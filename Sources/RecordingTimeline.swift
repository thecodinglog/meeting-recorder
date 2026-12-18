import AppKit
import SwiftUI

struct RecordingEditor: View {
    @ObservedObject var library: RecordingLibrary
    @Binding var editing: Bool
    let editingUnavailable: Bool
    let apply: () -> Void
    @State private var exportedClip: URL?

    var body: some View {
        VStack(spacing: 14) {
            HStack {
                SectionTitle(editing ? "편집 모드" : "재생 모드", systemImage: editing ? "scissors" : "waveform")
                Spacer()
                DelayedIndicator(active: library.isBusy || library.isLoading) { ProgressView().controlSize(.small) }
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

            RecordingTimeline(library: library, editing: editing)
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
                    .opacity(library.duration > 0 ? 1 : 0)
                    .animation(.easeOut(duration: 0.2), value: library.duration > 0)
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
                    }
                }
                .disabled(editingUnavailable || library.isBusy)
            } else {
                // 한 번 눌러 바로 바꾸도록 모든 배속을 펼쳐 둔다.
                HStack(spacing: 10) {
                    Image(systemName: "speedometer").foregroundStyle(.secondary).accessibilityHidden(true)
                    Picker("재생 속도", selection: $library.playbackRate) {
                        ForEach([Float(0.75), 1, 1.25, 1.5, 1.75, 2], id: \.self) { rate in
                            Text("\(rate.formatted())×").tag(rate)
                        }
                    }
                    .pickerStyle(.segmented).labelsHidden().frame(maxWidth: 340)
                    .help("재생 속도")
                    Spacer(minLength: 0)
                }.controlSize(.small).disabled(library.isBusy || library.duration <= 0)
            }
        }
        .padding(20).card()
        .onChange(of: library.selected?.id) { _, _ in
            exportedClip = nil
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

/// 확대하면 보이는 구간만 오디오에서 다시 읽어 세밀하게 그린다. 전체 화면은 캐시된 파형을 그대로 쓴다.
struct RecordingTimeline: View {
    @ObservedObject var library: RecordingLibrary
    let editing: Bool
    @State private var seeking = false
    @State private var dragAnchor: Double?
    @State private var viewport = WaveformViewport()
    @State private var pinchBase: Double?
    @State private var lastHandle: Bool?
    @State private var width: CGFloat = 0
    @State private var detail: Detail?

    private struct Detail: Equatable {
        let request: DetailRequest
        let peaks: [Float]
    }
    private struct DetailRequest: Equatable {
        let audio: URL
        let edit: UUID?
        let start: Double
        let end: Double
        let bins: Int
    }

    private static let height: CGFloat = 140
    private var duration: Double { max(library.duration, 0.01) }
    private var usable: CGFloat { max(1, width - 28) }
    private var bars: Int { max(1, Int(usable / 3)) }

    /// 캐시된 파형이 화면 막대 수보다 거칠어질 때만 보이는 구간을 다시 읽는다.
    private var detailRequest: DetailRequest? {
        guard editing, viewport.zoomed, let selected = library.selected, !library.waveform.isEmpty else { return nil }
        let span = viewport.span(duration)
        guard span / duration * Double(library.waveform.count) < Double(bars) else { return nil }
        return DetailRequest(audio: selected.audio, edit: selected.editID,
                             start: viewport.start, end: viewport.end(duration), bins: bars)
    }

    var body: some View {
        VStack(spacing: 10) {
            ZStack(alignment: .topTrailing) {
                timeline
                DelayedIndicator(active: library.isLoadingWaveform) {
                    HStack(spacing: 6) { ProgressView().controlSize(.mini); Text("파형 불러오는 중") }
                        .font(.caption).foregroundStyle(.secondary).padding(10)
                }
                .allowsHitTesting(false)
            }
            .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = $0 }
            HStack {
                ForEach(0..<5) { index in
                    if index > 0 { Spacer(minLength: 0) }
                    Text(RecordingLibrary.time(viewport.start + viewport.span(duration) * Double(index) / 4))
                        .font(.system(size: 9, design: .monospaced)).foregroundStyle(.secondary)
                }
            }.padding(.horizontal, 14)
                .opacity(library.duration > 0 ? 1 : 0)
                .animation(.easeOut(duration: 0.2), value: library.duration > 0)
            if editing {
                if viewport.zoomed { overview }
                zoomControls
            }
        }
        .onChange(of: editing) { _, _ in dragAnchor = nil; lastHandle = nil; viewport.reset() }
        .onChange(of: library.selected?.id) { _, _ in viewport.reset(); detail = nil }
        .onReceive(library.clock.$position) { follow($0) }
        .task(id: detailRequest) { await loadDetail() }
    }

    private var timeline: some View {
        let width = self.width
        let viewport = self.viewport
        let duration = self.duration
        let x = { (time: Double) in CGFloat(viewport.x(of: time, width: Double(width), duration: duration)) }
        let startX = x(library.trimStart), endX = x(library.trimEnd)
        let height = Self.height
        return ZStack(alignment: .topLeading) {
            Canvas { context, size in drawBackground(in: &context, size: size, startX: startX, endX: endX) }
                .contentShape(Rectangle())
                .gesture(DragGesture(minimumDistance: 0).onChanged { value in
                    if !seeking { library.scrubbingChanged(true); seeking = true }
                    let time = viewport.time(at: value.location.x, width: Double(width), duration: duration)
                    library.scrub(to: editing ? min(max(time, library.trimStart), library.trimEnd) : time)
                }.onEnded { _ in library.scrubbingChanged(false); seeking = false })
                .simultaneousGesture(MagnifyGesture().onChanged { value in
                    guard editing else { return }
                    if pinchBase == nil { pinchBase = self.viewport.zoom }
                    let anchor = self.viewport.time(at: value.startLocation.x, width: Double(width), duration: duration)
                    self.viewport.setZoom((pinchBase ?? 1) * value.magnification, anchor: anchor, duration: duration)
                }.onEnded { _ in pinchBase = nil })
                .accessibilityLabel(editing ? "편집 구간 안의 재생 위치" : "녹음 파형과 재생 위치")
            // 녹음을 바꾸면 막대가 비었다가 분석이 끝나면 채워진다. 바탕은 그대로 두고 막대만 서서히 나타나게 한다.
            Canvas { context, size in drawBars(in: &context, size: size, startX: startX, endX: endX) }
                .opacity(library.waveform.isEmpty ? 0 : 1)
                .animation(.easeOut(duration: 0.25), value: library.waveform.isEmpty)
                .allowsHitTesting(false)
                .accessibilityHidden(true)

            PlaybackPositionView(clock: library.clock) { position in
                let cursor = x(position)
                if cursor >= 0, cursor <= width {
                    ZStack(alignment: .topLeading) {
                        Rectangle().fill(Theme.blue).frame(width: 2, height: height).offset(x: cursor - 1)
                        Circle().fill(Theme.blue).frame(width: 6, height: 6).offset(x: cursor - 3, y: -2)
                    }.allowsHitTesting(false)
                }
            }
            if !editing, library.duration > 0 {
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
                    .position(x: x(min(capture.time, duration)), y: height - 14)
                }
            }
            if editing {
                if startX >= 0, startX <= width {
                    handle(start: true).position(x: startX - 7, y: height / 2)
                }
                if endX >= 0, endX <= width {
                    handle(start: false).position(x: endX + 7, y: height / 2)
                }
            }
        }
        .coordinateSpace(name: "recordingTrim")
        .frame(height: height)
        .clipped()
    }

    /// 파형 바탕과 편집 구간 칠하기. 녹음을 바꿔도 그대로 남는다.
    private func drawBackground(in context: inout GraphicsContext, size: CGSize, startX: CGFloat, endX: CGFloat) {
        context.fill(Path(roundedRect: CGRect(origin: .zero, size: size), cornerRadius: 6),
                     with: .color(Color.primary.opacity(0.035)))
        let left = max(0, startX), right = min(size.width, endX)
        if editing, right > left {
            context.fill(Path(CGRect(x: left, y: 0, width: right - left, height: size.height)),
                         with: .color(.yellow.opacity(0.2)))
        }
    }

    /// 막대는 선택 안과 밖 두 경로로 모아 한 번씩만 그린다.
    private func drawBars(in context: inout GraphicsContext, size: CGSize, startX: CGFloat, endX: CGFloat) {
        let left = max(0, startX), right = min(size.width, endX)
        let usable = max(1, size.width - 28)
        let count = max(1, Int(usable / 3))
        let span = viewport.span(duration)
        // 녹음에서 가장 큰 진폭을 기준으로 맞춰 조용한 부분과 말소리의 차이가 드러나게 한다.
        let reference = max(library.waveform.max() ?? 0, 0.02)
        let detail = self.detail.flatMap { current in
            current.request.audio == library.selected?.audio && current.request.edit == library.selected?.editID ? current : nil
        }
        var inside = Path(), outside = Path()
        for index in 0..<count {
            let from = viewport.start + span * Double(index) / Double(count)
            let to = viewport.start + span * Double(index + 1) / Double(count)
            let level = min(level(from: from, to: to, detail: detail) / reference, 1)
            let barHeight = max(1, CGFloat(pow(level, 0.6)) * (size.height - 20))
            let x = 14 + (CGFloat(index) + 0.5) / CGFloat(count) * usable
            let bar = CGRect(x: x, y: (size.height - barHeight) / 2, width: 0, height: barHeight)
            if !editing || (to > library.trimStart && from < library.trimEnd) {
                inside.move(to: CGPoint(x: bar.minX, y: bar.minY)); inside.addLine(to: CGPoint(x: bar.minX, y: bar.maxY))
            } else {
                outside.move(to: CGPoint(x: bar.minX, y: bar.minY)); outside.addLine(to: CGPoint(x: bar.minX, y: bar.maxY))
            }
        }
        let style = StrokeStyle(lineWidth: 2, lineCap: .round)
        context.stroke(inside, with: .color((editing ? Color.orange : Theme.blue).opacity(0.8)), style: style)
        context.stroke(outside, with: .color(Color.secondary.opacity(0.25)), style: style)
        if editing, right > left {
            context.stroke(Path(CGRect(x: startX, y: 1, width: max(0, endX - startX), height: size.height - 2)),
                           with: .color(.yellow), lineWidth: 2)
        }
    }

    private func level(from: Double, to: Double, detail: Detail?) -> Float {
        if let detail, !detail.peaks.isEmpty, from >= detail.request.start - 1e-6, to <= detail.request.end + 1e-6 {
            return Self.peak(detail.peaks, from: from - detail.request.start, to: to - detail.request.start,
                             length: detail.request.end - detail.request.start)
        }
        return Self.peak(library.waveform, from: from, to: to, length: duration)
    }

    private static func peak(_ values: [Float], from: Double, to: Double, length: Double) -> Float {
        guard !values.isEmpty, length > 0 else { return 0 }
        let count = Double(values.count)
        let first = min(values.count - 1, max(0, Int(from / length * count)))
        let last = min(values.count, max(first + 1, Int((to / length * count).rounded(.up))))
        return values[first..<last].max() ?? 0
    }

    private func loadDetail() async {
        guard let request = detailRequest else { return }
        if detail?.request == request { return }
        // 확대·이동을 연달아 할 때 마지막 위치만 읽는다.
        try? await Task.sleep(for: .milliseconds(120))
        guard !Task.isCancelled,
              let peaks = try? await RecordingWaveform.detail(request.audio, from: request.start, to: request.end,
                                                               bins: request.bins),
              !Task.isCancelled else { return }
        detail = Detail(request: request, peaks: peaks)
    }

    /// 확대한 상태에서 재생 위치가 화면을 벗어나면 다음 화면으로 넘긴다.
    private func follow(_ position: Double) {
        guard editing, viewport.zoomed, library.isPlaying, !seeking,
              !viewport.contains(position, duration: duration) else { return }
        viewport.pan(to: position - viewport.span(duration) * 0.05, duration: duration)
    }

    private var focus: Double {
        if let lastHandle { return lastHandle ? library.trimStart : library.trimEnd }
        if viewport.contains(library.position, duration: duration) { return library.position }
        return viewport.start + viewport.span(duration) / 2
    }

    private var zoomControls: some View {
        HStack(spacing: 8) {
            Button { viewport.setZoom(viewport.zoom / 2, anchor: focus, duration: duration) } label: {
                Image(systemName: "minus.magnifyingglass")
            }
            .help("축소").disabled(!viewport.zoomed)
            Button { viewport.setZoom(viewport.zoom * 2, anchor: focus, duration: duration) } label: {
                Image(systemName: "plus.magnifyingglass")
            }
            .help("확대").disabled(viewport.zoom >= WaveformViewport.maxZoom(library.duration) - 0.001)
            Text(viewport.zoomed ? "×\(viewport.zoom.formatted(.number.precision(.fractionLength(0...1))))" : "전체")
                .font(.caption.monospacedDigit()).foregroundStyle(.secondary).frame(minWidth: 34, alignment: .leading)
            Spacer()
            Button("시작점") { reveal(library.trimStart, handle: true) }.help("시작 핸들을 확대해서 보기")
            Button("끝점") { reveal(library.trimEnd, handle: false) }.help("끝 핸들을 확대해서 보기")
            Button("전체 보기") { viewport.reset() }.disabled(!viewport.zoomed)
        }
        .buttonStyle(.borderless).controlSize(.small)
    }

    /// 핸들 주변 약 10초를 크게 보여 준다.
    private func reveal(_ time: Double, handle: Bool) {
        lastHandle = handle
        let zoom = max(viewport.zoom, min(WaveformViewport.maxZoom(library.duration), library.duration / 10))
        viewport.setZoom(zoom, anchor: time, duration: duration)
        viewport.pan(to: time - viewport.span(duration) / 2, duration: duration)
    }

    /// 전체 파형 위에 지금 보이는 구간을 표시한다. 끌면 화면이 이동한다.
    private var overview: some View {
        GeometryReader { geometry in
            let width = geometry.size.width
            let span = viewport.span(duration)
            let left = CGFloat(viewport.start / duration) * width
            let size = max(6, CGFloat(span / duration) * width)
            ZStack(alignment: .topLeading) {
                Canvas { context, size in
                    let count = max(1, Int(size.width / 2))
                    let reference = max(library.waveform.max() ?? 0, 0.02)
                    var bars = Path()
                    for index in 0..<count {
                        let value = Self.peak(library.waveform, from: Double(index) / Double(count),
                                              to: Double(index + 1) / Double(count), length: 1)
                        let height = max(1, CGFloat(min(value / reference, 1)) * (size.height - 4))
                        let x = (CGFloat(index) + 0.5) / CGFloat(count) * size.width
                        bars.move(to: CGPoint(x: x, y: (size.height - height) / 2))
                        bars.addLine(to: CGPoint(x: x, y: (size.height + height) / 2))
                    }
                    context.fill(Path(roundedRect: CGRect(origin: .zero, size: size), cornerRadius: 4),
                                 with: .color(Color.primary.opacity(0.04)))
                    context.stroke(bars, with: .color(Color.secondary.opacity(0.45)), lineWidth: 1)
                }
                RoundedRectangle(cornerRadius: 4)
                    .fill(Color.orange.opacity(0.18))
                    .overlay(RoundedRectangle(cornerRadius: 4).strokeBorder(Color.orange, lineWidth: 1.5))
                    .frame(width: size, height: geometry.size.height)
                    .offset(x: min(left, width - size))
                    .allowsHitTesting(false)
            }
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0).onChanged { value in
                let center = Double(min(max(value.location.x / max(width, 1), 0), 1)) * duration
                viewport.pan(to: center - span / 2, duration: duration)
            })
            .accessibilityLabel("확대한 구간 위치")
        }
        .frame(height: 24)
    }

    private func visibleCaptures(width: CGFloat) -> [MeetingCapture] {
        var occupied = Set<Int>()
        return library.captures.filter {
            occupied.insert(Int(min($0.time, library.duration) / library.duration * Double(width) / 18)).inserted
        }
    }

    private func handle(start: Bool) -> some View {
        Image(systemName: start ? "chevron.left" : "chevron.right")
            .font(.system(size: 11, weight: .bold)).foregroundStyle(.black)
            .frame(width: 14, height: 52).background(.yellow, in: RoundedRectangle(cornerRadius: 3))
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0, coordinateSpace: .named("recordingTrim"))
                .onChanged { value in
                    if dragAnchor == nil { dragAnchor = start ? library.trimStart : library.trimEnd }
                    lastHandle = start
                    // 확대한 만큼 같은 거리를 끌어도 더 짧은 시간만 움직인다.
                    let movement = Double(value.translation.width / usable) * viewport.span(duration)
                    updateHandle(start: start, time: (dragAnchor ?? 0) + movement)
                }.onEnded { _ in dragAnchor = nil })
            .accessibilityLabel(start ? "자르기 시작 핸들" : "자르기 끝 핸들")
            .accessibilityValue(RecordingLibrary.time(start ? library.trimStart : library.trimEnd))
            .accessibilityAdjustableAction { direction in
                let value = start ? library.trimStart : library.trimEnd
                let step = viewport.zoomed ? 0.01 : 0.1
                switch direction {
                case .increment: updateHandle(start: start, time: value + step)
                case .decrement: updateHandle(start: start, time: value - step)
                @unknown default: break
                }
            }
    }

    private func updateHandle(start: Bool, time: Double) {
        if library.isPlaying || library.isPreparingSample { library.pause() }
        let rounded = (time * 100).rounded() / 100
        if start {
            let value = TrimTimelineMath.start(rounded, end: library.trimEnd, duration: library.duration)
            if value != library.trimStart { library.trimStart = value }
        } else {
            let value = TrimTimelineMath.end(rounded, start: library.trimStart, duration: library.duration)
            if value != library.trimEnd { library.trimEnd = value }
        }
    }
}

/// 금방 끝나는 로딩에 표시가 번쩍이지 않도록, 일정 시간 넘게 이어질 때만 보여 준다.
/// 자리는 늘 잡아 두어 표시가 나타나고 사라져도 주변이 움직이지 않는다.
struct DelayedIndicator<Content: View>: View {
    let active: Bool
    var delay: Duration = .milliseconds(300)
    @ViewBuilder var content: Content
    @State private var shown = false

    var body: some View {
        content
            .opacity(shown ? 1 : 0)
            .accessibilityHidden(!shown)
            .task(id: active) {
                guard active else { shown = false; return }
                try? await Task.sleep(for: delay)
                if !Task.isCancelled { withAnimation(.easeOut(duration: 0.15)) { shown = true } }
            }
    }
}
