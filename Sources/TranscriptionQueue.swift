import Combine
import Foundation

/// 전사와 회의록 작성을 한 번에 하나씩 실행해 캡처에 필요한 자원을 남긴다.
@MainActor
final class TranscriptionQueue: ObservableObject {
    enum Kind: String {
        case transcription = "전사"
        case minutes = "회의록 작성"
        var title: String { rawValue }
    }

    private struct Key: Hashable {
        var path: String
        var kind: Kind
    }

    struct Request {
        let minutes: MeetingMinutesRequest?
        var kind: Kind { minutes == nil ? .transcription : .minutes }
        let source: URL
        let isFolder: Bool
        let speakerEngine: SpeakerEngine
        let maxSpeakers: Int?
        let track: TranscriptionTrack
        let libraryFolder: URL?
        let managedFolders: [URL]
        let automatic: Bool

        init(source: URL, track: TranscriptionTrack = .full, speakerEngine: SpeakerEngine = .ecapa, maxSpeakers: Int? = nil,
             libraryFolder: URL? = nil, managedFolders: [URL] = [], minutes: MeetingMinutesRequest? = nil,
             automatic: Bool = false, restoredFolder: Bool? = nil) {
            self.minutes = minutes
            self.automatic = automatic
            let normalized = source.resolvingSymlinksInPath().standardizedFileURL
            let parent = normalized.deletingLastPathComponent()
            if normalized.lastPathComponent.caseInsensitiveCompare(RecordingStore.compactAudioName) == .orderedSame,
               managedFolders.contains(where: { $0.standardizedFileURL.path == parent.deletingLastPathComponent().path }) {
                self.source = parent
            } else {
                self.source = normalized
            }
            isFolder = restoredFolder ?? ((try? self.source.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false)
            self.track = isFolder ? track : .full
            self.speakerEngine = speakerEngine
            self.maxSpeakers = maxSpeakers
            self.libraryFolder = libraryFolder
            self.managedFolders = managedFolders
        }

        func run(checkpoint: URL? = nil, protectFolder: @escaping @Sendable (URL) async throws -> Void = { _ in },
                 progress: @escaping @Sendable (String) async -> Void = { _ in }) async throws -> URL {
            if let minutes {
                try await protectFolder(source)
                return try await minutes.run(in: source, progress: progress)
            }
            let folder: URL?
            if let libraryFolder {
                folder = try await RecordingImport.prepare(source, in: libraryFolder, managedFolders: managedFolders)
            } else {
                folder = isFolder ? source : nil
            }
            if let folder {
                try await protectFolder(folder)
                return try await Transcriber.transcribe(folder: folder, track: track, speakerEngine: speakerEngine,
                                                        maxSpeakers: maxSpeakers, checkpoint: checkpoint, progress: progress)
            }
            return try await Transcriber.transcribe(file: source, speakerEngine: speakerEngine, maxSpeakers: maxSpeakers,
                                                    checkpoint: checkpoint, progress: progress)
        }
    }

    enum Status: String {
        case waiting = "대기"
        case transcribing = "처리 중"
        case completed = "완료"
        case failed = "실패"

        var isPending: Bool { self == .waiting || self == .transcribing }
    }

    struct Item: Identifiable {
        var id = UUID()
        let request: Request
        var status: Status = .waiting
        var output: URL?
        var error: String?
        var diagnostics: URL?
        var elapsed: TimeInterval?
        var peakBytes: UInt64 = 0
        fileprivate var requestedManually = false
        fileprivate var dependency: UUID?
        fileprivate var retryBeforeMinutes: Request?
        fileprivate(set) var destination: URL?

        var source: URL { request.source }

        fileprivate var entry: QueueEntry {
            QueueEntry(id: id, source: source, minutes: request.kind == .minutes, isFolder: request.isFolder,
                       destination: destination, library: request.libraryFolder, track: request.track,
                       engine: request.speakerEngine.rawValue, maxSpeakers: request.maxSpeakers)
        }
    }

    @Published private(set) var items: [Item] = []
    var canReadFolder: ((URL) -> Bool)?
    @Published private(set) var processingFolder: URL?
    var onFinish: ((Item) async -> Void)?
    var onDrain: (() -> Void)?
    var onHold: (() -> Void)?
    private let process: ((Request) async throws -> URL)?
    private var currentTask: Task<URL, Error>?
    private var cancelledID: UUID?
    private var journal: QueueJournal?
    private var journalDirectory: URL?
    private var restoring = false
    private var checkStartupMemory = false
    private var memoryRetry: Task<Void, Never>?
    var limitedStartupMemory: () -> Bool = ResourceMonitor.limitedStartupMemory
    @Published private(set) var reviews: [QueueEntry] = []
    @Published private(set) var restoreMessage: String?
    @Published private(set) var persistenceError: String?
    @Published private(set) var preparingForQuit = false
    @Published private(set) var isComparing = false
    private(set) var comparisonFolders = Set<URL>()
    var cancelComparison: (() -> Void)?
    var acceptsWork: Bool { !preparingForQuit && !restoring && (journalDirectory == nil || journal != nil) }
    @Published private(set) var progress = ""
    private var worker: Task<Void, Never>?
    private var savingRecording = false
    private var deferAutomatic = false
    private var holdRecording = false
    private var memoryPressure = false
    @Published private(set) var hold: Hold?
    @Published private(set) var isProcessing = false

    enum Hold: String {
        case saving = "녹음 저장과 복구가 끝나면 작업을 시작합니다."
        case recording = "녹음이 끝나면 작업을 시작합니다."
        case battery = "전원을 연결하면 자동 전사를 시작합니다."
        case memory = "메모리 여유가 생기면 작업을 시작합니다."
    }

    var waitingReason: String? { isProcessing ? nil : hold?.rawValue }

    var pendingCount: Int { items.filter { $0.status.isPending }.count }
    var waitingCount: Int { items.filter { $0.status == .waiting }.count }
    var completedCount: Int { items.filter { $0.status == .completed }.count }
    var failedCount: Int { items.filter { $0.status == .failed }.count }
    var current: Item? { items.first { $0.status == .transcribing } }

    init(process: ((Request) async throws -> URL)? = nil) {
        self.process = process
    }

    /// 복구가 끝난 뒤에만 저장 큐를 연결한다. 점검용 실행과 테스트는 연결하지 않는다.
    func restorePending(in roots: [URL], directory: URL = QueueJournal.defaultDirectory) async {
        guard !restoring, !isProcessing, journal == nil, items.isEmpty else { return }
        restoring = true
        journalDirectory = directory
        do {
            let (store, jobs, review) = try await Task.detached(priority: .utility) {
                let store = try QueueJournal(directory: directory)
                let entries = try store.read(in: roots)
                let jobs = try entries.filter { !$0.minutes }.map { entry -> Item in
                    guard let engine = entry.engine.flatMap(SpeakerEngine.init(rawValue:)), let track = entry.track else {
                        throw CocoaError(.fileReadCorruptFile)
                    }
                    let request = Request(source: entry.resumeURL, track: track, speakerEngine: engine,
                                          maxSpeakers: entry.maxSpeakers,
                                          libraryFolder: entry.destination == nil ? entry.library : nil,
                                          managedFolders: roots, automatic: true,
                                          restoredFolder: entry.destination != nil || entry.isFolder)
                    return Item(id: entry.id, request: request, destination: entry.destination)
                }
                store.discardOrphans(keeping: entries)
                return (store, jobs, entries.filter(\.minutes))
            }.value
            journal = store
            items = jobs
            checkStartupMemory = !jobs.isEmpty
            reviews = review
            if !jobs.isEmpty || !review.isEmpty {
                restoreMessage = [
                    jobs.isEmpty ? nil : "중단된 전사 \(jobs.count)건을 복원했습니다.",
                    review.isEmpty ? nil : "작업 큐에서 회의록 \(review.count)건을 다시 검토하세요."
                ].compactMap { $0 }.joined(separator: "\n")
            }
            restoring = false
            persist()
            schedule()
        } catch {
            restoring = false
            persistenceError = "작업 큐를 열지 못했습니다. \(error.localizedDescription)"
        }
    }

    @discardableResult
    private func persist() -> Bool {
        guard let journal else { return journalDirectory == nil || (pendingCount == 0 && reviews.isEmpty) }
        do {
            let jobs = items.compactMap { item -> QueueEntry? in
                guard item.status.isPending, item.id != cancelledID,
                      cancelledID == nil || item.dependency != cancelledID else { return nil }
                return item.entry
            }
            try journal.save(jobs + reviews)
            if persistenceError != nil { persistenceError = nil }
            return true
        } catch {
            persistenceError = "작업 큐를 저장하지 못했습니다. \(error.localizedDescription)"
            return false
        }
    }

    func retryPersistence(in roots: [URL]) async {
        guard let directory = journalDirectory else { return }
        if journal == nil { await restorePending(in: roots, directory: directory) }
        else if persist() { schedule() }
    }

    func removeReview(_ id: UUID) {
        reviews.removeAll { $0.id == id }
        persist()
    }

    /// 진행 중인 작업까지 저장하고 중단한다. 중단 중 완료된 작업은 다음 실행에서 걸러낸다.
    @discardableResult
    func prepareForQuit() -> Bool {
        guard !preparingForQuit else { return true }
        guard persist() else { return false }
        preparingForQuit = true
        memoryRetry?.cancel()
        memoryRetry = nil
        if isComparing { cancelComparison?() }
        currentTask?.cancel()
        return true
    }

    func beginComparison(in folders: Set<URL> = []) -> Bool {
        guard acceptsWork, !isProcessing, pendingCount == 0, !savingRecording, !memoryPressure, !holdRecording,
              persistenceError == nil, folders.allSatisfy({ canReadFolder?($0) != false }) else { return false }
        comparisonFolders = folders
        isComparing = true
        isProcessing = true
        return true
    }

    func endComparison() {
        guard isComparing else { return }
        comparisonFolders.removeAll()
        isComparing = false
        cancelComparison = nil
        isProcessing = false
        if pendingCount == 0 || preparingForQuit { onDrain?() }
        else { schedule() }
    }

    @discardableResult
    func enqueue(_ requests: [Request]) -> Int {
        guard acceptsWork else { return 0 }
        var pending: [Key: UUID] = [:]
        for item in items where item.status.isPending {
            pending[Key(path: item.source.path, kind: item.request.kind)] = item.id
        }
        var additions: [Item] = []
        for request in requests {
            let key = Key(path: request.source.path, kind: request.kind)
            guard pending[key] == nil else { continue }
            var item = Item(request: request)
            if request.kind == .minutes {
                item.dependency = pending[Key(path: key.path, kind: .transcription)]
            }
            additions.append(item)
            pending[key] = item.id
        }
        if !additions.isEmpty {
            let approved = Set(additions.filter { $0.request.kind == .minutes }.map(\.source))
            if !approved.isEmpty { reviews.removeAll { approved.contains($0.source) } }
            items.append(contentsOf: additions)
            persist()
        }
        schedule()
        return additions.count
    }

    func removeWaiting(_ id: UUID) {
        guard let index = items.firstIndex(where: { $0.id == id && $0.status == .waiting }) else { return }
        let removed = items.remove(at: index)
        if removed.request.kind == .transcription { journal?.discardCheckpoint(removed.id) }
        resolveDependents(of: removed, failure: "선행 전사를 취소했습니다.")
        persist()
        schedule()
        if worker == nil, pendingCount == 0 { onDrain?() }
    }

    func canRetry(_ item: Item) -> Bool {
        item.status == .failed && !items.contains { $0.source == item.source && $0.request.kind == item.request.kind && $0.status.isPending }
    }

    func retry(_ id: UUID) {
        guard let index = items.firstIndex(where: { $0.id == id }), canRetry(items[index]) else { return }
        var item = items.remove(at: index)
        if let prerequisite = item.retryBeforeMinutes {
            enqueue([prerequisite])
        }
        if item.request.kind == .minutes {
            item.dependency = items.first {
                $0.status.isPending && $0.source == item.source && $0.request.kind == .transcription
            }?.id
        }
        item.retryBeforeMinutes = nil
        item.status = .waiting
        item.error = nil
        item.diagnostics = nil
        item.elapsed = nil
        item.peakBytes = 0
        item.requestedManually = true
        items.append(item)
        persist()
        schedule()
    }

    func clearFinished() {
        for item in items where item.status == .failed && item.request.kind == .transcription {
            journal?.discardCheckpoint(item.id)
        }
        items.removeAll { !$0.status.isPending }
    }

    func clearHistory(in folder: URL) {
        let path = folder.standardizedFileURL.path
        func belongs(_ url: URL) -> Bool { url.path == path || url.path.hasPrefix(path + "/") }
        let discarded = items.filter { !$0.status.isPending &&
            (belongs($0.source) || $0.output.map(belongs) == true || $0.destination.map(belongs) == true) }
        for item in discarded where item.status == .failed && item.request.kind == .transcription {
            journal?.discardCheckpoint(item.id)
        }
        let ids = Set(discarded.map(\.id))
        items.removeAll { ids.contains($0.id) }
        reviews.removeAll { belongs($0.source) }
        persist()
    }

    func removeAllWaiting() {
        for item in items where item.status == .waiting && item.request.kind == .transcription {
            journal?.discardCheckpoint(item.id)
        }
        items.removeAll { $0.status == .waiting }
        persist()
        schedule()
        if worker == nil, pendingCount == 0 { onDrain?() }
    }

    func cancelCurrent(_ id: UUID) {
        guard current?.id == id else { return }
        cancelledID = id
        persist()
        currentTask?.cancel()
    }

    private func resolveDependents(of item: Item, failure: String?) {
        for index in items.indices where items[index].dependency == item.id {
            items[index].dependency = nil
            if let failure {
                items[index].status = .failed
                items[index].error = failure
                items[index].retryBeforeMinutes = item.request
            }
        }
    }

    /// 녹음 저장 중에는 진행 중인 작업까지만 마치고 다음 작업을 보류한다.
    func setSavingRecording(_ saving: Bool) {
        savingRecording = saving
        schedule()
    }

    func setResourceHolds(recording: Bool, battery: Bool, memory: Bool) {
        holdRecording = recording
        deferAutomatic = battery
        memoryPressure = memory
        schedule()
    }

    func startOnBattery() {
        guard hold == .battery, let index = items.firstIndex(where: { $0.status == .waiting }) else { return }
        items[index].requestedManually = true
        schedule()
    }

    private func reason(for item: Item) -> Hold? {
        if savingRecording { return .saving }
        if memoryPressure { return .memory }
        if holdRecording { return .recording }
        if deferAutomatic && item.request.automatic && !item.requestedManually { return .battery }
        if checkStartupMemory {
            if limitedStartupMemory() { return .memory }
            checkStartupMemory = false
        }
        return nil
    }

    private func schedule() {
        guard worker == nil, !isComparing, !preparingForQuit, persistenceError == nil else { return }
        let next = items.first(where: { $0.status == .waiting })
        let newHold = next.flatMap { reason(for: $0) }
        if hold != newHold { hold = newHold }
        // 시작 전부터 메모리가 부족했다면 정상 복귀 이벤트가 오지 않을 수 있다.
        // 복원할 작업이 이 조건에만 막힌 동안에 한해 여유 공간을 다시 확인한다.
        if newHold == .memory, checkStartupMemory, !memoryPressure {
            if memoryRetry == nil {
                memoryRetry = Task { [weak self] in
                    do { try await Task.sleep(for: .seconds(30)) } catch { return }
                    self?.memoryRetry = nil
                    self?.schedule()
                }
            }
        } else {
            memoryRetry?.cancel()
            memoryRetry = nil
        }
        if next == nil { checkStartupMemory = false }
        guard next != nil else { return }
        guard newHold == nil else { onHold?(); return }
        isProcessing = true
        worker = Task { await drain() }
    }

    private func protectFolder(_ folder: URL) throws {
        guard canReadFolder?(folder) != false else { throw RecordingError.invalid("이 녹음의 저장이나 편집이 끝난 뒤 다시 시도하세요.") }
        processingFolder = folder
        if journal != nil, let index = items.firstIndex(where: { $0.status == .transcribing }),
           items[index].destination != folder {
            items[index].destination = folder
            guard persist() else { throw RecordingError.invalid(persistenceError ?? "작업 큐 저장 실패") }
        }
    }

    private func updateProgress(_ value: String) { progress = value }

    private func drain() async {
        while !preparingForQuit, persistenceError == nil,
              let index = items.firstIndex(where: { $0.status == .waiting }), reason(for: items[index]) == nil {
            let id = items[index].id
            let request = items[index].request
            let tracker = ResourceUsageTracker()
            let start = ProcessInfo.processInfo.systemUptime
            items[index].status = .transcribing
            do {
                let task = Task(priority: .utility) { [self, process] in
                    try await ResourceUsageTracker.$current.withValue(tracker) {
                        try await QueueReceipt.$current.withValue(journal == nil ? nil : id) {
                            try Task.checkCancellation()
                            if let process { return try await process(request) }
                            return try await request.run(checkpoint: journal?.checkpoint(id), protectFolder: { folder in
                                try await self.protectFolder(folder)
                            }, progress: { value in
                                await self.updateProgress(value)
                            })
                        }
                    }
                }
                currentTask = task
                let output = try await task.value
                // 대기 항목 삭제·기록 비우기로 배열 위치가 달라질 수 있다.
                if let index = items.firstIndex(where: { $0.id == id }) {
                    items[index].output = output
                    items[index].status = .completed
                }
            } catch {
                if preparingForQuit || persistenceError != nil, id != cancelledID,
                   let position = items.firstIndex(where: { $0.id == id }) {
                    items[position].status = .waiting
                } else if let index = items.firstIndex(where: { $0.id == id }) {
                    let cancelled = request.kind == .minutes ? "회의록 작성을 취소했습니다." : "음성 전사를 취소했습니다."
                    items[index].error = error is CancellationError ? cancelled : error.localizedDescription
                    items[index].diagnostics = (error as? TranscriptionDiagnostics.Failure)?.diagnostics
                    items[index].status = .failed
                }
            }
            currentTask = nil
            cancelledID = nil
            if let position = items.firstIndex(where: { $0.id == id }) {
                items[position].elapsed = ProcessInfo.processInfo.systemUptime - start
                items[position].peakBytes = tracker.peakBytes
            }
            if processingFolder != nil { processingFolder = nil }
            if !progress.isEmpty { progress = "" }
            if let item = items.first(where: { $0.id == id }), item.status != .waiting {
                resolveDependents(of: item, failure: item.status == .failed ? "선행 전사에 실패해 회의록을 작성하지 못했습니다." : nil)
                persist()
                await onFinish?(item)
            }
        }
        worker = nil
        isProcessing = false
        if pendingCount == 0 || preparingForQuit { onDrain?() }
        else { schedule() }
    }
}
