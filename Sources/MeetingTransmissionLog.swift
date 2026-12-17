import Foundation

enum MeetingPrivacyStatus: String, Codable, Sendable {
    case masked, reviewed, original

    var title: String {
        switch self {
        case .masked: "가림 적용"
        case .reviewed: "검토 후 원문 사용"
        case .original: "원문 사용"
        }
    }
}

/// 녹음별 AI 요청의 시도와 결과만 기록한다. 제목, 원문, 요청문, 오류 내용, 가릴 이름 목록은 기록하지 않는다.
struct MeetingTransmissionLog: Sendable {
    static let fileName = ".meeting-ai-events.json"
    static let limit = 100
    let folders: [URL]
    let provider: MeetingLLMProvider
    let model: String
    let privacy: MeetingPrivacyStatus

    enum Kind: String, Codable, Sendable {
        case partial = "부분 요약"
        case minutes = "회의록 작성"
        // 회의 비교는 제거했지만 예전 전송 기록을 읽기 위해 남긴다.
        case comparison = "회의 비교"
    }

    enum Outcome: String, Codable, Sendable {
        case pending = "응답 미확인"
        case received = "응답 수신"
        case failed = "요청 실패"
        case cancelled = "취소"
        case skipped = "전송 전 중단"
    }

    struct Event: Codable, Identifiable, Sendable {
        let id: UUID
        let started: Date
        let provider: MeetingLLMProvider
        let model: String
        let kind: Kind
        let privacy: MeetingPrivacyStatus
        var outcome: Outcome
        /// 함께 보낸 캡처 수. 이전 이력에는 없다.
        var images: Int? = nil
    }

    /// 직접 입력한 모델 값에서 경로나 임의의 문장이 기록되는 일을 피한다.
    static func displayModel(_ model: String) -> String {
        let value = model.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty else { return "기본 모델 (자동)" }
        guard value.utf8.count <= 96, value.range(of: #"^[a-zA-Z][a-zA-Z0-9_.:-]*$"#,
                                                 options: .regularExpression) != nil else { return "직접 입력 모델" }
        return value
    }

    static func events(in folder: URL) throws -> [Event] {
        let file = folder.appendingPathComponent(fileName)
        guard FileManager.default.fileExists(atPath: file.path) else { return [] }
        let events = try JSONDecoder().decode([Event].self, from: RecordingInfo.readMetadata(file))
        guard events.count <= limit, Set(events.map(\.id)).count == events.count else {
            throw RecordingError.invalid("AI 전송 이력 파일을 확인하세요.")
        }
        return events
    }

    static func open(in folder: URL) async throws -> [Event] {
        try Task.checkCancellation()
        return try events(in: folder)
    }

    /// 작업 완료 표시와 구분해 요청 직전에 한 번, CLI 응답 확인 시 한 번만 쓴다.
    private static func write(_ event: Event, in folder: URL) throws {
        try DocumentTransaction.exclusively(in: folder) {
            var items = try events(in: folder)
            if let i = items.firstIndex(where: { $0.id == event.id }) { items[i] = event }
            else {
                items.insert(event, at: 0)
                if items.count > limit { items.removeLast() }
            }
            let data = try JSONEncoder().encode(items)
            guard data.count <= 1_024 * 1_024 else { throw CocoaError(.fileWriteOutOfSpace) }
            try data.write(to: folder.appendingPathComponent(fileName), options: .atomic)
        }
    }

    func track(_ kind: Kind, images: Int = 0, perform: () async throws -> String) async throws -> String {
        try Task.checkCancellation()
        var event = Event(id: UUID(), started: Date(), provider: provider, model: Self.displayModel(model),
                          kind: kind, privacy: privacy, outcome: .pending, images: images > 0 ? images : nil)
        var recorded: [URL] = []
        defer {
            // 저장 장치가 분리되면 처음 기록한 ‘응답 미확인’ 상태가 남는다.
            for folder in recorded { try? Self.write(event, in: folder) }
        }
        do {
            for folder in Set(folders) {
                try Self.write(event, in: folder)
                recorded.append(folder)
            }
        } catch {
            event.outcome = .skipped
            throw RecordingError.invalid("AI 전송 이력을 저장할 수 없어 전송을 중단했습니다. 녹음 폴더와 저장 공간을 확인하세요.")
        }
        do {
            try Task.checkCancellation()
            let response = try await perform()
            event.outcome = .received
            return response
        } catch {
            event.outcome = Task.isCancelled || error is CancellationError ? .cancelled : .failed
            throw error
        }
    }
}
