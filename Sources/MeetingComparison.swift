import AppKit
import SwiftUI

/// 두 회의록의 가린 사본을 메모리에 잠시 보관한다. 미리보기 확인 후 이 문자열만 전송한다.
struct MeetingComparison {
    let content: String
    let pages: [String]
    let folders: [URL]
    let warnings: [String]
    private let privacy: MeetingPrivacyStatus

    static func prepare(previous: SavedRecording, current: SavedRecording, rules: MeetingPrivacy) async throws -> Self {
        let project = try MeetingProject.load(in: previous.folder)
        guard previous.id != current.id, !project.isEmpty, try MeetingProject.load(in: current.folder) == project,
              !previous.transcriptOutdated, !current.transcriptOutdated else {
            throw RecordingError.invalid("같은 프로젝트에 속한 서로 다른 두 회의록을 선택하세요.")
        }
        guard previous.createdAt <= current.createdAt else { throw RecordingError.invalid("이전 회의와 이번 회의의 순서를 확인하세요.") }
        var profiles: [SpeakerProfile] = []
        var texts: [String] = []
        var warnings: [String] = []
        for (label, recording) in [("이전 회의", previous), ("이번 회의", current)] {
            if let warning = await MeetingMinutesFreshness.check(recording).warning {
                warnings.append("\(label) · \(warning)")
            }
            try Task.checkCancellation()
            let folder = recording.folder
            let document = try RecordingInfo.readMetadata(folder.appendingPathComponent(MeetingDocuments.minutesName))
            guard let minutes = String(data: document, encoding: .utf8),
                  !minutes.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw RecordingError.invalid("회의록 파일 내용을 확인하세요.")
            }
            let savedProfiles = folder.appendingPathComponent(MeetingDocuments.speakersName)
            if FileManager.default.fileExists(atPath: savedProfiles.path) {
                let data = try RecordingInfo.readMetadata(savedProfiles)
                profiles += try JSONDecoder().decode(MeetingDocuments.SpeakerAssignments.self, from: data).profiles
            }
            let state = try MeetingTaskState.load(in: folder)
            let completed = MeetingSummary(minutes).tasks.filter { state.completed.contains($0.id) }.map(\.title)
            let status = completed.isEmpty ? "" : "\n앱에서 완료 표시한 작업\n" + completed.joined(separator: "\n")
            let date = recording.createdAt.formatted(.dateTime.year().month().day().hour().minute().locale(Locale(identifier: "ko_KR")))
            texts.append("\(recording.title) · \(date)\n\(minutes)\(status)")
        }
        let redactor = try MeetingRedactor(rules, profiles: profiles)
        let masked = try texts.map(redactor.apply)
        let content = "이전 회의\n\(masked[0])\n\n이번 회의\n\(masked[1])"
        guard content.utf8.count <= 96 * 1_024 else {
            throw RecordingError.invalid("두 회의록의 합계가 96 KiB를 넘습니다. 더 짧은 회의록을 선택하세요.")
        }
        return Self(content: content, pages: MeetingLLM.chunks(content, limit: 6_000),
                    folders: [previous.folder, current.folder], warnings: warnings,
                    privacy: masked == texts ? .reviewed : .masked)
    }

    var prompt: String {
        """
        같은 프로젝트의 두 회의록을 바탕으로 변화만 정리하세요. 다음 네 제목을 순서대로 사용하세요.
        1. 완료된 사항
        2. 진행 중인 사항
        3. 변경된 결정
        4. 다음 회의에서 확인할 사항
        근거가 있는 항목에 이전 회의 또는 이번 회의를 표시하고 회의록에 근거 시각이 있으면 그대로 붙이세요.
        변경된 결정은 기존 내용과 바뀐 내용을 함께 쓰세요. 완료 표시는 사용자가 앱에서 체크한 상태입니다.
        이번 회의에 언급이 없는 항목의 상태는 확인할 사항으로 남기세요. 회의별 익명 표기만으로 동일인을 추정하지 마세요.
        <meeting_data>
        \(content)
        </meeting_data>
        """
    }

    func run(provider: MeetingLLMProvider, model: String) async throws -> String {
        let status = await MeetingLLM.status(provider)
        try Task.checkCancellation()
        guard status.ready, let executable = status.executable else { throw RecordingError.invalid(status.detail) }
        let log = MeetingTransmissionLog(folders: folders, provider: provider, model: model, privacy: privacy)
        return try await log.track(.comparison) {
            try await MeetingLLM.request(prompt, provider: provider, model: model, executable: executable)
        }
    }
}

struct MeetingComparisonView: View {
    @ObservedObject var recorder: Recorder
    @ObservedObject var notes: MeetingNotesModel
    let recordings: [SavedRecording]
    @Environment(\.dismiss) private var dismiss
    @State private var previous: URL?
    @State private var current: URL?
    @State private var rules = MeetingPrivacy()
    @State private var preview: MeetingComparison?
    @State private var result: String?
    @State private var error: String?
    @State private var work: Task<Void, Never>?
    @State private var copied = false
    @State private var confirmStale = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("이전 회의와 비교").font(.title2.bold())
                Spacer()
                Text(notes.provider.title).foregroundStyle(.secondary)
            }
            if let result {
                ScrollView {
                    Text(verbatim: result).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                }
                HStack {
                    Text("창을 닫으면 비교 결과가 사라집니다.").font(.caption).foregroundStyle(.secondary)
                    Spacer()
                    Button(copied ? "복사됨" : "결과 복사") {
                        NSPasteboard.general.clearContents()
                        copied = NSPasteboard.general.setString(result, forType: .string)
                    }
                    Button("닫기") { dismiss() }.keyboardShortcut(.cancelAction)
                }
            } else {
                Group {
                    picker("이전 회의", selection: $previous, excluding: current)
                    picker("이번 회의", selection: $current, excluding: previous)
                    MeetingPrivacyControls(rules: $rules)
                }.disabled(work != nil)
                if let preview {
                    if !preview.warnings.isEmpty {
                        Label(preview.warnings.joined(separator: "\n"), systemImage: "exclamationmark.triangle")
                            .font(.callout).foregroundStyle(.orange)
                        Text("이전 이름이 남아 있으면 가릴 표현에 추가한 뒤 미리보기를 다시 확인하세요.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    MeetingPreviewPages(pages: preview.pages)
                } else {
                    Text("회의 제목과 날짜, 저장된 회의록, 앱에서 완료 표시한 작업을 먼저 확인합니다. 전사를 수정했다면 두 회의록을 최신 상태로 갱신하세요.")
                        .foregroundStyle(.secondary).frame(maxWidth: .infinity, maxHeight: .infinity)
                }
                if let error { Text(error).foregroundStyle(.red).font(.callout) }
                HStack {
                    if work != nil {
                        ProgressView().controlSize(.small)
                        Button("취소") { work?.cancel() }
                    } else {
                        Button("닫기") { dismiss() }.keyboardShortcut(.cancelAction)
                    }
                    Spacer()
                    Button("전송 내용 미리보기") { prepare() }
                        .disabled(work != nil || previous == nil || current == nil)
                    Button("확인한 사본으로 비교") {
                        if preview?.warnings.isEmpty == true { compare() } else { confirmStale = true }
                    }.buttonStyle(.borderedProminent)
                        .disabled(work != nil || preview == nil || !recorder.canAddTranscriptions)
                }
            }
        }
        .padding(22).frame(minWidth: 700, idealWidth: 780, minHeight: 580, idealHeight: 660)
        .interactiveDismissDisabled(work != nil)
        .alert("저장된 회의록으로 비교할까요?", isPresented: $confirmStale) {
            Button("취소", role: .cancel) {}
            Button("확인한 사본으로 비교") { compare() }
        } message: {
            Text(preview?.warnings.joined(separator: "\n") ?? "")
        }
        .onChange(of: previous) { clear() }
        .onChange(of: current) { clear() }
        .onChange(of: rules) { clear() }
        .onChange(of: recordings) { clear() }
        .onDisappear { work?.cancel() }
    }

    private func picker(_ label: String, selection: Binding<URL?>, excluding: URL?) -> some View {
        Picker(label, selection: selection) {
            Text("회의록 선택").tag(nil as URL?)
            ForEach(recordings) { item in
                Text("\(item.createdAt.formatted(date: .abbreviated, time: .shortened)) · \(item.title)")
                    .tag(Optional(item.folder)).disabled(item.folder == excluding)
            }
        }
    }

    private func clear() {
        work?.cancel()
        preview = nil
        confirmStale = false
        error = nil
    }

    private func prepare() {
        guard work == nil,
              let older = recordings.first(where: { $0.id == previous }),
              let newer = recordings.first(where: { $0.id == current }) else { return }
        error = nil
        preview = nil
        work = Task {
            defer { work = nil }
            do {
                if notes.folder == older.folder || notes.folder == newer.folder { try notes.persistProfileChanges() }
                let data = try await MeetingComparison.prepare(previous: older, current: newer, rules: rules)
                try Task.checkCancellation()
                preview = data
            } catch {
                if !Task.isCancelled { self.error = error.localizedDescription }
            }
        }
    }

    private func compare() {
        guard work == nil, let preview else { return }
        let queue = recorder.transcriptionQueue
        guard queue.beginComparison(in: Set(preview.folders)) else {
            error = "작업 큐가 비고 녹음 저장과 자원 대기가 끝나면 다시 시도하세요."
            return
        }
        error = nil
        let provider = notes.provider, model = notes.model
        let action = Task {
            defer { work = nil; queue.endComparison() }
            do {
                let text = try await preview.run(provider: provider, model: model)
                try Task.checkCancellation()
                result = text
            } catch {
                if !Task.isCancelled { self.error = error.localizedDescription }
            }
        }
        queue.cancelComparison = { action.cancel() }
        work = action
    }
}
