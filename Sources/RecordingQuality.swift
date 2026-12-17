import SwiftUI

/// 음량계가 계산한 최댓값과 저장 시각을 이용한다. 원음이나 버퍼 목록은 보관하지 않는다.
struct RecordingQuality: Codable, Sendable, Equatable {
    static let fileName = ".recording-quality.json"
    static let limit = 1_024
    enum Kind: String, Codable, Sendable {
        case quiet = "무음"
        case gap = "입력 끊김"
    }
    struct Event: Codable, Sendable, Equatable {
        let kind: Kind
        let microphone: Bool
        let start: Double
        let end: Double
        var label: String { "\(microphone ? "마이크" : "시스템") \(kind.rawValue)" }
    }
    var events: [Event] = []
    var interruptions = 0
    var truncated = false

    func save(in folder: URL) throws {
        try JSONEncoder().encode(self).write(to: folder.appendingPathComponent(Self.fileName), options: .atomic)
    }

    static func read(in folder: URL) throws -> Self? {
        let url = folder.appendingPathComponent(fileName)
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        let value = try JSONDecoder().decode(Self.self, from: RecordingInfo.readMetadata(url))
        guard value.events.count <= limit, value.interruptions >= 0,
              value.events.allSatisfy({ $0.start >= 0 && $0.start < $0.end && $0.end < 1e9 }) else {
            throw CocoaError(.fileReadCorruptFile)
        }
        return value
    }

    func clipped(from start: Double, to end: Double) -> Self {
        let kept = events.compactMap { event -> Event? in
            let a = max(event.start, start), b = min(event.end, end)
            guard a < b else { return nil }
            return Event(kind: event.kind, microphone: event.microphone, start: a - start, end: b - start)
        }
        return Self(events: kept, interruptions: kept.filter { $0.kind == .gap }.count, truncated: truncated)
    }
}

struct RecordingQualityMeter {
    private struct Channel {
        var first: Double?
        var end: Double?
        var quiet: Double?
        var events: [RecordingQuality.Event] = []
        var gaps = 0
        var truncated = false

        mutating func record(_ kind: RecordingQuality.Kind, _ mic: Bool, _ a: Double, _ b: Double) {
            guard b - a >= (kind == .gap ? 0.25 : 5) else { return }
            if kind == .gap { gaps += 1 }
            guard events.count < RecordingQuality.limit else { truncated = true; return }
            events.append(.init(kind: kind, microphone: mic, start: a, end: b))
        }

        mutating func observe(_ mic: Bool, _ start: Double, _ duration: Double, _ silent: Bool) {
            if first == nil { first = start }
            if let end, start - end >= 0.25 {
                if let quiet { record(.quiet, mic, quiet, end) }
                quiet = nil
                record(.gap, mic, end, start)
            }
            if silent {
                if quiet == nil { quiet = start }
            } else if let quiet {
                record(.quiet, mic, quiet, start)
                self.quiet = nil
            }
            end = max(end ?? start, start + duration)
        }

        mutating func finish(_ mic: Bool, from origin: Double, until last: Double) {
            guard let first, let end else { record(.gap, mic, origin, last); return }
            if let quiet { record(.quiet, mic, quiet, end) }
            // 장치별 시작과 종료 지연은 짧은 정상 편차를 허용한다.
            if first - origin >= 1 { record(.gap, mic, origin, first) }
            if last - end >= 1 { record(.gap, mic, end, last) }
        }
    }
    private var system = Channel()
    private var mic = Channel()

    mutating func observe(microphone: Bool, start: Double, duration: Double, level: Float, muted: Bool) {
        guard start.isFinite, duration.isFinite, duration > 0 else { return }
        if microphone { mic.observe(true, start, duration, !muted && level == 0) }
        else { system.observe(false, start, duration, !muted && level == 0) }
    }

    func report(withMicrophone: Bool) -> RecordingQuality {
        guard let origin = [system.first, mic.first].compactMap({ $0 }).min(),
              let last = [system.end, mic.end].compactMap({ $0 }).max() else { return RecordingQuality() }
        var system = system, mic = mic
        system.finish(false, from: origin, until: last)
        if withMicrophone { mic.finish(true, from: origin, until: last) }
        let events = (system.events + mic.events).sorted { $0.start < $1.start }
        let trimmed = events.prefix(RecordingQuality.limit).map {
            RecordingQuality.Event(kind: $0.kind, microphone: $0.microphone,
                                   start: $0.start - origin, end: $0.end - origin)
        }
        return RecordingQuality(events: trimmed, interruptions: system.gaps + mic.gaps,
                                truncated: system.truncated || mic.truncated || trimmed.count < events.count)
    }
}

struct RecordingQualityView: View {
    @ObservedObject var library: RecordingLibrary
    let report: RecordingQuality
    @State private var expanded = false
    var body: some View {
        DisclosureGroup(isExpanded: $expanded) {
            if expanded {
                VStack(alignment: .leading, spacing: 8) {
                    Text("5초 이상 조용한 구간과 입력 시각이 0.25초 이상 벌어진 구간입니다. 선택하면 2초 전부터 들을 수 있습니다.")
                        .font(.caption).foregroundStyle(.secondary)
                    if report.truncated { Text("일부 구간만 표시합니다.").font(.caption) }
                    if !report.events.isEmpty {
                        ScrollView {
                            LazyVStack(spacing: 6) {
                                ForEach(report.events.indices, id: \.self) { i in
                                    let event = report.events[i]
                                    Button {
                                        library.playDiagnostic(at: event.start)
                                    } label: {
                                        HStack {
                                            Text(event.label)
                                            Spacer()
                                            Text("\(RecordingLibrary.time(event.start)) – \(RecordingLibrary.time(event.end))")
                                                .monospacedDigit()
                                            Image(systemName: "play.circle")
                                        }.contentShape(Rectangle())
                                    }.buttonStyle(.plain).padding(.vertical, 4)
                                }
                            }
                        }.frame(height: min(170, CGFloat(report.events.count) * 34))
                    }
                }.padding(.top, 8)
            }
        } label: {
            HStack {
                Label("녹음 품질", systemImage: "waveform.path.ecg").font(.headline)
                Spacer()
                Text("입력 끊김 \(report.interruptions)회 · 무음 \(report.events.filter { $0.kind == .quiet }.count)곳")
                    .font(.callout).foregroundStyle(.secondary)
            }
        }.padding(16).card().disabled(library.isBusy || library.isLoading)
    }
}
