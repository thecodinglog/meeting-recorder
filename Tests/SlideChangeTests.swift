import AppKit
import CoreGraphics
import Testing
@testable import MeetingRecorder

struct SlideChangeTests {
    /// 바탕 밝기 위에 칸 범위를 칠한 화면
    private func grid(_ base: UInt8 = 240, _ boxes: [(x: Range<Int>, y: Range<Int>, value: UInt8)] = []) -> SlideGrid {
        var cells = [UInt8](repeating: base, count: SlideGrid.count)
        for box in boxes {
            for y in box.y { for x in box.x { cells[y * SlideGrid.width + x] = box.value } }
        }
        return SlideGrid(cells: cells)
    }

    private func content(_ text: String, faces: Int = 0, video: Double = 0) -> SlideContent {
        SlideContent(words: SlideContent.words(in: [text]), faces: faces, video: video)
    }

    @Test func gridAveragesPixelsIntoCells() throws {
        let width = 128, height = 72
        var bytes = [UInt8](repeating: 0, count: width * height * 4)
        // 왼쪽 절반만 흰색
        for y in 0..<height { for x in 0..<(width / 2) { for c in 0..<3 { bytes[(y * width + x) * 4 + c] = 255 } } }
        let grid = try #require(bytes.withUnsafeBytes {
            SlideGrid(bgra: $0.baseAddress!, width: width, height: height, bytesPerRow: width * 4)
        })
        #expect(grid.cells[0] >= 254 && grid.cells[SlideGrid.width - 1] == 0)
        #expect(bytes.withUnsafeBytes { SlideGrid(bgra: $0.baseAddress!, width: 10, height: 10, bytesPerRow: 40) } == nil)
    }

    @Test func waitsUntilScreenStopsAndOnlyOncePerSlide() {
        var detector = SlideChangeDetector()
        let first = grid(240, [(0..<40, 5..<10, 30)])
        detector.observe(first, at: 0)
        #expect(detector.candidate(at: 1) == nil)  // 아직 멈춘 지 2초가 안 됨
        #expect(detector.candidate(at: 2.1) == first)
        detector.markEvaluated(first)
        #expect(detector.candidate(at: 10) == nil)  // 같은 화면은 다시 판단하지 않음

        // 새 슬라이드가 전환 효과로 두 프레임에 걸쳐 나타난다.
        let half = grid(240, [(0..<40, 5..<10, 120), (0..<30, 15..<25, 120)])
        let second = grid(240, [(0..<50, 5..<10, 30), (0..<30, 15..<25, 30)])
        detector.observe(half, at: 11)
        detector.observe(second, at: 12)
        #expect(detector.candidate(at: 13) == nil)
        #expect(detector.candidate(at: 14.1) == second)
    }

    @Test func constantlyChangingVideoTileIsIgnored() {
        var detector = SlideChangeDetector()
        let slide = [(x: 0..<48, y: 5..<10, value: UInt8(30))]
        // 오른쪽 위 참가자 영상이 매초 바뀐다.
        for second in 0..<8 {
            let tile = (x: 52..<64, y: 0..<8, value: UInt8(second % 2 == 0 ? 20 : 200))
            detector.observe(grid(240, slide + [tile]), at: Double(second))
        }
        #expect(detector.mask[3 * SlideGrid.width + 58])
        #expect(!detector.mask[7 * SlideGrid.width + 10])
        #expect(detector.candidate(at: 7.5) != nil)

        // 한 번 크게 바뀐 칸(슬라이드 전환)은 계속 바뀌는 칸으로 보지 않는다.
        var other = SlideChangeDetector()
        other.observe(grid(), at: 0)
        other.observe(grid(10), at: 1)
        #expect(!other.mask.contains(true))
    }

    @Test func wordsIgnoreCaseSymbolsAndSingleLetters() {
        #expect(SlideContent.words(in: ["• 3분기 매출: 12% 증가", "API Gateway / a"])
                == ["3분기", "매출", "12", "증가", "api", "gateway"])
    }

    @Test func judgeKeepsNewSlidesAndSkipsRepeats() {
        let quarter = content("3분기 매출 현황 국내 매출 전년 대비 증가 해외 매출 환율 영향 감소 신규 고객 확보")
        let next = content("다음 단계 채용 계획 확정 예산 재배분 검토 고객 인터뷰 일정 공유")
        #expect(SlideJudge.decide(previous: nil, current: quarter, distance: nil, canReplace: false) == .add)
        #expect(SlideJudge.decide(previous: quarter, current: next, distance: 0.25, canReplace: true) == .add)
        // 숫자 하나, 오인식 낱말 하나가 달라진 같은 슬라이드
        let typo = content("3분기 매출 현황 국내 매출 전년 대비 증가 해외 매출 환율 영햠 감소 신규 고객 확보")
        #expect(SlideJudge.decide(previous: quarter, current: typo, distance: 0.05, canReplace: true) == .skip)
        // 앱 화면과 로그에 보여 줄 이유
        let verdict = SlideJudge.evaluate(previous: quarter, current: typo, distance: 0.05, canReplace: true)
        #expect(verdict.reason == "같은 슬라이드" && verdict.detail == "낱말 겹침 87%")
        #expect(SlideJudge.evaluate(previous: nil, current: quarter, distance: nil, canReplace: false).reason == "첫 화면")
    }

    @Test func judgeReplacesBuildUpSlides() {
        let before = content("3분기 매출 현황 국내 매출 전년 대비 증가 해외 매출 환율 영향 감소")
        let after = content("3분기 매출 현황 국내 매출 전년 대비 증가 해외 매출 환율 영향 감소 4분기 목표 영업이익률")
        #expect(SlideJudge.decide(previous: before, current: after, distance: 0.12, canReplace: true) == .replace)
        // 바꿀 수 없으면 충분히 늘었을 때만 새로 저장한다.
        #expect(SlideJudge.decide(previous: before, current: after, distance: 0.12, canReplace: false) == .add)
        let oneMore = content("3분기 매출 현황 국내 매출 전년 대비 증가 해외 매출 환율 영향 감소 목표")
        #expect(SlideJudge.decide(previous: before, current: oneMore, distance: 0.05, canReplace: false) == .skip)
    }

    @Test func judgeSkipsParticipantScreensAndUsesImageDistance() {
        let slide = content("분기 실적 요약 매출 이익 비용")
        #expect(SlideJudge.decide(previous: slide, current: content("김철수 이영희", faces: 4), distance: 0.9, canReplace: false) == .skip)
        #expect(SlideJudge.decide(previous: slide, current: content("", video: 0.7), distance: 0.9, canReplace: false) == .skip)
        #expect(SlideJudge.decide(previous: nil, current: content("발표자", faces: 1), distance: nil, canReplace: false) == .skip)
        // 글자가 거의 없는 그림 슬라이드는 이미지 특징으로 판단한다.
        let photo = content("")
        #expect(SlideJudge.decide(previous: slide, current: photo, distance: 0.95, canReplace: false) == .add)
        #expect(SlideJudge.decide(previous: photo, current: photo, distance: 0.03, canReplace: false) == .skip)
        #expect(SlideJudge.decide(previous: photo, current: photo, distance: 0.26, canReplace: false) == .add)
        #expect(SlideJudge.decide(previous: photo, current: photo, distance: nil, canReplace: false) == .skip)
    }

    @Test func maskedTextUsesVisionCoordinates() {
        var mask = [Bool](repeating: false, count: SlideGrid.count)
        mask[0] = true  // 왼쪽 위 칸
        #expect(SlideVision.masked(CGRect(x: 0, y: 0.98, width: 0.01, height: 0.01), mask))
        #expect(!SlideVision.masked(CGRect(x: 0, y: 0, width: 0.01, height: 0.01), mask))
        #expect(!SlideVision.masked(CGRect(x: 0, y: 0.98, width: 0.01, height: 0.01), []))
    }

    @Test func replaceKeepsSlideStartAndRemovesOldFile() throws {
        let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent("Slides-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let context = try #require(CGContext(data: nil, width: 200, height: 100, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        let picture = try MeetingCaptureImage.optimize(try #require(context.makeImage()))

        let manual = try MeetingCaptures.add(picture, time: 3, date: Date(timeIntervalSince1970: 1_000), in: root)
        let first = try MeetingCaptures.add(picture, time: 40, date: Date(timeIntervalSince1970: 2_000), auto: true, in: root)
        let replaced = try MeetingCaptures.replace(first.id, with: picture, date: Date(timeIntervalSince1970: 2_030), in: root)
        let items = try MeetingCaptures.read(in: root)
        #expect(items.map(\.id) == [manual.id, replaced.id])
        #expect(replaced.time == 40 && replaced.auto == true && manual.auto == nil)
        #expect(!FileManager.default.fileExists(atPath: root.appendingPathComponent(first.file).path))
        #expect(FileManager.default.fileExists(atPath: root.appendingPathComponent(replaced.file).path))
        #expect(throws: (any Error).self) { try MeetingCaptures.replace(first.id, with: picture, date: Date(), in: root) }
    }

    /// 실제 Vision으로 합성 슬라이드를 읽어 판단까지 확인한다.
    @Test func visionReadsKoreanSlides() throws {
        func slide(_ lines: [String]) throws -> CGImage {
            let context = try #require(CGContext(data: nil, width: 1_600, height: 900, bitsPerComponent: 8, bytesPerRow: 0,
                space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
            context.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
            context.fill(CGRect(x: 0, y: 0, width: 1_600, height: 900))
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)
            for (index, line) in lines.enumerated() {
                (line as NSString).draw(at: NSPoint(x: 100, y: 760 - index * 90),
                                        withAttributes: [.font: NSFont.systemFont(ofSize: index == 0 ? 64 : 42)])
            }
            NSGraphicsContext.restoreGraphicsState()
            return try #require(context.makeImage())
        }
        let lines = ["3분기 매출 현황", "국내 매출 전년 대비 12% 증가", "해외 매출은 환율 영향으로 감소"]
        let before = try SlideVision.analyze(slide(lines), mask: [])
        let after = try SlideVision.analyze(slide(lines + ["4분기 목표 영업이익률 15%"]), mask: [])
        let other = try SlideVision.analyze(slide(["다음 단계", "채용 계획 확정", "예산 재배분 검토"]), mask: [])
        #expect(before.content.words.contains("매출") && before.content.faces == 0)
        #expect(SlideJudge.decide(previous: before.content, current: after.content,
                                  distance: SlideVision.distance(before.print, after.print), canReplace: true) == .replace)
        #expect(SlideJudge.decide(previous: before.content, current: other.content,
                                  distance: SlideVision.distance(before.print, other.print), canReplace: true) == .add)
    }
}
