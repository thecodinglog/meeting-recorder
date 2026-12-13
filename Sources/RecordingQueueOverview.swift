import Combine
import SwiftUI

/// 큐 항목이 바뀔 때만 폴더별 상태를 갱신한다. 진행 단계 문자열은 실행 중인 행만 구독한다.
@MainActor
final class RecordingQueueOverview: ObservableObject {
    struct Job: Equatable {
        let id: UUID
        let kind: TranscriptionQueue.Kind
        let status: TranscriptionQueue.Status
    }
    struct Jobs: Equatable {
        var transcript: Job?
        var minutes: Job?
        var pending: Bool { transcript?.status.isPending == true || minutes?.status.isPending == true }
    }
    @Published private(set) var folders: [URL: Jobs] = [:]
    private var subscription: AnyCancellable?

    init(queue: TranscriptionQueue?) {
        guard let queue else { return }
        subscription = queue.$items.combineLatest(queue.$processingFolder)
            .sink { [weak self] items, processing in
                guard let self else { return }
                let updated = Self.index(items, processing: processing)
                if self.folders != updated { self.folders = updated }
            }
    }

    static func index(_ items: [TranscriptionQueue.Item], processing: URL?) -> [URL: Jobs] {
        var result: [URL: Jobs] = [:]
        for item in items {
            let active = item.status == .transcribing ? processing : nil
            let folder = active ?? item.destination ?? item.output?.deletingLastPathComponent()
                ?? (item.request.isFolder ? item.source : item.source.deletingLastPathComponent())
            let job = Job(id: item.id, kind: item.request.kind, status: item.status)
            // 재시도한 최신 작업이 이전 실패를 대체한다. 같은 폴더의 진행 중인 작업은 우선 표시한다.
            let key: WritableKeyPath<Jobs, Job?> = job.kind == .transcription ? \.transcript : \.minutes
            guard result[folder]?[keyPath: key]?.status != .transcribing else { continue }
            result[folder, default: Jobs()][keyPath: key] = job
        }
        return result
    }
}

struct RecordingJobLabel: View {
    let job: RecordingQueueOverview.Job
    let queue: TranscriptionQueue

    private var title: String { job.kind == .transcription ? "전사" : "회의록" }
    private var symbol: String {
        switch job.status {
        case .waiting: "clock"
        case .transcribing: "waveform"
        case .completed: "checkmark.circle"
        case .failed: "exclamationmark.triangle"
        }
    }
    private var tint: Color {
        switch job.status {
        case .waiting, .completed: .secondary
        case .transcribing: Theme.blue
        case .failed: .red
        }
    }

    var body: some View {
        Group {
            if job.status == .transcribing {
                ActiveRecordingJob(queue: queue, title: title, symbol: symbol)
            } else {
                Label("\(title) \(job.status.rawValue)", systemImage: symbol)
            }
        }
        .font(.caption.monospacedDigit()).foregroundStyle(tint).lineLimit(1)
    }
}

private struct ActiveRecordingJob: View {
    @ObservedObject var queue: TranscriptionQueue
    let title: String
    let symbol: String

    var body: some View {
        let phase = queue.progress.isEmpty ? "\(title) 처리 중" : queue.progress
        let message = phase.hasPrefix(title) ? phase : "\(title) · \(phase)"
        Label(message, systemImage: symbol).truncationMode(.middle).help(message)
    }
}
