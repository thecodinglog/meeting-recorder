import Foundation
import Combine

@MainActor
final class MeetingNotesModel: ObservableObject {
    @Published private(set) var document: TranscriptDocument?
    @Published private(set) var folder: URL?
    @Published var profiles: [SpeakerProfile] = []
    @Published var provider: MeetingLLMProvider = MeetingLLMProvider(rawValue: UserDefaults.standard.string(forKey: "minutes.provider") ?? "") ?? .codex {
        didSet { UserDefaults.standard.set(provider.rawValue, forKey: "minutes.provider") }
    }
    @Published var codexModel = UserDefaults.standard.string(forKey: "minutes.codex.model") ?? "" {
        didSet { UserDefaults.standard.set(codexModel, forKey: "minutes.codex.model") }
    }
    @Published var claudeModel = UserDefaults.standard.string(forKey: "minutes.claude.model") ?? "" {
        didSet { UserDefaults.standard.set(claudeModel, forKey: "minutes.claude.model") }
    }
    @Published var extraRequest = ""
    @Published private(set) var codexModels: [MeetingModelOption] = []
    @Published private(set) var modelListError: String?
    @Published private(set) var statuses: [MeetingLLMStatus] = []
    @Published private(set) var checking = false
    @Published private(set) var isGenerating = false
    @Published private(set) var progress = ""
    @Published private(set) var error: String?
    @Published private(set) var message: String?
    @Published private(set) var minutesURL: URL?
    private var job: Task<Void, Never>?
    typealias Generator = (TranscriptDocument, [SpeakerProfile], MeetingLLMProvider, String, String,
                          @escaping @Sendable (String) async -> Void) async throws -> String
    private let generator: Generator

    init(generator: @escaping Generator = { document, profiles, provider, model, request, progress in
        try await MeetingLLM.generate(document: document, profiles: profiles, provider: provider,
                                      model: model, request: request, progress: progress)
    }) { self.generator = generator }

    var selectedStatus: MeetingLLMStatus? { statuses.first { $0.provider == provider } }
    var models: [MeetingModelOption] { provider == .codex ? codexModels : MeetingModels.claude }
    var model: String { provider == .codex ? codexModel : claudeModel }
    var isCurrent: Bool {
        guard minutesURL != nil, let document, let folder else { return false }
        return MeetingDocuments.minutesAreCurrent(document: document, profiles: profiles, in: folder)
    }

    func load(_ recording: SavedRecording?) {
        guard !isGenerating else { return }
        if let document, let folder { try? MeetingDocuments.saveProfiles(profiles, document: document, in: folder) }
        folder = recording?.folder
        document = nil; profiles = []; minutesURL = nil; error = nil; message = nil; extraRequest = ""
        guard let recording else { return }
        let minutes = recording.folder.appendingPathComponent(MeetingDocuments.minutesName)
        if FileManager.default.fileExists(atPath: minutes.path) { minutesURL = minutes }
        guard MeetingDocuments.transcriptURL(in: recording.folder) != nil else { return }
        do {
            let loaded = try MeetingDocuments.load(in: recording.folder, title: recording.title)
            document = loaded
            profiles = MeetingDocuments.profiles(for: loaded, in: recording.folder)
        } catch { self.error = error.localizedDescription }
    }

    func refreshAccounts() async {
        guard !checking else { return }
        checking = true
        async let codex = MeetingLLM.status(.codex)
        async let claude = MeetingLLM.status(.claude)
        statuses = await [codex, claude]
        modelListError = nil
        if let codex = statuses.first(where: { $0.provider == .codex }), codex.ready, let executable = codex.executable {
            do { codexModels = try await MeetingModels.codex(executable: executable) }
            catch { modelListError = error.localizedDescription }
        }
        checking = false
    }

    func saveProfiles() {
        guard let document, let folder else { return }
        do {
            try MeetingDocuments.saveProfiles(profiles, document: document, in: folder)
            message = "화자 정보를 저장했습니다."
            error = nil
        } catch { self.error = "화자 정보 저장 실패: \(error.localizedDescription)" }
    }

    func generate(onComplete: @escaping () -> Void) {
        guard !isGenerating, let document, let folder, !document.segments.isEmpty else { return }
        let profiles = profiles, provider = provider, model = model, request = extraRequest
        do { try MeetingDocuments.saveProfiles(profiles, document: document, in: folder) }
        catch { self.error = error.localizedDescription; return }
        isGenerating = true; error = nil; message = nil; progress = "계정 연결 확인 중…"
        job = Task {
            defer { isGenerating = false; job = nil; progress = "" }
            do {
                let text = try await generator(document, profiles, provider, model, request) { [self] value in
                        await updateProgress(value)
                    }
                try Task.checkCancellation()
                guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw RecordingError.invalid("AI가 빈 회의록을 반환했습니다.") }
                let destination = folder.appendingPathComponent(MeetingDocuments.minutesName)
                // 실패하면 이전 회의록을 유지한다. 메타데이터가 없으면 기존 결과를 최신으로 표시하지 않는다.
                let metadata = MeetingDocuments.MinutesMetadata(fingerprint: MeetingDocuments.fingerprint(document, profiles: profiles),
                    provider: provider.rawValue, model: model, createdAt: Date())
                let data = try JSONEncoder().encode(metadata)
                let metadataURL = folder.appendingPathComponent(MeetingDocuments.metadataName)
                if FileManager.default.fileExists(atPath: metadataURL.path) { try FileManager.default.removeItem(at: metadataURL) }
                try text.write(to: destination, atomically: true, encoding: .utf8)
                try data.write(to: metadataURL, options: .atomic)
                minutesURL = destination
                message = "회의록을 저장했습니다. 결정사항과 담당자를 확인해 주세요."
                onComplete()
            } catch is CancellationError {
                message = "회의록 작성을 취소했습니다."
            } catch { self.error = "회의록 작성 실패: \(error.localizedDescription)" }
        }
    }

    private func updateProgress(_ value: String) { progress = value }

    func cancel() { job?.cancel() }
}
