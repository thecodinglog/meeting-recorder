import AVFoundation
import AppKit
import Combine
import OSLog
import UniformTypeIdentifiers

/// 녹음 중 자주 바뀌는 값(경과 시간·소리 크기).
/// Recorder가 직접 발행하면 값이 바뀔 때마다 앱 전체 장면과 닫힌 창까지 다시 계산된다(녹음 중 CPU의 대부분).
/// 이 값을 실제로 그리는 뷰만 따로 관찰하도록 분리한다.
@MainActor
final class RecordingMeter: ObservableObject {
    @Published fileprivate(set) var elapsedText = "00:00"
    @Published fileprivate(set) var systemLevel: Float = 0
    @Published fileprivate(set) var micLevel: Float = 0
    /// 지금 화면에 보이며 값을 관찰하는 뷰 수. 0이면 Recorder가 갱신 주기를 1초로 늦춘다.
    private(set) var liveViewers = 0 {
        didSet { if liveViewers != oldValue { onLiveViewersChange?() } }
    }
    fileprivate var onLiveViewersChange: (() -> Void)?
    func addLiveViewer() { liveViewers += 1 }
    func removeLiveViewer() { liveViewers = max(0, liveViewers - 1) }
}

/// 메뉴바 아이콘에 그릴 값. 아이콘은 한 번 바꿀 때마다 화면·Space마다 다시 그려져 비싸므로
/// (실측: 초당 네댓 번 바꾸면 녹음 중 메인 스레드 활동의 3분의 2), 경과 시간이 바뀌는 1초에 한 번만 갱신한다.
/// 녹음이 정상적으로 되고 있다는 것만 보여 주면 되므로 막대는 그 1초 동안 가장 컸던 소리를 나타낸다.
@MainActor
final class MenuBarMeter: ObservableObject {
    struct Value: Equatable {
        var elapsedText = "00:00"
        var systemLevel: Float = 0
        var micLevel: Float = 0
    }
    @Published fileprivate(set) var value = Value()
}

/// 메뉴바 상태와 녹음 시작·정지 흐름을 관리한다.
@MainActor
final class Recorder: ObservableObject, MeetingRecordingControl {
    @Published private(set) var isRecording = false
    @Published private(set) var isStarting = false
    @Published private(set) var isSaving = false {
        didSet { transcriptionQueue.setSavingRecording(isSaving) }
    }
    @Published private(set) var message: String?
    @Published private(set) var needsPermission = false
    @Published private(set) var lastRecording: URL?
    @Published private(set) var recordingMicrophone = false
    @Published private(set) var microphoneMuted = false
    var microphoneIncluded: Bool { recordingMicrophone && !microphoneMuted }
    @Published private(set) var systemMuted = false
    var systemIncluded: Bool { !systemMuted }
    @Published private(set) var lastTranscript: URL?
    /// 경과 시간·소리 크기는 meter가 발행한다. 화면에 계속 갱신해 보여 줄 뷰는 meter를 관찰한다.
    let meter = RecordingMeter()
    /// 메뉴바 아이콘 전용 값. 1초에 한 번만 바뀐다.
    let menuBarMeter = MenuBarMeter()
    /// 현재 값만 읽는다. 바뀌어도 Recorder를 관찰하는 뷰는 다시 그려지지 않는다.
    var elapsedText: String { meter.elapsedText }
    var systemLevel: Float { meter.systemLevel }
    var micLevel: Float { meter.micLevel }
    @Published private(set) var transcriptionError: String?
    @Published private(set) var transcriptionDiagnostics: URL?
    @Published var includeMicrophone = UserDefaults.standard.object(forKey: "includeMicrophone") as? Bool ?? true {
        didSet { UserDefaults.standard.set(includeMicrophone, forKey: "includeMicrophone") }
    }
    // 기본은 꺼짐. 켜고 끈 값은 다음 실행에도 유지한다.
    @Published var autoTranscribe = UserDefaults.standard.bool(forKey: "autoTranscribe") {
        didSet { UserDefaults.standard.set(autoTranscribe, forKey: "autoTranscribe") }
    }
    @Published var waitForPower = UserDefaults.standard.object(forKey: "queue.waitForPower") as? Bool ?? true {
        didSet {
            UserDefaults.standard.set(waitForPower, forKey: "queue.waitForPower")
            updateResourceHolds()
        }
    }
    @Published var waitUntilRecorded = UserDefaults.standard.object(forKey: "queue.waitUntilRecorded") as? Bool ?? true {
        didSet {
            UserDefaults.standard.set(waitUntilRecorded, forKey: "queue.waitUntilRecorded")
            updateResourceHolds()
        }
    }
    @Published var autoTranscriptionTrack = TranscriptionTrack(rawValue: UserDefaults.standard.string(forKey: "transcription.autoTrack") ?? "") ?? .full {
        didSet { UserDefaults.standard.set(autoTranscriptionTrack.rawValue, forKey: "transcription.autoTrack") }
    }
    @Published var preventSleepWhileRecording = UserDefaults.standard.object(forKey: "preventSleepWhileRecording") as? Bool ?? true {
        didSet {
            UserDefaults.standard.set(preventSleepWhileRecording, forKey: "preventSleepWhileRecording")
            recordingActivity.update(isRecording: isRecording, preventSleep: preventSleepWhileRecording,
                                     keepDisplayOn: keepDisplayOnWhileRecording)
        }
    }
    // 기본은 꺼짐. 화면이 꺼져도 잠자기만 막으면 녹음은 이어지고, 화면을 켜 두면 배터리를 더 쓴다.
    @Published var keepDisplayOnWhileRecording = UserDefaults.standard.bool(forKey: "keepDisplayOnWhileRecording") {
        didSet {
            UserDefaults.standard.set(keepDisplayOnWhileRecording, forKey: "keepDisplayOnWhileRecording")
            recordingActivity.update(isRecording: isRecording, preventSleep: preventSleepWhileRecording,
                                     keepDisplayOn: keepDisplayOnWhileRecording)
        }
    }

    let transcriptionQueue: TranscriptionQueue
    private var transcriptionUpdates: AnyCancellable?
    var transcribingCount: Int { transcriptionQueue.pendingCount }
    var transcribingSource: URL? { transcriptionQueue.current?.source }
    var isTranscribing: Bool { transcribingCount > 0 || transcriptionQueue.isProcessing }
    var canAddTranscriptions: Bool {
        !recovering && !quitAfterSave && transcriptionQueue.acceptsWork
    }
    private var libraryUpdates = Set<AnyCancellable>()

    /// 점검용(--snapshot): 실제 녹음 없이 '녹음 중' 화면만 보여 준다.
    func previewRecordingState() {
        isRecording = true
        recordingMicrophone = true
        meter.elapsedText = "27:14"
        meter.systemLevel = 0.58
        meter.micLevel = 0.31
        menuBarMeter.value = .init(elapsedText: "27:14", systemLevel: 0.58, micLevel: 0.31)
    }

    let watcher = MeetingWatcher()
    let windowCapture = MeetingWindowCapture()
    private let floatingPanel = RecordingFloatingPanel()
    /// 녹음 중 작은 창을 띄울지 기억한다. 켜 두면 다음 녹음에서도 자동으로 뜬다.
    @Published var showsFloatingPanel = UserDefaults.standard.bool(forKey: "floatingPanel") {
        didSet {
            UserDefaults.standard.set(showsFloatingPanel, forKey: "floatingPanel")
            updateFloatingPanel()
        }
    }
    let alerts = RecordingAlertMonitor()
    private var resources: ResourceMonitor?
    let notes = MeetingNotesModel()
    let library: RecordingLibrary
    let storage: RecordingStorage
    @Published private(set) var storageMessage: String?
    private var storageUpdates: AnyCancellable?

    private var capture: AudioCapture?
    private var sink: AudioSink?
    private var destination: RecordingDestination?
    private static let protectedNotice = "이 Mac에 녹음 중입니다. 종료 후 선택한 저장 위치로 옮깁니다."
    private var timer: Timer?
    private var timerIsFast = false
    private var startedAt: Double?
    @Published private var pausedAt: Double?
    var isPaused: Bool { pausedAt != nil }
    private var elapsed: TimeInterval? {
        guard let startedAt, !isPaused else { return nil }
        return max(0, CMClockGetTime(CMClockGetHostTimeClock()).seconds - startedAt)
    }
    private let recordingActivity = RecordingActivity()
    private var rawSystemLevel: Float = 0
    private var rawMicLevel: Float = 0
    // 메뉴바 아이콘을 마지막으로 갱신한 뒤의 최대 소리 크기
    private var iconSystemPeak: Float = 0
    private var iconMicPeak: Float = 0
    @Published private var recovering = false
    @Published private(set) var recoveryErrors: [URL: String] = [:]
    @Published private var quitAfterSave = false
    private var isStopping = false
    private var stopAfterStart = false

    var baseFolder: URL { storage.folder }

    init(baseFolder: URL? = nil, queue: TranscriptionQueue? = nil, monitorMeetings: Bool = true) {
        transcriptionQueue = queue ?? TranscriptionQueue()
        storage = RecordingStorage(overrideFolder: baseFolder ?? LifecycleCheck.outputFolder?.appendingPathComponent("recordings", isDirectory: true))
        library = RecordingLibrary(baseFolder: storage.folder, folders: storage.folders, automaticMaintenance: !LaunchMode.isCheck)
        library.$isBusy.dropFirst().sink { [weak self] busy in
            self?.objectWillChange.send()
            if !busy, self?.quitAfterSave == true { Task { self?.finishQuitIfReady() } }
        }.store(in: &libraryUpdates)
        library.$selected.map { $0?.folder }.removeDuplicates().dropFirst()
            .sink { [weak self] _ in self?.objectWillChange.send() }.store(in: &libraryUpdates)
        storageUpdates = storage.objectWillChange.sink { [weak self] in self?.objectWillChange.send() }
        transcriptionUpdates = transcriptionQueue.objectWillChange.sink { [weak self] in self?.objectWillChange.send() }
        library.canModifyRecording = { [weak self] folder in
            guard let self else { return false }
            return !self.recovering && !self.hasPendingWork(in: folder)
        }
        library.allowBackupRestore = { [weak self] in self?.canChangeStorage == true }
        library.onBackupRestore = { [weak self] restoring in
            guard let self else { return }
            self.recovering = restoring
            self.isSaving = restoring
            if !restoring { self.finishQuitIfReady() }
        }
        if !LaunchMode.isCheck, queue == nil {
            resources = ResourceMonitor()
            resources?.onChange = { [weak self] in self?.updateResourceHolds() }
            updateResourceHolds()
        }
        meter.onLiveViewersChange = { [weak self] in self?.updateMeterTimerRate() }
        transcriptionQueue.canReadFolder = { [weak self] folder in self?.canProcess(folder) == true }
        transcriptionQueue.onFinish = { [weak self] item in
            guard let self else { return }
            if let output = item.output {
                let folder = output.deletingLastPathComponent()
                if item.request.kind == .transcription { self.lastTranscript = output }
                await self.library.refreshDocument(at: output)
                if self.library.selected?.folder == folder {
                    if item.request.kind == .minutes { self.notes.refreshMinutes(in: folder) }
                    else { self.notes.load(self.library.selected) }
                }
            } else if let error = item.error {
                self.transcriptionDiagnostics = item.diagnostics
                let description = "\(item.request.kind.title) 실패 · \(item.source.lastPathComponent): \(error)"
                self.transcriptionError = description
                self.message = description
                audioLog.error("\(description, privacy: .public)")
            }
        }
        transcriptionQueue.onDrain = { [weak self] in self?.finishQuitIfReady() }
        transcriptionQueue.onHold = { [weak self] in
            guard self?.quitAfterSave == true else { return }
            Task { self?.finishQuitIfReady() }
        }
        library.beforeFolderChange = { [weak self] in try self?.notes.persistProfileChanges() }
        library.onRemove = { [weak self] removed in
            guard let self else { return }
            if self.lastRecording?.deletingLastPathComponent() == removed.folder { self.lastRecording = nil }
            if self.lastTranscript?.deletingLastPathComponent() == removed.folder { self.lastTranscript = nil }
            if self.notes.folder == removed.folder { self.notes.load(nil) }
            self.transcriptionQueue.clearHistory(in: removed.folder)
        }
        library.onChange = { [weak self] original, updated in
            guard let self else { return }
            if self.notes.folder == original.folder { self.notes.load(updated) }
            if self.lastRecording?.deletingLastPathComponent() == original.folder { self.lastRecording = updated.audio }
            if self.lastTranscript?.deletingLastPathComponent() == original.folder {
                self.lastTranscript = MeetingDocuments.transcriptURL(in: updated.folder)
            }
            if updated.folder != original.folder || updated.editID != original.editID {
                self.transcriptionQueue.clearHistory(in: original.folder)
            }
        }
        // 점검용: --selftest <초> 로 실행하면 그 시간만큼 녹음하고 저장한 뒤 종료한다.
        let args = CommandLine.arguments
        if let i = args.firstIndex(of: "--selftest") {
            let seconds = args.count > i + 1 ? Double(args[i + 1]) ?? 5 : 5
            Task {
                try? await Task.sleep(for: .seconds(1))
                start()
                try? await Task.sleep(for: .seconds(seconds + 1))
                quit()
            }
        }
        // 점검용: --transcribe <녹음 폴더> 로 실행하면 그 폴더의 회의록만 만들고 종료한다.
        if let i = args.firstIndex(of: "--transcribe"), args.count > i + 1 {
            transcribe(URL(fileURLWithPath: args[i + 1], isDirectory: true))
            quitAfterSave = true
        }
        if monitorMeetings, !LaunchMode.isCheck || LaunchMode.isLifecycleCheck { watcher.attach(self) }
        LifecycleCheck.runIfRequested(self)
        if !LaunchMode.isCheck {
            recovering = true
            isSaving = true
            Task {
                let recovered = await RecordingRecovery.recover(in: storage.folders)
                recoveryErrors = recovered.failures
                if !recovered.folders.isEmpty {
                    lastRecording = recovered.folders.last?.appendingPathComponent("전체.m4a")
                    await library.refresh(select: recovered.folders.last)
                }
                var notices: [String] = []
                if !recovered.folders.isEmpty { notices.append("중단된 녹음 \(recovered.folders.count)개를 복구했습니다.") }
                if !recovered.errors.isEmpty {
                    notices.append("녹음 \(recovered.errors.count)개를 복구하지 못했습니다. 녹음 목록의 복구함에서 원본을 확인하고 다시 시도하세요.\n" + recovered.errors.prefix(2).joined(separator: "\n"))
                }
                if queue == nil, baseFolder == nil {
                    await transcriptionQueue.restorePending(in: storage.folders)
                    if let restored = transcriptionQueue.restoreMessage { notices.append(restored) }
                    if let error = transcriptionQueue.persistenceError { notices.append(error) }
                }
                if !notices.isEmpty { message = notices.joined(separator: "\n") }
                recovering = false
                isSaving = false
                finishQuitIfReady()
            }
        }
    }

    /// 녹음 폴더의 전체 파일이나 직접 고른 음성·영상에서 전사를 만든다.
    /// 여러 개를 요청하면 앞 작업이 끝난 뒤 차례로 진행한다.
    func transcribe(_ url: URL, track: TranscriptionTrack = .full, maxSpeakers: Int? = nil) {
        transcribe([url], track: track, maxSpeakers: maxSpeakers)
    }

    func transcribe(_ urls: [URL], track: TranscriptionTrack = .full, maxSpeakers: Int? = nil) {
        guard canAddTranscriptions, prepareQueue(for: urls) else { return }
        enqueueTranscriptions(urls, track: track, maxSpeakers: maxSpeakers)
    }

    private func canProcess(_ source: URL) -> Bool {
        let path = source.resolvingSymlinksInPath().standardizedFileURL.path
        func belongs(to folder: URL?) -> Bool {
            guard let folder else { return false }
            return path == folder.path || path.hasPrefix(folder.path + "/")
        }
        return !recovering && !belongs(to: library.activeRecordingFolder) &&
            !library.removingFolders.contains(where: { belongs(to: $0) }) &&
            !library.cleaningFolders.contains(where: { belongs(to: $0) }) &&
            !RecordingRecovery.isPending(in: source) &&
            !RecordingRecovery.isPending(in: source.deletingLastPathComponent()) &&
            !(library.isBusy && belongs(to: library.selected?.folder))
    }

    func hasPendingWork(in folder: URL) -> Bool {
        let path = folder.path
        if transcriptionQueue.processingFolder?.path == path { return true }
        return transcriptionQueue.items.contains { item in
            item.status.isPending && (item.source.path == path || item.source.path.hasPrefix(path + "/"))
        }
    }

    private func transcriptionRequest(_ url: URL, track: TranscriptionTrack, maxSpeakers: Int?,
                                      automatic: Bool = false) -> TranscriptionQueue.Request {
        .init(source: url, track: track, speakerEngine: SpeakerEngine.selected(), maxSpeakers: maxSpeakers,
              libraryFolder: LaunchMode.isCheck ? nil : baseFolder, managedFolders: storage.folders, automatic: automatic)
    }

    private func prepareQueue(for urls: [URL]) -> Bool {
        guard transcriptionQueue.acceptsWork else {
            message = transcriptionQueue.persistenceError ?? "작업 큐를 확인하세요."
            return false
        }
        let managed = urls.allSatisfy { url in
            url.hasDirectoryPath && storage.folders.contains(url.deletingLastPathComponent())
        }
        if !LaunchMode.isCheck, !managed {
            do { try storage.prepareForRecording() }
            catch { message = error.localizedDescription; return false }
        }
        if !isTranscribing {
            transcriptionError = nil
            transcriptionDiagnostics = nil
        }
        return true
    }

    private func enqueueTranscriptions(_ urls: [URL], track: TranscriptionTrack, maxSpeakers: Int?, automatic: Bool = false) {
        let available = urls.filter(canProcess)
        let added = transcriptionQueue.enqueue(available.map {
            transcriptionRequest($0, track: track, maxSpeakers: maxSpeakers, automatic: automatic)
        })
        if available.count != urls.count {
            message = "녹음·저장·편집 중이거나 복구가 필요한 파일을 제외했습니다."
        } else if added == 0 {
            message = "선택한 항목은 이미 작업 큐에 있습니다."
        }
    }

    func generateMinutes(_ recordings: [SavedRecording], track: TranscriptionTrack = .full, maxSpeakers: Int? = nil,
                         reviewed: [URL: MeetingMinutesRequest]? = nil) {
        guard canAddTranscriptions, !recordings.isEmpty else { return }
        guard reviewed != nil || !notes.privacy.enabled else {
            message = "개인정보 가림 미리보기에서 전송할 내용을 먼저 확인하세요."
            return
        }
        if recordings.contains(where: { $0.folder == notes.folder }) {
            do { try notes.persistProfileChanges() }
            catch { message = "화자 정보 저장 실패: \(error.localizedDescription)"; return }
        }
        var requests: [TranscriptionQueue.Request] = []
        var skipped = 0
        let waiting = Set(transcriptionQueue.items.filter { $0.status.isPending && $0.request.kind == .minutes }.map(\.source))
        for recording in recordings where !waiting.contains(recording.folder) {
            guard canProcess(recording.folder) else { skipped += 1; continue }
            if let reviewed {
                guard !recording.transcriptOutdated, !hasPendingWork(in: recording.folder),
                      let minutes = reviewed[recording.folder], minutes.requiresReview else {
                    skipped += 1
                    continue
                }
                requests.append(.init(source: recording.folder, minutes: minutes))
                continue
            }
            if recording.transcriptOutdated || MeetingDocuments.transcriptURL(in: recording.folder) == nil {
                requests.append(transcriptionRequest(recording.folder, track: track, maxSpeakers: maxSpeakers))
            }
            let minutes = MeetingMinutesRequest(title: recording.title, provider: notes.provider,
                model: notes.model, extraRequest: notes.minutesRequest(in: recording.folder),
                captures: notes.suggestedCaptures(in: recording.folder))
            requests.append(.init(source: recording.folder, minutes: minutes))
        }
        let added = transcriptionQueue.enqueue(requests)
        if skipped > 0 { message = "녹음·저장·편집 중이거나 복구가 필요한 파일을 제외했습니다." }
        else if added == 0 { message = "선택한 항목은 이미 작업 큐에 있습니다." }
    }

    func retryTranscription(_ id: UUID) {
        guard canAddTranscriptions,
              let item = transcriptionQueue.items.first(where: { $0.id == id }),
              item.request.kind == .transcription,
              canProcess(item.source), transcriptionQueue.canRetry(item) else { return }
        let description = item.error.map { "\(item.request.kind.title) 실패 · \(item.source.lastPathComponent): \($0)" }
        if transcriptionError == description {
            transcriptionError = nil
            transcriptionDiagnostics = nil
        }
        if message == description { message = nil }
        transcriptionQueue.retry(id)
    }

    func openLastTranscript() {
        if let lastTranscript { NSWorkspace.shared.open(lastTranscript) }
    }

    /// 최근 녹음 폴더. 아직 회의록이 없을 때만 돌려준다.
    var lastFolderWithoutTranscript: URL? {
        guard let folder = lastRecording?.deletingLastPathComponent() else { return nil }
        return MeetingDocuments.transcriptURL(in: folder) == nil ? folder : nil
    }

    /// 녹음 폴더나 음성·영상 파일을 골라 회의록을 만든다. 이미 있으면 새로 만든다.
    @discardableResult
    func chooseAndTranscribe() -> Bool {
        guard canAddTranscriptions else { return false }
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = true
        panel.allowsMultipleSelection = true
        panel.allowedContentTypes = Transcriber.fileExtensions.compactMap { UTType(filenameExtension: $0) }
        panel.directoryURL = baseFolder
        panel.message = "파일·녹음 폴더를 여러 개 선택하세요. 오디오를 앱 저장 폴더에 보관하고 차례로 전사한 뒤 회의록을 작성할 수 있습니다."
        panel.prompt = "큐에 추가"
        NSApp.activate(ignoringOtherApps: true)
        guard panel.runModal() == .OK, canAddTranscriptions else { return false }
        return chooseTrackAndTranscribe(panel.urls)
    }

    @discardableResult
    func chooseTrackAndTranscribe(_ urls: [URL]) -> Bool {
        let folders = urls.map { transcriptionRequest($0, track: .full, maxSpeakers: nil) }
            .filter(\.isFolder).map(\.source)
        let choices = TranscriptionTrack.availableTracks(in: folders)
        var track = TranscriptionTrack.full
        if choices.count > 1 {
            let alert = NSAlert()
            alert.messageText = "전사할 트랙 선택"
            alert.informativeText = "선택한 녹음 폴더에 적용합니다. 개별 파일은 선택한 파일의 소리를 전사합니다."
            let picker = NSPopUpButton(frame: NSRect(x: 0, y: 0, width: 180, height: 26))
            picker.addItems(withTitles: choices.map(\.rawValue))
            picker.setAccessibilityLabel("전사할 트랙")
            alert.accessoryView = picker
            alert.addButton(withTitle: "전사 시작")
            alert.addButton(withTitle: "취소")
            guard alert.runModal() == .alertFirstButtonReturn else { return false }
            track = choices[picker.indexOfSelectedItem]
        }
        transcribe(urls, track: track)
        return true
    }

    func start() {
        guard !quitAfterSave, !isStarting, !isRecording, !isSaving else { return }
        isStarting = true
        updateResourceHolds()
        stopAfterStart = false
        message = nil
        needsPermission = false
        Task {
            await startCapture()
            isStarting = false
            updateResourceHolds()
            if !isRecording { watcher.recordingStopped() }
            if stopAfterStart, isRecording { stop() }
            finishQuitIfReady()
        }
    }

    func setMicrophoneIncluded(_ included: Bool) {
        guard isRecording, !isStopping, recordingMicrophone, included != microphoneIncluded else { return }
        sink?.setMicrophoneMuted(!included)
        microphoneMuted = !included
        alerts.resetMicrophone()
        rawMicLevel = 0
        iconMicPeak = 0
        meter.micLevel = 0
        menuBarMeter.value.micLevel = 0
    }

    func setSystemIncluded(_ included: Bool) {
        guard isRecording, !isStopping, included != systemIncluded else { return }
        sink?.setSystemMuted(!included)
        systemMuted = !included
        alerts.resetSystem()
        rawSystemLevel = 0
        iconSystemPeak = 0
        meter.systemLevel = 0
        menuBarMeter.value.systemLevel = 0
    }

    func togglePause() {
        guard isRecording, !isStopping, let sink, let startedAt else { return }
        let now = CMClockGetTime(CMClockGetHostTimeClock())
        sink.setPaused(!isPaused, at: now)
        alerts.resetSilence()
        if let pausedAt {
            self.startedAt = startedAt + now.seconds - pausedAt
            self.pausedAt = nil
            startMeterTimer()
        } else {
            pausedAt = now.seconds
            timer?.invalidate()
            timer = nil
            timerIsFast = false
            meter.micLevel = 0
            meter.systemLevel = 0
            rawMicLevel = 0
            rawSystemLevel = 0
            iconMicPeak = 0
            iconSystemPeak = 0
            menuBarMeter.value = .init(elapsedText: meter.elapsedText, systemLevel: 0, micLevel: 0)
        }
    }

    func stop() {
        if isStarting, !isRecording {
            stopAfterStart = true
            return
        }
        guard isRecording, !isStopping, let sink else { return }
        isStopping = true
        Task {
            await capture?.stop()
            await finalize(sink)
        }
    }

    func quit() {
        quitAfterSave = true
        if isStarting || isRecording {
            stop()
        } else {
            if isSaving || isTranscribing || library.isBusy {
                message = "녹음과 작업 대기열을 저장한 뒤 종료합니다."
            }
            finishQuitIfReady()
        }
    }

    private func finishQuitIfReady() {
        guard quitAfterSave, !isStarting, !isRecording, !isSaving, !library.isBusy else { return }
        if !LaunchMode.isCheck {
            if !transcriptionQueue.preparingForQuit, !transcriptionQueue.prepareForQuit() {
                quitAfterSave = false
                message = transcriptionQueue.persistenceError ?? "작업 대기열을 저장할 수 없어 종료를 보류했습니다."
                return
            }
            if transcriptionQueue.isProcessing { return }
        } else if isTranscribing {
            return
        }
        library.pause()
        NSApp.terminate(nil)
    }

    private func updateResourceHolds() {
        library.setMemoryPressure(resources?.underPressure == true)
        transcriptionQueue.setResourceHolds(recording: waitUntilRecorded && (isStarting || isRecording),
                                            battery: waitForPower && resources?.onBattery == true,
                                            memory: resources?.underPressure == true)
    }

    func openFolder() {
        do { try storage.prepareForRecording(); NSWorkspace.shared.open(baseFolder) }
        catch { message = error.localizedDescription }
    }

    var canChangeStorage: Bool { !isStarting && !isRecording && !isSaving && !isTranscribing && !library.isBusy && !quitAfterSave }

    func recover(_ entry: RecoveryShelf.Entry, from shelf: RecoveryShelf, to destination: URL?) async throws -> URL {
        guard canChangeStorage, !library.isLoading, !hasPendingWork(in: entry.folder) else {
            throw RecordingError.invalid("녹음과 대기 중인 작업이 끝난 뒤 다시 시도하세요.")
        }
        recovering = true
        isSaving = true
        defer { recovering = false; isSaving = false; finishQuitIfReady() }
        do {
            let saved = try await library.recover(entry, from: shelf, to: destination)
            recoveryErrors[entry.folder] = nil
            if entry.recording == nil { lastRecording = saved.appendingPathComponent("전체.m4a") }
            message = "저장 완료 · \(saved.path)"
            return saved
        } catch {
            recoveryErrors[entry.folder] = error.localizedDescription
            throw error
        }
    }

    func chooseStorageFolder() async {
        guard canChangeStorage else { return }
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.directoryURL = baseFolder
        panel.message = "새 녹음과 백업을 저장할 폴더를 선택하세요. 기존 녹음은 이전 위치에서 계속 볼 수 있습니다."
        panel.prompt = "저장 위치로 사용"
        NSApp.activate(ignoringOtherApps: true)
        guard panel.runModal() == .OK, let folder = panel.url else { return }
        await changeStorage(to: folder)
    }

    func changeStorage(to folder: URL) async {
        guard canChangeStorage else { storageMessage = "녹음·저장·편집·전사·회의록 작성이 끝난 뒤 위치를 변경하세요."; return }
        do {
            try storage.use(folder)
            await library.changeStorage(to: storage.folder, folders: storage.folders)
            storageMessage = "새 녹음부터 선택한 폴더에 저장합니다. 이전 녹음도 목록에서 계속 사용할 수 있습니다."
        } catch { storageMessage = "저장 위치를 변경하지 못했습니다: \(error.localizedDescription)" }
    }

    func openPrivacySettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") {
            NSWorkspace.shared.open(url)
        }
    }

    // MARK: - 녹음

    private func startCapture() async {
        do { try storage.prepareForRecording() }
        catch { fail(error.localizedDescription); return }
        let withMic = includeMicrophone
        if withMic, await !AVCaptureDevice.requestAccess(for: .audio) {
            fail("마이크 권한이 없습니다. 시스템 설정 > 개인정보 보호 및 보안 > 마이크에서 허용하세요.", permission: true)
            return
        }

        do {
            let root = baseFolder
            let protect = !LaunchMode.isCheck && RecordingDestination.needsProtection(root)
            let plan = try RecordingDestination(root: root, name: Self.timestamp(),
                                                protectedRoot: protect ? RecordingDestination.localRoot : nil)
            let folder = plan.working
            library.activeRecordingFolder = folder

            let sink = AudioSink(folder: folder)
            sink.onStop = { [weak self, weak sink] error in
                guard let sink else { return }
                Task { @MainActor in self?.captureDidStop(sink, error: error) }
            }
            let capture = AudioCapture(sink: sink)
            do {
                try await capture.start(withMicrophone: withMic)
                try sink.checkInputFailure()
            } catch {
                // 일부 입력만 열린 실패에서도 파일과 장치를 모두 닫는다.
                await capture.stop()
                _ = await sink.finish()
                throw error
            }
            self.capture = capture
            self.sink = sink
            destination = plan
            if plan.protected { message = Self.protectedNotice }
            beginRecordingState(withMicrophone: withMic)
            windowCapture.activeApp = { [weak self] in self?.watcher.activeApp }
            windowCapture.begin(folder: sink.folder) { [weak self] in self?.elapsed }
            updateFloatingPanel()
            if !LaunchMode.isCheck { alerts.begin(folder: sink.folder, withMicrophone: withMic) }
        } catch {
            library.activeRecordingFolder = nil
            let permission: Bool
            if case CaptureFailure.audio = error { permission = true } else { permission = false }
            fail("녹음을 시작하지 못했습니다: \(error.localizedDescription)", permission: permission)
        }
    }

    private func captureDidStop(_ stoppedSink: AudioSink, error: Error) {
        guard isRecording, !isStopping, sink === stoppedSink else { return }
        message = "녹음이 중단되었습니다: \(error.localizedDescription)"
        alerts.interrupted()
        stop()
    }

    private func finalize(_ sink: AudioSink) async {
        guard self.sink === sink else { return }
        capture = nil
        self.sink = nil
        isStopping = false
        isSaving = true
        let plan = destination
        destination = nil
        endRecordingState()
        watcher.recordingStopped()

        let (tracks, errors) = await sink.finish()
        var savedFolder = sink.folder
        var notice: [String] = []
        var notes = errors
        if tracks.isEmpty {
            notes.append("녹음된 소리가 없습니다.")
        } else if tracks.count == 1 {
            let output = sink.folder.appendingPathComponent("전체.m4a")
            do {
                let source = tracks[0].url
                try await Task.detached(priority: .utility) { try FileManager.default.copyItem(at: source, to: output) }.value
                lastRecording = output
            }
            catch { lastRecording = tracks[0].url; notes.append("전체 파일 복사 실패: \(error.localizedDescription)") }
        } else {
            let output = sink.folder.appendingPathComponent("전체.m4a")
            do {
                try await Mixer.mix(tracks, to: output)
                lastRecording = output
            } catch {
                lastRecording = tracks[0].url
                notes.append("합치기에 실패해 트랙별 파일만 저장했습니다: \(error.localizedDescription)")
            }
        }
        Transcriber.saveOffsets(tracks, in: sink.folder)
        if !tracks.isEmpty, notes.isEmpty {
            do { try sink.completeRecovery(tracks: tracks) }
            catch { notes.append("복구 원본을 보관했습니다: \(error.localizedDescription)") }
        }
        if let plan, plan.protected {
            if notes.isEmpty {
                do {
                    savedFolder = try await plan.publish()
                    lastRecording = savedFolder.appendingPathComponent("전체.m4a")
                } catch { notice.append("선택한 위치로 옮기지 못했습니다. \(error.localizedDescription)") }
            }
            if savedFolder == sink.folder {
                notice.append("이 Mac에 보관했습니다. 녹음 목록의 복구함에서 다시 저장할 수 있습니다. \(savedFolder.path)")
            }
            if message == Self.protectedNotice { message = nil }
        }
        if !notes.isEmpty {
            audioLog.error("녹음 저장 결과: \(notes.joined(separator: "\n"), privacy: .private)")
        }
        if !notes.isEmpty || !notice.isEmpty {
            message = ([message].compactMap { $0 } + notes + notice).joined(separator: "\n")
        }
        audioLog.info("녹음 저장 완료: 트랙 \(tracks.count, privacy: .public)개")
        library.activeRecordingFolder = nil

        if !tracks.isEmpty {
            if !LaunchMode.isCheck {
                let keepSelection = library.isBrowsingRecordings || library.isPlaying || library.isBusy
                await library.refresh(select: keepSelection ? nil : savedFolder)
            }
            // 자체 테스트는 회의록까지 확인하도록 항상 작성한다.
            if notes.isEmpty, !LaunchMode.isLifecycleCheck, autoTranscribe || LaunchMode.isSelfTest, prepareQueue(for: [savedFolder]) {
                enqueueTranscriptions([savedFolder], track: autoTranscriptionTrack, maxSpeakers: nil, automatic: true)
            }
        }
        isSaving = false
        finishQuitIfReady()
    }

    private func beginRecordingState(withMicrophone: Bool) {
        isRecording = true
        recordingMicrophone = withMicrophone
        startedAt = CMClockGetTime(CMClockGetHostTimeClock()).seconds
        meter.elapsedText = "00:00"
        menuBarMeter.value = .init()
        iconSystemPeak = 0
        iconMicPeak = 0
        recordingActivity.update(isRecording: true, preventSleep: preventSleepWhileRecording,
                                 keepDisplayOn: keepDisplayOnWhileRecording)
        startMeterTimer()
    }

    private func updateFloatingPanel() {
        if isRecording, showsFloatingPanel, !LaunchMode.isCheck { floatingPanel.show(self) }
        else { floatingPanel.hide() }
    }

    /// 실시간 미터가 보일 때만 0.2초마다, 아니면 경과 시간의 초가 바뀐 직후에 1초마다 깨어난다.
    private func startMeterTimer() {
        timer?.invalidate()
        let fast = meter.liveViewers > 0
        let timer = Timer(fire: fast ? Date(timeIntervalSinceNow: 0.2) : nextSecondDate(),
                          interval: fast ? 0.2 : 1, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.tick() }
        }
        // 정확한 시각일 필요는 없다. 시스템이 다른 깨어남과 묶어 처리하게 둔다.
        // 느린 주기도 초 경계 뒤에서만 늦어지므로 표시가 초를 건너뛰지 않는다.
        timer.tolerance = fast ? 0.05 : 0.1
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
        timerIsFast = fast
    }

    /// 패널이나 작은 창이 열리고 닫힐 때 주기를 바꾼다. 일시정지 중이면 타이머가 없으므로 그대로 둔다.
    private func updateMeterTimerRate() {
        guard timer != nil, (meter.liveViewers > 0) != timerIsFast else { return }
        startMeterTimer()
    }

    /// 다음 초 경계 바로 뒤. 1초 타이머가 시계와 어긋나도 매번 여기에 다시 맞춘다.
    private func nextSecondDate() -> Date {
        let fraction = (elapsed ?? 0).truncatingRemainder(dividingBy: 1)
        return Date(timeIntervalSinceNow: 1 - fraction + 0.02)
    }

    private func endRecordingState() {
        isRecording = false
        windowCapture.end()
        updateFloatingPanel()
        alerts.end()
        updateResourceHolds()
        recordingMicrophone = false
        microphoneMuted = false
        systemMuted = false
        timer?.invalidate()
        timer = nil
        timerIsFast = false
        startedAt = nil
        pausedAt = nil
        stopAfterStart = false
        recordingActivity.update(isRecording: false, preventSleep: preventSleepWhileRecording,
                                 keepDisplayOn: keepDisplayOnWhileRecording)
        meter.systemLevel = 0
        meter.micLevel = 0
        rawSystemLevel = 0
        rawMicLevel = 0
        menuBarMeter.value = .init()
        iconSystemPeak = 0
        iconMicPeak = 0
    }

    /// 반복 점검에서 캡처 객체가 실제로 해제됐는지 약한 참조로 확인한다.
    func captureResourceProbe() -> CaptureResourceProbe {
        CaptureResourceProbe(stream: capture, sink: sink)
    }

    var isCaptureIdle: Bool {
        !isStarting && !isStopping && !isRecording && !isSaving && capture == nil && sink == nil &&
        timer == nil && startedAt == nil && !isPaused && !recordingActivity.isActive
    }

    private func tick() {
        guard let elapsed else { return }
        let seconds = Int(elapsed)
        let h = seconds / 3600, m = (seconds % 3600) / 60, s = seconds % 60
        let text = h > 0 ? String(format: "%d:%02d:%02d", h, m, s) : String(format: "%02d:%02d", m, s)
        let secondChanged = text != meter.elapsedText
        if secondChanged { meter.elapsedText = text }

        // 소리가 끊겨도 막대가 바로 떨어지지 않게 천천히 줄인다.
        if let levels = sink?.takeLevels() {
            rawSystemLevel = max(levels.system, rawSystemLevel * 0.6)
            rawMicLevel = max(levels.microphone, rawMicLevel * 0.6)
            // 패널의 막대는 8단계로 나눠 눈에 보이는 단계가 바뀔 때만 갱신한다.
            let system = (rawSystemLevel * 8).rounded() / 8
            let mic = (rawMicLevel * 8).rounded() / 8
            if system != meter.systemLevel { meter.systemLevel = system }
            if mic != meter.micLevel { meter.micLevel = mic }
            iconSystemPeak = max(iconSystemPeak, levels.system)
            iconMicPeak = max(iconMicPeak, levels.microphone)
        }

        // 메뉴바 아이콘은 초가 바뀔 때만, 그 사이 가장 컸던 소리로 한 번에 갱신한다.
        if secondChanged {
            alerts.observe(system: iconSystemPeak, microphone: iconMicPeak, micEnabled: microphoneIncluded,
                           systemEnabled: systemIncluded)
            menuBarMeter.value = .init(
                elapsedText: text,
                systemLevel: (iconSystemPeak * 8).rounded() / 8,
                micLevel: (iconMicPeak * 8).rounded() / 8)
            iconSystemPeak = 0
            iconMicPeak = 0
        }
        if !timerIsFast { timer?.fireDate = nextSecondDate() }
    }

    private func fail(_ text: String, permission: Bool = false) {
        message = text
        needsPermission = permission
    }

    private static func timestamp() -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "ko_KR")
        formatter.dateFormat = "yyyy-MM-dd_HH-mm-ss"
        return formatter.string(from: Date())
    }
}
