import Foundation
import Combine

@MainActor
final class MeetingNotesModel: ObservableObject {
    @Published private(set) var document: TranscriptDocument?
    @Published private(set) var folder: URL?
    @Published var profiles: [SpeakerProfile] = [] { didSet { currentFingerprint = nil } }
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
    @Published private(set) var error: String?
    @Published private(set) var message: String?
    @Published private(set) var minutesURL: URL?
    private var savedProfiles: [SpeakerProfile] = []
    private var savedMinutesFingerprint: String?
    private var currentFingerprint: String?

    var selectedStatus: MeetingLLMStatus? { statuses.first { $0.provider == provider } }
    var models: [MeetingModelOption] { provider == .codex ? codexModels : MeetingModels.claude }
    var model: String { provider == .codex ? codexModel : claudeModel }
    var isCurrent: Bool {
        guard minutesURL != nil, let document, let savedMinutesFingerprint else { return false }
        if currentFingerprint == nil { currentFingerprint = MeetingDocuments.fingerprint(document, profiles: profiles) }
        return currentFingerprint == savedMinutesFingerprint
    }

    func load(_ recording: SavedRecording?) {
        try? persistProfileChanges()
        if folder != recording?.folder { extraRequest = "" }
        folder = recording?.folder
        document = nil; profiles = []; minutesURL = nil; error = nil; message = nil
        savedProfiles = []
        savedMinutesFingerprint = nil
        guard let recording else { return }
        refreshMinutes(in: recording.folder)
        guard MeetingDocuments.transcriptURL(in: recording.folder) != nil else { return }
        do {
            let loaded = try MeetingDocuments.load(in: recording.folder, title: recording.title)
            document = loaded
            profiles = MeetingDocuments.profiles(for: loaded, in: recording.folder)
            savedProfiles = profiles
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

    func refreshMinutes(in updatedFolder: URL) {
        guard updatedFolder == folder else { return }
        let file = updatedFolder.appendingPathComponent(MeetingDocuments.minutesName)
        minutesURL = FileManager.default.fileExists(atPath: file.path) ? file : nil
        savedMinutesFingerprint = (try? Data(contentsOf: updatedFolder.appendingPathComponent(MeetingDocuments.metadataName)))
            .flatMap { try? JSONDecoder().decode(MeetingDocuments.MinutesMetadata.self, from: $0) }?.fingerprint
    }

    func persistProfileChanges() throws {
        guard let document, let folder, savedProfiles != profiles else { return }
        try MeetingDocuments.saveProfiles(profiles, document: document, in: folder)
        savedProfiles = profiles
    }

    func saveProfiles() {
        guard document != nil else { return }
        do {
            try persistProfileChanges()
            message = "화자 정보를 저장했습니다."
            error = nil
        } catch { self.error = "화자 정보 저장 실패: \(error.localizedDescription)" }
    }
}

/// 대기열에는 작성 옵션만 보관하고, 실행 차례가 오면 해당 폴더의 전사와 화자를 읽는다.
struct MeetingMinutesRequest {
    let title: String
    let provider: MeetingLLMProvider
    let model: String
    let extraRequest: String

    typealias Generator = (TranscriptDocument, [SpeakerProfile], MeetingLLMProvider, String, String,
                           @escaping @Sendable (String) async -> Void) async throws -> String

    func run(in folder: URL, progress: @escaping @Sendable (String) async -> Void,
             generator: Generator = { document, profiles, provider, model, request, progress in
                 try await MeetingLLM.generate(document: document, profiles: profiles, provider: provider,
                                               model: model, request: request, progress: progress)
             }) async throws -> URL {
        let document = try MeetingDocuments.load(in: folder, title: title)
        guard !document.segments.isEmpty else { throw RecordingError.invalid("전사에 발화가 없습니다.") }
        let profiles = MeetingDocuments.profiles(for: document, in: folder)
        let text = try await generator(document, profiles, provider, model, extraRequest, progress)
        try Task.checkCancellation()
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw RecordingError.invalid("AI가 빈 회의록을 반환했습니다.")
        }
        let destination = folder.appendingPathComponent(MeetingDocuments.minutesName)
        let metadata = MeetingDocuments.MinutesMetadata(fingerprint: MeetingDocuments.fingerprint(document, profiles: profiles),
                                                       provider: provider.rawValue, model: model, createdAt: Date())
        let data = try JSONEncoder().encode(metadata)
        let metadataURL = folder.appendingPathComponent(MeetingDocuments.metadataName)
        if FileManager.default.fileExists(atPath: metadataURL.path) { try FileManager.default.removeItem(at: metadataURL) }
        try text.write(to: destination, atomically: true, encoding: .utf8)
        try data.write(to: metadataURL, options: .atomic)
        return destination
    }
}
