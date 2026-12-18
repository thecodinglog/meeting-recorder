import AppKit
import SwiftUI

/// 녹음 중 항상 위에 떠 있는 작은 창. 회의 앱의 포커스를 빼앗지 않는다.
@MainActor
final class RecordingFloatingPanel {
    private final class Panel: NSPanel {
        override var canBecomeKey: Bool { true }
    }

    /// 다른 앱을 쓰는 중에도 첫 클릭으로 버튼이 눌리게 한다.
    private final class HostingView: NSHostingView<RecordingFloatingView> {
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    }

    private var panel: NSPanel?
    private static let frameName = "RecordingFloatingPanel"

    func show(_ recorder: Recorder) {
        guard panel == nil else { return }
        let host = HostingView(rootView: RecordingFloatingView(recorder: recorder, capture: recorder.windowCapture) { [weak self] size in
            self?.fit(size)
        })
        // 펼치고 접을 때 창 크기는 fit(_:)에서 직접 맞춘다.
        host.sizingOptions = []
        let size = host.fittingSize
        let panel = Panel(contentRect: NSRect(origin: .zero, size: size),
                          styleMask: [.nonactivatingPanel, .borderless], backing: .buffered, defer: false)
        panel.contentView = host
        // 버튼을 눌러도 회의 앱의 키보드 입력을 가져오지 않는다.
        panel.becomesKeyOnlyIfNeeded = true
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.level = .floating
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.isMovableByWindowBackground = true
        // 옮겨 둔 자리를 기억하되, 모니터를 뺀 뒤 화면 밖에 남지 않게 한다.
        let restored = panel.setFrameUsingName(Self.frameName)
        panel.setContentSize(size)
        if !restored || !NSScreen.screens.contains(where: { $0.visibleFrame.contains(panel.frame) }),
           let screen = NSScreen.main?.visibleFrame {
            panel.setFrameOrigin(NSPoint(x: screen.maxX - panel.frame.width - 16, y: screen.minY + 16))
        }
        panel.setFrameAutosaveName(Self.frameName)
        panel.orderFrontRegardless()
        self.panel = panel
    }

    /// 내용 크기에 맞춘다. 화면 아래쪽에 있으면 아래 가장자리를, 위쪽에 있으면 위 가장자리를 고정한다.
    private func fit(_ size: CGSize) {
        guard let panel, size.width > 0, size.height > 0,
              abs(panel.frame.width - size.width) > 0.5 || abs(panel.frame.height - size.height) > 0.5 else { return }
        var frame = panel.frame
        let visible = (panel.screen ?? NSScreen.main)?.visibleFrame
        if let visible, frame.midY < visible.midY {
            frame.origin.y = frame.minY
        } else {
            frame.origin.y = frame.maxY - size.height
        }
        frame.size = size
        if let visible {
            frame.origin.y = min(max(frame.origin.y, visible.minY), visible.maxY - frame.height)
        }
        panel.setFrame(frame, display: true)
    }

    func hide() {
        guard let panel else { return }
        self.panel = nil
        panel.orderOut(nil)
        // 작은 창 안의 닫기·정지 버튼에서 호출될 수 있으므로 클릭 처리가 끝난 뒤 해제한다.
        // 창을 닫기만 하면 SwiftUI의 onDisappear가 오지 않아 미터 관찰자 수가 남으므로 뷰를 먼저 뗀다.
        DispatchQueue.main.async {
            panel.contentView = nil
            panel.close()
        }
    }
}

struct RecordingFloatingView: View {
    static let expandedKey = "floating.expanded"

    @ObservedObject var recorder: Recorder
    @ObservedObject var capture: MeetingWindowCapture
    /// 도움말 화면 찍기에서 펼친 모양을 보여 줄 때 쓴다.
    var previewExpanded = false
    var onResize: ((CGSize) -> Void)? = nil
    @AppStorage(expandedKey) private var expanded = false

    private var showsTray: Bool { previewExpanded || (expanded && !LaunchMode.isCheck) }

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack(spacing: 7) {
                Circle().fill(recorder.isPaused ? Theme.amber : Theme.red).frame(width: 8, height: 8)
                MeterReader(meter: recorder.meter, live: true) { elapsed, _, _ in
                    Text(elapsed).font(.system(size: 15, weight: .semibold).monospacedDigit())
                }
                Text(recorder.isPaused ? "일시정지" : "녹음 중").font(.caption).foregroundStyle(.secondary)
                Spacer(minLength: 6)
                Button { withAnimation(.easeOut(duration: 0.2)) { expanded.toggle() } } label: {
                    Image(systemName: showsTray ? "chevron.up" : "chevron.down").font(.system(size: 9, weight: .bold))
                        .foregroundStyle(.secondary).frame(width: 18, height: 18).contentShape(Rectangle())
                }
                .buttonStyle(.plain).help(showsTray ? "캡처 목록 접기" : "캡처 목록 펼치기")
                .accessibilityLabel(showsTray ? "캡처 목록 접기" : "캡처 목록 펼치기")
                Button { recorder.showsFloatingPanel = false } label: {
                    Image(systemName: "xmark").font(.system(size: 9, weight: .bold)).foregroundStyle(.secondary)
                        .frame(width: 18, height: 18).contentShape(Rectangle())
                }
                .buttonStyle(.plain).help("작은 창 닫기 · 녹음은 계속됩니다").accessibilityLabel("작은 창 닫기")
            }
            HStack(spacing: 6) {
                button(recorder.isPaused ? "play.fill" : "pause.fill", recorder.isPaused ? "녹음 재개" : "일시정지") { recorder.togglePause() }
                button("stop.fill", "녹음 정지", tint: Theme.red) { recorder.stop() }
                Divider().frame(height: 20)
                MeterReader(meter: recorder.meter, live: true) { _, system, mic in
                    HStack(spacing: 6) {
                        source("회의 소리", on: recorder.systemIncluded, level: system,
                               icons: ("speaker.wave.2.fill", "speaker.slash.fill")) { recorder.setSystemIncluded(!recorder.systemIncluded) }
                        source("내 마이크", on: recorder.microphoneIncluded, level: mic,
                               icons: ("mic.fill", "mic.slash.fill")) { recorder.setMicrophoneIncluded(!recorder.microphoneIncluded) }
                            .disabled(!recorder.recordingMicrophone)
                    }
                }
            }
            HStack(spacing: 6) {
                Button { capture.capture() } label: {
                    Label(capture.count > 0 ? "화면 캡처 · \(capture.count)장" : "화면 캡처", systemImage: "camera.fill")
                        .font(.callout.weight(.medium))
                        .frame(maxWidth: .infinity).frame(height: 26).contentShape(Rectangle())
                        .background(RoundedRectangle(cornerRadius: 7).fill(Theme.blue.opacity(0.28)))
                }
                .buttonStyle(.plain)
                .opacity(recorder.isPaused || capture.isCapturing ? 0.45 : 1)
                .disabled(recorder.isPaused || capture.isCapturing)
                .help("선택한 창 캡처 · \(MeetingWindowCapture.shortcutLabel)")
                button("macwindow.badge.plus", "캡처할 창 선택") { capture.chooseWindow() }
            }
            // 안내 문구가 바뀌어도 창 높이가 흔들리지 않게 한 줄로 유지한다.
            Text(capture.message ?? capture.target ?? "캡처할 창을 선택하세요.")
                .font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.tail)
                .help(capture.message ?? capture.target ?? "")
            if showsTray {
                FloatingCaptureTray(capture: capture).transition(.opacity)
            }
        }
        .padding(12)
        .frame(width: 252)
        .background {
            // 버튼이 없는 곳을 끌면 창을 옮긴다. 재질 위에 두어야 클릭이 이 뷰로 온다.
            ZStack {
                RoundedRectangle(cornerRadius: 14, style: .continuous).fill(.regularMaterial)
                WindowDragArea()
            }
        }
        .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(Color.primary.opacity(0.12)))
        .fixedSize(horizontal: false, vertical: true)
        .onGeometryChange(for: CGSize.self) { $0.size } action: { onResize?($0) }
    }

    private func button(_ icon: String, _ title: String, tint: Color = .primary, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon).foregroundStyle(tint).frame(width: 30, height: 26).contentShape(Rectangle())
                .background(RoundedRectangle(cornerRadius: 7).fill(Color.primary.opacity(0.07)))
        }
        .buttonStyle(.plain).help(title).accessibilityLabel(title)
    }

    private func source(_ title: String, on: Bool, level: Float, icons: (String, String), action: @escaping () -> Void) -> some View {
        button(on ? icons.0 : icons.1, "\(title) \(on ? "끄기" : "켜기")", tint: on ? Theme.blue : .secondary, action: action)
            .overlay(alignment: .bottom) {
                Capsule().fill(Theme.blue).frame(width: 24 * CGFloat(on ? level : 0), height: 2).padding(.bottom, 2)
                    .allowsHitTesting(false)
            }
    }
}

/// 펼친 작은 창의 캡처 모음. 찍은 순서대로 왼쪽부터 쌓고, 새 캡처는 잠깐 크게 보여 준 뒤 다음 칸으로 옮긴다.
struct FloatingCaptureTray: View {
    static let size = CGSize(width: 228, height: 132)
    static let cell = CGSize(width: 72, height: 41)
    /// 새 캡처를 크게 보여 주는 시간
    static let spotlightSeconds = 2.5

    @ObservedObject var capture: MeetingWindowCapture
    @State private var images: [UUID: CGImage] = [:]
    @State private var spotlight: UUID?
    /// 목록 칸에 이미 자리 잡은 캡처. 새 캡처는 크게 보여 준 뒤에 칸에 넣는다.
    @State private var placed: Set<UUID> = []
    @State private var dismissal: Task<Void, Never>?
    @Namespace private var space

    var body: some View {
        ScrollViewReader { scroll in
            ZStack {
                if capture.captures.isEmpty {
                    Label("캡처가 여기에 모입니다", systemImage: "photo.on.rectangle")
                        .font(.caption).foregroundStyle(.secondary)
                } else {
                    ScrollView {
                        LazyVGrid(columns: Array(repeating: GridItem(.fixed(Self.cell.width), spacing: 6), count: 3), spacing: 6) {
                            ForEach(capture.captures) { item in cell(item).id(item.id) }
                        }
                    }
                    .scrollIndicators(.never)
                }
                if let id = spotlight, let item = capture.captures.first(where: { $0.id == id }) {
                    spotlightView(item)
                }
            }
            .frame(width: Self.size.width, height: Self.size.height)
            .onChange(of: capture.latest) { _, id in
                guard let id else { return }
                // 새 캡처가 들어갈 마지막 칸이 보이게 한다.
                withAnimation { scroll.scrollTo(id, anchor: .bottom) }
                present(id)
            }
        }
        .task(id: capture.captures.map(\.id)) {
            let ids = Set(capture.captures.map(\.id))
            images = images.filter { ids.contains($0.key) }
            for item in capture.captures { await load(item) }
        }
        .onAppear { placed = Set(capture.captures.map(\.id)) }
        .onDisappear { dismissal?.cancel() }
    }

    private func picture(_ item: MeetingCapture, fill: Bool) -> some View {
        ZStack {
            Rectangle().fill(Color.primary.opacity(0.08))
            if let image = images[item.id] {
                if fill { Image(decorative: image, scale: 1).resizable().scaledToFill() }
                else { Image(decorative: image, scale: 1).resizable().scaledToFit() }
            }
        }
        .clipped()
    }

    @ViewBuilder private func cell(_ item: MeetingCapture) -> some View {
        if item.id == spotlight || !placed.contains(item.id) {
            // 크게 보여 주는 동안 자리만 비워 둔다.
            Color.clear.frame(width: Self.cell.width, height: Self.cell.height)
        } else {
            Button { open(item) } label: {
                picture(item, fill: true)
                    .frame(width: Self.cell.width, height: Self.cell.height)
                    .clipShape(RoundedRectangle(cornerRadius: 4))
                    .overlay(RoundedRectangle(cornerRadius: 4).strokeBorder(Color.primary.opacity(0.15)))
                    .overlay(alignment: .topTrailing) {
                        if item.auto == true {
                            Image(systemName: "sparkles").font(.system(size: 7, weight: .bold)).foregroundStyle(.white)
                                .padding(2).background(Circle().fill(Theme.blue)).padding(2)
                        }
                    }
                    .matchedGeometryEffect(id: item.id, in: space)
            }
            .buttonStyle(.plain)
            .help("\(RecordingLibrary.time(item.time))\(item.auto == true ? " · 자동" : "") · 눌러서 열기")
        }
    }

    private func spotlightView(_ item: MeetingCapture) -> some View {
        picture(item, fill: false)
            .frame(width: Self.size.width, height: Self.size.height - 4)
            .background(Color.black.opacity(0.85))
            .clipShape(RoundedRectangle(cornerRadius: 8))
            .overlay(alignment: .bottomLeading) {
                Text("\(RecordingLibrary.time(item.time))\(item.auto == true ? " · 자동" : "")")
                    .font(.caption2.monospacedDigit().weight(.medium)).foregroundStyle(.white)
                    .padding(.horizontal, 6).padding(.vertical, 2)
                    .background(Capsule().fill(.black.opacity(0.55))).padding(6)
            }
            .shadow(radius: 6)
            .matchedGeometryEffect(id: item.id, in: space)
            .transition(.asymmetric(insertion: .scale(scale: 0.4).combined(with: .opacity), removal: .identity))
            .zIndex(1)
            .onTapGesture { open(item) }
    }

    private func present(_ id: UUID) {
        dismissal?.cancel()
        dismissal = Task {
            // 이미지를 먼저 읽어 두어 날아가는 동안 빈칸이 보이지 않게 한다.
            if let item = capture.captures.first(where: { $0.id == id }) { await load(item) }
            guard !Task.isCancelled, capture.captures.contains(where: { $0.id == id }) else {
                placed.insert(id)
                return
            }
            withAnimation(.spring(response: 0.35, dampingFraction: 0.8)) {
                // 앞서 크게 보이던 캡처가 있으면 함께 목록으로 보낸다.
                if let previous = spotlight { placed.insert(previous) }
                spotlight = id
            }
            try? await Task.sleep(for: .seconds(Self.spotlightSeconds))
            guard !Task.isCancelled else { return }
            withAnimation(.spring(response: 0.55, dampingFraction: 0.85)) {
                placed.insert(id)
                spotlight = nil
            }
        }
    }

    private func load(_ item: MeetingCapture) async {
        guard images[item.id] == nil, let folder = capture.captureFolder else { return }
        let url = folder.appendingPathComponent(item.file)
        if let image = await Task.detached(priority: .utility, operation: { CaptureThumbnail.load(url, maxPixels: 480) }).value {
            images[item.id] = image
        }
    }

    private func open(_ item: MeetingCapture) {
        guard let folder = capture.captureFolder else { return }
        NSWorkspace.shared.open(folder.appendingPathComponent(item.file))
    }
}

/// 작은 창의 빈 곳을 끌어 창을 옮긴다. 다른 앱을 쓰는 중에도 첫 클릭으로 바로 끌린다.
private struct WindowDragArea: NSViewRepresentable {
    final class DragView: NSView {
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
        override var mouseDownCanMoveWindow: Bool { true }
        override func mouseDown(with event: NSEvent) { window?.performDrag(with: event) }
    }

    func makeNSView(context: Context) -> NSView { DragView() }
    func updateNSView(_ nsView: NSView, context: Context) {}
}
