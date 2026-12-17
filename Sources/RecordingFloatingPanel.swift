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
        let host = HostingView(rootView: RecordingFloatingView(recorder: recorder, capture: recorder.windowCapture,
                                                               bookmarks: recorder.bookmarks))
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

    func hide() {
        guard let panel else { return }
        self.panel = nil
        panel.orderOut(nil)
        // 작은 창 안의 닫기·정지 버튼에서 호출될 수 있으므로 클릭 처리가 끝난 뒤 해제한다.
        DispatchQueue.main.async { panel.close() }
    }
}

struct RecordingFloatingView: View {
    @ObservedObject var recorder: Recorder
    @ObservedObject var capture: MeetingWindowCapture
    @ObservedObject var bookmarks: RecordingBookmarks

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack(spacing: 7) {
                Circle().fill(recorder.isPaused ? Theme.amber : Theme.red).frame(width: 8, height: 8)
                MeterReader(meter: recorder.meter, live: true) { elapsed, _, _ in
                    Text(elapsed).font(.system(size: 15, weight: .semibold).monospacedDigit())
                }
                Text(recorder.isPaused ? "일시정지" : "녹음 중").font(.caption).foregroundStyle(.secondary)
                Spacer(minLength: 6)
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
                Divider().frame(height: 20)
                button("bookmark.fill", "10초 전 위치에 책갈피 추가", tint: .orange) {
                    capture.clearMessage()
                    bookmarks.add()
                }
                    .disabled(recorder.isPaused)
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
            Text(capture.message ?? bookmarks.message ?? capture.target ?? "캡처할 창을 선택하세요.")
                .font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.tail)
                .help(capture.message ?? bookmarks.message ?? capture.target ?? "")
        }
        .padding(12)
        .frame(width: 252)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(Color.primary.opacity(0.12)))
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
