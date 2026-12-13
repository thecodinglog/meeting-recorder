import AppKit
import SwiftUI

struct TranscriptionQueueView: View {
    @ObservedObject var recorder: Recorder
    @ObservedObject var queue: TranscriptionQueue
    @Environment(\.openWindow) private var openWindow
    @State private var unavailable = false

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
                Text("전체 \(queue.items.count + queue.reviews.count)개")
                Text("대기 \(queue.waitingCount)")
                Text("처리 중 \(queue.isProcessing ? 1 : 0)").foregroundStyle(Theme.blue)
                if !queue.reviews.isEmpty { Text("검토 \(queue.reviews.count)").foregroundStyle(.orange) }
                Text("완료 \(queue.completedCount)")
                Text("실패 \(queue.failedCount)").foregroundStyle(queue.failedCount > 0 ? Color.red : Color.secondary)
                Spacer()
                Button("처리 기록 비우기") { queue.clearFinished() }
                    .disabled(queue.completedCount + queue.failedCount == 0)
                    .help("완료·실패 항목을 목록에서 지웁니다. 원본과 전사 파일은 유지됩니다.")
            }
            .font(.callout.monospacedDigit())
            if let error = queue.persistenceError {
                HStack {
                    Text(error).font(.callout).foregroundStyle(.red).textSelection(.enabled)
                    Button("다시 시도") {
                        Task { await queue.retryPersistence(in: recorder.storage.folders) }
                    }
                }
            } else if queue.isComparing {
                Label("회의를 비교하고 있습니다. 다음 작업은 비교가 끝나면 시작합니다.", systemImage: "arrow.left.arrow.right")
                    .font(.callout).foregroundStyle(.secondary)
            } else if let reason = queue.waitingReason {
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
            if queue.items.isEmpty && queue.reviews.isEmpty {
                ContentUnavailableView("대기 중인 작업이 없습니다", systemImage: "doc.badge.plus",
                                       description: Text("녹음 목록에서 여러 항목을 선택해 전사하거나 회의록을 작성하세요."))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(spacing: 10) {
                        ForEach(queue.reviews, id: \.id) { entry in
                            HStack {
                                VStack(alignment: .leading, spacing: 5) {
                                    Label("검토 필요 · \(entry.source.lastPathComponent)", systemImage: "doc.text.magnifyingglass")
                                        .font(.headline).lineLimit(1)
                                    Text("이전 회의록 요청입니다. 녹음 목록에서 전송할 내용을 다시 확인하세요.")
                                        .font(.caption).foregroundStyle(.secondary)
                                }
                                Spacer()
                                Button("녹음 열기") { openRecording(entry.source) }.disabled(recorder.library.isBusy)
                                Button("목록에서 제외") { queue.removeReview(entry.id) }
                            }.padding(14).card()
                        }
                        ForEach(queue.items) { item in row(item) }
                    }.padding(2)
                }
            }
            Text("다음 실행에서 미완료 전사를 다시 시작합니다. 회의록은 내용을 다시 확인하고 요청할 때만 AI로 전송합니다.")
                .font(.caption).foregroundStyle(.secondary)
        }
        .padding(24)
        .frame(minWidth: 720, minHeight: 440)
        .background(Color(nsColor: .windowBackgroundColor))
        .alert("이 녹음을 찾을 수 없습니다.", isPresented: $unavailable) {
            Button("확인") {}
        } message: {
            Text("저장 위치와 녹음 폴더를 다시 확인하세요.")
        }
    }

    private func openRecording(_ folder: URL) {
        Task {
            await recorder.library.refresh(select: folder)
            guard recorder.library.selected?.folder.path == folder.path else {
                unavailable = true
                return
            }
            openWindow(id: "recordings")
            NotificationCenter.default.post(name: RecordingSidebar.showRecording, object: folder)
            NSApp.activate(ignoringOtherApps: true)
        }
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
                    if item.request.kind == .minutes {
                        Button("내용 확인…") { openRecording(item.source) }
                            .disabled(recorder.library.isBusy)
                            .help("녹음 목록에서 현재 전사와 가림 설정을 확인하고 회의록을 다시 요청하세요.")
                    } else {
                        Button("재시도") { recorder.retryTranscription(item.id) }
                            .disabled(!recorder.canAddTranscriptions || !queue.canRetry(item))
                            .accessibilityLabel("\(item.source.lastPathComponent) \(item.request.kind.title) 재시도")
                    }
                }
                if let output = item.output {
                    let title = item.request.kind == .minutes ? "회의록 열기" : "전사 열기"
                    Button(title) { NSWorkspace.shared.open(output) }
                        .accessibilityLabel("\(item.source.lastPathComponent) \(title)")
                    if item.request.kind == .transcription {
                        Button("회의록 작성…") {
                            openRecording(output.deletingLastPathComponent())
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
                            .help("실행한 프로그램과 그 하위 프로세스의 메모리를 합산한 표본 중 최댓값입니다.")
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
