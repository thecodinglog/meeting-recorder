import AppKit
import SwiftUI

struct RecordingEditor: View {
    @ObservedObject var library: RecordingLibrary
    @Binding var editing: Bool
    let editingUnavailable: Bool
    let apply: () -> Void
    @State private var exportedClip: URL?
    @State private var rangeBounds = RecordingRangeBounds()
    @State private var showRanges = false

    var body: some View {
        VStack(spacing: 14) {
            HStack {
                Label(editing ? "편집 모드" : "재생 모드", systemImage: editing ? "scissors" : "waveform")
                    .font(.headline).foregroundStyle(editing ? Color.orange : Theme.blue)
                Spacer()
                if library.isBusy || library.isLoading { ProgressView().controlSize(.small) }
                if !editing {
                    if library.canCreateCompactAudio {
                        Button("용량 줄이기", systemImage: "arrow.down.right.and.arrow.up.left") {
                            Task { await library.createCompactAudio() }
                        }
                        .disabled(editingUnavailable || library.isBusy)
                    }
                    Button { enterEditing() } label: { Label("편집", systemImage: "scissors") }
                        .disabled(editingUnavailable || library.isBusy || library.duration <= 0)
                }
            }
            HStack(spacing: 8) {
                TextField("녹음 이름", text: $library.name)
                    .font(.title3.weight(.semibold)).textFieldStyle(.plain)
                    .onSubmit { Task { await library.rename() } }
                    .accessibilityLabel("녹음 파일과 폴더 이름")
                Button { Task { await library.rename() } } label: { Image(systemName: "checkmark.circle") }
                    .buttonStyle(.plain).foregroundStyle(Theme.blue).help("녹음 파일과 폴더 이름 함께 변경")
                    .disabled(!library.canApplyName)
            }
            .disabled(editingUnavailable || editing || library.isBusy)
            if let selected = library.selected {
                Text(selected.createdAt.formatted(.dateTime.year().month().day().hour().minute().locale(Locale(identifier: "ko_KR"))))
                    .font(.caption).foregroundStyle(.secondary)
            }

            RecordingTimeline(library: library, editing: editing, rangeBounds: $rangeBounds, showRanges: showRanges)
                .disabled(library.isBusy || library.duration <= 0)

            HStack(spacing: 24) {
                PlaybackPositionView(clock: library.clock) { Text(RecordingLibrary.time($0)) }
                    .font(.system(.callout, design: .monospaced)).foregroundStyle(Theme.blue)
                Spacer()
                Button { jump(-5) } label: { Image(systemName: "gobackward.5").font(.title2) }
                    .buttonStyle(.plain).accessibilityLabel("5초 뒤로")
                Button { togglePlayback() } label: {
                    Image(systemName: library.isPlaying ? "pause.circle.fill" : "play.circle.fill")
                        .font(.system(size: 46)).foregroundStyle(Theme.blue)
                }
                .buttonStyle(.plain).accessibilityLabel(library.isPlaying ? "일시 정지" : "재생")
                Button { jump(5) } label: { Image(systemName: "goforward.5").font(.title2) }
                    .buttonStyle(.plain).accessibilityLabel("5초 앞으로")
                Spacer()
                Text(RecordingLibrary.time(library.duration))
                    .font(.system(.callout, design: .monospaced)).foregroundStyle(.secondary)
            }
            .disabled(library.isBusy || library.duration <= 0)

            if editing {
                VStack(spacing: 12) {
                    HStack {
                        Text("시작 \(RecordingLibrary.time(library.trimStart))")
                        Spacer()
                        Text("남길 길이 \(RecordingLibrary.time(max(0, library.trimEnd - library.trimStart)))").bold()
                        Spacer()
                        Text("끝 \(RecordingLibrary.time(library.trimEnd))")
                    }.font(.system(.caption, design: .monospaced))
                    Divider()
                    HStack {
                        Button("편집 취소") { leaveEditing() }
                        Spacer()
                        Button("구간 저장…", systemImage: "square.and.arrow.down") { saveClip() }
                            .disabled(!library.canTrim)
                            .help("원본을 유지하고 선택한 구간을 M4A로 저장합니다.")
                        Button("자르기 적용…") { library.pause(); apply() }
                            .buttonStyle(.borderedProminent).tint(Theme.blue).disabled(!library.canTrim)
                    }
                    if let exportedClip {
                        HStack {
                            Button { NSWorkspace.shared.activateFileViewerSelecting([exportedClip]) } label: {
                                Label(exportedClip.lastPathComponent, systemImage: "folder").lineLimit(1)
                            }.buttonStyle(.link)
                            Spacer()
                            ShareLink(item: exportedClip) { Label("공유", systemImage: "square.and.arrow.up") }
                        }
                    } else {
                        Text("구간 저장은 별도 파일을 만듭니다. 자르기를 적용하면 녹음에 노란 구간만 남습니다.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
                .disabled(editingUnavailable || library.isBusy)
            } else {
                HStack {
                    Picker("재생 속도", selection: $library.playbackRate) {
                        ForEach([Float(0.75), 1, 1.25, 1.5, 1.75, 2], id: \.self) { rate in
                            Text("\(rate.formatted())×").tag(rate)
                        }
                    }.fixedSize()
                    Spacer()
                    Toggle("무음 건너뛰기", isOn: $library.skipSilence).toggleStyle(.switch)
                        .help("일반 재생에서 2초 이상 조용한 구간을 건너뜁니다. 원음은 유지됩니다.")
                        .disabled(library.waveform.isEmpty || library.repeatingRange != nil)
                }.controlSize(.small).disabled(library.isBusy || library.duration <= 0)
                Text("파형을 클릭·드래그해 재생 위치를 이동하세요. ‘편집’을 누르면 좌우 자르기 핸들이 나타납니다.")
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                Divider()
                RecordingRangeEditor(library: library, editingUnavailable: editingUnavailable,
                                     bounds: $rangeBounds, expanded: $showRanges) { range in
                    enterEditing()
                    library.trimStart = range.start
                    library.trimEnd = range.end
                }
                .id(library.selected?.id)
            }
        }
        .padding(20).card()
        .onChange(of: library.selected?.id) { _, _ in
            exportedClip = nil
            rangeBounds = RecordingRangeBounds()
            showRanges = false
        }
    }

    private func saveClip() {
        guard let selected = library.selected, library.canTrim, !library.isBusy else { return }
        library.pause()
        let panel = NSOpenPanel()
        panel.title = "선택한 구간을 저장할 폴더"
        panel.prompt = "구간 저장"
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK, let folder = panel.url, library.selected == selected else { return }
        let destination = TranscriptClip.destination(in: folder, title: selected.title,
                                                     start: library.trimStart, end: library.trimEnd)
        Task {
            guard library.selected == selected else { return }
            if await library.exportClip(to: destination) { exportedClip = destination }
        }
    }

    private func enterEditing() {
        exportedClip = nil
        library.pause()
        rangeBounds = RecordingRangeBounds()
        showRanges = false
        library.trimStart = 0
        library.trimEnd = library.duration
        editing = true
    }
    private func leaveEditing() {
        library.pause()
        library.trimStart = 0
        library.trimEnd = library.duration
        editing = false
    }
    private func togglePlayback() {
        if editing, !library.isPlaying { library.previewSelection(fromCurrent: true) }
        else { library.togglePlayback() }
    }
    private func jump(_ amount: Double) {
        library.seek(to: min(max(library.position + amount, editing ? library.trimStart : 0), editing ? library.trimEnd : library.duration))
    }
}

struct RecordingTimeline: View {
    @ObservedObject var library: RecordingLibrary
    let editing: Bool
    @Binding var rangeBounds: RecordingRangeBounds
    let showRanges: Bool
    @State private var seeking = false
    @State private var dragAnchor: Double?

    var body: some View {
        VStack(spacing: 12) {
            ZStack(alignment: .topTrailing) {
                timeline(height: 140, handles: editing)
                if library.isLoadingWaveform {
                    HStack(spacing: 6) { ProgressView().controlSize(.mini); Text("파형 불러오는 중") }
                        .font(.caption).foregroundStyle(.secondary).padding(10).allowsHitTesting(false)
                }
            }
            HStack {
                ForEach(0..<5) { index in
                    if index > 0 { Spacer(minLength: 0) }
                    Text(RecordingLibrary.time(library.duration * Double(index) / 4))
                        .font(.system(size: 9, design: .monospaced)).foregroundStyle(.secondary)
                }
            }.padding(.horizontal, 14)
            if editing {
                Label("좌우의 노란 핸들을 안쪽으로 끌어 남길 구간을 정하세요", systemImage: "arrow.left.and.right")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .onChange(of: editing) { _, _ in dragAnchor = nil }
    }

    private func timeline(height: CGFloat, handles: Bool) -> some View {
        GeometryReader { geometry in
            let width = geometry.size.width
            let usable = max(1, width - 28)
            let duration = max(library.duration, 0.01)
            let startX = 14 + CGFloat(library.trimStart / duration) * usable
            let endX = 14 + CGFloat(library.trimEnd / duration) * usable
            ZStack(alignment: .topLeading) {
                Canvas { context, size in
                    context.fill(Path(roundedRect: CGRect(origin: .zero, size: size), cornerRadius: 6),
                                 with: .color(Color.primary.opacity(0.035)))
                    if editing {
                        context.fill(Path(CGRect(x: startX, y: 0, width: max(0, endX - startX), height: size.height)),
                                     with: .color(.yellow.opacity(0.2)))
                    }
                    let count = max(1, Int(usable / 3))
                    for index in 0..<count {
                        let begin = index * library.waveform.count / count
                        let finish = min(library.waveform.count, max(begin + 1, (index + 1) * library.waveform.count / count))
                        let peak = begin < finish ? library.waveform[begin..<finish].max() ?? 0 : 0
                        let amplitude = CGFloat(pow(min(max(peak, 0), 1), 0.45))
                        let barHeight = max(1, amplitude * (size.height - 20))
                        let x = 14 + CGFloat(index) / CGFloat(count) * usable
                        var bar = Path()
                        bar.move(to: CGPoint(x: x, y: (size.height - barHeight) / 2))
                        bar.addLine(to: CGPoint(x: x, y: (size.height + barHeight) / 2))
                        let inside = !editing || (x >= startX && x <= endX)
                        context.stroke(bar, with: .color(inside ? (editing ? Color.orange : Theme.blue).opacity(0.8) : Color.secondary.opacity(0.25)),
                                       style: StrokeStyle(lineWidth: 2, lineCap: .round))
                    }
                    if handles {
                        context.stroke(Path(CGRect(x: startX, y: 1, width: max(0, endX - startX), height: size.height - 2)),
                                       with: .color(.yellow), lineWidth: 2)
                    } else if !library.ranges.isEmpty {
                        // 전체 표시는 하나의 경로로 그린다. 선택한 구간에만 조절 핸들을 붙인다.
                        var marks = Path()
                        for range in library.ranges {
                            let left = 14 + CGFloat(range.start / duration) * usable
                            let length = CGFloat((range.end - range.start) / duration) * usable
                            marks.addRect(CGRect(x: left, y: size.height - 4, width: max(1, length), height: 3))
                        }
                        context.fill(marks, with: .color(.teal.opacity(0.8)))
                    }
                }
                .contentShape(Rectangle())
                .gesture(DragGesture(minimumDistance: 0).onChanged { value in
                    if !seeking { library.scrubbingChanged(true); seeking = true }
                    let time = TrimTimelineMath.time(at: value.location.x, width: width, duration: library.duration)
                    library.scrub(to: editing ? min(max(time, library.trimStart), library.trimEnd) : time)
                }.onEnded { _ in library.scrubbingChanged(false); seeking = false })
                .accessibilityLabel(handles ? "편집 구간 안의 재생 위치" : "녹음 파형과 재생 위치")

                PlaybackPositionView(clock: library.clock) { position in
                    let cursor = 14 + CGFloat(position / duration) * usable
                    ZStack(alignment: .topLeading) {
                        Rectangle().fill(Theme.blue).frame(width: 2, height: height)
                            .offset(x: min(max(cursor - 1, 0), width - 2))
                        Circle().fill(Theme.blue).frame(width: 6, height: 6)
                            .offset(x: min(max(cursor - 3, 0), width - 6), y: -2)
                    }.allowsHitTesting(false)
                }
                if !handles, library.duration > 0 {
                    ForEach(visibleBookmarks(width: usable)) { bookmark in
                        Button {
                            library.pause()
                            library.seek(to: bookmark.time)
                            library.togglePlayback()
                        } label: {
                            Image(systemName: "bookmark.fill")
                                .foregroundStyle(.orange)
                                .frame(width: 16, height: 22)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .help("\(RecordingLibrary.time(bookmark.time)) \(bookmark.note)")
                        .accessibilityLabel("책갈피 재생 \(RecordingLibrary.time(bookmark.time)) \(bookmark.note)")
                        .position(x: 14 + CGFloat(bookmark.time / duration) * usable, y: 10)
                    }
                }
                if !handles, library.duration > 0 {
                    ForEach(visibleCaptures(width: usable)) { capture in
                        Button {
                            library.pause()
                            library.seek(to: min(capture.time, library.duration))
                            NotificationCenter.default.post(name: MeetingCaptureList.showCapture, object: capture.id)
                        } label: {
                            Image(systemName: "camera.fill").font(.system(size: 10))
                                .foregroundStyle(.teal)
                                .frame(width: 18, height: 20)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .help("\(RecordingLibrary.time(capture.time)) 캡처 보기")
                        .accessibilityLabel("캡처 보기 \(RecordingLibrary.time(capture.time))")
                        .position(x: 14 + CGFloat(min(capture.time, duration) / duration) * usable, y: height - 14)
                    }
                }
                if handles {
                    handle(start: true, width: width).position(x: startX - 7, y: height / 2)
                    handle(start: false, width: width).position(x: endX + 7, y: height / 2)
                } else if showRanges || library.repeatingRange != nil {
                    RecordingRangeOverlay(library: library, bounds: $rangeBounds, editable: showRanges,
                                          width: width, height: height)
                }
            }
            .coordinateSpace(name: "recordingTrim")
        }
        .frame(height: height)
    }

    /// 같은 위치에 겹치는 표시는 하나만 그린다. 전체 항목은 책갈피 목록에 남는다.
    private func visibleBookmarks(width: CGFloat) -> [RecordingBookmark] {
        var occupied = Set<Int>()
        return library.bookmarks.filter { mark in
            guard mark.time >= 0, mark.time < library.duration else { return false }
            return occupied.insert(Int(mark.time / library.duration * Double(width) / 16)).inserted
        }
    }

    private func visibleCaptures(width: CGFloat) -> [MeetingCapture] {
        var occupied = Set<Int>()
        return library.captures.filter {
            occupied.insert(Int(min($0.time, library.duration) / library.duration * Double(width) / 18)).inserted
        }
    }

    private func handle(start: Bool, width: CGFloat) -> some View {
        Image(systemName: start ? "chevron.left" : "chevron.right")
            .font(.system(size: 11, weight: .bold)).foregroundStyle(.black)
            .frame(width: 14, height: 52).background(.yellow, in: RoundedRectangle(cornerRadius: 3))
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0, coordinateSpace: .named("recordingTrim"))
                .onChanged { value in
                    if dragAnchor == nil { dragAnchor = start ? library.trimStart : library.trimEnd }
                    let movement = Double(value.translation.width / max(width - 28, 1)) * library.duration
                    updateHandle(start: start, time: (dragAnchor ?? 0) + movement)
                }.onEnded { _ in dragAnchor = nil })
            .accessibilityLabel(start ? "자르기 시작 핸들" : "자르기 끝 핸들")
            .accessibilityValue(RecordingLibrary.time(start ? library.trimStart : library.trimEnd))
            .accessibilityAdjustableAction { direction in
                let value = start ? library.trimStart : library.trimEnd
                switch direction {
                case .increment: updateHandle(start: start, time: value + 0.1)
                case .decrement: updateHandle(start: start, time: value - 0.1)
                @unknown default: break
                }
            }
    }

    private func updateHandle(start: Bool, time: Double) {
        if library.isPlaying || library.isPreparingSample { library.pause() }
        let rounded = (time * 10).rounded() / 10
        if start {
            let value = TrimTimelineMath.start(rounded, end: library.trimEnd, duration: library.duration)
            if value != library.trimStart { library.trimStart = value }
        } else {
            let value = TrimTimelineMath.end(rounded, start: library.trimStart, duration: library.duration)
            if value != library.trimEnd { library.trimEnd = value }
        }
    }
}
