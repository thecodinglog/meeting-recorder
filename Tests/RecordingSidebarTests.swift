import AppKit
import SwiftUI
import Testing
@testable import MeetingRecorder

@MainActor
private final class SidebarState: ObservableObject {
    @Published var selection: Set<URL> = []
    @Published var query = ""
}

private struct SidebarHost: View {
    let library: RecordingLibrary
    @ObservedObject var state: SidebarState

    var body: some View {
        RecordingSidebar(library: library, selection: $state.selection, query: $state.query)
    }
}

@MainActor
struct RecordingSidebarTests {
    @Test func nativeMultiSelectionAndSearchKeepOnlyVisibleRecordings() async throws {
        _ = NSApplication.shared
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        for name in ["월요일 회의", "화요일 회의", "수요일 회의"] {
            let folder = root.appendingPathComponent(name)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try Data().write(to: folder.appendingPathComponent("전체.m4a"))
            let text = name.hasPrefix("수") ? "결산" : "시제품 납기"
            try text.write(to: folder.appendingPathComponent(MeetingDocuments.transcriptName),
                           atomically: true, encoding: .utf8)
        }
        let library = RecordingLibrary(baseFolder: root, automaticMaintenance: false)
        await library.refresh()
        let state = SidebarState()
        let host = NSHostingView(rootView: SidebarHost(library: library, state: state))
        let window = NSWindow(contentRect: NSRect(x: -2000, y: -2000, width: 360, height: 480),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = host
        window.orderFrontRegardless()
        defer { window.orderOut(nil); window.contentView = nil }
        func waitFor(_ condition: () -> Bool) async throws {
            for _ in 0..<100 {
                host.layoutSubtreeIfNeeded()
                if condition() { return }
                try await Task.sleep(for: .milliseconds(20))
            }
            try #require(condition())
        }
        func table(in view: NSView) -> NSTableView? {
            if let table = view as? NSTableView { return table }
            return view.subviews.lazy.compactMap { table(in: $0) }.first
        }
        try await waitFor { table(in: host)?.numberOfRows == 3 }
        let list = try #require(table(in: host))
        #expect(list.allowsMultipleSelection)
        list.selectRowIndexes(IndexSet(integersIn: 0..<3), byExtendingSelection: false)
        try await waitFor { state.selection.count == 3 }
        state.query = "시제품 납기"
        try await waitFor { list.numberOfRows == 2 }
        list.selectRowIndexes(IndexSet(integersIn: 0..<2), byExtendingSelection: false)
        try await waitFor { state.selection.count == 2 }
        let selected = state.selection
        let file = try #require(selected.first).appendingPathComponent(MeetingDocuments.minutesName)
        try "공급 일정".write(to: file, atomically: true, encoding: .utf8)
        await library.refreshDocument(at: file)
        try await Task.sleep(for: .milliseconds(350))
        #expect(state.selection == selected)
        state.query = "결산"
        try await waitFor { list.numberOfRows == 1 }
        #expect(state.selection.isEmpty)
    }
}
