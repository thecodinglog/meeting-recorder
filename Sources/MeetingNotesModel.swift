import Foundation
import Combine

@MainActor
final class MeetingNotesModel: ObservableObject {
    @Published private(set) var document: TranscriptDocument? {
        didSet { transcriptRevision = UUID() }
    }
    private(set) var transcriptRevision = UUID()
    private(set) var samples: [String: Transcriber.Segment] = [:]
    @Published private(set) var folder: URL?
    @Published var profiles: [SpeakerProfile] = [] {
        didSet { freshness = reference.status(for: profiles) }
    }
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
    @Published var includeBookmarks = false
    /// 켜져 있으면 캡처를 회의록 작성에 함께 쓴다. 미리보기에서 보낼 이미지를 고를 수 있다.
    @Published var includeCaptures = true
    @Published var privacy = MeetingPrivacy()
    @Published private(set) var templates: MeetingTemplates
    @Published var templateID: String {
        didSet { preferences.set(templateID, forKey: "minutes.templateID") }
    }
    private let preferences: UserDefaults

    init(preferences: UserDefaults = .standard) {
        self.preferences = preferences
        let templates = MeetingTemplates(preferences: preferences)
        self.templates = templates
        self.templateID = templates.template(for: preferences.string(forKey: "minutes.templateID") ?? "").id
    }

    func saveTemplate(_ template: MeetingTemplate) throws {
        try templates.save(template, preferences: preferences)
        templateID = template.id
    }

    func removeTemplate(_ template: MeetingTemplate) throws {
        try templates.remove(template, preferences: preferences)
        templateID = MeetingTemplates.general.id
    }

    func suggestedCaptures(in folder: URL) -> [UUID] {
        guard includeCaptures, let captures = try? MeetingCaptures.read(in: folder) else { return [] }
        return MeetingCaptures.suggested(captures).map(\.id)
    }

    func minutesRequest(in folder: URL) -> String {
        let template = templates.template(for: templateID)
        var request = ["\(template.name) 양식으로 작성하세요. \(template.instructions)", extraRequest]
        if includeBookmarks {
            let bookmarks = RecordingBookmarks.prompt(in: folder)
            if !bookmarks.isEmpty {
                request.append("다음 책갈피 시각의 발화를 우선 확인하세요. 메모는 참고용이며 전사에서 확인된 사실만 쓰세요.\n\(bookmarks)")
            }
        }
        return request.filter { !$0.isEmpty }.joined(separator: "\n")
    }
    @Published private(set) var codexModels: [MeetingModelOption] = []
    @Published private(set) var modelListError: String?
    @Published private(set) var statuses: [MeetingLLMStatus] = []
    @Published private(set) var checking = false
    @Published private(set) var error: String?
    @Published private(set) var message: String?
    @Published private(set) var minutesURL: URL?
    private var savedProfiles: [SpeakerProfile] = []
    @Published private(set) var minutesMetadata: MeetingDocuments.MinutesMetadata?
    @Published private(set) var freshness = MeetingMinutesFreshness.unknown
    private var reference = MeetingMinutesFreshness.Reference.unknown
    private var transcriptFingerprint: String?
    private var transcriptOutdated = false
    private var speakerReadFailed = false

    var selectedStatus: MeetingLLMStatus? { statuses.first { $0.provider == provider } }
    var models: [MeetingModelOption] { provider == .codex ? codexModels : MeetingModels.claude }
    var model: String { provider == .codex ? codexModel : claudeModel }
    var isCurrent: Bool { freshness == .current }

    func load(_ recording: SavedRecording?, persistChanges: Bool = true) {
        if persistChanges, recording?.folder != folder || recording?.transcriptOutdated != true { try? persistProfileChanges() }
        if folder != recording?.folder { extraRequest = ""; includeBookmarks = false; privacy.enabled = true }
        folder = recording?.folder
        reference = .unknown
        transcriptFingerprint = nil
        transcriptOutdated = recording?.transcriptOutdated ?? false
        speakerReadFailed = false
        document = nil; profiles = []; minutesURL = nil; error = nil; message = nil
        samples = [:]
        savedProfiles = []
        minutesMetadata = nil
        guard let recording else { return }
        defer { refreshMinutes(in: recording.folder) }
        guard MeetingDocuments.transcriptURL(in: recording.folder) != nil else { return }
        do {
            let loaded = try MeetingDocuments.load(in: recording.folder, title: recording.title)
            document = loaded
            samples = loaded.samples
            if FileManager.default.fileExists(atPath: recording.folder.appendingPathComponent(MeetingDocuments.minutesName).path) {
                transcriptFingerprint = MeetingDocuments.fingerprint(loaded)
            }
            do {
                profiles = try MeetingDocuments.readProfiles(for: loaded, in: recording.folder,
                                                            transcriptFingerprint: transcriptFingerprint)
            } catch {
                speakerReadFailed = true
                profiles = loaded.speakerIDs.map { SpeakerProfile(id: $0) }
                self.error = error.localizedDescription
            }
            savedProfiles = profiles
        } catch { self.error = error.localizedDescription }
    }

    func refreshAccounts() async {
        guard !checking else { return }
        checking = true
        statuses = [await MeetingLLM.status(.codex), await MeetingLLM.status(.claude)]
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
        minutesMetadata = (try? RecordingInfo.readMetadata(updatedFolder.appendingPathComponent(MeetingDocuments.metadataName)))
            .flatMap { try? JSONDecoder().decode(MeetingDocuments.MinutesMetadata.self, from: $0) }
        if minutesURL != nil, transcriptOutdated {
            reference = .transcriptChanged
        } else if minutesURL != nil, let minutesMetadata, let document, !speakerReadFailed {
            if transcriptFingerprint == nil { transcriptFingerprint = MeetingDocuments.fingerprint(document) }
            reference = MeetingMinutesFreshness.reference(minutesMetadata, document: document, profiles: savedProfiles,
                                                          transcriptFingerprint: transcriptFingerprint)
        } else {
            reference = .unknown
        }
        freshness = reference.status(for: profiles)
    }

    func persistProfileChanges() throws {
        guard let document, let folder, savedProfiles != profiles else { return }
        try MeetingDocuments.saveProfiles(profiles, document: document, in: folder)
        savedProfiles = profiles
        if speakerReadFailed {
            speakerReadFailed = false
            refreshMinutes(in: folder)
        }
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
    var captures: [UUID] = []
    var review: MeetingReview? = nil
    var requiresReview: Bool { review != nil }

    typealias Generator = (TranscriptDocument, [SpeakerProfile], MeetingLLMProvider, String, String,
                           @escaping @Sendable (String) async -> Void) async throws -> String

    func run(in folder: URL, progress: @escaping @Sendable (String) async -> Void,
             generator: Generator? = nil) async throws -> URL {
        let document = try MeetingDocuments.load(in: folder, title: title)
        guard !document.segments.isEmpty else { throw RecordingError.invalid("전사에 발화가 없습니다.") }
        let transcript = MeetingDocuments.fingerprint(document)
        let profiles = try MeetingDocuments.readProfiles(for: document, in: folder, transcriptFingerprint: transcript)
        let privacy: MeetingPrivacyStatus = review.map { $0.original == $0.approved ? .reviewed : .masked } ?? .original
        let log = MeetingTransmissionLog(folders: [folder], provider: provider, model: model, privacy: privacy)
        let images = try MeetingAttachment.load(captures, in: folder)
        let text: String
        if let review {
            let original = MeetingPayload(document: document, profiles: profiles, request: extraRequest, images: images)
            let redactor = try MeetingRedactor(review.rules, profiles: profiles)
            let payload = try review.validated(original, using: redactor)
            try Task.checkCancellation()
            text = try await MeetingLLM.generate(payload: payload, redactor: redactor, log: log, progress: progress)
        } else if let generator {
            text = try await log.track(.minutes) {
                try await generator(document, profiles, provider, model, extraRequest, progress)
            }
        } else {
            let payload = MeetingPayload(document: document, profiles: profiles, request: extraRequest, images: images)
            text = try await MeetingLLM.generate(payload: payload, log: log, progress: progress)
        }
        try Task.checkCancellation()
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw RecordingError.invalid("AI가 빈 회의록을 반환했습니다.")
        }
        let metadata = MeetingDocuments.MinutesMetadata(fingerprint: MeetingDocuments.fingerprint(document, profiles: profiles),
                                                       provider: provider.rawValue, model: model, createdAt: Date(), privacy: privacy,
                                                       transcriptFingerprint: transcript,
                                                       speakerFingerprint: MeetingMinutesFreshness.speakerFingerprint(profiles))
        return try MeetingMinutesHistory.save(text, metadata: metadata, in: folder)
    }
}
