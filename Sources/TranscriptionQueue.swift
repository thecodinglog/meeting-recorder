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

        init(source: URL, track: TranscriptionTrack = .full, speakerEngine: SpeakerEngine = .ecapa, maxSpeakers: Int? = nil,
             libraryFolder: URL? = nil, managedFolders: [URL] = [], minutes: MeetingMinutesRequest? = nil) {
            self.minutes = minutes
            let normalized = source.resolvingSymlinksInPath().standardizedFileURL
            let parent = normalized.deletingLastPathComponent()
            if normalized.lastPathComponent.caseInsensitiveCompare(RecordingStore.compactAudioName) == .orderedSame,
               managedFolders.contains(where: { $0.standardizedFileURL.path == parent.deletingLastPathComponent().path }) {
                self.source = parent
            } else {
                self.source = normalized
            }
            isFolder = (try? self.source.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
            self.track = isFolder ? track : .full
            self.speakerEngine = speakerEngine
            self.maxSpeakers = maxSpeakers
            self.libraryFolder = libraryFolder
            self.managedFolders = managedFolders
        }

        func run(protectFolder: @escaping @Sendable (URL) async throws -> Void = { _ in },
                 progress: @escaping @Sendable (String) async -> Void = { _ in }) async throws -> URL {
            if let minutes { return try await minutes.run(in: source, progress: progress) }
            let folder: URL?
            if let libraryFolder {
                folder = try await RecordingImport.prepare(source, in: libraryFolder, managedFolders: managedFolders)
            } else {
                folder = isFolder ? source : nil
            }
            if let folder {
                try await protectFolder(folder)
                return try await Transcriber.transcribe(folder: folder, track: track, speakerEngine: speakerEngine, maxSpeakers: maxSpeakers)
            }
            return try await Transcriber.transcribe(file: source, speakerEngine: speakerEngine, maxSpeakers: maxSpeakers)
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
        let id = UUID()
        let request: Request
        var status: Status = .waiting
        var output: URL?
        var error: String?
        var diagnostics: URL?
        fileprivate var dependency: UUID?
        fileprivate var retryBeforeMinutes: Request?

        var source: URL { request.source }
    }

    @Published private(set) var items: [Item] = []
    var canReadFolder: ((URL) -> Bool)?
    @Published private(set) var processingFolder: URL?
    var onFinish: ((Item) async -> Void)?
    var onDrain: (() -> Void)?
    private let process: ((Request) async throws -> URL)?
    private var currentTask: Task<URL, Error>?
    @Published private(set) var progress = ""
    private var worker: Task<Void, Never>?
    @Published private(set) var isProcessing = false

    var pendingCount: Int { items.filter { $0.status.isPending }.count }
    var waitingCount: Int { items.filter { $0.status == .waiting }.count }
    var completedCount: Int { items.filter { $0.status == .completed }.count }
    var failedCount: Int { items.filter { $0.status == .failed }.count }
    var current: Item? { items.first { $0.status == .transcribing } }

    init(process: ((Request) async throws -> URL)? = nil) {
        self.process = process
    }

    @discardableResult
    func enqueue(_ requests: [Request]) -> Int {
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
        guard !additions.isEmpty else { return 0 }
        items.append(contentsOf: additions)
        startWorker()
        return additions.count
    }

    func removeWaiting(_ id: UUID) {
        guard let index = items.firstIndex(where: { $0.id == id && $0.status == .waiting }) else { return }
        let removed = items.remove(at: index)
        resolveDependents(of: removed, failure: "선행 전사를 취소했습니다.")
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
        items.append(item)
        startWorker()
    }

    func clearFinished() {
        items.removeAll { !$0.status.isPending }
    }

    func cancelCurrentMinutes() {
        guard current?.request.kind == .minutes else { return }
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

    private func startWorker() {
        guard worker == nil else { return }
        isProcessing = true
        worker = Task { await drain() }
    }

    private func protectFolder(_ folder: URL) throws {
        guard canReadFolder?(folder) != false else { throw RecordingError.invalid("이 녹음의 저장이나 편집이 끝난 뒤 다시 시도하세요.") }
        processingFolder = folder
    }

    private func updateProgress(_ value: String) { progress = value }

    private func drain() async {
        while let index = items.firstIndex(where: { $0.status == .waiting }) {
            let id = items[index].id
            let request = items[index].request
            items[index].status = .transcribing
            do {
                let task = Task(priority: .utility) { [self, process] in
                    if let process { return try await process(request) }
                    return try await request.run(protectFolder: { folder in
                        try await self.protectFolder(folder)
                    }, progress: { value in
                        await self.updateProgress(value)
                    })
                }
                currentTask = task
                let output = try await task.value
                // 대기 항목 삭제·기록 비우기로 배열 위치가 달라질 수 있다.
                if let index = items.firstIndex(where: { $0.id == id }) {
                    items[index].output = output
                    items[index].status = .completed
                }
            } catch {
                if let index = items.firstIndex(where: { $0.id == id }) {
                    items[index].error = error is CancellationError ? "회의록 작성을 취소했습니다." : error.localizedDescription
                    items[index].diagnostics = (error as? TranscriptionDiagnostics.Failure)?.diagnostics
                    items[index].status = .failed
                }
            }
            currentTask = nil
            if processingFolder != nil { processingFolder = nil }
            if !progress.isEmpty { progress = "" }
            if let item = items.first(where: { $0.id == id }) {
                resolveDependents(of: item, failure: item.status == .failed ? "선행 전사에 실패해 회의록을 작성하지 못했습니다." : nil)
                await onFinish?(item)
            }
        }
        worker = nil
        isProcessing = false
        onDrain?()
    }
}
