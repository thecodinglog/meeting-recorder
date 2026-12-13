import AppKit
import SwiftUI

struct TranscriptionQueueView: View {
    @ObservedObject var recorder: Recorder
    @ObservedObject var queue: TranscriptionQueue
    @Environment(\.openWindow) private var openWindow

    init(recorder: Recorder) {
        self.recorder = recorder
        queue = recorder.transcriptionQueue
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                VStack(alignment: .leading, spacing: 5) {
                    Label("작업 큐", systemImage: "list.bullet.rectangle").font(.title2.bold())
                    Text("녹음별 전사와 회의록 작성을 순서대로 처리합니다.")
                        .font(.callout).foregroundStyle(.secondary)
                }
                Spacer()
                Button { recorder.chooseAndTranscribe() } label: {
                    Label("파일·폴더 추가…", systemImage: "plus")
                }
                .buttonStyle(.borderedProminent)
                .disabled(!recorder.canAddTranscriptions || !Transcriber.isAvailable)
            }
            HStack(spacing: 14) {
                Text("전체 \(queue.items.count)개")
                Text("대기 \(queue.waitingCount)")
                Text("처리 중 \(queue.current == nil ? 0 : 1)").foregroundStyle(Theme.blue)
                Text("완료 \(queue.completedCount)")
                Text("실패 \(queue.failedCount)").foregroundStyle(queue.failedCount > 0 ? Color.red : Color.secondary)
                Spacer()
                Button("처리 기록 비우기") { queue.clearFinished() }
                    .disabled(queue.completedCount + queue.failedCount == 0)
                    .help("완료·실패 항목을 목록에서 지웁니다. 원본과 전사 파일은 유지됩니다.")
            }
            .font(.callout.monospacedDigit())
            if let reason = queue.waitingReason {
                HStack {
                    Label(reason, systemImage: "pause.circle").font(.callout).foregroundStyle(.secondary)
                    if queue.hold == .battery {
                        Button("지금 시작") { queue.startOnBattery() }
                            .help("맨 앞의 자동 전사 한 건을 배터리로 시작합니다.")
                    }
                }
            } else if !Transcriber.isAvailable {
                Text("파일을 추가하려면 whisper-cli와 전사 모델을 설치하세요. 도움말에서 구성 요소 상태를 확인할 수 있습니다.")
                    .font(.callout).foregroundStyle(.secondary)
            } else if !recorder.canAddTranscriptions {
                Text("현재 새 작업을 추가할 수 없습니다.")
                    .font(.callout).foregroundStyle(.secondary)
            }
            if queue.items.isEmpty {
                ContentUnavailableView("대기 중인 작업이 없습니다", systemImage: "doc.badge.plus",
                                       description: Text("녹음 목록에서 여러 항목을 선택해 전사하거나 회의록을 작성하세요."))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(spacing: 10) {
                        ForEach(queue.items) { item in row(item) }
                    }.padding(2)
                }
            }
            Text("가져온 오디오와 전사는 앱 저장 폴더에 보관하며 녹음 목록에서 회의록을 작성할 수 있습니다. 큐 기록은 앱을 종료할 때까지 유지됩니다.")
                .font(.caption).foregroundStyle(.secondary)
        }
        .padding(24)
        .frame(minWidth: 720, minHeight: 440)
        .background(Color(nsColor: .windowBackgroundColor))
    }

    private func row(_ item: TranscriptionQueue.Item) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .top, spacing: 12) {
                if item.status == .transcribing {
                    ProgressView().controlSize(.small).padding(.top, 3)
                } else {
                    Image(systemName: symbol(item.status)).foregroundStyle(tint(item.status)).padding(.top, 3)
                }
                VStack(alignment: .leading, spacing: 4) {
                    Text("\(item.request.kind.title) · \(item.source.lastPathComponent)").font(.headline).lineLimit(2)
                    if item.request.kind == .transcription, item.request.isFolder {
                        Text("전사 트랙 · \(item.request.track.rawValue)").font(.caption)
                    }
                    Text(item.source.deletingLastPathComponent().path)
                        .font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                        .help(item.source.path)
                }
                Spacer(minLength: 8)
                Text(item.status.rawValue).font(.callout.bold()).foregroundStyle(tint(item.status))
                if item.status == .waiting {
                    Button("대기 취소") { queue.removeWaiting(item.id) }
                        .accessibilityLabel("\(item.source.lastPathComponent) 대기 취소")
                }
                if item.status == .transcribing {
                    Button(item.request.kind == .minutes ? "작성 취소" : "전사 취소") { queue.cancelCurrent(item.id) }
                }
                if item.status == .failed {
                    Button("재시도") { recorder.retryTranscription(item.id) }
                        .disabled(!recorder.canAddTranscriptions || !queue.canRetry(item))
                        .accessibilityLabel("\(item.source.lastPathComponent) \(item.request.kind.title) 재시도")
                }
                if let output = item.output {
                    let title = item.request.kind == .minutes ? "회의록 열기" : "전사 열기"
                    Button(title) { NSWorkspace.shared.open(output) }
                        .accessibilityLabel("\(item.source.lastPathComponent) \(title)")
                    if item.request.kind == .transcription {
                        Button("회의록 작성…") {
                            Task {
                                let folder = output.deletingLastPathComponent()
                                await recorder.library.refresh(select: folder)
                                openWindow(id: "recordings")
                                NotificationCenter.default.post(name: RecordingSidebar.showRecording, object: folder)
                                NSApp.activate(ignoringOtherApps: true)
                            }
                        }.disabled(recorder.library.isBusy)
                    }
                }
            }
            if item.status == .transcribing, !queue.progress.isEmpty {
                Text(queue.progress).font(.caption).foregroundStyle(.secondary)
            }
            if let elapsed = item.elapsed {
                HStack {
                    Text(String(format: "처리 시간 %.1f초", elapsed))
                    if item.peakBytes > 0 {
                        Text(String(format: "외부 작업 최대 메모리 %.1f MiB", Double(item.peakBytes) / 1_048_576))
                            .help("약 0.25초마다 측정한 개별 외부 프로세스의 최댓값입니다.")
                    }
                }.font(.caption.monospacedDigit()).foregroundStyle(.secondary)
            }
            if let error = item.error {
                Text(error).font(.callout).foregroundStyle(.red).textSelection(.enabled)
                if let diagnostics = item.diagnostics {
                    Button("진단 기록 열기") { NSWorkspace.shared.open(diagnostics) }
                }
            }
        }
        .padding(14).card()
    }

    private func tint(_ status: TranscriptionQueue.Status) -> Color {
        switch status {
        case .waiting: .secondary
        case .transcribing: Theme.blue
        case .completed: .green
        case .failed: .red
        }
    }

    private func symbol(_ status: TranscriptionQueue.Status) -> String {
        switch status {
        case .waiting: "clock"
        case .transcribing: "waveform"
        case .completed: "checkmark.circle.fill"
        case .failed: "exclamationmark.triangle.fill"
        }
    }
}
