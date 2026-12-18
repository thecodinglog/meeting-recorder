import CoreMedia
import CoreVideo
@preconcurrency import ScreenCaptureKit
import Vision

/// 회의 창을 1초에 한 번 낮은 해상도로 받아, 화면이 멈추고 달라졌을 때만 알린다.
/// 화면이 그대로면 ScreenCaptureKit이 프레임을 보내지 않아 거의 일하지 않는다.
final class SlideWatcher: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    struct Candidate: Sendable {
        let grid: SlideGrid
        let mask: [Bool]
        /// 화면이 마지막으로 움직인 시각(systemUptime)
        let changedAt: Double
    }

    /// 분석용 프레임의 긴 변. 저장할 때는 따로 원본 화질로 다시 찍는다.
    static let analysisEdge = 1_280
    /// 자동 캡처 사이의 최소 간격
    static let minimumGap = 5.0

    private let queue = DispatchQueue(label: "local.cothe.MeetingRecorder.slides", qos: .utility)
    private var stream: SCStream?
    private var timer: DispatchSourceTimer?
    private var detector = SlideChangeDetector()
    private var busy = false
    private var lastCapture = -Double.infinity
    private let onCandidate: @Sendable (Candidate) -> Void
    private let onStop: @Sendable (Error) -> Void

    init(onCandidate: @escaping @Sendable (Candidate) -> Void, onStop: @escaping @Sendable (Error) -> Void) {
        self.onCandidate = onCandidate
        self.onStop = onStop
    }

    static func now() -> Double { ProcessInfo.processInfo.systemUptime }

    func start(filter: SCContentFilter) async throws {
        let configuration = SCStreamConfiguration()
        let scale = Double(filter.pointPixelScale)
        let width = filter.contentRect.width * scale, height = filter.contentRect.height * scale
        let fit = min(1, Double(Self.analysisEdge) / max(1, max(width, height)))
        configuration.width = max(SlideGrid.width, Int(width * fit))
        configuration.height = max(SlideGrid.height, Int(height * fit))
        configuration.minimumFrameInterval = CMTime(value: 1, timescale: 1)
        configuration.pixelFormat = kCVPixelFormatType_32BGRA
        configuration.queueDepth = 3
        configuration.showsCursor = false
        configuration.ignoreShadowsSingleWindow = true
        let stream = SCStream(filter: filter, configuration: configuration, delegate: self)
        try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: queue)
        try await stream.startCapture()
        queue.sync {
            self.stream = stream
            let timer = DispatchSource.makeTimerSource(queue: queue)
            timer.schedule(deadline: .now() + 1, repeating: 1, leeway: .milliseconds(300))
            timer.setEventHandler { [weak self] in self?.tick() }
            timer.resume()
            self.timer = timer
        }
    }

    func stop() async {
        let stream: SCStream? = queue.sync {
            timer?.cancel()
            timer = nil
            defer { self.stream = nil }
            return self.stream
        }
        try? await stream?.stopCapture()
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer buffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, buffer.isValid,
              let info = (CMSampleBufferGetSampleAttachmentsArray(buffer, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]])?.first,
              let raw = info[.status] as? Int, SCFrameStatus(rawValue: raw) == .complete,
              let pixels = buffer.imageBuffer else { return }
        CVPixelBufferLockBaseAddress(pixels, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pixels, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(pixels),
              let grid = SlideGrid(bgra: base, width: CVPixelBufferGetWidth(pixels), height: CVPixelBufferGetHeight(pixels),
                                   bytesPerRow: CVPixelBufferGetBytesPerRow(pixels)) else { return }
        detector.observe(grid, at: Self.now())
    }

    func stream(_ stream: SCStream, didStopWithError error: any Error) {
        queue.async { [self] in
            timer?.cancel()
            timer = nil
            self.stream = nil
        }
        onStop(error)
    }

    private func tick() {
        let now = Self.now()
        guard stream != nil, !busy, now - lastCapture >= Self.minimumGap, let grid = detector.candidate(at: now) else { return }
        busy = true
        onCandidate(Candidate(grid: grid, mask: detector.mask, changedAt: now - detector.stillFor(at: now)))
    }

    /// 판단이 끝나면 부른다. 판단하지 못했으면(녹음 일시정지 등) grid 없이 불러 나중에 다시 판단하게 한다.
    func finish(_ grid: SlideGrid?, captured: Bool) {
        queue.async { [self] in
            if let grid { detector.markEvaluated(grid) }
            if captured { lastCapture = Self.now() }
            busy = false
        }
    }
}

/// 기기 안의 Vision 모델로 화면의 글자, 얼굴, 이미지 특징을 읽는다.
enum SlideVision {
    struct Result: @unchecked Sendable {
        let content: SlideContent
        let print: VNFeaturePrintObservation?
    }

    /// 얼굴 상자가 화면의 이 비율보다 커야 참가자 영상으로 본다. 화면 공유 옆의 작은 썸네일은 뺀다.
    static let faceArea = 0.005

    static func analyze(_ image: CGImage, mask: [Bool]) throws -> Result {
        let text = VNRecognizeTextRequest()
        text.recognitionLevel = .accurate
        text.recognitionLanguages = ["ko-KR", "en-US"]
        text.usesLanguageCorrection = false
        let faces = VNDetectFaceRectanglesRequest()
        let print = VNGenerateImageFeaturePrintRequest()
        try VNImageRequestHandler(cgImage: image).perform([text, faces, print])
        // 참가자 이름표, 채팅처럼 계속 바뀌는 칸의 글자는 비교에서 뺀다.
        let lines = (text.results ?? []).filter { $0.confidence >= 0.4 && !masked($0.boundingBox, mask) }
            .compactMap { $0.topCandidates(1).first?.string }
        let bigFaces = (faces.results ?? []).filter { $0.boundingBox.width * $0.boundingBox.height >= faceArea }.count
        let video = mask.isEmpty ? 0 : Double(mask.filter { $0 }.count) / Double(mask.count)
        return Result(content: SlideContent(words: SlideContent.words(in: lines), faces: bigFaces, video: video),
                      print: print.results?.first)
    }

    /// Vision 좌표는 왼쪽 아래가 원점이다.
    static func masked(_ box: CGRect, _ mask: [Bool]) -> Bool {
        guard mask.count == SlideGrid.count else { return false }
        let x = min(SlideGrid.width - 1, max(0, Int(box.midX * Double(SlideGrid.width))))
        let y = min(SlideGrid.height - 1, max(0, Int((1 - box.midY) * Double(SlideGrid.height))))
        return mask[y * SlideGrid.width + x]
    }

    static func distance(_ a: VNFeaturePrintObservation?, _ b: VNFeaturePrintObservation?) -> Float? {
        guard let a, let b else { return nil }
        var distance: Float = 0
        return (try? a.computeDistance(&distance, to: b)) == nil ? nil : distance
    }

    /// 첫 글자 인식은 모델을 불러오느라 수십 초 걸릴 수 있어 감시를 시작할 때 미리 한 번 돌린다.
    nonisolated(unsafe) private static var warmed = false
    static func warmUp() {
        guard !warmed else { return }
        warmed = true
        guard let context = CGContext(data: nil, width: 64, height: 64, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue),
              let image = context.makeImage() else { return }
        _ = try? analyze(image, mask: [])
    }
}
