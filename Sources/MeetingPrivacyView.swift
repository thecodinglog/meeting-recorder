import SwiftUI

struct MeetingPrivacyControls: View {
    @Binding var rules: MeetingPrivacy
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 16) {
                Toggle("전화번호", isOn: $rules.phone)
                Toggle("이메일", isOn: $rules.email)
                Toggle("참석자 이름", isOn: $rules.participants)
                Toggle("고객사명", isOn: $rules.customers)
                Toggle("금액", isOn: $rules.amounts)
            }.toggleStyle(.checkbox)
            if rules.participants {
                TextField("화자 정보에 없는 참석자 이름 · 쉼표로 구분", text: $rules.names)
            }
            if rules.customers {
                TextField("가릴 고객사명 직접 입력 · 쉼표로 구분", text: $rules.companies)
            }
            TextField("그 밖에 가릴 표현 · 쉼표로 구분", text: $rules.terms)
            Text("화자 이름과 입력한 표현, 숫자·이메일 형식을 이 Mac에서 찾습니다. 누락된 표현은 위에 추가한 뒤 다시 확인하세요.")
                .font(.caption).foregroundStyle(.secondary)
        }.textFieldStyle(.roundedBorder)
    }
}

/// 긴 문서의 전체 레이아웃을 한 번에 계산하지 않는다.
struct MeetingPreviewPages: View {
    let pages: [String]
    @State private var page = 0

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if pages.count > 1 {
                HStack {
                    Button("이전 쪽") { page -= 1 }.disabled(page == 0)
                    Text("\(page + 1) / \(pages.count)").monospacedDigit()
                    Button("다음 쪽") { page += 1 }.disabled(page + 1 >= pages.count)
                }
            }
            ScrollView {
                Text(verbatim: pages.indices.contains(page) ? pages[page] : "")
                    .textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading).padding(12)
            }
            .id(page)
            .background(.background, in: RoundedRectangle(cornerRadius: 8))
            .frame(minHeight: 160, maxHeight: .infinity)
        }
    }
}

struct MeetingMinutesButton: View {
    @ObservedObject var recorder: Recorder
    @ObservedObject var notes: MeetingNotesModel
    let recordings: [SavedRecording]
    let track: TranscriptionTrack
    let maxSpeakers: Int
    @Environment(\.openWindow) private var openWindow
    @State private var batch: Batch?
    @State private var warning = false
    @State private var error: String?

    private struct Batch: Identifiable {
        let id = UUID()
        let recordings: [SavedRecording]
    }

    private var missing: [SavedRecording] {
        recordings.filter { $0.transcriptOutdated || recorder.library.transcriptByFolder[$0.folder] == nil }
    }

    private var captureCount: Int {
        recordings.reduce(0) { $0 + notes.suggestedCaptures(in: $1.folder).count }
    }

    var body: some View {
        let needsTranscript = notes.privacy.enabled && !missing.isEmpty
        let title = needsTranscript ? "미리보기용 전사 시작" : notes.privacy.enabled ? "전송 내용 미리보기…" : "원문으로 회의록 작성…"
        Button(title) {
            if !notes.privacy.enabled { warning = true; return }
            if needsTranscript {
                recorder.transcribe(missing.map(\.folder), track: track, maxSpeakers: maxSpeakers == 0 ? nil : maxSpeakers)
                return
            }
            do {
                if recordings.contains(where: { $0.folder == notes.folder }) { try notes.persistProfileChanges() }
                error = nil
                batch = Batch(recordings: recordings)
            } catch { self.error = error.localizedDescription }
        }
        .buttonStyle(.borderedProminent)
        .disabled(!recorder.canAddTranscriptions || recorder.library.isBusy || recordings.isEmpty ||
                  recordings.contains { recorder.hasPendingWork(in: $0.folder) } ||
                  (!notes.privacy.enabled && notes.selectedStatus?.ready != true) ||
                  (!missing.isEmpty && !Transcriber.isAvailable))
        .sheet(item: $batch) { batch in
            MeetingReviewSheet(recorder: recorder, notes: notes, recordings: batch.recordings)
        }
        .confirmationDialog("가림 없이 원문을 \(notes.provider.title)에 전송할까요?", isPresented: $warning, titleVisibility: .visible) {
            Button("원문으로 작성") {
                recorder.generateMinutes(recordings, track: track, maxSpeakers: maxSpeakers == 0 ? nil : maxSpeakers)
                notes.includeBookmarks = false
                notes.privacy.enabled = true
                if recordings.count > 1, recorder.isTranscribing { openWindow(id: "transcriptions") }
            }
            Button("취소", role: .cancel) {}
        } message: {
            Text("녹음 \(recordings.count)개의 제목, 전사, 화자 정보와 작성 요청\(warning && captureCount > 0 ? ", 화면 캡처 \(captureCount)장" : "")을 전송합니다. 전사가 없으면 먼저 전사합니다.")
        }
        if let error { Text(error).foregroundStyle(.red).font(.caption) }
    }
}

struct MeetingReviewSheet: View {
    @ObservedObject var recorder: Recorder
    @ObservedObject var notes: MeetingNotesModel
    let recordings: [SavedRecording]
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openWindow) private var openWindow
    @State private var index = 0
    @State private var rules = MeetingPrivacy()
    @State private var captures: [MeetingCapture] = []
    @State private var chosen = Set<UUID>()
    @State private var captureFolder: URL?
    @State private var reviewed: [URL: MeetingMinutesRequest] = [:]
    @State private var ready: MeetingMinutesRequest?
    @State private var pages: [String] = []
    @State private var revision = UUID()
    @State private var loading = true
    @State private var error: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("전송 내용 미리보기").font(.title2.bold())
                Spacer()
                Text("\(notes.provider.title) · 녹음 \(index + 1) / \(recordings.count)").foregroundStyle(.secondary)
            }
            MeetingPrivacyControls(rules: $rules)
            if !captures.isEmpty, captureFolder == recordings[index].folder {
                MeetingCapturePicker(folder: recordings[index].folder, captures: captures, selection: $chosen).disabled(loading)
            }
            if !pages.isEmpty {
                MeetingPreviewPages(pages: pages).id(revision)
            } else {
                VStack {
                    if loading { ProgressView("전송할 사본을 준비하고 있습니다…") }
                    else { Text("설정을 적용하려면 미리보기를 갱신하세요.").foregroundStyle(.secondary) }
                }.frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            if let error { Text(error).font(.callout).foregroundStyle(.red) }
            Text("확인한 사본으로 회의록을 작성합니다. 긴 전사는 여러 번 나누어 보내며 부분 요약을 다시 전달합니다. 원본 전사는 그대로 유지됩니다.")
                .font(.caption).foregroundStyle(.secondary)
            if notes.selectedStatus?.ready != true { Text("전송하려면 선택한 AI의 연결 상태를 확인하세요.").foregroundStyle(.orange).font(.caption) }
            HStack {
                Button("취소") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("미리보기 갱신") { refresh() }.disabled(loading)
                Spacer()
                if index > 0 {
                    Button("이전 녹음") { index -= 1; refresh() }.disabled(loading)
                }
                let last = index == recordings.count - 1
                Button(last ? "확인한 사본으로 회의록 작성" : "확인 후 다음 녹음") {
                    guard let ready, ready.review?.rules == rules, Set(ready.captures) == chosen else { return }
                    reviewed[recordings[index].folder] = ready
                    if !last { index += 1; refresh(); return }
                    guard reviewed.count == recordings.count else { return }
                    recorder.generateMinutes(recordings, reviewed: reviewed)
                    notes.includeBookmarks = false
                    dismiss()
                    if recordings.count > 1, recorder.isTranscribing { openWindow(id: "transcriptions") }
                }.buttonStyle(.borderedProminent)
                    .disabled(loading || ready?.review?.rules != rules || !recorder.canAddTranscriptions ||
                              (last && notes.selectedStatus?.ready != true))
            }
        }
        .padding(22).frame(minWidth: 700, idealWidth: 780, minHeight: captures.isEmpty ? 560 : 680, idealHeight: captures.isEmpty ? 650 : 780)
        .onChange(of: rules) { _, _ in
            pages = []
            ready = nil
            error = nil
        }
        .onChange(of: chosen) { _, updated in
            guard let ready, Set(ready.captures) != updated else { return }
            pages = []
            self.ready = nil
            error = nil
        }
        .task(id: revision) { await load() }
    }

    private func refresh() {
        loading = true
        ready = nil
        error = nil
        pages = []
        revision = UUID()
    }

    private func load() async {
        let recording = recordings[index], options = rules
        if captureFolder != recording.folder {
            captures = (try? MeetingCaptures.read(in: recording.folder)) ?? []
            chosen = Set(notes.suggestedCaptures(in: recording.folder))
            captureFolder = recording.folder
        }
        let selection = chosen
        let request = MeetingMinutesRequest(title: recording.title, provider: notes.provider, model: notes.model,
                                            extraRequest: notes.minutesRequest(in: recording.folder),
                                            captures: captures.map(\.id).filter(selection.contains))
        do {
            let result = try await MeetingReview.prepare(request, in: recording.folder, rules: options)
            let preview = await result.payload.previewPages()
            try Task.checkCancellation()
            if rules == options, chosen == selection {
                ready = result.request
                pages = preview
            }
        } catch is CancellationError { return }
        catch { self.error = error.localizedDescription }
        loading = false
    }
}
