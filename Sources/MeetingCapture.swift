import AppKit
import Carbon.HIToolbox
import CryptoKit
import ImageIO
@preconcurrency import ScreenCaptureKit
import UniformTypeIdentifiers

/// 파일 이름에는 캡처한 시각을, 명세에는 녹음 재생 위치를 남긴다. 자르기로 재생 위치가 바뀌어도 파일 이름은 유지한다.
struct MeetingCapture: Identifiable, Codable, Equatable, Sendable {
    var id = UUID()
    var time: Double
    let file: String
    let capturedAt: Date
}

enum MeetingCaptures {
    static let fileName = ".meeting-captures.json"
    /// 편집 전 ZIP 백업은 항목을 512개까지 복원한다. 오디오와 문서 몫을 남겨 둔다.
    static let limit = 300
    /// 회의록 한 번에 함께 보내는 이미지 수
    static let sendLimit = 20

    /// 앱이 만든 이름만 캡처로 취급한다. 폴더에 있는 다른 이미지는 옮기거나 지우지 않는다.
    static func isCaptureFile(_ name: String) -> Bool {
        name.precomposedStringWithCanonicalMapping.range(
            of: #"^캡처 [0-9]{4}-[0-9]{2}-[0-9]{2} [0-9]{2}\.[0-9]{2}\.[0-9]{2}(-[0-9]{1,3})?\.(png|jpg)$"#,
            options: .regularExpression) != nil
    }

    static func read(in folder: URL) throws -> [MeetingCapture] {
        let file = folder.appendingPathComponent(fileName)
        guard FileManager.default.fileExists(atPath: file.path) else { return [] }
        let items = try JSONDecoder().decode([MeetingCapture].self, from: RecordingInfo.readMetadata(file))
        guard items.count <= limit, items.allSatisfy({ $0.time.isFinite && $0.time >= 0 && $0.time < 1e9 && isCaptureFile($0.file) }),
              Set(items.map(\.id)).count == items.count, Set(items.map(\.file)).count == items.count else {
            throw CocoaError(.fileReadCorruptFile)
        }
        return items
    }

    static func save(_ items: [MeetingCapture], in folder: URL) throws {
        guard items.count <= limit else { throw RecordingError.invalid("캡처는 녹음마다 \(limit)장까지 저장할 수 있습니다.") }
        try JSONEncoder().encode(items.sorted { $0.time < $1.time })
            .write(to: folder.appendingPathComponent(fileName), options: .atomic)
    }

    static func add(_ image: MeetingCaptureImage, time: Double, date: Date, in folder: URL) throws -> MeetingCapture {
        let items = try read(in: folder)
        guard items.count < limit else { throw RecordingError.invalid("캡처는 녹음마다 \(limit)장까지 저장할 수 있습니다.") }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd HH.mm.ss"
        let base = "캡처 " + formatter.string(from: date)
        // 같은 초에 여러 번 눌러도 앞의 캡처를 덮어쓰지 않는다. 확장자가 달라도 번호를 나눈다.
        var name = base, number = 1
        while ["png", "jpg"].contains(where: {
            FileManager.default.fileExists(atPath: folder.appendingPathComponent("\(name).\($0)").path)
        }) {
            number += 1
            name = "\(base)-\(number)"
        }
        let item = MeetingCapture(time: max(0, time), file: "\(name).\(image.fileExtension)", capturedAt: date)
        let url = folder.appendingPathComponent(item.file)
        try image.data.write(to: url, options: .withoutOverwriting)
        do { try save(items + [item], in: folder) }
        catch {
            try? FileManager.default.removeItem(at: url)
            throw error
        }
        return item
    }

    /// 편집본에서만 호출한다. 남긴 구간 밖의 이미지는 편집 전 ZIP 백업에 남는다.
    static func trim(in folder: URL, start: Double, end: Double) throws {
        let items = try read(in: folder)
        guard !items.isEmpty else { return }
        var kept: [MeetingCapture] = []
        for var item in items {
            if item.time >= start, item.time < end {
                item.time -= start
                kept.append(item)
            } else {
                let file = folder.appendingPathComponent(item.file)
                if FileManager.default.fileExists(atPath: file.path) { try FileManager.default.removeItem(at: file) }
            }
        }
        try save(kept, in: folder)
    }

    /// 명세에 있는 일반 파일만 복사한다.
    static func copy(from source: URL, to target: URL) throws {
        let items = try read(in: source).filter { RecordingSpace.File(source.appendingPathComponent($0.file)) != nil }
        guard !items.isEmpty else { return }
        for item in items {
            try FileManager.default.copyItem(at: source.appendingPathComponent(item.file),
                                             to: target.appendingPathComponent(item.file))
        }
        try save(items, in: target)
    }

    /// 보낼 수 있는 수보다 많으면 회의 전체에 고르게 퍼지도록 고른다.
    static func suggested(_ items: [MeetingCapture], limit: Int = sendLimit) -> [MeetingCapture] {
        guard items.count > limit, limit > 1 else { return Array(items.prefix(max(0, limit))) }
        return (0..<limit).map { items[$0 * (items.count - 1) / (limit - 1)] }
    }
}

/// 저장본과 AI 전송본은 같은 파일이다. 미리보기에서 본 이미지가 그대로 전송된다.
struct MeetingCaptureImage: Sendable {
    let data: Data
    let fileExtension: String
    /// 슬라이드의 작은 글자를 읽을 수 있으면서 AI가 다시 축소하지 않는 크기
    static let maxEdge = 1_920

    static func optimize(_ image: CGImage, maxEdge: Int = maxEdge) throws -> Self {
        let failed = RecordingError.invalid("캡처 이미지를 저장 형식으로 바꾸지 못했습니다.")
        guard image.width > 0, image.height > 0 else { throw failed }
        let scale = min(1, Double(maxEdge) / Double(max(image.width, image.height)))
        let width = max(1, Int((Double(image.width) * scale).rounded()))
        let height = max(1, Int((Double(image.height) * scale).rounded()))
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: space, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { throw failed }
        // 창 모서리의 투명한 부분이 검게 저장되지 않게 한다.
        context.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        context.interpolationQuality = .high
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        guard let resized = context.makeImage(), let png = encode(resized, as: .png),
              let jpeg = encode(resized, as: .jpeg) else { throw failed }
        // 글자와 단색 위주의 슬라이드는 PNG가 선명하고 작다. 영상·사진이 많으면 JPEG가 훨씬 작다.
        return png.count <= jpeg.count * 5 / 4 ? Self(data: png, fileExtension: "png") : Self(data: jpeg, fileExtension: "jpg")
    }

    private static func encode(_ image: CGImage, as type: UTType) -> Data? {
        let output = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(output, type.identifier as CFString, 1, nil) else { return nil }
        let options: [CFString: Any] = type == .jpeg ? [kCGImageDestinationLossyCompressionQuality: 0.82] : [:]
        CGImageDestinationAddImage(destination, image, options as CFDictionary)
        return CGImageDestinationFinalize(destination) ? output as Data : nil
    }
}

/// 외부 AI에 보낼 캡처. 검토한 파일과 실제로 보낼 파일이 같은지 검증값으로 확인한다.
struct MeetingAttachment: Equatable, Sendable {
    let capture: UUID
    let label: String
    let url: URL
    let digest: Data
    var mediaType: String { url.pathExtension.lowercased() == "png" ? "image/png" : "image/jpeg" }

    static func load(_ ids: [UUID], in folder: URL) throws -> [Self] {
        guard !ids.isEmpty else { return [] }
        guard ids.count <= MeetingCaptures.sendLimit else {
            throw RecordingError.invalid("캡처는 한 번에 \(MeetingCaptures.sendLimit)장까지 보낼 수 있습니다.")
        }
        let recording = try RecordingStore.recording(in: folder)
        let wanted = Set(ids)
        let items = try MeetingCaptures.read(in: folder).filter { wanted.contains($0.id) }
        guard items.count == wanted.count else {
            throw RecordingError.invalid("선택한 캡처를 찾지 못했습니다. 미리보기를 갱신하세요.")
        }
        return try items.sorted { $0.time < $1.time }.map { item in
            let url = folder.appendingPathComponent(item.file)
            // 전사와 같은 시간축을 쓴다. 편집한 녹음은 잘라낸 앞부분의 길이를 더한다.
            let seconds = Int(item.time + recording.mainOffset)
            return Self(capture: item.id,
                        label: String(format: "%02d:%02d:%02d", seconds / 3600, seconds / 60 % 60, seconds % 60),
                        url: url, digest: Data(SHA256.hash(data: try contents(of: url))))
        }
    }

    func data() throws -> Data {
        let data = try Self.contents(of: url)
        guard Data(SHA256.hash(data: data)) == digest else {
            throw RecordingError.invalid("미리보기 이후 캡처가 달라졌습니다. 전송할 내용을 다시 확인하세요.")
        }
        return data
    }

    private static func contents(of url: URL) throws -> Data {
        guard let file = RecordingSpace.File(url), file.bytes > 0, file.bytes <= 8 * 1_024 * 1_024 else {
            throw RecordingError.invalid("‘\(url.lastPathComponent)’ 캡처를 읽을 수 없습니다.")
        }
        return try file.readChecked { try $0.readToEnd() ?? Data() }
    }
}

/// 회의 앱의 창 중 캡처할 창을 고른다. 화면 녹화 권한이 있을 때만 쓴다.
struct MeetingWindowCandidate: Equatable {
    let bundleID: String
    let title: String
    let size: CGSize
    var area: CGFloat { size.width * size.height }

    private static let browserTitles = ["meet", "zoom", "teams", "webex", "회의", "미팅"]

    static func best(in windows: [Self], apps: [MeetingWatcher.MeetingApp], active: String?) -> Int? {
        // 지금 마이크를 쓰는 회의 앱을 먼저 찾고, 없으면 다른 회의 앱의 창을 찾는다.
        for group in [apps.filter { $0.name == active }, apps] {
            let matches = windows.indices.filter { index in
                let window = windows[index]
                guard window.size.width >= 320, window.size.height >= 240 else { return false }
                return group.contains { app in
                    guard app.prefixes.contains(where: { window.bundleID.hasPrefix($0) }) else { return false }
                    // 브라우저는 회의와 관계없는 창이 많아 제목으로 한 번 더 확인한다.
                    return app.id != "browser" || browserTitles.contains { window.title.lowercased().contains($0) }
                }
            }
            if let best = matches.max(by: { windows[$0].area < windows[$1].area }) { return best }
        }
        return nil
    }
}

/// 녹음 중 선택한 창을 사용자가 누를 때만 한 장씩 캡처한다. 화면을 계속 읽지 않는다.
@MainActor
final class MeetingWindowCapture: NSObject, ObservableObject {
    nonisolated static let shortcutLabel = "⌃⌥⌘C"
    nonisolated static let autoDetectKey = "capture.autoDetect"
    @Published private(set) var target: String?
    @Published private(set) var message: String?
    @Published private(set) var count = 0
    @Published private(set) var isCapturing = false
    @Published private(set) var isRecording = false
    @Published private(set) var shortcutAvailable = false
    var activeApp: (() -> String?)?
    private var filter: SCContentFilter?
    private var captureAfterPicking = false
    private var picking = false
    private var folder: URL?
    private var recordingTime: (() -> TimeInterval?)?
    private var key: EventHotKeyRef?
    private var handler: EventHandlerRef?

    static var canDetect: Bool { UserDefaults.standard.bool(forKey: autoDetectKey) && CGPreflightScreenCaptureAccess() }

    func begin(folder: URL, useShortcut: Bool = !LaunchMode.isCheck, recordingTime: @escaping () -> TimeInterval?) {
        end()
        self.folder = folder
        self.recordingTime = recordingTime
        isRecording = true
        if useShortcut { registerShortcut() }
    }

    func end() {
        if let key { UnregisterEventHotKey(key) }
        if let handler { RemoveEventHandler(handler) }
        key = nil
        handler = nil
        shortcutAvailable = false
        if picking {
            SCContentSharingPicker.shared.remove(self)
            SCContentSharingPicker.shared.isActive = false
            picking = false
        }
        folder = nil
        recordingTime = nil
        filter = nil
        target = nil
        message = nil
        count = 0
        captureAfterPicking = false
        isCapturing = false
        isRecording = false
    }

    deinit {
        if let key { UnregisterEventHotKey(key) }
        if let handler { RemoveEventHandler(handler) }
    }

    /// 점검용(--snapshot): 실제 캡처 없이 선택된 상태만 보여 준다.
    func previewState(target: String, count: Int) {
        guard LaunchMode.isCheck else { return }
        isRecording = true
        self.target = target
        self.count = count
    }

    func chooseWindow() { presentPicker(thenCapture: false) }
    func clearMessage() { message = nil }

    private func presentPicker(thenCapture: Bool) {
        guard folder != nil else { return }
        captureAfterPicking = thenCapture
        let picker = SCContentSharingPicker.shared
        var configuration = SCContentSharingPickerConfiguration()
        configuration.allowedPickerModes = [.singleWindow]
        if let id = Bundle.main.bundleIdentifier { configuration.excludedBundleIDs = [id] }
        picker.defaultConfiguration = configuration
        if !picking { picker.add(self); picking = true }
        picker.isActive = true
        picker.present(using: .window)
    }

    func capture() {
        guard let folder, !isCapturing else { return }
        guard let time = recordingTime?() else {
            message = "녹음을 재개한 뒤 캡처하세요."
            return
        }
        if filter == nil, !Self.canDetect {
            message = "캡처할 창을 고르면 바로 캡처합니다."
            presentPicker(thenCapture: true)
            return
        }
        isCapturing = true
        let date = Date()
        Task {
            defer { if self.folder == folder { isCapturing = false } }
            do {
                let selected: SCContentFilter
                if let filter { selected = filter }
                else if let found = try await detect() { selected = found }
                else {
                    guard self.folder == folder else { return }
                    message = "회의 창을 찾지 못했습니다. 창을 직접 고르면 바로 캡처합니다."
                    presentPicker(thenCapture: true)
                    return
                }
                let image = try await Self.screenshot(selected)
                // 이미지 변환은 녹음 화면 갱신과 겹치지 않게 별도 작업에서 처리한다.
                let optimized = try await Task.detached(priority: .userInitiated) { try MeetingCaptureImage.optimize(image) }.value
                // 그 사이 녹음이 끝났으면 저장 중인 폴더에 파일을 더하지 않는다.
                guard self.folder == folder else { return }
                let item = try MeetingCaptures.add(optimized, time: time, date: date, in: folder)
                count += 1
                message = "\(RecordingLibrary.time(item.time)) 화면을 캡처했습니다."
            } catch {
                guard self.folder == folder else { return }
                audioLog.error("창 캡처 실패: \(error.localizedDescription, privacy: .public)")
                message = "캡처하지 못했습니다. 창이 열려 있는지 확인하거나 다시 선택하세요. \(error.localizedDescription)"
            }
        }
    }

    private static func screenshot(_ filter: SCContentFilter) async throws -> CGImage {
        let configuration = SCStreamConfiguration()
        let scale = CGFloat(filter.pointPixelScale)
        configuration.width = max(1, Int(filter.contentRect.width * scale))
        configuration.height = max(1, Int(filter.contentRect.height * scale))
        configuration.showsCursor = false
        configuration.ignoreShadowsSingleWindow = true
        configuration.captureResolution = .best
        return try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: configuration)
    }

    private func detect() async throws -> SCContentFilter? {
        let content = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true)
        let windows = content.windows.filter { $0.windowLayer == 0 }
        let candidates = windows.map {
            MeetingWindowCandidate(bundleID: $0.owningApplication?.bundleIdentifier ?? "", title: $0.title ?? "", size: $0.frame.size)
        }
        guard let index = MeetingWindowCandidate.best(in: candidates, apps: MeetingWatcher.apps, active: activeApp?()) else { return nil }
        target = "자동 인식 · " + Self.name(windows[index])
        return SCContentFilter(desktopIndependentWindow: windows[index])
    }

    private static func name(_ window: SCWindow) -> String {
        let title = window.title ?? ""
        return title.isEmpty ? window.owningApplication?.applicationName ?? "선택한 창" : title
    }

    private func picked(_ filter: SCContentFilter) {
        guard folder != nil else { return }
        self.filter = filter
        if #available(macOS 15.2, *), let window = filter.includedWindows.first { target = Self.name(window) }
        else { target = "선택한 창" }
        message = nil
        if captureAfterPicking {
            captureAfterPicking = false
            capture()
        }
    }

    private func registerShortcut() {
        // 녹음 중 ⌃⌥⌘C 조합만 등록한다. 책갈피 단축키와 번호로 구분한다.
        let target = GetApplicationEventTarget()
        var type = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        let status = InstallEventHandler(target, { _, event, context in
            guard let event, let context else { return OSStatus(eventNotHandledErr) }
            var token = EventHotKeyID()
            guard GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID),
                                    nil, MemoryLayout<EventHotKeyID>.size, nil, &token) == noErr,
                  token.signature == 0x4D52424D, token.id == 2 else { return OSStatus(eventNotHandledErr) }
            MainActor.assumeIsolated {
                Unmanaged<MeetingWindowCapture>.fromOpaque(context).takeUnretainedValue().capture()
            }
            return noErr
        }, 1, &type, Unmanaged.passUnretained(self).toOpaque(), &handler)
        guard status == noErr else { return }
        shortcutAvailable = RegisterEventHotKey(UInt32(kVK_ANSI_C), UInt32(cmdKey | optionKey | controlKey),
                                                EventHotKeyID(signature: 0x4D52424D, id: 2), target, 0, &key) == noErr
    }
}

extension MeetingWindowCapture: SCContentSharingPickerObserver {
    nonisolated func contentSharingPicker(_ picker: SCContentSharingPicker, didCancelFor stream: SCStream?) {
        Task { @MainActor in
            captureAfterPicking = false
            message = nil
        }
    }

    nonisolated func contentSharingPicker(_ picker: SCContentSharingPicker, didUpdateWith filter: SCContentFilter, for stream: SCStream?) {
        Task { @MainActor in picked(filter) }
    }

    nonisolated func contentSharingPickerStartDidFailWithError(_ error: any Error) {
        let text = error.localizedDescription
        Task { @MainActor in
            captureAfterPicking = false
            message = "창 선택기를 열지 못했습니다. \(text)"
        }
    }
}
