import AppKit
import SwiftUI
import Testing
@testable import MeetingRecorder

@Suite(.serialized)
@MainActor
struct MenuBarPanelSizerTests {
    @Test func contentChangesResizeTheWindowWithoutMovingItsTopEdge() async throws {
        _ = NSApplication.shared
        let model = PanelModel()
        let host = NSHostingView(rootView: TestPanel(model: model))
        // MenuBarExtra가 이전 크기를 유지하는 상황을 재현한다.
        host.sizingOptions = []
        let window = NSWindow(contentRect: NSRect(x: 100, y: 100, width: 300, height: 600),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = host
        showPanel(window)
        defer {
            window.orderOut(nil)
            window.contentView = nil
        }
        await settle(host)
        try #require(window.isVisible)
        let top = window.frame.maxY

        for height: CGFloat in [400, 240, 500, 240, 400] {
            model.height = height
            await settle(host)
            #expect(abs(window.contentView!.bounds.height - height) < 1)
            #expect(abs(window.frame.maxY - top) < 1)
            #expect(abs(window.frame.width - 300) < 1)
        }

        // 닫힌 동안 호스트가 이전 크기를 복원하거나 내용이 바뀌면 다음에 열 때 맞춘다.
        window.orderOut(nil)
        window.setContentSize(NSSize(width: 300, height: 600))
        let restoredTop = window.frame.maxY
        model.height = 350
        await settle(host)
        #expect(abs(window.frame.height - 600) < 1)

        showPanel(window)
        await settle(host)
        #expect(abs(window.contentView!.bounds.height - model.height) < 1)
        #expect(abs(window.frame.maxY - restoredTop) < 1)

        // 같은 콘텐츠 크기도 새로 열 때 한 번 적용할 수 있다.
        window.orderOut(nil)
        window.setContentSize(NSSize(width: 300, height: 600))
        await settle(host)
        showPanel(window)
        await settle(host)
        #expect(abs(window.frame.height - model.height) < 1)
    }

    @Test func detachedSizerDoesNotResizeItsFormerWindow() async {
        _ = NSApplication.shared
        let window = NSWindow(contentRect: NSRect(x: 100, y: 100, width: 300, height: 500),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        let container = NSView(frame: NSRect(x: 0, y: 0, width: 300, height: 500))
        window.contentView = container
        window.orderFrontRegardless()
        defer { window.orderOut(nil) }
        let sizer = MenuBarPanelSizer.SizingView(frame: NSRect(x: 0, y: 0, width: 300, height: 200))
        container.addSubview(sizer)
        sizer.removeFromSuperview()
        try? await Task.sleep(for: .milliseconds(80))
        #expect(window.frame.height == 500)
    }

    private func showPanel(_ window: NSWindow) {
        window.orderFrontRegardless()
        // 테스트 창은 키 창이 되지 않으므로 메뉴바 패널이 열릴 때의 알림을 보낸다.
        NotificationCenter.default.post(name: NSWindow.didBecomeKeyNotification, object: window)
    }

    private func settle(_ host: NSView) async {
        host.layoutSubtreeIfNeeded()
        try? await Task.sleep(for: .milliseconds(150))
        host.layoutSubtreeIfNeeded()
    }
}

@MainActor
private final class PanelModel: ObservableObject {
    @Published var height: CGFloat = 400
}

private struct TestPanel: View {
    @ObservedObject var model: PanelModel
    var body: some View {
        Color.clear
            .frame(width: 300, height: model.height)
            .fixedSize()
            .background(MenuBarPanelSizer())
    }
}
