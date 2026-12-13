import Foundation
import Testing
@testable import MeetingRecorder

struct MeetingNotesTests {
    private func temporaryFolder() throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("MeetingNotesTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }

    @Test func damagedUTF8KeepsAllSegmentsAndPreservesEvidence() throws {
        let root = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let diagnostic = try TranscriptionDiagnostics(source: root, temporaryRoot: root, archiveRoot: root.appendingPathComponent("logs"))
        let prefix = Data(#"{"transcription":[{"offsets":{"from":0,"to":1000},"text":"앞 "#.utf8)
        let suffix = Data(#" 뒤"},{"offsets":{"from":1000,"to":2000},"text":"정상 문장"}]}"#.utf8)
        let broken = prefix + Data([0xed, 0x9d]) + suffix
        let result = try Transcriber.decodeWhisper(broken, speaker: "화자1")
        #expect(result.count == 2)
        #expect(result[0].text == "앞 � 뒤")
        #expect(result[1].text == "정상 문장")
        try broken.write(to: diagnostic.work.appendingPathComponent("result.json"))
        try diagnostic.retainWarning("문자 복구")
        let archive = diagnostic.archiveRoot.appendingPathComponent(diagnostic.work.lastPathComponent)
        diagnostic.removeWork()
        #expect(try Data(contentsOf: archive.appendingPathComponent("result.json")) == broken)
        #expect(diagnostic.warnings == ["문자 복구"])
        #expect(throws: (any Error).self) { try Transcriber.decodeWhisper(Data([0x7b, 0xff, 0x7d]), speaker: "화자") }
    }

    @Test func legacyTranscriptNamesRolesAndStaleness() throws {
        let root = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let legacy = root.appendingPathComponent(MeetingDocuments.legacyTranscriptName)
        try "회의록 · 옛 회의\n설명\n\n[00:00:01] 나: 금요일까지 검토하겠습니다.\n[00:00:03] 상대방1: 네 확인했습니다.\n".write(to: legacy, atomically: true, encoding: .utf8)
        var document = try MeetingDocuments.load(in: root, title: "회의")
        #expect(document.speakerIDs == ["나", "상대방1"])
        var profiles = MeetingDocuments.profiles(for: document, in: root)
        profiles[0].name = "김개발"; profiles[0].role = "개발 담당"
        try MeetingDocuments.saveProfiles(profiles, document: document, in: root)
        document.title = "회의 이름 변경"
        #expect(MeetingDocuments.profiles(for: document, in: root) == profiles)
        #expect(document.text(profiles: profiles).contains("김개발 (개발 담당): 금요일까지"))
        let metadata = MeetingDocuments.MinutesMetadata(fingerprint: MeetingDocuments.fingerprint(document, profiles: profiles), provider: "codex", model: "", createdAt: Date())
        try JSONEncoder().encode(metadata).write(to: root.appendingPathComponent(MeetingDocuments.metadataName))
        #expect(MeetingDocuments.minutesAreCurrent(document: document, profiles: profiles, in: root))
        profiles[0].role = "기획"
        #expect(!MeetingDocuments.minutesAreCurrent(document: document, profiles: profiles, in: root))
        document.segments[0].text += " 수정"
        #expect(MeetingDocuments.profiles(for: document, in: root)[0].name.isEmpty)
        let fresh = root.appendingPathComponent(MeetingDocuments.transcriptName)
        try document.text().write(to: fresh, atomically: true, encoding: .utf8)
        #expect(MeetingDocuments.transcriptURL(in: root) == fresh)
    }

    @Test func subscriptionStatusRejectsMeteredCredentials() {
        let exe = URL(fileURLWithPath: "/test/cli")
        func result(_ out: String = "", _ err: String = "", _ code: Int32 = 0) -> LocalCommandResult {
            .init(status: code, stdout: Data(out.utf8), stderr: Data(err.utf8))
        }
        #expect(MeetingLLM.parseStatus(result("", "Logged in using ChatGPT"), provider: .codex, executable: exe).ready)
        #expect(!MeetingLLM.parseStatus(result("", "Logged in using an API key"), provider: .codex, executable: exe).ready)
        #expect(!MeetingLLM.parseStatus(result("", "Not logged in", 1), provider: .codex, executable: exe).ready)
        #expect(MeetingLLM.parseStatus(result(#"{"loggedIn":true,"authMethod":"claude.ai","apiProvider":"firstParty","subscriptionType":"max"}"#), provider: .claude, executable: exe).ready)
        #expect(!MeetingLLM.parseStatus(result(#"{"loggedIn":true,"authMethod":"api_key","apiProvider":"firstParty"}"#), provider: .claude, executable: exe).ready)
    }

    @Test func responsesMustBeCompletedAndContainNoToolWork() throws {
        func result(_ text: String) -> LocalCommandResult { .init(status: 0, stdout: Data(text.utf8), stderr: Data()) }
        let message = ##"{"type":"item.completed","item":{"type":"agent_message","text":"# 회의록\n결정 없음"}}"##
        let complete = #"{"type":"turn.completed","usage":{}}"#
        #expect(try MeetingLLM.answer(result(message + "\n" + complete), provider: .codex).hasPrefix("# 회의록"))
        #expect(throws: (any Error).self) { try MeetingLLM.answer(result(message), provider: .codex) }
        #expect(throws: (any Error).self) { try MeetingLLM.answer(result(#"{"type":"item.completed","item":{"type":"command_execution"}}"# + "\n" + complete), provider: .codex) }
        #expect(try MeetingLLM.answer(result(##"{"is_error":false,"result":"# 회의록"}"##), provider: .claude) == "# 회의록")
        #expect(throws: (any Error).self) { try MeetingLLM.answer(result(#"{"is_error":true,"result":"사용 한도"}"#), provider: .claude) }
        #expect(throws: (any Error).self) { try MeetingLLM.answer(result(#"{"is_error":false,"result":""}"#), provider: .claude) }
    }

    @Test func longInputChunksPreserveTextAndOrder() {
        let lines = (0..<100).map { "\($0) " + String(repeating: "가", count: 50) }
        let parts = MeetingLLM.chunks(lines.joined(separator: "\n"), limit: 150)
        #expect(parts.count > 1)
        #expect(parts.joined().trimmingCharacters(in: .newlines) == lines.joined(separator: "\n"))
        #expect(parts.allSatisfy { $0.count <= 151 })
        let long = String(repeating: "가", count: 501)
        #expect(MeetingLLM.chunks(long, limit: 150).joined().trimmingCharacters(in: .newlines) == long)
    }

    @Test func commandsIsolateToolsAndKeepLoginEnvironment() {
        for provider in MeetingLLMProvider.allCases {
            let args = MeetingLLM.arguments(provider: provider, model: "model-test")
            #expect(args.contains("model-test"))
            if provider == .codex {
                #expect(args.contains("--ignore-user-config")); #expect(args.contains("--ignore-rules"))
                #expect(args.contains("features.shell_tool=false")); #expect(args.contains("features.apps=false"))
                #expect(args.contains("--ephemeral"))
            } else {
                #expect(args.contains("--safe-mode")); #expect(args.contains("--strict-mcp-config"))
                #expect(args[args.firstIndex(of: "--tools")! + 1] == "")
                #expect(!args.contains("--bare"))
            }
        }
        let environment = MeetingLLM.environment(executable: URL(fileURLWithPath: "/test/cli"))
        #expect(environment["HOME"] != nil)
        #expect(environment["ANTHROPIC_API_KEY"] == nil)
        #expect(environment["OPENAI_API_KEY"] == nil)
    }

    @Test func processHandlesLongInputNonzeroExitTimeoutAndCancellation() async throws {
        let input = String(repeating: "전사 데이터\n", count: 40_000)
        let echo = try await LocalCommand.run(executable: URL(fileURLWithPath: "/bin/cat"), arguments: [], input: input, environment: [:])
        #expect(echo.text == input)
        let failure = try await LocalCommand.run(executable: URL(fileURLWithPath: "/usr/bin/false"), arguments: [], environment: [:])
        #expect(failure.status != 0)
        await #expect(throws: (any Error).self) {
            try await LocalCommand.run(executable: URL(fileURLWithPath: "/bin/sleep"), arguments: ["5"], environment: [:], timeout: 0.1)
        }
        let task = Task { try await LocalCommand.run(executable: URL(fileURLWithPath: "/bin/sleep"), arguments: ["5"], environment: [:]) }
        try await Task.sleep(for: .milliseconds(100))
        task.cancel()
        await #expect(throws: CancellationError.self) { try await task.value }
    }

    @Test @MainActor func generationSavesNamedMinutesAndPreservesPreviousOnFailureOrCancel() async throws {
        let root = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let transcript = "[00:00:01] 화자1: 금요일까지 수정합니다.\n"
        try transcript.write(to: root.appendingPathComponent(MeetingDocuments.transcriptName), atomically: true, encoding: .utf8)
        let item = SavedRecording(folder: root, title: "테스트", audio: root.appendingPathComponent("전체.m4a"),
                                  createdAt: Date(), mainOffset: 0, transcriptOutdated: false)
        let notes = MeetingNotesModel()
        notes.load(item)
        notes.profiles[0].name = "민수"; notes.profiles[0].role = "개발"
        try notes.persistProfileChanges()
        let request = MeetingMinutesRequest(title: item.title, provider: .codex, model: "", extraRequest: "")
        let url = try await request.run(in: root, progress: { _ in }) { document, profiles, _, _, _, progress in
            #expect(document.segments.count == 1)
            #expect(profiles[0].name == "민수")
            #expect(profiles[0].role == "개발")
            await progress("작성 중")
            return "# 회의록\n민수(개발): 금요일까지 수정"
        }
        notes.refreshMinutes(in: root)
        #expect(notes.isCurrent)
        #expect(url == root.appendingPathComponent(MeetingDocuments.minutesName))
        let original = try Data(contentsOf: url)
        await #expect(throws: (any Error).self) {
            try await request.run(in: root, progress: { _ in }) { _, _, _, _, _, _ in
                throw RecordingError.invalid("테스트 연결 오류")
            }
        }
        #expect(try Data(contentsOf: url) == original)
        let job = Task {
            try await request.run(in: root, progress: { _ in }) { _, _, _, _, _, _ in
                try await Task.sleep(for: .seconds(5))
                return "덮어쓰면 안 됨"
            }
        }
        job.cancel()
        await #expect(throws: CancellationError.self) { try await job.value }
        #expect(try Data(contentsOf: url) == original)
    }

    @Test func actualDiagnosticRecoveryWhenRequested() throws {
        guard let path = ProcessInfo.processInfo.environment["MEETING_WHISPER_RECOVERY_FIXTURE"] else { return }
        let raw = try Data(contentsOf: URL(fileURLWithPath: path))
        #expect(String(data: raw, encoding: .utf8) == nil)
        let recovered = try Transcriber.decodeWhisper(raw, speaker: "나")
        #expect(recovered.count == 1573)
        #expect(recovered.filter { $0.text.contains("�") }.count == 1)
        print("실제 실패 결과: 1573개 발화 복구, 손상 문자 포함 발화 1개")
    }

    @Test func modelMenuExcludesHiddenAndDuplicateEntries() {
        let result = MeetingModels.parsePage(["data": [
            ["id": "model-a", "displayName": "Model A"],
            ["id": "hidden-model", "hidden": true],
            ["id": "model-a", "displayName": "Duplicate"],
            ["model": "model-b"], ["id": ""]
        ]])
        #expect(result.map(\.id) == ["model-a", "model-b"])
        #expect(result.map(\.title) == ["Model A", "model-b"])
    }

    @Test func installedCodexModelListWhenRequested() async throws {
        guard ProcessInfo.processInfo.environment["MEETING_MODEL_SMOKE"] == "1" else { return }
        let executable = try #require(MeetingLLM.locate(.codex))
        let models = try await MeetingModels.codex(executable: executable)
        #expect(!models.isEmpty)
        #expect(Set(models.map(\.id)).count == models.count)
        print("Codex 공식 모델 목록: \(models.map(\.title).joined(separator: ", "))")
    }

    // 명시적으로 요청한 개발 검증에서만 가상 회의로 실제 로그인과 응답을 확인한다.
    @Test(arguments: MeetingLLMProvider.allCases) func installedAccountSmoke(_ provider: MeetingLLMProvider) async throws {
        guard ProcessInfo.processInfo.environment["MEETING_LLM_SMOKE"] == "1" else { return }
        let status = await MeetingLLM.status(provider)
        #expect(status.ready, "\(provider.title): \(status.detail)")
        let executable = try #require(status.executable)
        let output = try await MeetingLLM.request("가상 테스트 회의입니다. [00:00:01] 화자1(민수, 개발): 금요일까지 오류를 수정하겠습니다. [00:00:05] 화자2(지연, 진행): 수정 후 제가 확인하겠습니다. 결정과 할 일만 5줄 안으로 요약하세요.", provider: provider, model: "", executable: executable)
        #expect(output.contains("민수"))
        #expect(output.contains("지연"))
        #expect(output.contains("금요일"))
        print("\(provider.title) 실제 구독 계정 요약 성공")
    }
}

extension MeetingNotesTests {
    @Test func failedTranscriptWriteKeepsPreviousDocument() throws {
        let root = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        var doc = TranscriptDocument(title: "회의", segments: [
            .init(start: 1, end: 2, speaker: "화자", text: "이전 전사")
        ])
        let output = try MeetingDocuments.saveTranscript(doc, in: root)
        try FileManager.default.removeItem(at: output)
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: false)
        doc.segments[0].text = "저장 실패"
        #expect(throws: (any Error).self) { try MeetingDocuments.saveTranscript(doc, in: root) }
        #expect(try MeetingDocuments.load(in: root, title: "회의").segments.first?.text == "이전 전사")
    }

    @Test func interruptedDocumentPairRollsBackOnReopen() throws {
        let root = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let doc = TranscriptDocument(title: "회의", segments: [
            .init(start: 1, end: 2, speaker: "화자", text: "이전 전사")
        ])
        let output = try MeetingDocuments.saveTranscript(doc, in: root)
        let data = root.appendingPathComponent(MeetingDocuments.dataName)
        let journal = root.appendingPathComponent(".meeting-documents-pending")
        try FileManager.default.createDirectory(at: journal, withIntermediateDirectories: false)
        try Data().write(to: journal.appendingPathComponent("v1"))
        try FileManager.default.moveItem(at: data, to: journal.appendingPathComponent("old-" + MeetingDocuments.dataName))
        try Data("새 JSON".utf8).write(to: data)
        try Data("새 전사".utf8).write(to: journal.appendingPathComponent("new-" + MeetingDocuments.transcriptName))
        #expect(try MeetingDocuments.load(in: root, title: "회의").segments == doc.segments)
        #expect(try String(contentsOf: output, encoding: .utf8) == doc.text())
        #expect(!FileManager.default.fileExists(atPath: journal.path))
        try DocumentTransaction.repair(in: root)
    }
}
