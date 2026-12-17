import AppKit
import AVFoundation
import Combine

@MainActor
final class PlaybackClock: ObservableObject {
    @Published fileprivate(set) var position: Double = 0
}

/// 목록·재생기를 메뉴바와 편집 창에서 공유한다. 창을 닫아도 재생 위치를 유지한다.
@MainActor
final class RecordingLibrary: ObservableObject {
    @Published private(set) var items: [SavedRecording] = []
    @Published private(set) var selected: SavedRecording?
    @Published private(set) var transcripts: [SavedTranscript] = []
    @Published private(set) var minutesFolders: Set<URL> = []
    private(set) var transcriptByFolder: [URL: URL] = [:]
    @Published private(set) var documentRevision = UUID()
    private var revisions: [(previous: UUID, folder: URL, memoOnly: Bool)] = []

    /// 연속 갱신은 한 번에 반영한다. 전체 갱신 또는 오래된 버전은 파일 상태를 다시 확인한다.
    func documentChanges(since revision: UUID, includingMemos: Bool = true) -> Set<URL>? {
        if revision == documentRevision { return [] }
        guard let index = revisions.firstIndex(where: { $0.previous == revision }) else { return nil }
        return Set(revisions[index...].compactMap { includingMemos || !$0.memoOnly ? $0.folder : nil })
    }
    private var completedTranscripts: Set<URL> = []
    var isBrowsingRecordings = false
    var activeRecordingFolder: URL?
    private(set) var removingFolders = Set<URL>()
    var canModifyRecording: ((URL) -> Bool)?

    func canModify(_ recording: SavedRecording) -> Bool {
        recording.folder != activeRecordingFolder && canModifyRecording?(recording.folder) != false
    }

    func withTranscriptEdit(_ recording: SavedRecording, perform: () async throws -> Void) async throws {
        guard !isBusy, !isLoading, selected == recording, canModify(recording), !recording.transcriptOutdated else {
            throw RecordingError.invalid("녹음 작업을 마친 뒤 전사를 수정하세요.")
        }
        isBusy = true
        defer { isBusy = false }
        try await perform()
    }
    @Published private(set) var duration: Double = 0
    @Published private(set) var canCreateCompactAudio = false
    let clock = PlaybackClock()
    private(set) var position: Double {
        get { clock.position }
        set { if clock.position != newValue { clock.position = newValue } }
    }
    @Published private(set) var isPlaying = false
    struct SpeakerSample: Equatable {
        let speaker: String
        let start: Double
        let end: Double
    }
    @Published private(set) var speakerSample: SpeakerSample?
    @Published private(set) var isPreparingSample = false
    private var sampleRequest = UUID()
    @Published private(set) var isBusy = false
    @Published private(set) var isLoading = false
    @Published private(set) var underMemoryPressure = false
    @Published private var expiringBackups = false
    var allowBackupRestore: (() -> Bool)?
    var onBackupRestore: ((Bool) -> Void)?
    @Published var message: String?
    @Published var name = ""
    var canApplyName: Bool {
        guard let selected else { return false }
        return name != selected.title || selected.folder.lastPathComponent != selected.title
    }
    @Published var trimStart: Double = 0
    @Published var trimEnd: Double = 0
    @Published private(set) var waveform: [Float] = []
    @Published private(set) var longSilenceSeconds: Double?
    @Published private(set) var quality: RecordingQuality?
    @Published var playbackRate: Float = 1 {
        didSet {
            if isPlaying, speakerSample == nil, previewEnd == nil, !startingRange { player?.rate = playbackRate }
        }
    }
    @Published var skipSilence = false
    private var silence = PlaybackSilence()
    @Published private(set) var bookmarks: [RecordingBookmark] = []
    @Published private(set) var captures: [MeetingCapture] = []
    @Published private(set) var ranges: [RecordingRange] = []
    @Published private(set) var repeatingRange: RecordingRange?
    @Published private(set) var isLoadingWaveform = false
    var onChange: ((SavedRecording, SavedRecording) -> Void)?
    var beforeFolderChange: (() throws -> Void)?
    var onRemove: ((SavedRecording) -> Void)?

    @Published private(set) var baseFolder: URL
    private var stores: [URL: RecordingStore]
    var storageRoots: Set<URL> { Set(stores.keys) }
    private(set) var cleaningFolders = Set<URL>()
    private var player: AVPlayer?
    private var observer: Any?
    private var endObserver: NSObjectProtocol?
    private var cleanupTimer: Timer?
    private var selectionGeneration = UUID()
    private var refreshGeneration = UUID()
    private var waveformTask: Task<Void, Never>?
    private var waveformRequested = false
    private var previewEnd: Double?
    private var scrubbing = false
    private var resumeAfterScrubbing = false
    private var resumePreviewEnd: Double?
    private let playbackMuted: Bool
    private let waveformCache: WaveformCache?
    private var history: PlaybackHistory
    private var startingRange = false
    private var termination: AnyCancellable?

    init(baseFolder: URL, folders: [URL]? = nil, automaticMaintenance: Bool = true, playbackMuted: Bool = false,
         resumeDefaults: UserDefaults? = nil) {
        self.baseFolder = baseFolder.resolvingSymlinksInPath().standardizedFileURL
        self.playbackMuted = playbackMuted
        waveformCache = automaticMaintenance ? .standard : nil
        history = PlaybackHistory(defaults: resumeDefaults ?? (automaticMaintenance && !LaunchMode.isCheck ? .standard : nil))
        stores = [:]
        for root in folders ?? [baseFolder] {
            let root = root.resolvingSymlinksInPath().standardizedFileURL
            stores[root] = RecordingStore(baseFolder: root)
        }
        guard automaticMaintenance else { return }
        termination = NotificationCenter.default.publisher(for: NSApplication.willTerminateNotification)
            .sink { [weak self] _ in self?.history.flush() }
        Task { await refresh(); await cleanup() }
        // 앱을 종료한 동안 만료된 ZIP은 다음 실행 때 정리한다.
        let timer = Timer(timeInterval: 6 * 60 * 60, repeats: true) { [weak self] _ in
            Task { @MainActor in await self?.cleanup() }
        }
        timer.tolerance = 60
        RunLoop.main.add(timer, forMode: .common)
        cleanupTimer = timer
    }

    deinit {
        if let observer { player?.removeTimeObserver(observer) }
        if let endObserver { NotificationCenter.default.removeObserver(endObserver) }
        cleanupTimer?.invalidate()
        waveformTask?.cancel()
    }

    func refresh(select folder: URL? = nil) async {
        let generation = UUID()
        refreshGeneration = generation
        var found: [SavedRecording] = []
        for store in stores.values {
            do { found += try await store.list() }
            catch { audioLog.error("저장 폴더 조회 실패: \(error.localizedDescription, privacy: .public)") }
        }
        guard generation == refreshGeneration else { return }
        items = found.filter { $0.folder != activeRecordingFolder && !removingFolders.contains($0.folder) }
            .sorted { $0.createdAt > $1.createdAt }
        refreshTranscripts()
        let desired = (folder ?? selected?.folder)?.resolvingSymlinksInPath().standardizedFileURL
        if let item = items.first(where: { $0.folder == desired }) ?? items.first,
           selected != item || player == nil {
            await select(item)
        } else if items.isEmpty { unload(); selected = nil }
    }

    func refreshTranscripts(completed: URL? = nil) {
        if let completed { completedTranscripts.insert(completed) }
        let titles = Dictionary(items.map { ($0.folder, $0.title) }, uniquingKeysWith: { first, _ in first })
        var seen = Set<URL>()
        minutesFolders = Set(items.filter { FileManager.default.fileExists(atPath: $0.folder.appendingPathComponent(MeetingDocuments.minutesName).path) }.map(\.folder))
        transcriptByFolder = Dictionary(items.compactMap { item in
            MeetingDocuments.transcriptURL(in: item.folder).map { (item.folder, $0) }
        }, uniquingKeysWith: { first, _ in first })
        let candidates = Array(transcriptByFolder.values) + completedTranscripts
        transcripts = candidates.compactMap { candidate -> SavedTranscript? in
            let url = candidate.resolvingSymlinksInPath().standardizedFileURL
            guard seen.insert(url).inserted,
                  let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .contentModificationDateKey]),
                  values.isRegularFile == true else { return nil }
            let title = [Transcriber.transcriptName, MeetingDocuments.legacyTranscriptName].contains(url.lastPathComponent)
                ? (titles[url.deletingLastPathComponent()] ?? url.deletingLastPathComponent().lastPathComponent)
                : url.deletingPathExtension().lastPathComponent
            return SavedTranscript(url: url, title: title, modifiedAt: values.contentModificationDate ?? .distantPast)
        }.sorted(by: SavedTranscript.newestFirst)
        completedTranscripts = completedTranscripts.intersection(transcripts.map(\.url))
        revisions.removeAll(keepingCapacity: true)
        documentRevision = UUID()
    }

    func refreshDocument(at output: URL) async {
        let file = output.resolvingSymlinksInPath().standardizedFileURL
        let folder = file.deletingLastPathComponent()
        guard let index = items.firstIndex(where: { $0.folder == folder }) else {
            if file.lastPathComponent != MeetingDocuments.minutesName { completedTranscripts.insert(file) }
            await refresh()
            return
        }

        if file.lastPathComponent == MeetingDocuments.minutesName {
            minutesFolders.insert(folder)
        } else if let values = try? file.resourceValues(forKeys: [.isRegularFileKey, .contentModificationDateKey]),
                  values.isRegularFile == true {
            let original = items[index]
            if original.transcriptOutdated, let updated = try? RecordingStore.recording(in: folder) {
                items[index] = updated
                if selected?.folder == folder { selected = updated }
            }
            let transcript = SavedTranscript(url: file, title: items[index].title,
                                             modifiedAt: values.contentModificationDate ?? .distantPast)
            let previous = transcriptByFolder.updateValue(file, forKey: folder)
            var remaining = transcripts.filter { $0.url != file && $0.url != previous }
            let insertion = remaining.firstIndex { SavedTranscript.newestFirst(transcript, $0) } ?? remaining.endIndex
            remaining.insert(transcript, at: insertion)
            transcripts = remaining
        }
        documentDidChange(in: folder)
    }

    func memoDidChange(in folder: URL) { documentDidChange(in: folder, memoOnly: true) }

    private func documentDidChange(in folder: URL, memoOnly: Bool = false) {
        if revisions.count == 64 { revisions.removeFirst() }
        revisions.append((documentRevision, folder, memoOnly))
        documentRevision = UUID()
    }

    func changeStorage(to folder: URL, folders: [URL]) async {
        guard !isBusy else { return }
        pause()
        baseFolder = folder.resolvingSymlinksInPath().standardizedFileURL
        for root in folders {
            let root = root.resolvingSymlinksInPath().standardizedFileURL
            if stores[root] == nil { stores[root] = RecordingStore(baseFolder: root) }
        }
        await refresh()
        await cleanup()
    }

    private func store(for recording: SavedRecording) throws -> RecordingStore {
        let root = recording.folder.deletingLastPathComponent().resolvingSymlinksInPath().standardizedFileURL
        guard let store = stores[root] else { throw RecordingError.invalid("이 녹음의 저장 위치를 찾지 못했습니다.") }
        return store
    }

    func select(_ item: SavedRecording) async {
        guard !isBusy else { return }
        unload()
        let generation = UUID()
        selectionGeneration = generation
        selected = item
        name = item.title
        bookmarks = (try? RecordingBookmarks.read(in: item.folder)) ?? []
        captures = (try? MeetingCaptures.read(in: item.folder)) ?? []
        quality = try? RecordingQuality.read(in: item.folder)
        isLoading = true
        message = nil
        do {
            let metadata = try await RecordingStore.playbackMetadata(for: item)
            guard generation == selectionGeneration else { return }
            let length = metadata.duration
            canCreateCompactAudio = metadata.canCreateCompactAudio
            duration = length
            do { ranges = try RecordingRanges.read(in: item.folder).compactMap { $0.playable(in: length) } }
            catch { message = "중요 구간을 열지 못했습니다. \(error.localizedDescription)" }
            trimStart = 0
            trimEnd = length
            let player = AVPlayer(url: item.audio)
            player.currentItem?.audioTimePitchAlgorithm = .timeDomain
            player.isMuted = playbackMuted
            player.automaticallyWaitsToMinimizeStalling = false
            self.player = player
            let resume = history.open(item, duration: length)
            if resume > 0 { seekPlayer(to: resume) }
            observer = player.addPeriodicTimeObserver(forInterval: CMTime(seconds: 0.1, preferredTimescale: 600), queue: .main) {
                [weak self, weak player] time in
                Task { @MainActor in
                    guard let self, self.player === player, self.isPlaying, !self.isPreparingSample,
                          !self.scrubbing, !self.startingRange, time.seconds.isFinite else { return }
                    self.position = min(max(time.seconds, 0), self.duration)
                    if self.repeatingRange != nil { return }
                    if let end = self.previewEnd, time.seconds >= end {
                        self.pause()
                        self.seekPlayer(to: end)
                    } else if self.previewEnd == nil {
                        self.history.update(self.position, duration: self.duration)
                        if self.skipSilence, let target = self.silence.target(at: time.seconds) {
                            self.seek(to: target)
                        }
                    }
                }
            }
            endObserver = NotificationCenter.default.addObserver(forName: AVPlayerItem.didPlayToEndTimeNotification,
                                                                 object: player.currentItem, queue: .main) { [weak self, weak player] _ in
                Task { @MainActor in
                    guard let self, let player, self.player === player, self.isPlaying,
                          !self.isPreparingSample, !self.startingRange else { return }
                    if let range = self.repeatingRange {
                        self.startRange(range, player: player)
                        return
                    }
                    if self.previewEnd == nil {
                        self.position = self.duration
                        self.history.update(0, duration: self.duration)
                    }
                    self.pause()
                }
            }
            if waveformRequested { startWaveform(item, duration: length, generation: generation) }
        } catch {
            guard generation == selectionGeneration else { return }
            message = "재생할 수 없습니다: \(error.localizedDescription)"
        }
        if generation == selectionGeneration { isLoading = false }
    }

    func requestWaveform() {
        waveformRequested = true
        guard !underMemoryPressure, waveformTask == nil, waveform.isEmpty, let selected, duration > 0 else { return }
        startWaveform(selected, duration: duration, generation: selectionGeneration)
    }

    /// 화면에 필요한 분석만 메모리 여유가 돌아온 뒤 다시 요청한다. 재생과 녹음은 유지한다.
    func setMemoryPressure(_ limited: Bool) {
        guard limited != underMemoryPressure else { return }
        underMemoryPressure = limited
        if limited {
            waveformTask?.cancel()
            waveformTask = nil
            isLoadingWaveform = false
            waveform = []
            longSilenceSeconds = nil
            silence = PlaybackSilence()
        } else if waveformRequested {
            requestWaveform()
        }
    }

    func hideWaveform() {
        waveformRequested = false
        waveformTask?.cancel()
        waveformTask = nil
        isLoadingWaveform = false
    }

    private func startWaveform(_ item: SavedRecording, duration: Double, generation: UUID) {
        guard !underMemoryPressure else { return }
        isLoadingWaveform = true
        waveformTask = Task { [weak self, waveformCache] in
            let analysis = try? await RecordingWaveform.analyze(item, duration: duration, cache: waveformCache)
            guard !Task.isCancelled, let self, self.selectionGeneration == generation else { return }
            self.silence = analysis?.silence ?? PlaybackSilence()
            self.waveform = analysis?.peaks ?? []
            self.longSilenceSeconds = self.waveform.isEmpty ? nil : min(duration, self.silence.longSilenceSeconds)
            self.isLoadingWaveform = false
            self.waveformTask = nil
        }
    }

    func togglePlayback() {
        guard !isBusy, let player else { return }
        if isPlaying || isPreparingSample { pause(); return }
        previewEnd = nil
        if position >= duration - 0.05 { seek(to: 0) }
        player.playImmediately(atRate: playbackRate)
        isPlaying = true
    }

    func playDiagnostic(at start: Double) {
        guard !isBusy, let player, duration > 0 else { return }
        pause()
        seekPlayer(to: max(0, start - 2))
        previewEnd = duration
        player.playImmediately(atRate: 1)
        isPlaying = true
    }

    func pause() {
        history.flush()
        sampleRequest = UUID()
        player?.pause()
        if repeatingRange != nil {
            player?.currentItem?.forwardPlaybackEndTime = .invalid
            repeatingRange = nil
            startingRange = false
        }
        isPlaying = false
        isPreparingSample = false
        previewEnd = nil
        speakerSample = nil
    }

    func seek(to seconds: Double) {
        guard player != nil, duration > 0, seconds.isFinite else { return }
        if speakerSample != nil || repeatingRange != nil { pause() }
        seekPlayer(to: seconds)
        if previewEnd == nil { history.update(position, duration: duration) }
    }

    private func seekPlayer(to seconds: Double) {
        guard let player, duration > 0, seconds.isFinite else { return }
        position = min(max(seconds, 0), duration)
        player.seek(to: CMTime(seconds: position, preferredTimescale: 48_000),
                    toleranceBefore: .zero, toleranceAfter: .zero)
    }

    func scrub(to seconds: Double) {
        position = min(max(seconds, 0), duration)
        if !scrubbing { seek(to: position) }
    }

    func scrubbingChanged(_ editing: Bool) {
        if editing {
            // 화자 미리듣기 중 직접 탐색하면 해당 샘플 재생을 끝낸다.
            resumeAfterScrubbing = isPlaying && speakerSample == nil && repeatingRange == nil
            resumePreviewEnd = previewEnd
            pause()
            scrubbing = true
        } else {
            scrubbing = false
            if resumePreviewEnd != nil { seekPlayer(to: position) }
            else { seek(to: position) }
            if resumeAfterScrubbing, resumePreviewEnd == nil || position < resumePreviewEnd! {
                previewEnd = resumePreviewEnd
                player?.playImmediately(atRate: previewEnd == nil ? playbackRate : 1)
                isPlaying = true
            }
            resumeAfterScrubbing = false
            resumePreviewEnd = nil
        }
    }

    func previewSelection(fromCurrent: Bool = false) {
        guard validTrim, let player else { return }
        pause()
        let start = fromCurrent && position >= trimStart && position < trimEnd - 0.05 ? position : trimStart
        seekPlayer(to: start)
        previewEnd = trimEnd
        player.play()
        isPlaying = true
    }

    func playSample(_ segment: Transcriber.Segment) {
        guard !isBusy, !isLoading, let player, let selected else { return }
        if speakerSample?.speaker == segment.speaker { pause(); return }
        pause()
        let start = max(0, segment.start - selected.mainOffset)
        let end = min(duration, segment.end - selected.mainOffset, start + 8)
        guard start.isFinite, end.isFinite, end > start, start < duration else {
            message = "이 발화는 현재 편집된 재생 범위 밖에 있습니다."; return
        }
        message = nil
        position = start
        speakerSample = SpeakerSample(speaker: segment.speaker, start: start, end: end)
        isPreparingSample = true
        let request = UUID()
        sampleRequest = request
        // 이전 seek 완료가 나중에 도착해 다른 화자를 재생하지 않도록 요청을 구분한다.
        player.seek(to: CMTime(seconds: start, preferredTimescale: 48_000),
                    toleranceBefore: .zero, toleranceAfter: .zero) { [weak self, weak player] finished in
            Task { @MainActor in
                guard let self, let player, self.player === player, self.sampleRequest == request else { return }
                guard finished else { self.pause(); return }
                self.isPreparingSample = false
                self.previewEnd = end
                player.play()
                self.isPlaying = true
            }
        }
    }

    func playRange(_ range: RecordingRange) {
        guard !isBusy, !isLoading, let player, let range = range.playable(in: duration) else { return }
        pause()
        repeatingRange = range
        player.currentItem?.forwardPlaybackEndTime = CMTime(seconds: range.end, preferredTimescale: 48_000)
        isPlaying = true
        startRange(range, player: player)
    }

    // AVPlayer가 B에서 정지할 때만 A로 이동한다. 반복용 고빈도 타이머가 필요 없다.
    private func startRange(_ range: RecordingRange, player: AVPlayer) {
        startingRange = true
        position = range.start
        let request = UUID()
        sampleRequest = request
        player.seek(to: CMTime(seconds: range.start, preferredTimescale: 48_000),
                    toleranceBefore: .zero, toleranceAfter: .zero) { [weak self, weak player] finished in
            Task { @MainActor in
                guard let self, let player, self.player === player, self.sampleRequest == request,
                      self.repeatingRange == range else { return }
                guard finished else { self.pause(); return }
                self.startingRange = false
                player.playImmediately(atRate: self.playbackRate)
            }
        }
    }

    @discardableResult
    func saveRange(_ range: RecordingRange, removing: Bool = false) -> Bool {
        guard let selected, canModify(selected), !isBusy, !isLoading else { return false }
        do {
            guard !RecordingRecovery.isPending(in: selected.folder),
                  try RecordingStore.recording(in: selected.folder) == selected else {
                throw RecordingError.invalid("복구를 마치고 녹음 목록을 새로 고친 뒤 다시 시도하세요.")
            }
            ranges = try RecordingRanges.updating(range, removing: removing, in: selected.folder, duration: duration)
                .compactMap { $0.playable(in: duration) }
            if repeatingRange?.id == range.id { pause() }
            return true
        } catch { message = error.localizedDescription; return false }
    }

    var validTrim: Bool {
        duration > 0 && trimStart.isFinite && trimEnd.isFinite && trimStart >= 0 &&
        trimEnd <= duration + 0.01 && trimEnd - trimStart >= 0.1
    }
    var canTrim: Bool { validTrim && (trimStart > 0.001 || trimEnd < duration - 0.001) }
    var hasOtherTracks: Bool {
        guard let selected else { return false }
        return RecordingStore.trackNames.contains { FileManager.default.fileExists(atPath: selected.folder.appendingPathComponent($0).path) }
    }

    func setFavorite(_ recording: SavedRecording, enabled: Bool) {
        guard !isBusy, !isLoading, canModify(recording), recording.favorite != enabled,
              let index = items.firstIndex(of: recording) else { return }
        do {
            try RecordingFavorite.set(enabled, for: recording)
            items[index].favorite = enabled
            if selected?.folder == recording.folder { selected = items[index] }
        } catch { message = error.localizedDescription }
    }

    func saveBookmark(_ mark: RecordingBookmark, removing: Bool = false) {
        guard let selected, canModify(selected), !isBusy, !isLoading else { return }
        do {
            var updated = try RecordingBookmarks.read(in: selected.folder)
            updated.removeAll { $0.id == mark.id }
            if !removing {
                updated.append(mark)
                updated.sort { $0.time < $1.time }
            }
            try RecordingBookmarks.save(updated, in: selected.folder)
            bookmarks = updated
        } catch { message = error.localizedDescription }
    }

    /// 이미지는 휴지통으로 옮긴 뒤 목록에서 뺀다.
    func removeCapture(_ capture: MeetingCapture) {
        guard let selected, canModify(selected), !isBusy, !isLoading else { return }
        do {
            let file = selected.folder.appendingPathComponent(capture.file)
            if FileManager.default.fileExists(atPath: file.path) {
                try FileManager.default.trashItem(at: file, resultingItemURL: nil)
            }
            let updated = try MeetingCaptures.read(in: selected.folder).filter { $0.id != capture.id }
            try MeetingCaptures.save(updated, in: selected.folder)
            captures = updated
        } catch { message = "캡처를 삭제하지 못했습니다. \(error.localizedDescription)" }
    }

    func exportClip(to destination: URL) async -> Bool {
        guard let selected, canModify(selected), !isBusy, canTrim else { return false }
        pause()
        isBusy = true
        defer { isBusy = false }
        do {
            try await TranscriptClip.export(selected, start: trimStart, end: trimEnd, to: destination,
                                            managedFolders: Array(stores.keys))
            message = "선택한 구간을 \(destination.lastPathComponent)에 저장했습니다."
            return true
        } catch {
            message = error.localizedDescription
            return false
        }
    }

    func canRemove(_ recordings: [SavedRecording]) -> Bool {
        !isBusy && !recordings.isEmpty && recordings.allSatisfy { item in
            canModify(item) && !stores.keys.contains(where: {
                $0 == item.folder || $0.path.hasPrefix(item.folder.path + "/")
            })
        }
    }

    /// 모든 항목을 먼저 확인하고, 중간에 볼륨 연결이 끊기면 이동하지 못한 항목을 남긴다.
    @discardableResult
    func moveToTrash(_ recordings: [SavedRecording],
                     move: @escaping @Sendable (URL) throws -> Void = {
                         try FileManager.default.trashItem(at: $0, resultingItemURL: nil)
                     }) async -> Set<URL> {
        let ids = Set(recordings.map(\.folder))
        guard canRemove(recordings), ids.count == recordings.count, ids.isSubset(of: Set(items.map(\.folder))) else {
            message = "녹음이나 작업이 끝난 뒤 목록을 새로 고치고 다시 선택하세요."
            return []
        }
        isBusy = true
        removingFolders = ids
        var removed = Set<URL>()
        var failure: String?
        let previous = selected?.folder
        let previousIndex = items.firstIndex { $0.folder == previous } ?? 0
        do {
            try beforeFolderChange?()
            for item in recordings {
                try await store(for: item).validateChange(item)
            }
            if let previous, ids.contains(previous) { unload() }
            for item in recordings {
                guard canModify(item) else { throw RecordingError.invalid("‘\(item.title)’에 진행 중인 작업이 있습니다.") }
                try await store(for: item).trash(item, move: move)
                removed.insert(item.folder)
                onRemove?(item)
            }
        } catch { failure = error.localizedDescription }
        removingFolders = []
        isBusy = false
        let remaining = items.filter { !removed.contains($0.folder) }
        let next = remaining.isEmpty ? nil : remaining[min(previousIndex, remaining.count - 1)].folder
        await refresh(select: previous.flatMap { removed.contains($0) ? next : $0 })
        if let failure {
            message = "\(recordings.count)개 중 \(removed.count)개를 휴지통으로 옮겼습니다. \(failure)"
        } else {
            message = "녹음 \(removed.count)개를 휴지통으로 옮겼습니다."
        }
        return removed
    }

    func rename() async {
        guard let original = selected, canModify(original), !isBusy, canApplyName else { return }
        do { try beforeFolderChange?() }
        catch { message = error.localizedDescription; return }
        isBusy = true
        let previous = position
        unload()
        do {
            let updated = try await store(for: original).rename(original, to: name)
            isBusy = false
            onChange?(original, updated)
            await refresh(select: updated.folder)
            seekPlayer(to: previous)
            message = "녹음 폴더와 전체 파일의 이름을 바꿨습니다."
        } catch {
            isBusy = false
            await select(original)
            seekPlayer(to: previous)
            message = error.localizedDescription
        }
    }

    func createCompactAudio() async {
        guard let selected, !isBusy, canCreateCompactAudio, canModify(selected) else { return }
        isBusy = true
        defer { isBusy = false }
        message = "용량을 줄인 버전을 만들고 있습니다…"
        do {
            let result = try await store(for: selected).createCompactAudio(for: selected)
            canCreateCompactAudio = false
            let original = ByteCountFormatter.string(fromByteCount: Int64(result.originalBytes), countStyle: .file)
            let compact = ByteCountFormatter.string(fromByteCount: Int64(result.compactBytes), countStyle: .file)
            message = "같은 폴더에 ‘용량 줄인 버전.m4a’를 저장했습니다. 원본 \(original) → 축소본 \(compact)"
        } catch {
            message = "용량 줄이기 실패: \(error.localizedDescription)"
        }
    }

    @discardableResult
    func trim(includingTracks: Bool) async -> Bool {
        guard let original = selected, canModify(original), !isBusy, canTrim else { return false }
        let start = trimStart, end = trimEnd
        isBusy = true
        unload()
        message = "원본을 백업하고 선택한 구간을 저장하고 있습니다…"
        do {
            let updated = try await store(for: original).trim(original, start: start, end: end, includingTracks: includingTracks)
            isBusy = false
            onChange?(original, updated)
            await refresh(select: updated.folder)
            message = includingTracks
                ? "전체와 개별 트랙을 함께 잘랐습니다. 기존 회의록을 포함한 원본은 백업에 30일간 보관됩니다."
                : "전체 파일만 잘랐습니다. 개별 트랙은 유지하며 남긴 구간만 전사합니다. 이전 문서와 원본은 백업에 30일간 보관됩니다."
            return true
        } catch {
            isBusy = false
            await select(original)
            trimStart = min(start, max(0, duration - 0.1))
            trimEnd = min(end, duration)
            message = "편집하지 못했습니다: \(error.localizedDescription)"
            return false
        }
    }

    func openBackups() {
        let root = selected?.folder.deletingLastPathComponent() ?? baseFolder
        let folder = root.appendingPathComponent("백업", isDirectory: true)
        do {
            if !FileManager.default.fileExists(atPath: root.path), root != RecordingStorage.defaultFolder {
                throw RecordingError.invalid("백업을 열 저장 위치를 찾지 못했습니다. 디스크 연결을 확인하세요.")
            }
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            NSWorkspace.shared.open(folder)
        } catch { message = error.localizedDescription }
    }

    func exportMinutes(_ format: MinutesExport, recording: SavedRecording) async {
        guard !isBusy, selected == recording, canModify(recording), activeRecordingFolder == nil else { return }
        isBusy = true
        defer { isBusy = false }
        do {
            try beforeFolderChange?()
            let freshness = await MeetingMinutesFreshness.check(recording)
            if let warning = freshness.warning {
                let alert = NSAlert()
                alert.messageText = freshness.title
                alert.informativeText = "\(warning) 저장된 회의록을 그대로 내보낼까요?"
                alert.addButton(withTitle: "취소")
                alert.addButton(withTitle: "그대로 내보내기")
                guard alert.runModal() == .alertSecondButtonReturn else { return }
            }
            guard let destination = format.chooseDestination(for: recording) else { return }
            try await format.write(recording, to: destination, roots: storageRoots)
            message = "회의록을 저장했습니다. \(destination.path)"
        } catch { message = error.localizedDescription }
    }

    func recover(_ entry: RecoveryShelf.Entry, from shelf: RecoveryShelf, to target: URL?) async throws -> URL {
        guard !isBusy, !isLoading, activeRecordingFolder == nil else { throw RecoveryShelf.changed }
        try beforeFolderChange?()
        isBusy = true
        let affected = selected?.folder == entry.folder
        if affected { unload() }
        do {
            let folder = try await shelf.perform(entry, to: target, roots: storageRoots)
            if let original = entry.recording, let updated = try? RecordingStore.recording(in: folder) {
                onChange?(original, updated)
            }
            isBusy = false
            let managed = storageRoots.contains { $0.path == folder.deletingLastPathComponent().path }
            await refresh(select: managed && (affected || !isPlaying) ? folder : nil)
            return folder
        } catch {
            isBusy = false
            await refresh()
            throw error
        }
    }

    var canRestoreBackup: Bool {
        !isBusy && !isLoading && activeRecordingFolder == nil && !underMemoryPressure &&
            !expiringBackups && allowBackupRestore?() != false
    }

    @discardableResult
    func restoreBackup(_ entry: RecordingSpace.Entry) async throws -> SavedRecording {
        guard canRestoreBackup else {
            throw RecordingError.invalid("녹음과 진행 중인 작업이 끝나고 메모리 여유가 생기면 복원하세요.")
        }
        try beforeFolderChange?()
        isBusy = true
        onBackupRestore?(true)
        defer { onBackupRestore?(false) }
        do {
            let saved = try await RecordingBackupRestore.restore(entry, roots: storageRoots)
            isBusy = false
            await refresh(select: saved.folder)
            message = "‘\(saved.title)’ 녹음을 새 폴더에 복원했습니다."
            return saved
        } catch {
            isBusy = false
            throw error
        }
    }

    func cleanStorage(_ entries: [RecordingSpace.Entry]) async throws {
        guard !isBusy, !entries.isEmpty, activeRecordingFolder == nil,
              entries.compactMap(\.recording).allSatisfy(canModify) else {
            throw RecordingError.invalid("녹음·저장·편집 또는 선택한 녹음의 작업을 마친 뒤 다시 시도하세요.")
        }
        isBusy = true
        cleaningFolders = Set(entries.compactMap { $0.recording?.folder })
        defer { cleaningFolders = []; isBusy = false }
        do {
            try await RecordingSpace.clean(entries, roots: storageRoots)
        } catch {
            await updateCompactAvailability()
            throw error
        }
        await updateCompactAvailability()
    }

    private func updateCompactAvailability() async {
        guard let selected, cleaningFolders.contains(selected.folder) else { return }
        canCreateCompactAudio = (try? await RecordingStore.playbackMetadata(for: selected).canCreateCompactAudio) ?? false
    }

    private func cleanup() async {
        guard !isBusy, !expiringBackups else { return }
        expiringBackups = true
        defer { expiringBackups = false }
        for store in stores.values {
            guard !isBusy else { return }
            do { try await store.cleanupBackups() }
            catch { audioLog.error("만료 백업 정리 실패: \(error.localizedDescription, privacy: .public)") }
        }
    }

    private func unload() {
        pause()
        history.close()
        selectionGeneration = UUID()
        waveformTask?.cancel()
        waveformTask = nil
        waveform = []
        longSilenceSeconds = nil
        silence = PlaybackSilence()
        quality = nil
        bookmarks = []
        captures = []
        ranges = []
        isLoadingWaveform = false
        if let observer { player?.removeTimeObserver(observer) }
        observer = nil
        if let endObserver { NotificationCenter.default.removeObserver(endObserver) }
        endObserver = nil
        player?.replaceCurrentItem(with: nil)
        player = nil
        position = 0
        duration = 0
        canCreateCompactAudio = false
        trimStart = 0
        trimEnd = 0
        isLoading = false
        scrubbing = false
        resumeAfterScrubbing = false
        resumePreviewEnd = nil
    }

    static func time(_ seconds: Double) -> String {
        let value = max(0, seconds.isFinite ? seconds : 0)
        let hours = Int(value) / 3_600, minutes = Int(value) / 60 % 60
        return hours > 0 ? String(format: "%d:%02d:%04.1f", hours, minutes, value.truncatingRemainder(dividingBy: 60))
            : String(format: "%02d:%04.1f", Int(value) / 60, value.truncatingRemainder(dividingBy: 60))
    }
}

struct SavedTranscript: Identifiable, Equatable {
    var id: URL { url }
    let url: URL
    let title: String
    let modifiedAt: Date

    static func newestFirst(_ lhs: Self, _ rhs: Self) -> Bool {
        lhs.modifiedAt == rhs.modifiedAt ? lhs.url.path < rhs.url.path : lhs.modifiedAt > rhs.modifiedAt
    }
}
