import SwiftUI

struct RecordingRangeEditor: View {
    @ObservedObject var library: RecordingLibrary
    let editingUnavailable: Bool
    @Binding var bounds: RecordingRangeBounds
    @Binding var expanded: Bool
    let editClip: (RecordingRange) -> Void
    @State private var id = UUID()
    @State private var name = ""
    @State private var notice: String?
    @State private var deletion: RecordingRange?

    private var saved: Bool { library.ranges.contains { $0.id == id } }
    private var canWrite: Bool {
        !editingUnavailable && !library.isBusy && !library.isLoading && library.selected.map(library.canModify) == true
    }
    private var draft: RecordingRange? {
        guard let start = bounds.start, let end = bounds.end else { return nil }
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        return RecordingRange(id: id, name: name, start: start, end: end).playable(in: library.duration)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Button { expanded.toggle() } label: {
                    HStack(spacing: 6) {
                        Image(systemName: expanded ? "chevron.down" : "chevron.right").font(.caption)
                        Label("중요 구간 \(library.ranges.count)개", systemImage: "bookmark.square")
                    }.font(.headline)
                }.buttonStyle(.plain)
                Spacer()
                if let active = library.repeatingRange {
                    Text(active.name).foregroundStyle(.secondary).lineLimit(1)
                    Button("반복 중지", systemImage: "stop.fill") { library.pause() }
                        .controlSize(.small)
                } else if !expanded {
                    Button("A–B 반복", systemImage: "repeat") { expanded = true }
                        .controlSize(.small)
                }
            }
            if expanded {
                HStack {
                    point(starting: true)
                    point(starting: false)
                    Spacer(minLength: 0)
                    Button("새 구간", systemImage: "plus") { reset() }
                }
                HStack {
                    TextField("구간 이름", text: $name)
                        .textFieldStyle(.roundedBorder)
                        .onSubmit { save() }
                    Button(saved ? "수정 저장" : "저장") { save() }
                        .disabled(!canWrite || draft?.validName != true)
                    Button("A–B 반복", systemImage: "repeat") { repeatDraft() }
                        .disabled(draft == nil || library.repeatingRange?.id == id)
                    Button("편집 모드에서 열기", systemImage: "scissors") {
                        if let draft { editClip(draft) }
                    }.labelStyle(.iconOnly).help("이 구간을 편집 모드에서 열어 별도 파일로 저장하거나 자릅니다.")
                        .disabled(!canWrite || draft == nil)
                }
                Text(hint).font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                if !library.ranges.isEmpty {
                    ScrollView {
                        LazyVStack(spacing: 4) {
                            ForEach(library.ranges) { item in row(item) }
                        }
                    }.frame(height: min(156, CGFloat(library.ranges.count) * 52))
                }
            }
        }
        .controlSize(.small)
        .disabled(library.isBusy || library.isLoading || library.duration < RecordingRange.minimumDuration)
        .onAppear {
            if let range = library.repeatingRange { load(range) }
        }
        .onChange(of: bounds) { _, _ in notice = nil }
        .onChange(of: name) { _, _ in notice = nil }
        .confirmationDialog("중요 구간을 삭제할까요?", isPresented: Binding(
            get: { deletion != nil }, set: { if !$0 { deletion = nil } }
        ), presenting: deletion) { item in
            Button("구간 삭제", role: .destructive) {
                if canWrite, library.saveRange(item, removing: true), id == item.id { reset() }
            }
            Button("취소", role: .cancel) {}
        } message: { item in
            Text("‘\(item.name)’ 표시를 삭제합니다. 녹음 원본은 유지됩니다.")
        }
    }

    private var hint: String {
        if let notice { return notice }
        if name.count > RecordingRange.nameLimit { return "구간 이름은 100자까지 입력할 수 있습니다." }
        if library.repeatingRange != nil { return "반복 중에는 무음도 함께 재생합니다." }
        if !canWrite { return "녹음 작업이 끝나면 구간을 저장할 수 있습니다." }
        if bounds.end != nil { return "파형에서 A와 B를 끌어 구간을 조정하세요. 이름을 입력하면 저장할 수 있습니다." }
        return "현재 위치에서 A를 찍고, 0.5초 이상 지난 지점에서 B를 찍으세요."
    }

    private func point(starting: Bool) -> some View {
        HStack(spacing: 4) {
            Button(starting ? "A 지정" : "B 지정") {
                if library.repeatingRange != nil || library.speakerSample != nil { library.pause() }
                if !bounds.capture(starting: starting, at: library.position, duration: library.duration) {
                    notice = starting ? "끝에서 0.5초 이상 앞선 지점에 A를 지정하세요." : "A에서 0.5초 이상 지난 지점에 B를 지정하세요."
                } else { notice = nil }
            }
            .disabled(!starting && bounds.start == nil)
            .help(starting ? "현재 위치를 시작점으로 지정" : "현재 위치를 끝점으로 지정")
            Text((starting ? bounds.start : bounds.end).map(RecordingLibrary.time) ?? "--:--.-")
                .font(.system(.caption, design: .monospaced)).lineLimit(1)
        }
    }

    private func row(_ item: RecordingRange) -> some View {
        let active = library.repeatingRange?.id == item.id
        let playable = item.playable(in: library.duration)
        return HStack {
            Button {
                library.pause()
                load(playable ?? item)
                library.seek(to: item.start)
            } label: {
                VStack(alignment: .leading, spacing: 2) {
                    Text(item.name).font(.callout).lineLimit(1)
                    Text("\(RecordingLibrary.time(item.start)) – \(RecordingLibrary.time(item.end))")
                        .font(.system(.caption, design: .monospaced)).foregroundStyle(.secondary)
                }.frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
            }.buttonStyle(.plain).help("\(item.name) 선택 및 시작점으로 이동")
            Button {
                if active { library.pause() }
                else if let playable { load(playable); library.playRange(playable) }
            } label: {
                Label(active ? "반복 중지" : "구간 반복", systemImage: active ? "stop.fill" : "repeat")
            }.labelStyle(.iconOnly).disabled(playable == nil)
                .help(active ? "반복 중지" : "이 구간 반복 재생")
            Button("구간 삭제", systemImage: "trash", role: .destructive) { deletion = item }
                .labelStyle(.iconOnly).disabled(!canWrite).help("중요 구간 삭제")
        }
        .padding(.horizontal, 8).frame(height: 48)
        .background(id == item.id ? Theme.blue.opacity(0.1) : Color.clear, in: RoundedRectangle(cornerRadius: 6))
    }

    private func load(_ item: RecordingRange) {
        id = item.id
        name = item.name
        bounds = RecordingRangeBounds(start: item.start, end: item.end)
        notice = nil
    }

    private func reset() {
        if library.repeatingRange != nil { library.pause() }
        id = UUID()
        name = ""
        bounds = RecordingRangeBounds()
        notice = nil
    }

    private func repeatDraft() {
        guard var draft else { return }
        if draft.name.isEmpty { draft.name = "선택 구간" }
        library.playRange(draft)
    }

    private func save() {
        guard canWrite, let draft, draft.validName, library.saveRange(draft) else { return }
        name = draft.name
        notice = "‘\(draft.name)’ 구간을 저장했습니다."
    }
}

/// A·B를 움직일 때는 파형을 다시 분석하거나 재생기를 계속 탐색하지 않는다.
struct RecordingRangeOverlay: View {
    @ObservedObject var library: RecordingLibrary
    @Binding var bounds: RecordingRangeBounds
    let editable: Bool
    let width: CGFloat
    let height: CGFloat
    @State private var anchor: Double?

    var body: some View {
        let a = editable ? bounds.start : library.repeatingRange?.start
        let b = editable ? bounds.end : library.repeatingRange?.end
        ZStack(alignment: .topLeading) {
            if let a, let b {
                Rectangle().fill(Color.teal.opacity(0.15))
                    .frame(width: max(1, x(b) - x(a)), height: height)
                    .offset(x: x(a)).allowsHitTesting(false)
            }
            if let a { point(starting: true, time: a) }
            if let b { point(starting: false, time: b) }
        }
        .frame(width: width, height: height, alignment: .topLeading)
        .allowsHitTesting(editable)
    }

    private func x(_ time: Double) -> CGFloat {
        14 + CGFloat(min(1, max(0, time / max(library.duration, 0.01)))) * max(width - 28, 1)
    }

    @ViewBuilder private func point(starting: Bool, time: Double) -> some View {
        Rectangle().fill(.teal).frame(width: 2, height: height)
            .offset(x: x(time) - 1).allowsHitTesting(false)
        Text(starting ? "A" : "B")
            .font(.caption.bold()).foregroundStyle(.black)
            .frame(width: 18, height: 22).background(.teal, in: RoundedRectangle(cornerRadius: 4))
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 2, coordinateSpace: .named("recordingTrim"))
                .onChanged { value in
                    if anchor == nil { anchor = time; library.pause() }
                    let delta = Double(value.translation.width / max(width - 28, 1)) * library.duration
                    var moved = bounds
                    moved.move(starting: starting, to: (anchor ?? time) + delta, duration: library.duration)
                    if moved != bounds { bounds = moved }
                }.onEnded { _ in anchor = nil })
            .accessibilityLabel(starting ? "중요 구간 시작점 A" : "중요 구간 끝점 B")
            .accessibilityValue(RecordingLibrary.time(time))
            .accessibilityAdjustableAction { direction in
                library.pause()
                let change = direction == .increment ? 0.1 : -0.1
                bounds.move(starting: starting, to: time + change, duration: library.duration)
            }
            .position(x: x(time) + (starting ? -9 : 9), y: height - 12)
    }
}
