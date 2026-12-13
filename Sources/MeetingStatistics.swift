import SwiftUI

/// 전사 시간축을 현재 재생 구간에 맞춘다. 같은 화자의 겹치는 발화는 한 번만 합산한다.
struct MeetingStatistics: Sendable {
    struct Speaker: Identifiable, Sendable {
        let id: String
        let seconds: Double
        let share: Double
    }

    let duration: Double
    let speech: Double
    var estimatedSilence: Double { max(0, duration - speech) }
    var silenceShare: Double { estimatedSilence / duration }
    let speakers: [Speaker]

    private struct Coverage {
        var end = 0.0
        var seconds = 0.0

        mutating func append(from start: Double, to finish: Double) {
            seconds += max(0, finish - max(start, end))
            end = max(end, finish)
        }
    }

    static func calculate(segments: [Transcriber.Segment], offset: Double, duration: Double) async throws -> Self {
        guard offset.isFinite, offset >= 0, duration.isFinite, duration > 0, duration < 1e9 else {
            throw RecordingError.invalid("재생 시간을 확인할 수 없습니다.")
        }
        try Task.checkCancellation()
        var overall = Coverage()
        var speakers: [String: Coverage] = [:]
        var latest = -Double.infinity

        func append(_ item: Transcriber.Segment) {
            guard item.start.isFinite, item.end.isFinite else { return }
            let start = max(0, item.start - offset)
            let end = min(duration, item.end - offset)
            guard start < end else { return }
            overall.append(from: start, to: end)
            speakers[item.speaker, default: Coverage()].append(from: start, to: end)
        }

        // 일반 전사는 한 번 순회한다. 외부 편집으로 순서가 바뀐 경우에만 인덱스를 정렬한다.
        for i in segments.indices {
            if i.isMultiple(of: 256) { try Task.checkCancellation() }
            let start = segments[i].start
            guard start.isFinite else { continue }
            if start < latest {
                overall = Coverage()
                speakers.removeAll(keepingCapacity: true)
                var indices = segments.indices.filter { segments[$0].start.isFinite }
                var comparisons = 0
                try indices.sort { a, b in
                    comparisons += 1
                    if comparisons.isMultiple(of: 4_096) { try Task.checkCancellation() }
                    return segments[a].start < segments[b].start
                }
                for index in indices {
                    if index.isMultiple(of: 256) { try Task.checkCancellation() }
                    append(segments[index])
                }
                break
            }
            append(segments[i])
            latest = start
        }
        try Task.checkCancellation()
        let total = speakers.values.reduce(0.0) { $0 + $1.seconds }
        var rows = [Speaker]()
        rows.reserveCapacity(speakers.count)
        for (id, coverage) in speakers {
            let share: Double = total > 0 ? coverage.seconds / total : 0
            rows.append(Speaker(id: id, seconds: coverage.seconds, share: share))
        }
        rows.sort { lhs, rhs in
            if lhs.seconds == rhs.seconds { return lhs.id < rhs.id }
            return lhs.seconds > rhs.seconds
        }
        return Self(duration: duration, speech: min(duration, overall.seconds), speakers: rows)
    }
}

struct MeetingStatisticsView: View {
    @ObservedObject var library: RecordingLibrary
    @ObservedObject var notes: MeetingNotesModel
    let recording: SavedRecording
    @State var expanded = false
    @State private var result: MeetingStatistics?
    @State private var calculated: Input?
    @State private var failure: String?

    private struct Input: Equatable {
        let document: UUID
        let offset: Double
        let duration: Double
    }

    private var input: Input {
        Input(document: notes.transcriptRevision, offset: recording.mainOffset, duration: library.duration)
    }

    private var hasTranscript: Bool {
        notes.folder == recording.folder && !recording.transcriptOutdated && notes.document != nil
    }

    var body: some View {
        DisclosureGroup(isExpanded: $expanded) {
            if expanded {
                VStack(alignment: .leading, spacing: 10) {
                    if library.underMemoryPressure {
                        Text("메모리 여유가 생기면 통계를 계산합니다.")
                    } else if library.duration <= 0 {
                        Text("녹음 길이를 확인한 뒤 통계를 표시합니다.")
                    } else {
                        Text("녹음 길이 \(RecordingLibrary.time(library.duration))").font(.callout.monospacedDigit())
                        if let quiet = library.longSilenceSeconds {
                            Text("파형 기준 무음 추정(2초 이상) · \(RecordingLibrary.time(quiet)) · \(percent(quiet / library.duration))")
                                .font(.callout.monospacedDigit())
                            Text("현재 재생 파일에서 2초 이상 조용한 구간을 최대 4,096개까지 합산합니다. 짧은 쉼은 제외합니다.")
                                .font(.caption).foregroundStyle(.secondary)
                        } else if library.isLoadingWaveform {
                            Text("파형에서 무음 구간을 찾고 있습니다.").font(.callout).foregroundStyle(.secondary)
                        }
                        if !hasTranscript {
                            Text("현재 녹음을 전사하면 화자별 발언 시간과 비율을 확인할 수 있습니다.")
                                .font(.callout).foregroundStyle(.secondary)
                        } else if calculated == input, let result {
                            details(result)
                        } else if let failure {
                            Text(failure).foregroundStyle(.secondary)
                        } else {
                            Text("발언 시간 계산 중…").foregroundStyle(.secondary)
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading).padding(.top, 10)
            }
        } label: {
            Label("회의 통계 · 발언 시간과 무음 비율", systemImage: "chart.bar").font(.headline)
        }
        .padding(16).card()
        .onChange(of: library.underMemoryPressure) { _, limited in
            if limited { result = nil; calculated = nil }
        }
        .task(id: expanded && hasTranscript && !library.underMemoryPressure ? input : nil, priority: .utility) {
            let pending = input
            guard expanded, hasTranscript, !library.underMemoryPressure, pending.duration > 0,
                  calculated != pending, let document = notes.document else { return }
            failure = nil
            do {
                let summary = try await MeetingStatistics.calculate(segments: document.segments,
                    offset: pending.offset, duration: pending.duration)
                try Task.checkCancellation()
                guard pending == input, hasTranscript, !library.underMemoryPressure else { return }
                calculated = pending
                result = summary
            } catch {
                if !Task.isCancelled { failure = error.localizedDescription }
            }
        }
    }

    @ViewBuilder private func details(_ result: MeetingStatistics) -> some View {
        if result.speakers.isEmpty {
            Text("현재 재생 구간에 전사된 발화가 없습니다.").foregroundStyle(.secondary)
        } else {
            let names = Dictionary(notes.profiles.map { ($0.id, $0.displayName) }, uniquingKeysWith: { first, _ in first })
            let track = notes.document?.track.map { "\($0.rawValue) 트랙 전사" } ?? "현재 전사"
            Text("\(track) · 발화 구간 \(RecordingLibrary.time(result.speech))")
                .font(.callout.monospacedDigit())
            if library.longSilenceSeconds == nil && !library.isLoadingWaveform {
                Text("전사 기준 무음 추정 · \(RecordingLibrary.time(result.estimatedSilence)) · \(percent(result.silenceShare))")
                    .font(.callout.monospacedDigit()).foregroundStyle(.secondary)
                Text("전사에 발화가 없는 구간을 무음으로 추정합니다. 인식 누락이나 다른 트랙의 소리에 따라 실제 무음과 차이가 날 수 있습니다.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            ScrollView {
                LazyVStack(spacing: 6) {
                    ForEach(result.speakers) { row in
                        let name = names[row.id] ?? (row.id.isEmpty ? "화자 미지정" : row.id)
                        HStack(spacing: 8) {
                            Text(verbatim: name).lineLimit(1).frame(width: 100, alignment: .leading).help(name)
                            ProgressView(value: row.share).progressViewStyle(.linear).tint(Theme.blue)
                                .accessibilityHidden(true)
                            Text(RecordingLibrary.time(row.seconds)).monospacedDigit()
                            Text(percent(row.share)).monospacedDigit().frame(width: 64, alignment: .trailing)
                        }
                        .font(.callout).frame(height: 22).accessibilityElement(children: .combine)
                    }
                }
            }.frame(height: min(218, CGFloat(result.speakers.count) * 28))
            Text("발언 비율은 화자별 발언 시간 합계를 기준으로 계산합니다. 동시에 말한 시간은 각 화자에게 포함합니다.")
                .font(.caption).foregroundStyle(.secondary)
            Text("발언 시간은 전사한 트랙을 기준으로 추정합니다. 종료 시각이 없는 텍스트 전사는 발화당 8초로 계산합니다.")
                .font(.caption).foregroundStyle(.secondary)
        }
    }

    private func percent(_ value: Double) -> String {
        value.formatted(.percent.precision(.fractionLength(1)))
    }
}
