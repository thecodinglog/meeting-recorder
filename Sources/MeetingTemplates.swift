import SwiftUI

struct MeetingTemplate: Identifiable, Codable, Equatable {
    let id: String
    var name: String
    var instructions: String
}

struct MeetingTemplates {
    static let general = MeetingTemplate(id: "general", name: "일반 회의",
        instructions: "개요, 참석자, 핵심 요약, 주요 논의와 추가로 확인할 내용을 정리하세요.")
    private static let presets: [MeetingTemplate] = [
        general,
        .init(id: "weekly", name: "주간 회의", instructions: "업무별로 이번 주 진행 현황, 문제점과 지원 요청, 다음 주 계획을 정리하세요."),
        .init(id: "customer", name: "고객 미팅", instructions: "고객의 요구사항·불편, 제안한 대응 방안과 아직 합의되지 않은 쟁점을 구분하세요."),
        .init(id: "phone", name: "전화 통화", instructions: "통화 목적, 상대방의 요청, 서로 확인한 약속과 다음 연락 일정을 간결하게 정리하세요."),
        .init(id: "interview", name: "면접", instructions: "질문과 답변을 순서대로 짝짓고 답변에 나온 구체적 사례와 추가 확인 사항을 정리하세요."),
        .init(id: "lecture", name: "강의", instructions: "학습 목표, 핵심 개념과 설명, 예시, 복습할 항목을 주제별로 정리하세요.")
    ]
    private static let key = "minutes.customTemplates"
    private var custom: [MeetingTemplate]
    var all: [MeetingTemplate] { Self.presets + custom }

    init(preferences: UserDefaults) {
        custom = preferences.data(forKey: Self.key).flatMap {
            try? JSONDecoder().decode([MeetingTemplate].self, from: $0)
        } ?? []
    }

    func template(for id: String) -> MeetingTemplate { all.first { $0.id == id } ?? Self.general }
    func canEdit(_ template: MeetingTemplate) -> Bool { custom.contains { $0.id == template.id } }

    mutating func save(_ draft: MeetingTemplate, preferences: UserDefaults) throws {
        var template = draft
        template.name = draft.name.trimmingCharacters(in: .whitespacesAndNewlines)
        template.instructions = draft.instructions.trimmingCharacters(in: .whitespacesAndNewlines)
        guard (1...50).contains(template.name.count), (1...3_000).contains(template.instructions.count) else {
            throw RecordingError.invalid("이름은 1~50자, 작성 지침은 1~3,000자로 입력하세요.")
        }
        guard !Self.presets.contains(where: { $0.id == draft.id }),
              !all.contains(where: { $0.id != draft.id && $0.name.localizedCaseInsensitiveCompare(template.name) == .orderedSame }) else {
            throw RecordingError.invalid("다른 템플릿 이름을 입력하세요.")
        }
        var updated = custom
        if let index = custom.firstIndex(where: { $0.id == draft.id }) { updated[index] = template }
        else { updated.append(template) }
        try persist(updated, preferences: preferences)
    }

    mutating func remove(_ template: MeetingTemplate, preferences: UserDefaults) throws {
        guard canEdit(template) else { throw RecordingError.invalid("직접 만든 템플릿을 선택하세요.") }
        try persist(custom.filter { $0.id != template.id }, preferences: preferences)
    }

    private mutating func persist(_ updated: [MeetingTemplate], preferences: UserDefaults) throws {
        preferences.set(try JSONEncoder().encode(updated), forKey: Self.key)
        custom = updated
    }
}

struct MeetingTemplatePicker: View {
    @ObservedObject var notes: MeetingNotesModel
    @State private var draft: MeetingTemplate?
    @State private var deleting = false
    @State private var error: String?

    var body: some View {
        let selected = notes.templates.template(for: notes.templateID)
        HStack {
            Picker("회의록 템플릿", selection: $notes.templateID) {
                ForEach(notes.templates.all) { template in Text(template.name).tag(template.id) }
            }.pickerStyle(.menu)
            Button("새 템플릿…") {
                draft = MeetingTemplate(id: UUID().uuidString, name: "", instructions: selected.instructions)
            }
            if notes.templates.canEdit(selected) {
                Button("수정…") { draft = selected }
                Button("삭제", role: .destructive) { deleting = true }
            }
        }
        .sheet(item: $draft) { MeetingTemplateEditor(notes: notes, draft: $0) }
        .confirmationDialog("‘\(selected.name)’ 템플릿을 삭제할까요?", isPresented: $deleting, titleVisibility: .visible) {
            Button("삭제", role: .destructive) {
                do { try notes.removeTemplate(selected) }
                catch { self.error = error.localizedDescription }
            }
        }
        Text(selected.instructions).font(.caption).foregroundStyle(.secondary).lineLimit(3)
        if let error { Text(error).font(.caption).foregroundStyle(.red) }
    }
}

private struct MeetingTemplateEditor: View {
    @ObservedObject var notes: MeetingNotesModel
    @State var draft: MeetingTemplate
    @State private var error: String?
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("회의록 템플릿").font(.title2.bold())
            TextField("템플릿 이름", text: $draft.name).textFieldStyle(.roundedBorder)
            Text("작성 지침").font(.headline)
            TextEditor(text: $draft.instructions)
                .frame(height: 160).padding(6)
                .overlay(RoundedRectangle(cornerRadius: 6).stroke(.quaternary))
            Text("모든 회의록에는 결정 사항과 후속 할 일도 포함됩니다.").foregroundStyle(.secondary)
            if let error { Text(error).foregroundStyle(.red) }
            HStack {
                Spacer()
                Button("취소") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("저장") {
                    do { try notes.saveTemplate(draft); dismiss() }
                    catch { self.error = error.localizedDescription }
                }.keyboardShortcut(.defaultAction)
            }
        }.padding(24).frame(width: 480)
    }
}
