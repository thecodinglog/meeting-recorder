import CryptoKit
import Foundation

/// 이름 목록은 미리보기에서만 입력하며 설정 파일에 남기지 않는다.
struct MeetingPrivacy: Equatable, Sendable {
    var enabled = true
    var phone = true
    var email = true
    var participants = true
    var customers = true
    var amounts = false
    var names = ""
    var companies = ""
    var terms = ""
}

/// 이 규칙은 저장된 화자 이름과 직접 입력한 이름을 사전으로 쓴다.
/// 본문, 제목, 화자 역할, 사용자 지침에 같은 별칭을 적용한다.
struct MeetingRedactor {
    private static let email = #"(?<![a-z0-9._%+\-])[a-z0-9._%+\-]{1,64}@[a-z0-9.\-]{1,180}\.[a-z]{2,32}"#
    private static let phone = #"(?<![0-9])(?:(?:\+82[ \-.]?(?:\(0\)[ \-.]?)?|\(?0)(?:2|1[016789]|[3-6][0-9]|70|50[2-8]?)\)?[ \-.]?[0-9]{3,4}[ \-.]?[0-9]{4}|\+[0-9]{1,3}(?:[ \-.]?[0-9]){7,12})(?![0-9])"#
    private static let amounts = #"(?:[₩$€¥][ \t]*+[0-9][0-9,.]*+|(?<![0-9,.])(?:[0-9][0-9,.]*+[ \t]*+[조억만천백십]*+[ \t]*+){1,4}(?:원|달러|유로|엔|krw|usd))"#
    private let pattern: NSRegularExpression?
    private let aliases: [String: String]
    private let replacements: [String]
    private let maxBytes = 4 * 1_024 * 1_024

    init(_ rules: MeetingPrivacy, profiles: [SpeakerProfile]) throws {
        guard rules.enabled else { throw RecordingError.invalid("전송 전에 가림 설정을 확인하세요.") }
        guard rules.names.utf8.count + rules.companies.utf8.count + rules.terms.utf8.count <= 32 * 1_024 else {
            throw RecordingError.invalid("직접 입력한 이름과 표현의 합계가 32 KiB를 넘었습니다.")
        }
        var aliases: [String: String] = [:]
        func words(_ text: String) -> [String] {
            text.components(separatedBy: CharacterSet(charactersIn: ",\n"))
        }
        func add(_ entries: [String], label: String?) throws {
            var index = 0
            for value in entries {
                let term = value.trimmingCharacters(in: .whitespacesAndNewlines).precomposedStringWithCanonicalMapping
                guard !term.isEmpty, aliases[term.lowercased()] == nil else { continue }
                guard aliases.count < 256, term.count <= 160 else {
                    throw RecordingError.invalid("가릴 이름과 표현은 256개까지, 항목마다 160자까지 입력할 수 있습니다.")
                }
                var suffix = ""
                var position = index + 1
                while position > 0 {
                    position -= 1
                    suffix = String(UnicodeScalar(65 + position % 26)!) + suffix
                    position /= 26
                }
                aliases[term.lowercased()] = label.map { "\($0) \(suffix)" } ?? "[가림]"
                index += 1
            }
        }
        try add(words(rules.terms), label: nil)
        if rules.customers { try add(words(rules.companies), label: "고객사") }
        if rules.participants {
            // 예전 텍스트 전사는 화자 ID 자체가 실명인 경우가 있다.
            let speakers = profiles.flatMap { profile -> [String] in
                let generic = ["나", "마이크", "시스템", "미확인"].contains(profile.id)
                    || ["화자", "상대방"].contains { prefix in
                        profile.id.hasPrefix(prefix) && profile.id.dropFirst(prefix.count).allSatisfy(\.isNumber)
                    }
                let name = profile.name == "나" ? "" : profile.name
                return generic ? [name] : [name, profile.id]
            }
            try add(words(rules.names) + speakers, label: "참석자")
        }
        self.aliases = aliases
        var regexes: [String] = [], replacements: [String] = []
        if rules.email { regexes.append(Self.email); replacements.append("[이메일]") }
        if rules.phone { regexes.append(Self.phone); replacements.append("[전화번호]") }
        if rules.amounts { regexes.append(Self.amounts); replacements.append("[금액]") }
        if !aliases.isEmpty {
            let literals = aliases.keys.sorted { $0.count > $1.count }.map(NSRegularExpression.escapedPattern(for:))
            regexes.append(literals.joined(separator: "|"))
        }
        self.replacements = replacements
        self.pattern = regexes.isEmpty ? nil : try NSRegularExpression(
            pattern: regexes.map { "(\($0))" }.joined(separator: "|"), options: [.caseInsensitive])
    }

    func apply(_ value: String) throws -> String {
        try Task.checkCancellation()
        guard value.utf8.count <= maxBytes else {
            throw RecordingError.invalid("미리보기 한도인 4 MiB를 넘었습니다. 녹음을 나누어 전사하세요.")
        }
        guard let pattern else { return value }
        let normalized = value.precomposedStringWithCanonicalMapping
        let text = normalized as NSString
        var position = 0, result = ""
        var overflow = false
        pattern.enumerateMatches(in: normalized, range: NSRange(location: 0, length: text.length)) { match, _, stop in
            guard let match else { return }
            if Task.isCancelled || result.utf8.count > maxBytes { overflow = true; stop.pointee = true; return }
            result += text.substring(with: NSRange(location: position, length: match.range.location - position))
            if let index = replacements.indices.first(where: { match.range(at: $0 + 1).location != NSNotFound }) {
                result += replacements[index]
            } else {
                result += aliases[text.substring(with: match.range).lowercased()] ?? "[가림]"
            }
            position = NSMaxRange(match.range)
        }
        try Task.checkCancellation()
        guard !overflow else { throw RecordingError.invalid("가린 내용이 너무 큽니다. 녹음을 나누어 전사하세요.") }
        result += text.substring(from: position)
        guard result.utf8.count <= maxBytes else { throw RecordingError.invalid("가린 내용이 너무 큽니다. 녹음을 나누어 전사하세요.") }
        return result
    }
}

/// 외부 AI에 전달할 수 있는 사용자 데이터를 이 다섯 필드로 한정한다. 이미지에는 가림 규칙을 적용할 수 없다.
struct MeetingPayload: Equatable, Sendable {
    let title: String
    let request: String
    let roster: String
    let transcript: String
    let images: [MeetingAttachment]

    init(document: TranscriptDocument, profiles: [SpeakerProfile], request: String, images: [MeetingAttachment] = []) {
        self.images = images
        self.title = document.title
        self.request = request
        self.roster = profiles.map { "\($0.id) = \($0.displayName), 역할: \($0.role.isEmpty ? "미확인" : $0.role)" }
            .joined(separator: "\n")
        self.transcript = document.text(profiles: profiles)
    }

    private init(masking input: Self, using redactor: MeetingRedactor) throws {
        images = input.images
        title = try redactor.apply(input.title)
        request = try redactor.apply(input.request)
        roster = try redactor.apply(input.roster)
        transcript = try redactor.apply(input.transcript)
    }

    func masked(using redactor: MeetingRedactor) throws -> Self { try Self(masking: self, using: redactor) }

    var preview: String {
        ["회의 제목", title, "작성 지침과 추가 요청", request, "화자 정보", roster]
            .joined(separator: "\n\n") + (images.isEmpty ? "" : "\n\n화면 캡처 \(images.count)장 · 이미지 파일을 함께 전송\n\n" +
                images.map { "[\($0.label)]" }.joined(separator: " ")) + "\n\n전사\n\n" + transcript
    }

    func previewPages() async -> [String] { MeetingLLM.chunks(preview, limit: 6_000) }

    var fingerprint: Data {
        var digest = SHA256()
        for field in [title, request, roster, transcript] {
            digest.update(data: Data("\(field.utf8.count)\n".utf8))
            digest.update(data: Data(field.utf8))
        }
        for image in images {
            digest.update(data: Data("\(image.label)\n".utf8))
            digest.update(data: image.digest)
        }
        return Data(digest.finalize())
    }
}

/// 대기열에는 규칙과 검증값만 둔다. 실행 직전에 다시 읽은 전사 또는 가린 결과가 달라졌으면 전송하지 않는다.
struct MeetingReview: Sendable {
    let rules: MeetingPrivacy
    let original: Data
    let approved: Data

    static func prepare(_ request: MeetingMinutesRequest, in folder: URL, rules: MeetingPrivacy) async throws
        -> (request: MeetingMinutesRequest, payload: MeetingPayload) {
        try Task.checkCancellation()
        let document = try MeetingDocuments.load(in: folder, title: request.title)
        guard !document.segments.isEmpty else { throw RecordingError.invalid("전사에 발화가 없습니다.") }
        let profiles = try MeetingDocuments.readProfiles(for: document, in: folder, transcriptFingerprint: nil)
        let input = MeetingPayload(document: document, profiles: profiles, request: request.extraRequest,
                                   images: try MeetingAttachment.load(request.captures, in: folder))
        let masked = try input.masked(using: MeetingRedactor(rules, profiles: profiles))
        var ready = request
        ready.review = MeetingReview(rules: rules, original: input.fingerprint, approved: masked.fingerprint)
        return (ready, masked)
    }

    func validated(_ input: MeetingPayload, using redactor: MeetingRedactor) throws -> MeetingPayload {
        let changed = RecordingError.invalid("미리보기 이후 내용이 달라졌습니다. 전송할 내용을 다시 확인하세요.")
        guard original == input.fingerprint else { throw changed }
        let masked = try input.masked(using: redactor)
        guard approved == masked.fingerprint else { throw changed }
        return masked
    }
}
