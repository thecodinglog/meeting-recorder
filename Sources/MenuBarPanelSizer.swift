import AppKit
import SwiftUI

/// 현재 키 창 대신 메뉴바 패널만 닫는다. 다른 창과 도움말 미리보기에는 적용하지 않는다.
@MainActor
final class MenuBarPanelController: ObservableObject {
    weak var window: NSWindow?

    func dismiss() { window?.orderOut(nil) }
}

private struct DismissMenuBarPanelKey: EnvironmentKey {
    static let defaultValue: () -> Void = {}
}

extension EnvironmentValues {
    var dismissMenuBarPanel: () -> Void {
        get { self[DismissMenuBarPanelKey.self] }
        set { self[DismissMenuBarPanelKey.self] = newValue }
    }
}

/// MenuBarExtra는 내용이 줄어도 이전 창 높이를 유지할 수 있다.
/// fixedSize로 측정한 패널을 배경에서 관찰하고, 메뉴바에 붙은 윗변을 유지하며 창도 맞춘다.
/// 메뉴바 Scene에만 붙이므로 도움말의 미리보기나 다른 창에는 영향을 주지 않는다.
struct MenuBarPanelSizer: NSViewRepresentable {
    var controller: MenuBarPanelController? = nil

    func makeNSView(context: Context) -> SizingView {
        let view = SizingView()
        view.controller = controller
        return view
    }
    func updateNSView(_ view: SizingView, context: Context) {}

    final class SizingView: NSView {
        var controller: MenuBarPanelController?
        private var resizePending = false
        private var windowObservers: [NSObjectProtocol] = []
        private var lastRequestedSize: NSSize?

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            controller?.window = window
            for observer in windowObservers { NotificationCenter.default.removeObserver(observer) }
            windowObservers.removeAll()
            lastRequestedSize = nil
            if let window {
                windowObservers = [NSWindow.didChangeOcclusionStateNotification, NSWindow.didBecomeKeyNotification].map { name in
                    NotificationCenter.default.addObserver(forName: name, object: window, queue: .main) {
                        [weak self] note in self?.visibilityChanged(becameKey: note.name == NSWindow.didBecomeKeyNotification)
                    }
                }
            }
            scheduleResize()
        }

        override func setFrameSize(_ newSize: NSSize) {
            let oldSize = bounds.size
            super.setFrameSize(newSize)
            if bounds.size != oldSize { scheduleResize() }
        }

        private var visibleWindow: NSWindow? {
            guard let window, window.isVisible else { return nil }
            return window
        }

        private func visibilityChanged(becameKey: Bool) {
            if becameKey || visibleWindow == nil { lastRequestedSize = nil }
            scheduleResize()
        }

        private func scheduleResize() {
            guard !resizePending, visibleWindow != nil else { return }
            resizePending = true
            // SwiftUI/AppKit이 배치 중일 때 창 크기를 다시 바꾸지 않는다.
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.resizePending = false
                self.resizeWindowToContent()
            }
        }

        private func resizeWindowToContent() {
            guard let window = visibleWindow, bounds.width > 0, bounds.height > 0 else { return }
            let contentSize = NSSize(width: ceil(bounds.width), height: ceil(bounds.height))
            var target = window.frameRect(forContentRect: NSRect(origin: .zero, size: contentSize))
            // 작은 화면에서는 화면에 들어가는 높이까지만 요청한다.
            if let screen = window.screen { target.size.height = min(target.height, screen.visibleFrame.height) }
            let current = window.frame
            // SwiftUI가 창 크기를 다시 계산해도 같은 크기를 계속 요청하지 않는다.
            guard lastRequestedSize != target.size else { return }
            guard abs(current.width - target.width) > 0.5 || abs(current.height - target.height) > 0.5 else { return }
            lastRequestedSize = target.size
            target.origin = NSPoint(x: current.minX, y: current.maxY - target.height)
            window.setFrame(target, display: true, animate: false)
        }

        deinit {
            for observer in windowObservers { NotificationCenter.default.removeObserver(observer) }
        }
    }
}
