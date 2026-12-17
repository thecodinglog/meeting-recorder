import AppKit
import ImageIO
import SwiftUI

/// 메뉴바 패널의 캡처 줄
struct LiveCaptureView: View {
    @ObservedObject var capture: MeetingWindowCapture
    @Environment(\.dismissMenuBarPanel) private var dismissMenuBarPanel

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Button("화면 캡처", systemImage: "camera.fill") {
                    // 창 선택기가 열릴 때 메뉴바 패널이 회의 창을 가리지 않게 한다.
                    if capture.target == nil { dismissMenuBarPanel() }
                    capture.capture()
                }.disabled(capture.isCapturing)
                Button("창 선택…") { dismissMenuBarPanel(); capture.chooseWindow() }
                Spacer(minLength: 0)
                if capture.count > 0 { Text("\(capture.count)장").font(.caption).foregroundStyle(.secondary) }
            }
            if let target = capture.target {
                Label(target, systemImage: "macwindow").font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            Text(capture.message ?? (capture.shortcutAvailable ? "\(MeetingWindowCapture.shortcutLabel)로 선택한 창 캡처"
                                     : "선택한 창을 이미지로 저장합니다."))
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
    }
}

/// 원본 크기로 펼치지 않고 필요한 크기만 디코딩한다.
struct CaptureThumbnail: View {
    let url: URL
    let maxPixels: Int
    @State private var image: CGImage?
    @State private var failed = false

    var body: some View {
        ZStack {
            Rectangle().fill(Color.primary.opacity(0.05))
            if let image {
                Image(decorative: image, scale: 1).resizable().scaledToFit()
            } else if failed {
                Image(systemName: "photo.badge.exclamationmark").foregroundStyle(.secondary)
            } else {
                ProgressView().controlSize(.small)
            }
        }
        .task(id: url) {
            image = nil
            failed = false
            let (url, size) = (url, maxPixels)
            let loaded = await Task.detached(priority: .utility) { Self.load(url, maxPixels: size) }.value
            guard !Task.isCancelled else { return }
            image = loaded
            failed = loaded == nil
        }
    }

    nonisolated static func load(_ url: URL, maxPixels: Int) -> CGImage? {
        guard RecordingSpace.File(url) != nil, let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        return CGImageSourceCreateThumbnailAtIndex(source, 0, [
            kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true, kCGImageSourceThumbnailMaxPixelSize: maxPixels
        ] as CFDictionary)
    }
}

/// 재생 화면의 캡처 목록. 선택하면 그 시점으로 이동하고 크게 보여 준다.
struct MeetingCaptureList: View {
    static let showCapture = Notification.Name("showMeetingCapture")

    @ObservedObject var library: RecordingLibrary
    let recording: SavedRecording
    let editingUnavailable: Bool
    @State private var selected: UUID?

    private func url(_ capture: MeetingCapture) -> URL { recording.folder.appendingPathComponent(capture.file) }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Label("화면 캡처 \(library.captures.count)장", systemImage: "camera").font(.headline)
                Spacer()
                Text("누르면 캡처한 시점으로 이동합니다.").font(.caption).foregroundStyle(.secondary)
            }
            ScrollViewReader { scroll in
                ScrollView(.horizontal) {
                    LazyHStack(spacing: 10) {
                        ForEach(library.captures) { capture in thumbnail(capture).id(capture.id) }
                    }.padding(.bottom, 8)
                }
                .frame(height: 126)
                .onReceive(NotificationCenter.default.publisher(for: Self.showCapture)) { notification in
                    guard let id = notification.object as? UUID, library.captures.contains(where: { $0.id == id }) else { return }
                    selected = id
                    withAnimation { scroll.scrollTo(id, anchor: .center) }
                }
            }
            if let capture = library.captures.first(where: { $0.id == selected }) { detail(capture) }
        }
        .padding(16).card()
    }

    private func thumbnail(_ capture: MeetingCapture) -> some View {
        Button {
            selected = selected == capture.id ? nil : capture.id
            library.seek(to: min(capture.time, library.duration))
        } label: {
            VStack(spacing: 5) {
                CaptureThumbnail(url: url(capture), maxPixels: 320)
                    .frame(width: 150, height: 90).clipShape(RoundedRectangle(cornerRadius: 6))
                    .overlay(RoundedRectangle(cornerRadius: 6)
                        .strokeBorder(selected == capture.id ? Theme.blue : Color.primary.opacity(0.15),
                                      lineWidth: selected == capture.id ? 2 : 1))
                Text(RecordingLibrary.time(capture.time)).font(.caption.monospacedDigit())
                    .foregroundStyle(selected == capture.id ? Theme.blue : Color.secondary)
            }.contentShape(Rectangle())
        }
        .buttonStyle(.plain).disabled(library.isBusy || library.isLoading)
        .help(capture.file)
        .accessibilityLabel("\(RecordingLibrary.time(capture.time)) 캡처")
    }

    private func detail(_ capture: MeetingCapture) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            CaptureThumbnail(url: url(capture), maxPixels: 1_440)
                .frame(maxWidth: .infinity).frame(height: 360)
                .clipShape(RoundedRectangle(cornerRadius: 8))
            HStack {
                Text(capture.file).font(.caption).foregroundStyle(.secondary).lineLimit(1).textSelection(.enabled)
                Spacer()
                Button("여기부터 재생", systemImage: "play.fill") {
                    library.pause()
                    library.seek(to: min(capture.time, library.duration))
                    library.togglePlayback()
                }
                Button("이미지 열기") { NSWorkspace.shared.open(url(capture)) }
                Button("Finder에서 보기") { NSWorkspace.shared.activateFileViewerSelecting([url(capture)]) }
                Button("캡처 삭제", systemImage: "trash", role: .destructive) { library.removeCapture(capture) }
                    .labelStyle(.iconOnly).help("휴지통으로 이동").disabled(editingUnavailable)
            }.controlSize(.small).disabled(library.isBusy || library.isLoading)
        }
    }
}

/// AI로 보낼 캡처를 고른다. 이미지 안의 글자는 가릴 수 없어 직접 확인하게 한다.
struct MeetingCapturePicker: View {
    let folder: URL
    let captures: [MeetingCapture]
    @Binding var selection: Set<UUID>

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Label("함께 보낼 화면 캡처 \(selection.count) / \(captures.count)장", systemImage: "camera").font(.callout.bold())
                Spacer()
                Button("모두 해제") { selection = [] }.disabled(selection.isEmpty)
                Button(captures.count > MeetingCaptures.sendLimit ? "추천 \(MeetingCaptures.sendLimit)장" : "모두 선택") {
                    selection = Set(MeetingCaptures.suggested(captures).map(\.id))
                }
            }.controlSize(.small)
            ScrollView(.horizontal) {
                LazyHStack(spacing: 8) {
                    ForEach(captures) { capture in item(capture) }
                }.padding(.bottom, 8)
            }.frame(height: 112)
            Text("이미지 안의 이름·전화번호 등은 자동으로 가려지지 않습니다. 보내면 안 되는 캡처는 눌러서 빼세요. 두 번 누르면 크게 볼 수 있습니다. 한 번에 \(MeetingCaptures.sendLimit)장까지 보냅니다.")
                .font(.caption).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
        }
    }

    private func item(_ capture: MeetingCapture) -> some View {
        let on = selection.contains(capture.id)
        return VStack(spacing: 3) {
            CaptureThumbnail(url: folder.appendingPathComponent(capture.file), maxPixels: 320)
                .frame(width: 130, height: 78).clipShape(RoundedRectangle(cornerRadius: 5))
                .opacity(on ? 1 : 0.35)
                .overlay(RoundedRectangle(cornerRadius: 5).strokeBorder(on ? Theme.blue : Color.primary.opacity(0.15), lineWidth: on ? 2 : 1))
                .overlay(alignment: .topTrailing) {
                    Image(systemName: on ? "checkmark.circle.fill" : "circle")
                        .foregroundStyle(on ? Theme.blue : Color.secondary).padding(4)
                }
            Text(RecordingLibrary.time(capture.time)).font(.caption2.monospacedDigit()).foregroundStyle(.secondary)
        }
        .contentShape(Rectangle())
        .gesture(TapGesture(count: 2).onEnded { NSWorkspace.shared.open(folder.appendingPathComponent(capture.file)) })
        .simultaneousGesture(TapGesture().onEnded { toggle(capture.id) })
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(RecordingLibrary.time(capture.time)) 캡처 \(on ? "전송" : "제외")")
        .accessibilityAddTraits(.isButton)
        .accessibilityAction { toggle(capture.id) }
    }

    private func toggle(_ id: UUID) {
        if selection.contains(id) { selection.remove(id) }
        else if selection.count < MeetingCaptures.sendLimit { selection.insert(id) }
    }
}
