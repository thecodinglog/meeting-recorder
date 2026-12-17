import AVFoundation
import CoreGraphics
import ImageIO
import Testing
@testable import MeetingRecorder

struct MeetingCaptureTests {
    private func folder() throws -> URL {
        let folder = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent("Capture-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }

    private func image(width: Int, height: Int, noisy: Bool = false, clear: Bool = false) throws -> CGImage {
        let context = try #require(CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        if noisy {
            let bytes = try #require(context.data).assumingMemoryBound(to: UInt32.self)
            var value: UInt32 = 7
            for i in 0..<(width * height) {
                value = value &* 1_664_525 &+ 1_013_904_223
                bytes[i] = value | 0xFF00_0000
            }
        } else if !clear {
            context.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
            context.fill(CGRect(x: 0, y: 0, width: width, height: height))
            context.setFillColor(CGColor(red: 0.1, green: 0.2, blue: 0.6, alpha: 1))
            context.fill(CGRect(x: width / 8, y: height / 4, width: width / 2, height: height / 10))
        }
        return try #require(context.makeImage())
    }

    private func decode(_ data: Data) throws -> CGImage {
        let source = try #require(CGImageSourceCreateWithData(data as CFData, nil))
        return try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
    }

    private func writeAudio(to url: URL, seconds: Double = 2) throws {
        let format = try #require(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1))
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(48_000 * seconds)))
        buffer.frameLength = buffer.frameCapacity
        for frame in 0..<Int(buffer.frameLength) { buffer.floatChannelData![0][frame] = 0.05 * sin(Float(frame) * 0.01) }
        let file = try AVAudioFile(forWriting: url,
            settings: [AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 48_000, AVNumberOfChannelsKey: 1])
        try file.write(from: buffer)
    }

    @Test func slidesStaySharpAndBusyScreensStaySmall() throws {
        let slide = try MeetingCaptureImage.optimize(image(width: 5_120, height: 2_880))
        #expect(slide.fileExtension == "png")
        let resized = try decode(slide.data)
        #expect(resized.width == 1_920 && resized.height == 1_080)

        let busy = try MeetingCaptureImage.optimize(image(width: 2_000, height: 1_000, noisy: true))
        #expect(busy.fileExtension == "jpg")
        #expect(try decode(busy.data).width == 1_920)

        // 작은 창은 확대하지 않고, 투명한 부분은 검게 바꾸지 않는다.
        let small = try decode(MeetingCaptureImage.optimize(image(width: 400, height: 300, clear: true)).data)
        #expect(small.width == 400 && small.height == 300)
        let pixel = try #require(small.cropping(to: CGRect(x: 5, y: 5, width: 1, height: 1))?.dataProvider?.data as Data?)
        #expect(pixel.prefix(3).allSatisfy { $0 == 255 })
    }

    @Test func fileNamesShowClockTimeWithoutOverwriting() throws {
        let root = try folder()
        defer { try? FileManager.default.removeItem(at: root) }
        let picture = try MeetingCaptureImage.optimize(image(width: 400, height: 300))
        let date = try #require(Calendar.current.date(from: DateComponents(year: 2026, month: 12, day: 17, hour: 14, minute: 32, second: 5)))
        let first = try MeetingCaptures.add(picture, time: 75.5, date: date, in: root)
        let second = try MeetingCaptures.add(picture, time: 12, date: date, in: root)
        #expect(first.file == "캡처 2026-12-17 14.32.05.png")
        #expect(second.file == "캡처 2026-12-17 14.32.05-2.png")
        #expect(try MeetingCaptures.read(in: root).map(\.time) == [12, 75.5])
        #expect(MeetingCaptures.isCaptureFile(first.file.decomposedStringWithCanonicalMapping))
        for name in ["캡처.png", "사진 2026-12-17 14.32.05.png", "캡처 2026-12-17 14.32.05.png.exe", "../캡처 2026-12-17 14.32.05.png"] {
            #expect(!MeetingCaptures.isCaptureFile(name))
        }
    }

    @Test func suggestionCoversTheWholeMeeting() {
        let items = (0..<61).map { MeetingCapture(time: Double($0), file: "\($0)", capturedAt: .distantPast) }
        let picked = MeetingCaptures.suggested(items)
        #expect(picked.count == MeetingCaptures.sendLimit && Set(picked.map(\.id)).count == picked.count)
        #expect(picked.first?.time == 0 && picked.last?.time == 60)
        #expect(MeetingCaptures.suggested(Array(items.prefix(3))).count == 3)
        #expect(MeetingCaptures.suggested([]).isEmpty)
    }

    @MainActor @Test func detectsMeetingWindowAndIgnoresUnrelatedBrowserWindows() {
        let big = CGSize(width: 1_600, height: 1_000), medium = CGSize(width: 900, height: 700)
        let windows = [
            MeetingWindowCandidate(bundleID: "com.google.Chrome", title: "쇼핑몰", size: big),
            MeetingWindowCandidate(bundleID: "com.apple.finder", title: "회의", size: big),
            MeetingWindowCandidate(bundleID: "com.microsoft.teams2", title: "작은 도구", size: CGSize(width: 200, height: 100)),
            MeetingWindowCandidate(bundleID: "com.microsoft.teams2", title: "주간 회의", size: medium),
            MeetingWindowCandidate(bundleID: "us.zoom.xos", title: "Zoom Meeting", size: big)
        ]
        let apps = MeetingWatcher.apps
        #expect(MeetingWindowCandidate.best(in: windows, apps: apps, active: "Microsoft Teams") == 3)
        #expect(MeetingWindowCandidate.best(in: windows, apps: apps, active: nil) == 4)
        #expect(MeetingWindowCandidate.best(in: Array(windows.prefix(3)), apps: apps, active: "Zoom") == nil)
        let meet = [MeetingWindowCandidate(bundleID: "com.google.Chrome", title: "Meet - 주간", size: medium)]
        #expect(MeetingWindowCandidate.best(in: meet, apps: apps, active: "웹 브라우저") == 0)
    }

    @Test func trimKeepsMatchingCapturesAndBackupRestoresAll() async throws {
        let root = try folder()
        defer { try? FileManager.default.removeItem(at: root) }
        let recordingFolder = root.appendingPathComponent("기획 회의", isDirectory: true)
        try FileManager.default.createDirectory(at: recordingFolder, withIntermediateDirectories: true)
        try writeAudio(to: recordingFolder.appendingPathComponent("전체.m4a"))
        let picture = try MeetingCaptureImage.optimize(image(width: 400, height: 300))
        let early = try MeetingCaptures.add(picture, time: 0.1, date: Date(timeIntervalSince1970: 1_000), in: recordingFolder)
        let kept = try MeetingCaptures.add(picture, time: 1, date: Date(timeIntervalSince1970: 2_000), in: recordingFolder)
        let store = RecordingStore(baseFolder: root)
        let trimmed = try await store.trim(RecordingStore.recording(in: recordingFolder), start: 0.5, end: 1.5, includingTracks: false)
        let left = try MeetingCaptures.read(in: trimmed.folder)
        #expect(left.map(\.id) == [kept.id] && left.first?.time == 0.5)
        let names = try FileManager.default.contentsOfDirectory(atPath: trimmed.folder.path)
        #expect(names.contains(kept.file) && !names.contains(early.file))
        // 편집한 녹음은 잘라낸 앞부분을 더해 전사와 같은 시각을 쓴다.
        let attachment = try MeetingAttachment.load([kept.id], in: trimmed.folder)
        #expect(attachment.map(\.label) == ["00:00:01"])

        let listing = try await RecordingSpace.scan([], roots: [root])
        let restored = try await RecordingBackupRestore.restore(#require(listing.backups.first), roots: [root])
        #expect(try MeetingCaptures.read(in: restored.folder).map(\.id) == [early.id, kept.id])
        #expect(try Data(contentsOf: restored.folder.appendingPathComponent(early.file)) == picture.data)
    }

    @Test func protectedRecordingPublishesCapturesButNotUnknownImages() async throws {
        let root = try folder(), local = try folder()
        defer { for url in [root, local] { try? FileManager.default.removeItem(at: url) } }
        let picture = try MeetingCaptureImage.optimize(image(width: 400, height: 300))
        let plan = try RecordingDestination(root: root, name: "회의", protectedRoot: local)
        try writeAudio(to: plan.working.appendingPathComponent("전체.m4a"))
        let capture = try MeetingCaptures.add(picture, time: 1, date: Date(), in: plan.working)
        let stranger = plan.working.appendingPathComponent("다른 그림.png")
        try picture.data.write(to: stranger)
        await #expect(throws: RecordingError.self) { try await plan.publish() }
        try FileManager.default.removeItem(at: stranger)
        let saved = try await plan.publish()
        #expect(try MeetingCaptures.read(in: saved).map(\.id) == [capture.id])
        #expect(try Data(contentsOf: saved.appendingPathComponent(capture.file)) == picture.data)
    }

    @Test func reviewedCapturesReachOnlyTheFinalRequest() async throws {
        let root = try folder()
        defer { try? FileManager.default.removeItem(at: root) }
        try writeAudio(to: root.appendingPathComponent("전체.m4a"))
        let picture = try MeetingCaptureImage.optimize(image(width: 400, height: 300))
        let first = try MeetingCaptures.add(picture, time: 1, date: Date(timeIntervalSince1970: 1_000), in: root)
        let second = try MeetingCaptures.add(picture, time: 65, date: Date(timeIntervalSince1970: 2_000), in: root)
        let filler = String(repeating: "가", count: 13_000)
        let document = TranscriptDocument(title: "회의", segments: [
            .init(start: 1, end: 2, speaker: "화자1", text: filler), .init(start: 3, end: 4, speaker: "화자1", text: filler)
        ])
        _ = try MeetingDocuments.saveTranscript(document, in: root)
        var request = MeetingMinutesRequest(title: "회의", provider: .claude, model: "", extraRequest: "", captures: [second.id])
        let reviewed = try await MeetingReview.prepare(request, in: root, rules: MeetingPrivacy())
        #expect(reviewed.payload.images.map(\.label) == ["00:01:05"])
        #expect(reviewed.payload.preview.contains("화면 캡처 1장"))
        // 다른 캡처를 고르면 이미 확인한 내용으로 인정하지 않는다.
        request.captures = [first.id]
        let other = try await MeetingReview.prepare(request, in: root, rules: MeetingPrivacy())
        #expect(other.payload.fingerprint != reviewed.payload.fingerprint)

        var sent: [(String, Int)] = []
        let log = MeetingTransmissionLog(folders: [root], provider: .claude, model: "", privacy: .masked)
        let redactor = try MeetingRedactor(MeetingPrivacy(), profiles: [])
        _ = try await MeetingLLM.compose(payload: reviewed.payload, redactor: redactor, log: log, progress: { _ in }) { prompt, images in
            sent.append((prompt, images.count))
            return "요약"
        }
        #expect(sent.map(\.1) == [0, 0, 1])
        #expect(sent.last?.0.contains("이미지 1: [00:01:05]") == true)
        #expect(sent.dropLast().allSatisfy { !$0.0.contains("이미지 1") })
        #expect(try MeetingTransmissionLog.events(in: root).map(\.images) == [1, nil, nil])

        // 확인한 뒤 파일이 바뀌면 전송하지 않는다.
        try Data("바뀜".utf8).write(to: root.appendingPathComponent(second.file))
        #expect(throws: RecordingError.self) { try reviewed.payload.images[0].data() }
        try FileManager.default.removeItem(at: root.appendingPathComponent(first.file))
        #expect(throws: (any Error).self) { try MeetingAttachment.load([first.id], in: root) }
    }

    @Test func commandLinesCarryImagesForBothProviders() throws {
        let root = try folder()
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("image-1.png")
        try Data([1, 2, 3]).write(to: file)
        let codex = MeetingLLM.arguments(provider: .codex, model: "", images: [file, file])
        #expect(Array(codex.prefix(5)) == ["exec", "--image", file.path, "--image", file.path])
        #expect(codex[5].hasPrefix("--") && codex.last == "-")
        let claude = MeetingLLM.arguments(provider: .claude, model: "", images: [file])
        #expect(claude[try #require(claude.firstIndex(of: "--input-format")) + 1] == "stream-json")
        #expect(claude[try #require(claude.firstIndex(of: "--output-format")) + 1] == "stream-json")
        #expect(claude[try #require(claude.firstIndex(of: "--tools")) + 1] == "" && claude.contains("--safe-mode"))
        #expect(!MeetingLLM.arguments(provider: .claude, model: "").contains("stream-json"))

        func result(_ text: String) -> LocalCommandResult { .init(status: 0, stdout: Data(text.utf8), stderr: Data()) }
        let events = ##"{"type":"system"}"## + "\n" + ##"{"type":"assistant","message":{}}"## + "\n"
        #expect(try MeetingLLM.answer(result(events + ##"{"type":"result","is_error":false,"result":"# 회의록"}"## + "\n"), provider: .claude) == "# 회의록")
        #expect(throws: (any Error).self) { try MeetingLLM.answer(result(events), provider: .claude) }
        #expect(throws: (any Error).self) {
            try MeetingLLM.answer(result(events + ##"{"type":"result","is_error":true,"result":"한도"}"##), provider: .claude)
        }
    }

    // 명시적으로 요청한 개발 검증에서만 가상 이미지로 실제 응답을 확인한다.
    @Test(arguments: MeetingLLMProvider.allCases) func installedAccountReadsImageWhenRequested(_ provider: MeetingLLMProvider) async throws {
        guard ProcessInfo.processInfo.environment["MEETING_LLM_IMAGE_SMOKE"] == "1" else { return }
        let root = try folder()
        defer { try? FileManager.default.removeItem(at: root) }
        try writeAudio(to: root.appendingPathComponent("전체.m4a"))
        let item = try MeetingCaptures.add(MeetingCaptureImage.optimize(image(width: 800, height: 600)), time: 1, date: Date(), in: root)
        let status = await MeetingLLM.status(provider)
        let executable = try #require(status.executable)
        let output = try await MeetingLLM.request("첨부 이미지의 막대는 무슨 색인가요? 한 단어로 답하세요.",
            images: MeetingAttachment.load([item.id], in: root), provider: provider, model: "", executable: executable)
        #expect(output.contains("파란") || output.contains("파랑") || output.contains("남색"))
    }
}
