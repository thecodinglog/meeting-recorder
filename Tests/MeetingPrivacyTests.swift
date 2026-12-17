import Foundation
import Testing
@testable import MeetingRecorder

struct MeetingPrivacyTests {
    private func folder() throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("Privacy-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }

    @Test func aliasesApplyConsistentlyAndDoNotRewriteTimecodes() throws {
        var rules = MeetingPrivacy()
        rules.companies = "다람, 다람컴퍼니"
        rules.terms = "A+B"
        let profiles = [SpeakerProfile(id: "화자1", name: "김다온"), SpeakerProfile(id: "화자2", name: "오여름")]
        let redact = try MeetingRedactor(rules, profiles: profiles)
        let masked = try redact.apply("[01:02:03] 김다온·오여름·김다온 다람컴퍼니 A+B 3,000만 원")
        #expect(masked == "[01:02:03] 참석자 A·참석자 B·참석자 A 고객사 B [가림] 3,000만 원")
        #expect(try redact.apply("(02) 222-0000 / +82 10 1234 5678 / me+test@example.com") ==
                "[전화번호] / [전화번호] / [이메일]")
        rules.amounts = true
        rules.email = false
        rules.customers = false
        rules.phone = false
        rules.participants = false
        let amountOnly = try MeetingRedactor(rules, profiles: profiles)
        #expect(try amountOnly.apply("김다온 다람 3,000만 원 ₩25,100 1억 2천만 원") == "김다온 다람 [금액] [금액] [금액]")
        #expect(try amountOnly.apply("me@example.com 010-9999-2222") == "me@example.com 010-9999-2222")
    }

    @Test func onlyReviewedFieldsReachEveryChunkIncludingFinalRequest() async throws {
        let root = try folder()
        defer { try? FileManager.default.removeItem(at: root) }
        let title = "김가을 · 새빛상사"
        let raw = "김가을이 새빛상사에 25,000원과 010-1234-5678, x@example.com을 공유했습니다."
        // 가림으로 문장이 짧아진 뒤에도 두 발화의 합계가 24,000자를 넘도록 고정한다.
        let filler = String(repeating: "가", count: 13_000)
        let document = TranscriptDocument(title: title, segments: [
            .init(start: 1, end: 5, speaker: "화자1", text: "첫 발화 " + raw + filler),
            .init(start: 7, end: 10, speaker: "화자1", text: "둘째 발화 " + raw + filler)
        ], warnings: ["김가을 확인 필요"])
        let profiles = [SpeakerProfile(id: "화자1", name: "김가을", role: "새빛상사 담당")]
        _ = try MeetingDocuments.saveTranscript(document, in: root)
        try MeetingDocuments.saveProfiles(profiles, document: document, in: root)
        let request = MeetingMinutesRequest(title: title, provider: .codex, model: "",
                                            extraRequest: "김가을의 질문\n책갈피 [00:00:03] " + raw)
        var options = MeetingPrivacy()
        options.amounts = true
        options.companies = "새빛상사"
        let preview = try await MeetingReview.prepare(request, in: root, rules: options)
        let approval = try #require(preview.request.review)
        let payload = MeetingPayload(document: document, profiles: profiles, request: request.extraRequest)
        let redactor = try MeetingRedactor(approval.rules, profiles: profiles)
        let verified = try approval.validated(payload, using: redactor)
        #expect(verified == preview.payload)
        let secret = ["김가을", "새빛상사", "010-1234-5678", "25,000원", "x@example.com"]
        #expect(!secret.contains { verified.preview.contains($0) })
        let parts = MeetingLLM.chunks(verified.transcript)
        try #require(parts.count == 2)
        var calls = [String]()
        _ = try await MeetingLLM.compose(payload: verified, redactor: redactor, progress: { _ in }) { prompt, _ in
            calls.append(prompt)
            return "검토한 요약 \(calls.count) x@example.com"
        }
        try #require(calls.count == parts.count + 1)
        for prompt in calls {
            #expect(!secret.contains { prompt.contains($0) })
            #expect(prompt.contains(verified.roster))
            #expect(prompt.contains(verified.request))
        }
        for (i, part) in parts.enumerated() {
            #expect(calls[i].contains("<transcript_data>\n\(part)\n</transcript_data>"))
        }
        let final = try #require(calls.last)
        #expect(final.contains(verified.title))
        #expect(final.contains("검토한 요약 1 [이메일]\n\n---\n\n검토한 요약 2 [이메일]"))
        #expect(!final.contains(filler))
        let preserved = try MeetingDocuments.load(in: root, title: title)
        #expect(preserved.segments == document.segments)
        #expect(MeetingDocuments.profiles(for: preserved, in: root) == profiles)
        let changed = MeetingPayload(document: document, profiles: profiles, request: "새 요청")
        #expect(throws: RecordingError.self) { try approval.validated(changed, using: redactor) }
    }

    @Test func previousMeetingUsesOnlyChosenMinutesAndLocalCompletion() async throws {
        let a = try folder()
        defer { try? FileManager.default.removeItem(at: a) }
        let b = try folder()
        defer { try? FileManager.default.removeItem(at: b) }
        func recording(_ folder: URL, at seconds: Double) -> SavedRecording {
            SavedRecording(folder: folder, title: "김겨울 업무", audio: folder.appendingPathComponent("전체.m4a"),
                           createdAt: Date(timeIntervalSince1970: seconds), mainOffset: 0, transcriptOutdated: false)
        }
        let previous = recording(a, at: 100), current = recording(b, at: 200)
        let markdown = """
        ## 후속 할 일
        | 작업 | 담당자 | 기한 | 근거 시각 |
        | --- | --- | --- | --- |
        | 시연 준비 | 김겨울 | 미정 | [00:00:11] |
        """
        try markdown.write(to: a.appendingPathComponent(MeetingDocuments.minutesName), atomically: true, encoding: .utf8)
        try "시연 일정 변경. winter@example.com".write(to: b.appendingPathComponent(MeetingDocuments.minutesName),
                                                     atomically: true, encoding: .utf8)
        try "공유하지 않는 전사".write(to: b.appendingPathComponent(MeetingDocuments.transcriptName), atomically: true, encoding: .utf8)
        var state = MeetingTaskState()
        let task = try #require(MeetingSummary(markdown).tasks.first)
        state.completed.insert(task.id)
        try state.save(in: a)
        try MeetingProject.assign("발표", in: a)
        var options = MeetingPrivacy()
        options.names = "김겨울"
        await #expect(throws: RecordingError.self) {
            try await MeetingComparison.prepare(previous: previous, current: current, rules: options)
        }
        try MeetingProject.assign("발표", in: b)
        let result = try await MeetingComparison.prepare(previous: previous, current: current, rules: options)
        #expect(result.prompt.contains("완료 표시한 작업\n시연 준비"))
        #expect(result.prompt.contains("시연 일정 변경"))
        #expect(result.prompt.contains("참석자 A"))
        #expect(!result.prompt.contains("공유하지 않는 전사"))
        #expect(!result.prompt.contains("김겨울"))
        #expect(!result.prompt.contains("winter@example.com"))
        #expect(result.prompt.contains("변경된 결정"))
    }
}
