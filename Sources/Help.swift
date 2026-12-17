import AppKit
import AVFoundation
import SwiftUI

/// 도움말 창: 왼쪽 목차, 오른쪽 내용
/// 점검용: --snapshot <폴더> 로 실행하면 도움말 섹션마다 화면을 PNG로 저장하고 종료한다.
enum HelpSnapshot {
    @MainActor
    static func runIfRequested() {
        let args = CommandLine.arguments
        guard let i = args.firstIndex(of: "--snapshot"), args.count > i + 1 else { return }
        let folder = URL(fileURLWithPath: args[i + 1], isDirectory: true)
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(1))
            var pages: [(String, AnyView, CGSize)] = ([HelpContent.statusID] + HelpContent.sections.map(\.id)).map {
                ($0, AnyView(HelpView(selection: $0)), CGSize(width: 860, height: 1500))
            }
            pages.append(("prompt-start", AnyView(MeetingPromptView(
                kind: .start,
                title: "Microsoft Teams 회의가 시작된 것 같습니다",
                message: "녹음할까요? 녹음하기 전에 참석자 동의를 받으세요.",
                primary: "녹음 시작", secondary: "이번엔 안 함", deadline: nil,
                onPrimary: {}, onSecondary: {}).padding(20)), CGSize(width: 420, height: 190)))
            pages.append(("prompt-end", AnyView(MeetingPromptView(
                kind: .end,
                title: "Microsoft Teams 회의가 끝난 것 같습니다", message: "녹음을 정지할까요?",
                primary: "녹음 정지", secondary: "계속 녹음", deadline: Date().addingTimeInterval(97),
                onPrimary: {}, onSecondary: {}).padding(20)), CGSize(width: 420, height: 220)))

            // 패널: 대기 / 녹음 중
            let demo = FileManager.default.temporaryDirectory.appendingPathComponent("MeetingRecorder-preview-\(UUID().uuidString)")
            defer { try? FileManager.default.removeItem(at: demo) }
            let demoFolder = demo.appendingPathComponent("신사업 주간 회의")
            try? FileManager.default.createDirectory(at: demoFolder, withIntermediateDirectories: true)
            do {
                let format = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1)!
                let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 48_000 * 72)!
                buffer.frameLength = buffer.frameCapacity
                for frame in 0..<Int(buffer.frameLength) {
                    let seconds = Float(frame) / 48_000
                    let envelope = max(0, sin(seconds * 1.4)) * (0.12 + 0.08 * sin(seconds * 8))
                    buffer.floatChannelData![0][frame] = envelope * sin(seconds * 2 * .pi * 220)
                }
                let file = try AVAudioFile(forWriting: demoFolder.appendingPathComponent("전체.m4a"),
                    settings: [AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 48_000, AVNumberOfChannelsKey: 1])
                try file.write(from: buffer)
            } catch { audioLog.error("미리보기 오디오 생성 실패: \(error.localizedDescription, privacy: .public)") }
            let transcript = TranscriptDocument(title: demoFolder.lastPathComponent, segments: [
                .init(start: 5, end: 19, speaker: "진행자", text: "다음 주 일정을 확인하겠습니다."),
                .init(start: 20, end: 31, speaker: "담당자", text: "자료는 수요일까지 준비할게요."),
                .init(start: 32, end: 52, speaker: "진행자", text: "금요일 회의에서 예산안을 검토하겠습니다.")
            ])
            _ = try? MeetingDocuments.saveTranscript(transcript, in: demoFolder)
            if let item = try? RecordingStore.recording(in: demoFolder) { try? RecordingFavorite.set(true, for: item) }
            try? RecordingBookmarks.save([RecordingBookmark(time: 24.5, note: "일정 확정")], in: demoFolder)
            _ = try? RecordingRanges.updating(RecordingRange(name: "다음 주 일정", start: 20, end: 43),
                                             in: demoFolder, duration: 72)
            try? JSONEncoder().encode(MeetingMemo(text: "다음 주에 예산안 검토", tagInput: "신사업 주간회의"))
                .write(to: demoFolder.appendingPathComponent(MeetingMemo.fileName))
            for (index, title) in ["다음 주 일정", "예산안 검토 항목", "담당자별 준비 자료"].enumerated() {
                let slide = VStack(alignment: .leading, spacing: 26) {
                    Text(title).font(.system(size: 54, weight: .bold))
                    ForEach(1..<4) { Text("\($0). 검토 항목 \($0)").font(.system(size: 30)) }
                }
                .padding(60).frame(width: 1_280, height: 720, alignment: .topLeading)
                .background(Color.white).foregroundStyle(Color(red: 0.1, green: 0.2, blue: 0.4))
                guard let image = ImageRenderer(content: slide).cgImage, let picture = try? MeetingCaptureImage.optimize(image) else { continue }
                _ = try? MeetingCaptures.add(picture, time: [12, 24.8, 47][index], date: Date().addingTimeInterval(Double(index * 20)), in: demoFolder)
            }
            let unfinished = demo.appendingPathComponent("복구 대기 중인 회의", isDirectory: true)
                .appendingPathComponent(RecordingJournal.directoryName, isDirectory: true)
            try? FileManager.default.createDirectory(at: unfinished, withIntermediateDirectories: true)
            try? Data(count: 48_000).write(to: unfinished.appendingPathComponent("시스템.pcm"))
            let idle = Recorder(baseFolder: demo)
            pages.append(("settings", AnyView(SettingsView(recorder: idle)), CGSize(width: 520, height: 680)))
            await idle.library.refresh()
            if let selected = idle.library.selected {
                idle.notes.load(selected)
                idle.library.requestWaveform()
                let stats = MeetingStatisticsView(library: idle.library, notes: idle.notes,
                                                  recording: selected, expanded: true)
                pages.append(("statistics", AnyView(stats.padding(20).frame(width: 660, height: 380)
                    .background(Color(nsColor: .windowBackgroundColor))),
                              CGSize(width: 660, height: 380)))
                pages.append(("review", AnyView(MeetingReviewSheet(recorder: idle, notes: idle.notes, recordings: [selected])
                    .background(Color(nsColor: .windowBackgroundColor))),
                              CGSize(width: 780, height: 780)))
            }
            if ProcessInfo.processInfo.environment["MR_SNAPSHOT_PAGES"]?.split(separator: ",").contains("backups") == true {
                let backups = RecordingBackups(folder: demo.appendingPathComponent("백업", isDirectory: true))
                _ = try? await Task.detached(priority: .utility) { try backups.create(for: demoFolder) }.value
                pages.append(("backups", AnyView(RecordingSpaceView(library: idle.library, backups: true)),
                              CGSize(width: 630, height: 500)))
            }
            idle.library.seek(to: 24.5)
            idle.library.trimStart = 8.5
            idle.library.trimEnd = 65
            pages.append(("panel-idle", AnyView(snapshotPanel(idle)), CGSize(width: 340, height: 760)))
            pages.append(("recordings", AnyView(RecordingsView(library: idle.library, recorder: idle)), CGSize(width: 1020, height: 800)))
            pages.append(("recordings-edit", AnyView(RecordingsView(library: idle.library, recorder: idle, initialEditing: true)), CGSize(width: 1020, height: 800)))
            pages.append(("recovery", AnyView(RecordingRecoveryView(recorder: idle, library: idle.library)), CGSize(width: 650, height: 480)))
            pages.append(("transcription-progress", AnyView(TranscriptionProgressView(source: "신사업 주간 회의", operation: "전사", queuedCount: 1).padding(24)), CGSize(width: 620, height: 190)))
            let recording = Recorder()
            recording.previewRecordingState()
            recording.watcher.previewActiveApp("Microsoft Teams")
            recording.windowCapture.previewState(target: "주간 회의 | Microsoft Teams", count: 3)
            pages.append(("floating", AnyView(RecordingFloatingView(recorder: recording, capture: recording.windowCapture,
                bookmarks: recording.bookmarks).padding(20)), CGSize(width: 292, height: 190)))
            let empty = Recorder(baseFolder: demo.appendingPathComponent("빈 폴더", isDirectory: true))
            pages.append(("recovery-empty", AnyView(RecordingRecoveryView(recorder: empty, library: empty.library)), CGSize(width: 650, height: 480)))
            pages.append(("panel-recording", AnyView(snapshotPanel(recording)), CGSize(width: 340, height: 860)))

            for (id, view, size) in pages {
                if let selected = ProcessInfo.processInfo.environment["MR_SNAPSHOT_PAGES"],
                   !selected.split(separator: ",").contains(Substring(id)) { continue }
                let host = NSHostingView(rootView: view)
                host.frame = NSRect(origin: .zero, size: size)
                let window = NSWindow(contentRect: host.frame, styleMask: [.titled], backing: .buffered, defer: false)
                window.contentView = host
                window.setFrameOrigin(NSPoint(x: -20_000, y: -20_000))
                window.orderFront(nil)
                try? await Task.sleep(for: .seconds(1.3))  // 등장 애니메이션이 끝난 뒤 찍는다
                if let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) {
                    host.cacheDisplay(in: host.bounds, to: rep)
                    try? rep.representation(using: .png, properties: [:])?
                        .write(to: folder.appendingPathComponent("\(id).png"))
                }
                window.orderOut(nil)
            }
            NSApp.terminate(nil)
        }
    }

    /// 메뉴바 창 배경을 흉내 내어 패널을 찍는다.
    @MainActor
    private static func snapshotPanel(_ recorder: Recorder) -> some View {
        PanelView(recorder: recorder, watcher: recorder.watcher)
            .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(Color(nsColor: .windowBackgroundColor)))
            .padding(20)
    }
}

struct HelpView: View {
    @State private var selection: String?

    init(selection: String = HelpContent.statusID) {
        _selection = State(initialValue: selection)
    }

    var body: some View {
        NavigationSplitView {
            List(selection: $selection) {
                Label("구성 요소 상태", systemImage: "checklist").tag(HelpContent.statusID)
                ForEach(HelpContent.sections) { section in
                    Label(section.title, systemImage: section.icon).tag(section.id)
                }
            }
            .navigationSplitViewColumnWidth(210)
        } detail: {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    if selection == HelpContent.statusID || selection == nil {
                        StatusView()
                    } else if let section = HelpContent.sections.first(where: { $0.id == selection }) {
                        Text(section.title).font(.title2.bold())
                        ForEach(Array(section.blocks.enumerated()), id: \.offset) { _, block in
                            BlockView(block: block)
                        }
                    }
                }
                .padding(24)
                .frame(maxWidth: 680, alignment: .leading)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .frame(minWidth: 760, minHeight: 520)
    }
}

enum HelpBlock {
    case heading(String)
    case text(String)
    case bullets([String])
    case command(String, String)  // 설명, 명령어
}

struct HelpSection: Identifiable {
    let id: String
    let title: String
    let icon: String
    let blocks: [HelpBlock]
}

private struct BlockView: View {
    let block: HelpBlock

    var body: some View {
        switch block {
        case .heading(let text):
            Text(text).font(.headline).padding(.top, 6)
        case .text(let text):
            Text(LocalizedStringKey(text)).fixedSize(horizontal: false, vertical: true)
        case .bullets(let items):
            VStack(alignment: .leading, spacing: 6) {
                ForEach(items, id: \.self) { item in
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Text("•").foregroundStyle(.secondary)
                        Text(LocalizedStringKey(item)).fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
        case .command(let caption, let command):
            VStack(alignment: .leading, spacing: 4) {
                Text(caption).font(.callout).foregroundStyle(.secondary)
                HStack(alignment: .top) {
                    Text(command)
                        .font(.system(.callout, design: .monospaced))
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 8)
                    Button("복사") {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(command, forType: .string)
                    }
                    .controlSize(.small)
                }
                .padding(10)
                .background(RoundedRectangle(cornerRadius: 6).fill(Color.secondary.opacity(0.1)))
            }
        }
    }
}

/// 전사·화자 구분에 필요한 파일이 있는지 보여 준다.
private struct StatusView: View {
    private struct Item: Identifiable {
        let id = UUID()
        let name: String
        let path: String
        let role: String
    }

    private let items = [
        Item(name: "whisper-cli", path: Transcriber.whisperPath, role: "음성 전사 실행"),
        Item(name: "전사 모델", path: Transcriber.modelPath, role: "음성 전사"),
        Item(name: "음성 감지 도구", path: Transcriber.vadPath, role: "음성 구간 확인"),
        Item(name: "음성 감지 모델(VAD)", path: Transcriber.vadModelPath, role: "무음 구간의 잘못된 전사 줄이기"),
        Item(name: "가상환경 Python", path: Transcriber.pythonPath, role: "상대방 화자 구분"),
        Item(name: "화자 모델(ECAPA)", path: Transcriber.speakerModelPath, role: "상대방 화자 구분"),
        Item(name: "화자 구분 스크립트", path: Transcriber.diarizeScript, role: "상대방 화자 구분(앱 안에 포함)"),
    ]

    var body: some View {
        Text("구성 요소 상태").font(.title2.bold())
        Text("녹음은 추가 설치 없이 됩니다. 아래는 녹음 뒤 전사과 화자 구분에 쓰는 파일입니다.")
            .foregroundStyle(.secondary)
        Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 10) {
            ForEach(items) { item in
                let ok = !item.path.isEmpty && FileManager.default.fileExists(atPath: item.path)
                GridRow(alignment: .firstTextBaseline) {
                    Image(systemName: ok ? "checkmark.circle.fill" : "xmark.circle.fill")
                        .foregroundStyle(ok ? Color.green : Color.red)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(item.name).bold()
                        Text(item.role).font(.callout).foregroundStyle(.secondary)
                        Text(item.path.isEmpty ? "(없음)" : HelpContent.short(item.path))
                            .font(.system(.caption, design: .monospaced))
                            .foregroundStyle(.secondary)
                            .textSelection(.enabled)
                    }
                }
            }
        }
        .padding(.top, 4)
        Divider().padding(.vertical, 4)
        BlockView(block: .bullets([
            "**전사 자동 작성:** \(Transcriber.isAvailable ? "사용 가능" : "사용 불가 — whisper-cli 또는 전사 모델이 없습니다")",
            "**상대방 화자 구분:** \(Transcriber.canSplitSpeakers ? "사용 가능" : "사용 불가 — 상대방은 번호 없이 '상대방'으로 적힙니다")",
            "**회의 감지:** \(UserDefaults.standard.bool(forKey: MeetingWatcher.enabledKey) ? "켜짐 — \(MeetingWatcher.enabledAppNames.joined(separator: ", "))" : "꺼짐")",
            "**로그인할 때 자동 실행:** \(LoginItem.isOn ? "켜짐" : "꺼짐")",
            "**앱 위치:** \(HelpContent.short(Bundle.main.bundlePath))",
        ]))
    }
}

enum HelpContent {
    static let statusID = "status"
    // 설치 위치를 가정하지 않는다. 아래 개발 명령은 소스 저장소 루트에서 실행한다.
    static let project = "."

    static func short(_ path: String) -> String {
        path.replacingOccurrences(of: FileManager.default.homeDirectoryForCurrentUser.path, with: "~")
    }

    private static var app: String { "\"\(Bundle.main.bundlePath)\"" }

    static let sections: [HelpSection] = [
        HelpSection(id: "usage", title: "기본 사용법", icon: "record.circle", blocks: [
            .text("메뉴바의 마이크 아이콘을 누르면 패널이 열립니다. **녹음 시작**(⌘R)과 **녹음 정지**(⌘S)로 씁니다. 단축키는 패널이 열려 있을 때 동작합니다."),
            .bullets([
                "Teams, 네이버웍스, Zoom과 전화·FaceTime 통화에서 맥으로 들리는 소리와 내 마이크를 녹음합니다.",
                "전화 통화는 패널에서 **녹음 시작**을 누르거나 **설정 → 전화 자동 녹음**의 **전화 통화 감지 시 바로 녹음**을 사용하세요(기본 켜짐). **내 마이크 함께 녹음**을 켜야 내 목소리도 저장됩니다. 통화 소리가 아이폰에서만 나오면 맥으로 옮겨야 합니다.",
                "회의에 봇이 들어가지 않으므로 다른 참석자 화면에는 아무것도 표시되지 않습니다.",
                "**설정 → 녹음**에서 **내 마이크 함께 녹음**(기본 켜짐)을 끄면 회의 앱 소리만 녹음합니다.",
                "**일시정지**와 **녹음 재개**(⌘P)는 회의 소리와 마이크를 함께 멈추고 이어서 저장합니다. 장치 연결은 유지하며 정지한 시간은 녹음 길이와 책갈피 시각에서 빠집니다.",
                "**설정 → 녹음**의 **녹음 후 자동 전사**(기본 꺼짐)을 켜 두면 녹음이 끝난 뒤 전사.txt를 만듭니다. 켜고 끈 값은 다음 실행에도 유지됩니다.",
                "자동 작성을 꺼 두었을 때는 패널의 **최근 녹음으로 전사하기**나 **파일·폴더 골라서 전사하기**…로 필요할 때 만듭니다.",
                "패널 위쪽 작은 줄에 회의 감지 상태가 보입니다. 예: '회의 감지 중: Microsoft Teams·NAVER WORKS·Zoom', 'Microsoft Teams 회의 중'.",
                "패널의 **설정**에서 녹음 옵션, 전화 자동 녹음, 회의 감지와 로그인할 때 자동 실행을 바꿉니다.",
            ]),
            .heading("메뉴바 표시"),
            .bullets([
                "대기: 마이크 아이콘",
                "녹음 중: 🎙 막대, 🔊 막대, 경과 시간. 🎙 막대는 내 마이크(입력), 🔊 막대는 회의 소리(출력)의 크기입니다.",
                "저장 중: 모래시계",
                "음성 전사 중: 말풍선",
                "마이크를 함께 녹음할 때 패널의 **내 마이크** 스위치를 끄면 그때부터 회의 소리만 저장합니다. 다시 켜면 내 목소리도 이어서 녹음합니다. 다음 녹음은 설정에서 선택한 값으로 시작합니다.",
                "**회의 소리** 스위치를 끄면 그때부터 상대방 소리를 무음으로 저장합니다. 녹음 시간은 계속 흐르며 끈 구간의 소리는 나중에 되살릴 수 없습니다. 다음 녹음은 항상 켜진 상태로 시작합니다.",
            ]),
            .heading("알아 둘 점"),
            .bullets([
                "**설정 → 녹음**의 **녹음 중 잠자기 방지**(기본 켜짐)는 녹음 중 자동 잠자기를 막습니다. **녹음 중 화면 켜 두기**(기본 꺼짐)를 켜면 화면도 자동으로 꺼지지 않지만 배터리를 더 씁니다. 변경은 즉시 반영되고 다음 실행에도 유지되며, 녹음이 끝나면 해제됩니다. 덮개 닫기나 직접 선택한 잠자기는 막지 않습니다.",
                "녹음 중에 **종료**를 누르면 녹음과 작업 큐를 저장한 뒤 종료합니다. 다음 실행 때 중단된 전사를 다시 시작합니다.",
                "회의 중 알림음, 음악 등 맥에서 나는 다른 소리도 함께 녹음됩니다.",
                "녹음 중 메뉴바의 시간과 막대는 1초마다 갱신합니다. 막대는 그 1초 동안 가장 컸던 소리를 8단계로 보여 줍니다. 패널의 막대는 0.2초마다 움직입니다.",
            ]),
        ]),
        HelpSection(id: "detect", title: "회의 감지·자동 실행", icon: "dot.radiowaves.left.and.right", blocks: [
            .text("회의 앱이 마이크를 쓰기 시작하면 녹음을 제안하고, 마이크를 놓으면 정지를 제안합니다. 기본적으로 제안 창에서 직접 눌러야 시작됩니다. **전화 통화 감지 시 바로 녹음**을 켜면 전화 통화는 확인 창 없이 시작합니다."),
            .heading("회의가 시작되면"),
            .bullets([
                "회의 앱이 마이크를 쓰기 시작하고 약 4초 뒤, 화면 오른쪽 위에 'Microsoft Teams 회의가 시작된 것 같습니다' 창이 뜹니다.",
                "**녹음 시작**을 누르면 녹음합니다. **이번엔 안 함**을 누르면 이번 회의에서는 다시 묻지 않습니다.",
                "1분 동안 응답이 없으면 창만 닫히고 녹음하지 않습니다.",
                "이미 녹음 중이면 묻지 않습니다.",
            ]),
            .heading("전화 통화 자동 녹음"),
            .text("**설정 → 전화 자동 녹음**의 **전화 통화 감지 시 바로 녹음**(기본 켜짐)을 사용하면 전화 앱의 마이크 사용을 확인한 첫 감지에서 바로 시작합니다. 통화 종료를 감지하면 약 2~4초 안에 확인 창 없이 자동 정지·저장합니다. 일반 회의 감지를 꺼도 동작하며, 앱이 실행 중이고 녹음 권한이 허용되어 있어야 합니다. 감지에 몇 초가 걸릴 수 있고, 직접 정지한 통화는 다시 자동 시작하지 않습니다. Phone과 FaceTime이 동시에 실행되어 공유 통화 서비스의 주체를 구별할 수 없으면 자동 감지를 제한합니다."),
            .heading("회의가 끝나면"),
            .bullets([
                "녹음 중에 회의 앱이 마이크를 놓으면 약 10초 뒤 '회의가 끝난 것 같습니다' 창이 뜹니다.",
                "**녹음 정지**를 누르면 정지합니다(전사 자동 작성이 켜져 있으면 전사도 만듭니다). **계속 녹음**을 누르면 그대로 둡니다.",
                "**회의가 끝나고 응답이 없으면 2분 뒤 자동 정지**가 켜져 있으면(기본), 창에 남은 시간이 보이고 2분 뒤 정지합니다.",
                "그 사이 회의가 다시 이어지면(마이크를 다시 쓰면) 정지 제안을 거둡니다.",
            ]),
            .heading("감지하는 앱"),
            .bullets([
                "**Microsoft Teams** — `com.microsoft.teams…` (기본 켜짐)",
                "**NAVER WORKS** — `com.naver.naverworks` (기본 켜짐)",
                "**Zoom** — `us.zoom…` (기본 켜짐)",
                "**웹 브라우저** — Chrome·Safari·Edge·웨일 등 (기본 꺼짐). 브라우저로 들어간 회의를 잡으려면 켭니다. 음성 검색 같은 다른 마이크 사용도 회의로 볼 수 있습니다.",
            ]),
            .text("설정에서 앱별로 켜고 끌 수 있습니다."),
            .heading("어떻게 감지하나"),
            .bullets([
                "마이크 장치가 켜지면 macOS 오디오 시스템(Core Audio)이 알려 주고, 그동안만 2초마다 '지금 마이크를 쓰는 앱'을 묻습니다. 마이크가 꺼져 있는 대기 중에는 아무것도 하지 않습니다. 소리는 듣지 않고, 추가 권한도 필요 없습니다.",
                "회의 중에 내 마이크를 음소거해도 회의 앱은 마이크를 잡고 있으므로 회의 중으로 봅니다.",
                "이 앱은 감지 대상에 포함하지 않으므로 자신의 마이크 녹음을 회의로 착각하지 않습니다.",
            ]),
            .heading("로그인할 때 자동 실행"),
            .bullets([
                "처음 실행할 때 자동으로 켜집니다. **설정 > 로그인할 때 자동 실행**에서 끄고 켭니다.",
                "켜져 있으면 시스템 설정 > 일반 > 로그인 항목에 '회의 녹음기'가 보입니다. '허용이 필요하다'는 안내가 나오면 그곳에서 허용합니다.",
                "앱을 다른 폴더(예: /Applications)로 옮겼다면 이 설정을 껐다가 다시 켜세요.",
            ]),
        ]),
        HelpSection(id: "permission", title: "처음 권한 설정", icon: "lock.shield", blocks: [
            .text("처음 **녹음 시작**을 누르면 macOS가 세 가지를 묻습니다. 모두 **허용**해야 합니다."),
            .bullets([
                "**마이크** — 내 목소리 녹음",
                "**시스템 오디오 녹음** — 회의·전화 앱의 상대방 소리 녹음. 화면 영상은 녹화하지 않습니다.",
                "**화면 녹화** — 창 캡처를 쓸 때만 필요할 수 있습니다. **회의 창 자동 인식**을 켜면 반드시 필요합니다. macOS가 물으면 허용하고 앱을 다시 실행하세요.",
                "**문서 폴더 접근** — ~/Documents/회의녹음에 저장",
            ]),
            .text("시스템 오디오 권한은 허용한 뒤 앱을 **다시 실행**해야 적용되는 경우가 많습니다."),
            .text("설정 위치: 시스템 설정 > 개인정보 보호 및 보안 > 화면 및 시스템 오디오 녹음 / 마이크. macOS 버전에 따라 시스템 오디오 녹음 항목으로 표시됩니다. 업데이트 후 처음 녹음할 때 시스템 오디오 권한을 다시 물으면 허용하세요. 권한 문제가 생기면 패널에 **권한 설정 열기** 버튼이 나타납니다."),
        ]),
        HelpSection(id: "files", title: "저장되는 파일", icon: "folder", blocks: [
            .heading("앱 안에서 재생·이름 변경·자르기"),
            .bullets([
                "녹음이 끝나면 메뉴바 패널에서 바로 재생하고, 재생 막대를 드래그해 원하는 위치로 이동합니다. 음성 전사 중에도 재생할 수 있습니다.",
                "새 이름을 입력하고 Return 또는 확인 버튼을 누르면 녹음 폴더와 전체 M4A 파일의 이름이 함께 바뀝니다. 시스템·마이크 트랙 이름은 유지됩니다. 이름이 겹치면 다른 이름을 입력하세요.",
                "목록에서 하나 이상 선택하고 **삭제** 또는 우클릭 → **휴지통으로 이동**을 누르세요. 확인하면 해당 폴더 안의 모든 파일을 옮깁니다. Finder의 휴지통에서 복원한 뒤 목록을 새로 고치세요.",
                "**녹음 목록 · 재생과 편집**은 처음에 재생 모드로 열립니다. 파형을 클릭·드래그해 탐색하고 **편집**을 누르면 노란색 좌우 핸들이 나타납니다. 핸들을 끌어 남길 구간을 정하고 **자르기 적용**을 누르세요. **편집 취소**는 파일을 변경하지 않고 재생 모드로 돌아갑니다.",
                "**재생 속도**는 0.75~2배로 조절할 수 있습니다. **무음 건너뛰기**는 파형을 불러온 뒤 2초 이상 조용한 구간을 건너뜁니다. 화자 샘플과 편집·품질 확인은 원래 속도로 재생합니다.",
                "녹음을 다시 열면 마지막 재생 위치에서 이어 듣습니다. 끝까지 듣거나 파일을 자르면 처음으로 돌아갑니다. 화자·품질·편집 미리듣기와 구간 반복은 기존 위치를 유지합니다.",
                "**중요 구간**에서 A와 B를 지정하고 파형 손잡이를 끌어 조절합니다. **A–B 반복**을 누르면 무음도 함께 재생합니다. 0.5초 이상인 구간에 이름을 붙여 저장하거나 편집 모드로 열 수 있습니다.",
                "새 녹음에서 **녹음 품질**을 열면 마이크와 시스템 소리의 무음·입력 끊김 시각을 볼 수 있습니다. 구간을 누르면 2초 전부터 들려줍니다.",
                "선택한 부분만 따로 저장하려면 **구간 저장…**에서 녹음 보관 폴더 바깥을 선택하세요. 원본은 유지되며, 저장한 M4A를 **공유**로 보낼 수 있습니다.",
                "높은 비트레이트의 녹음에 **용량 줄이기**가 표시됩니다. 누르면 같은 폴더에 공유용 `용량 줄인 버전.m4a`를 추가합니다.",
                "목록 상단 **저장 공간**에서 녹음별 용량을 확인하세요. 공유용 축소본과 편집 전 ZIP 백업을 선택해 휴지통으로 옮길 수 있습니다.",
                "적용 전 **전체만 자르기 / 시스템·마이크 함께 자르기**를 선택합니다. 함께 자르면 각 트랙의 시작 시간차도 반영합니다. 두 방식 모두 기존 전사·화자 정보·회의록·축소본은 원본 ZIP에 보관합니다. 개별 트랙을 유지해도 남긴 구간만 전사합니다.",
                "원본 폴더를 **각 저장 위치/백업**에 ZIP으로 압축하고 무결성을 검사한 다음 편집본을 적용합니다. 재인코딩 없이 AAC 데이터를 유지해 자릅니다. 백업에 실패하면 원본을 바꾸지 않습니다.",
                "**저장 공간 → 편집 전 ZIP 백업 → 복원**을 누르면 편집 전 원본이 새 녹음으로 추가됩니다. 편집본과 백업은 그대로 유지합니다. 백업은 생성 후 30일이 지나면 자동 삭제합니다.",
            ]),
            .text("**설정 → 저장 위치 → 폴더 변경**에서 새 녹음을 저장할 위치를 바꿉니다. 기본은 `~/Documents/회의녹음`입니다. 기존 녹음은 이전 위치에서 재생·편집할 수 있습니다. 백업은 각 위치에서 30일 후 정리합니다."),
            .text("외장 디스크나 네트워크 폴더는 녹음을 시작하기 전에 연결하세요. 먼저 이 Mac에 녹음하고 종료할 때 선택한 위치로 옮깁니다. 연결이 끊기면 녹음 목록에서 Mac에 보관한 원본을 열 수 있습니다."),
            .text("**녹음 목록 → 복구함**에서 중단된 녹음의 원본 용량을 확인하고 **복구 재시도**를 누르세요. 공간이 부족하면 **다른 위치로 복구**를 선택하세요. 외장 디스크를 다시 연결한 뒤에는 **다시 저장**에서 옮길 위치를 지정합니다."),
            .bullets([
                "**전체.m4a** — 상대방 소리와 내 목소리를 시간에 맞춰 합친 파일",
                "**시스템.m4a** — 맥에서 나온 소리(회의 상대방)",
                "**마이크.m4a** — 내 목소리",
                "**전사.txt** — 시간·화자별 전사. 이전 버전의 회의록.txt도 읽습니다. 회의록.md는 AI가 정리한 문서입니다.",
                "**.tracks.json**(숨김 파일) — 두 트랙의 시작 시각 차이. 트랙 자르기와 전체 파일 복구에 사용합니다.",
            ]),
            .text("패널의 **최근 전사 열기**, **최근 녹음 Finder에서 보기**, **저장 폴더 열기**로 바로 열 수 있습니다."),
            .text("**녹음 목록 · 재생과 편집**의 왼쪽 목록에서 문서 아이콘은 완성된 전사를, 폴더 아이콘은 해당 녹음의 저장 폴더를 엽니다. 전사가 없는 녹음에는 문서 아이콘이 표시되지 않습니다."),
            .text("녹음 이름·날짜나 전사·회의록 속 단어를 검색하세요. **전사·회의록에서 바로 듣기**에서 화자를 고르거나 문장을 누르면 3초 전부터 재생합니다. ⌘ 클릭으로 여러 녹음을, ⇧ 클릭으로 연속된 녹음을 고를 수 있습니다."),
            .text("녹음 제목 옆 별표를 누르면 목록과 검색 결과 상단에 고정합니다. 전사와 회의록의 진행 단계는 녹음 제목 아래에 표시합니다."),
            .text("**회의 통계**에서 2초 이상 조용한 구간의 합계와 비율을 확인하세요. 전사가 있으면 화자별 발언 시간과 비율도 표시합니다. 동시에 말한 구간은 각 화자의 발언 시간에 포함됩니다."),
            .text("**녹음 메모 · 태그**를 추가하면 녹음 목록과 프로젝트에서 검색할 수 있습니다. 녹음 메모와 태그는 녹음 폴더에 저장하며 AI에 보내지 않습니다."),
            .text("녹음 중 패널에서 **책갈피**를 누르거나 ⌥⌘B를 누르면 10초 전 위치가 저장됩니다. 녹음 목록의 **책갈피**에서 해당 위치로 이동하거나 메모를 수정하세요. 재생 중에는 현재 위치에 추가할 수 있습니다."),
            .heading("화면 캡처와 작은 창"),
            .bullets([
                "녹음 중 **창 선택…**으로 회의 창을 고른 뒤 **화면 캡처**나 \(MeetingWindowCapture.shortcutLabel)를 누르면 그 창만 이미지로 저장합니다. 창을 고르지 않고 누르면 선택기가 열리고, 고르는 즉시 캡처합니다.",
                "파일 이름은 **캡처 2026-12-17 14.32.05.png**처럼 캡처한 시각입니다. 녹음 폴더에 저장하며 녹음마다 \(MeetingCaptures.limit)장까지 보관합니다.",
                "글자가 읽히도록 긴 변을 \(MeetingCaptureImage.maxEdge)픽셀 이내로 줄입니다. 슬라이드처럼 글자가 많은 화면은 PNG, 사진이나 영상이 많은 화면은 JPEG로 저장합니다.",
                "녹음 목록의 파형에서 카메라 표시를 누르거나 **화면 캡처** 목록에서 이미지를 누르면 캡처한 시점으로 이동하고 크게 보여 줍니다.",
                "**작은 창 항상 위에 표시**를 켜면 녹음 상태, 소리 스위치, 책갈피와 캡처 버튼이 다른 앱 위에 뜹니다. 화면 전체를 공유하면 상대에게도 보일 수 있으니 창만 공유하거나 작은 창을 닫으세요.",
            ]),
            .text("녹음 전 메뉴에서 녹음 가능 시간을 확인하세요. **설정 → 녹음 이상 알림**은 무음, 장치 변경과 남은 시간 30분·10분·5분·2분 미만을 알립니다. **저전력 작업 모드**에서 녹음 중 새 작업과 배터리 사용 중 자동 전사를 보류할 수 있습니다. 앱 사용량은 **지금 측정**, 작업별 사용량은 **작업 큐**에서 확인하세요."),
            .text("**지금 측정**은 앱 본체와 외부 작업의 합계를 함께 보여 줍니다. 합산 한도를 넘으면 사용량이 가장 큰 외부 작업을 중단합니다. 메모리가 부족하면 검색과 파형 분석을 보류하고 표시 중인 녹음의 재생과 녹음은 계속합니다."),
            .text("직접 고른 음성·영상 파일과 외부 녹음 폴더는 앱 저장 폴더로 가져와 녹음 목록에 표시합니다. 전사는 해당 녹음 폴더의 **전사.txt**에 저장하며, 화자를 확인한 뒤 **회의록 작성**으로 이어갈 수 있습니다. 선택한 원본은 유지합니다."),
        ]),
        HelpSection(id: "transcript", title: "음성 전사", icon: "text.bubble", blocks: [
            .text("녹음이나 음성·영상 파일로 전사를 만듭니다. 모든 처리는 이 맥 안에서 하며 외부로 보내지 않습니다."),
            .heading("만드는 방법"),
            .bullets([
                "**자동:** **설정 → 녹음**의 **녹음 후 자동 전사**을 켜면(기본 꺼짐) 녹음이 끝날 때마다 만듭니다.",
                "**최근 녹음:** 패널의 **최근 녹음으로 전사하기**. 방금 녹음에 아직 전사가 없을 때 보입니다.",
                "**직접 고르기:** 패널의 **파일·폴더 골라서 전사하기**…에서 고릅니다. 여러 개를 한꺼번에 고를 수 있고, 이미 전사가 있으면 새로 만듭니다.",
                "**작업 큐**에서 처리 상태를 확인하고, 작업을 추가하거나 취소할 수 있습니다. 앱을 다시 열면 중단된 전사부터 한 건씩 처리합니다. 미완료 회의록은 **검토 필요**에서 녹음을 열고 전송할 내용을 다시 확인하세요.",
                "5분이 넘는 녹음은 구간별 인식 결과를 임시 저장합니다. 재개하면 음성 파일을 다시 준비한 뒤 마지막으로 완료한 구간 다음부터 인식합니다. 원음이나 전사 설정이 달라지면 처음부터 인식합니다.",
                "**전사·회의록에서 바로 듣기**에서 연필을 누르면 발화와 화자를 고칠 수 있습니다. 문구를 선택해 공통 또는 프로젝트별 사전에 등록하세요. **교정 사전**에서 바뀔 문장을 확인하고 선택한 발화에만 적용합니다. 첫 수정 전 전사는 **전사 원본 열기**로 확인합니다.",
            ]),
            .heading("고를 수 있는 것"),
            .bullets([
                "**녹음 폴더**에서 **전체·마이크·시스템** 중 전사할 트랙을 고릅니다. 여러 폴더를 선택하면 공통으로 있는 트랙을 고를 수 있습니다. 결과는 각 폴더의 전사.txt에 저장합니다.",
                "**음성·영상 파일**(m4a, mp3, wav, aac, aiff, caf, flac, mp4, mov, m4v): 오디오를 저장 폴더로 가져와 **화자1, 화자2**…로 전사합니다. 전사와 회의록을 녹음 목록에서 확인할 수 있습니다.",
                "다른 녹음 앱, 휴대폰 녹음, 회의 앱이 저장한 녹화 파일도 쓸 수 있습니다.",
            ]),
            .heading("사용하는 것"),
            .bullets([
                "whisper-cli(whisper.cpp, Homebrew로 설치됨)",
                "전사 모델: `~/models/ggml-large-v3-turbo.bin`",
                "음성 감지 도구와 모델(`~/models/ggml-silero-v5.1.2.bin`)이 있으면 무음으로만 된 구간은 건너뛰고 말소리와 겹친 발화만 남깁니다.",
            ]),
            .heading("만드는 방식"),
            .bullets([
                "같은 사람이 2초 안에 이어서 말한 조각은 한 줄로 붙입니다.",
                "앞 구간의 문장을 다음 구간의 힌트로 넘기지 않습니다. whisper가 같은 문장을 수십 번 반복해 적는 오류를 막고, 속도도 2배 빨라집니다.",
                "형식: `[00:01:23] 화자1: …`, `[00:01:30] 화자2: …`",
            ]),
            .heading("걸리는 시간"),
            .text("녹음 길이의 1/5 정도입니다. 3분 남짓한 음성(세 사람 대화)은 전사와 화자 구분까지 약 40초가 걸렸고, 1시간 회의는 10~15분으로 예상합니다. 맥을 켠 뒤 처음 만들 때는 모델 파일(1.6GB)을 읽느라 조금 더 걸립니다. 작성 중에는 패널에 '음성 전사 중…'이 보이고, 새 녹음은 그동안에도 할 수 있습니다."),
            .heading("명령으로 만들기"),
            .command("패널 대신 명령으로도 됩니다. 경로에 녹음 폴더나 음성·영상 파일을 넣습니다. 끝나면 앱이 종료되니, 평소 쓰는 앱과 따로 실행됩니다.",
                     "open -n \(app) --args --transcribe ~/Documents/회의녹음/2026-10-23_10-54-05"),
        ]),
        HelpSection(id: "minutes", title: "AI 회의록", icon: "doc.text", blocks: [
            .text("음성 전사와 회의록 작성은 별도 단계입니다. 녹음 목록에서 전사를 만든 뒤 화자 이름·역할을 입력하고 Codex 또는 Claude를 선택하세요."),
            .text("회의록을 작성한 뒤 전사나 화자 정보가 바뀌면 변경 상태를 표시합니다. 내보내기와 비교 전에는 변경 여부를 확인하세요. 이전 화자 이름이 남아 있다면 비교 전에 가릴 표현에 추가하세요."),
            .text("일반·주간 회의, 고객 미팅, 전화 통화, 면접, 강의 양식을 선택하거나 직접 템플릿을 만드세요. 책갈피 시각과 메모는 이번 작성에 포함할 때만 선택한 AI로 보냅니다."),
            .text("녹음 목록 위쪽의 **프로젝트 · 할 일**에서 선택한 녹음을 프로젝트로 묶고 결정사항과 담당자별 할 일을 모아볼 수 있습니다. **미리 알림…**을 선택하고 확인하면 해당 항목을 미리 알림의 기본 목록에 복사합니다."),
            .bullets([
                "화자 왼쪽 재생 버튼으로 발화 8초를 듣고 이름·역할을 확인합니다. 모르면 비워 두어도 됩니다.",
                "설치된 공식 CLI의 기존 ChatGPT·Claude 구독 로그인을 사용합니다. 연결 상태는 화면에서 확인하고 새로 고칠 수 있습니다.",
                "모델 목록에서 바로 선택하세요. 기본 모델(자동)이나 직접 입력도 사용할 수 있고, 추가 정리 요청을 입력할 수 있습니다.",
                "**전송 내용 미리보기**에서 전화번호, 이메일, 화자 이름 등 가릴 항목을 고르세요. 고객사와 빠진 이름은 직접 입력하세요. 사본을 확인하면 선택한 AI에 보내고 결과를 회의록.md에 저장합니다. 가림을 끄고 원문 전송을 확인하면 원문이 전달됩니다.",
                "**화면 캡처를 AI에 함께 보내 회의록에 반영**(기본 켜짐)을 켜 두면 캡처를 한 번에 \(MeetingCaptures.sendLimit)장까지 함께 보냅니다. 이미지 안의 이름과 숫자는 자동으로 가려지지 않으므로 미리보기에서 보낼 캡처만 남기세요.",
                "**프로젝트 · 할 일**에서 프로젝트를 고르고 **이전 회의와 비교**를 누르세요. 두 회의록의 전송 내용을 확인하면 완료한 일, 진행 중인 일, 바뀐 결정과 다음에 확인할 사항을 정리합니다.",
                "**프로젝트 · 할 일 → 통합 검색**에서 프로젝트와 검색 범위를 선택한 뒤 Return을 누르세요. 녹음 제목, 결정 사항, 할 일, 회의록, 전사를 검색할 수 있습니다.",
                "**회의록 버전 관리**에서 이전 회의록과 달라진 줄을 확인하고 원하는 버전을 복원합니다. 이전 버전은 최대 10개, 합계 4 MiB까지 저장합니다.",
                "**AI 전송 이력**은 녹음별로 최근 100건의 요청 시각, AI와 모델, 개인정보 가림 상태와 결과를 표시합니다. 긴 전사의 부분 요약도 한 건씩 표시합니다.",
                "회의록이 있는 녹음을 하나 선택하고 상단 **회의록 내보내기**에서 PDF, Word 또는 Markdown을 고르세요. 현재 저장된 회의록을 새 파일로 만듭니다.",
                "왼쪽 목록의 전사·회의록·폴더 버튼으로 파일을 엽니다. 내용이 바뀌면 회의록을 다시 작성하세요.",
                "실행 중 취소할 수 있습니다. 오류나 취소가 발생하면 기존 회의록을 유지합니다.",
            ]),
        ]),
        HelpSection(id: "speakers", title: "화자 구분", icon: "person.2", blocks: [
            .heading("화자 표시"),
            .text("선택한 트랙에서 목소리를 나눠 화자 번호를 붙입니다. 화자별 대표 발화를 들어보고 이름을 입력할 수 있습니다."),
            .heading("여러 화자"),
            .bullets([
                "설치한 화자 구분 모델로 비슷한 목소리를 묶고 **화자1, 화자2, 화자3…** 번호를 붙입니다.",
                "**전체 화자 수 상한**에는 본인을 포함한 인원을 지정합니다.",
                "화자가 한 명으로 판단되거나 화자 구분을 실행할 수 없으면 번호 없이 ‘화자’로 표시합니다.",
            ]),
            .heading("정확도"),
            .bullets([
                "목소리가 뚜렷이 다른 2~4명 회의는 잘 나뉩니다.",
                "비슷한 목소리, 짧은 맞장구, 여러 사람이 동시에 말하는 구간에서는 틀릴 수 있습니다.",
                "Teams·네이버웍스는 음성을 압축해서 보내므로 대면 녹음보다 조금 덜 정확할 수 있습니다.",
            ]),
            .heading("기준값 조정"),
            .text("`\(project)/diarize/diarize.py`의 **THRESHOLD**(기본 0.6)를 바꿉니다. 한 사람이 둘로 쪼개지면 값을 **키우고**, 두 사람이 하나로 합쳐지면 값을 **줄입니다**. 고친 뒤 다시 빌드해야 앱에 반영됩니다."),
            .heading("가상환경"),
            .bullets([
                "화자 구분은 `\(short(Transcriber.pythonPath))`의 Python으로 실행합니다. 가상머신이나 Docker가 아니라, 이 앱 전용 Python과 라이브러리를 넣어 둔 폴더입니다.",
                "설치 안내는 저장소 README에 있습니다. Python 3.12와 diarize/requirements.txt의 패키지를 사용합니다.",
                "macOS 시스템 Python이나 다른 프로젝트와 섞이지 않습니다.",
                "가상환경은 화자 구분에 사용합니다.",
            ]),
            .command("소스 저장소 루트에서 실행(Homebrew의 python@3.12 필요)",
                     "MR_VENV=\"$HOME/Library/Application Support/MeetingRecorder/venv\"\n\"$(brew --prefix python@3.12)/bin/python3.12\" -m venv \"$MR_VENV\"\n\"$MR_VENV/bin/python\" -m pip install -r diarize/requirements.txt"),
        ]),
        HelpSection(id: "trouble", title: "문제 해결", icon: "wrench.and.screwdriver", blocks: [
            .heading("허용했는데 권한 요청이 계속 뜰 때"),
            .text("macOS는 앱의 서명으로 같은 앱인지 판단합니다. 서명이 바뀌면 권한을 다시 허용해야 할 수 있습니다. 개발 인증서가 없는 환경에서는 빌드할 때 임시 서명을 사용합니다. 권한 요청이 계속되면:"),
            .bullets([
                "시스템 설정 > 개인정보 보호 및 보안 > 화면 및 시스템 오디오 녹음에서 **MeetingRecorder**를 선택하고 **−**로 삭제합니다.",
                "앱을 다시 실행하고 **녹음 시작**을 눌러 다시 허용합니다.",
            ]),
            .command("또는 이 앱의 화면 녹음 허용 기록만 지웁니다(다른 앱에는 영향 없음).",
                     "tccutil reset ScreenCapture local.cothe.MeetingRecorder"),
            .heading("녹음 폴더나 파일이 생기지 않을 때"),
            .text("권한, 특히 **문서 폴더 접근**에서 '허용 안 함'을 누르지 않았는지 확인합니다. 패널에 뜬 안내 문구를 확인합니다."),
            .heading("시스템.m4a가 무음일 때"),
            .text("녹음하는 동안 맥에서 실제로 소리가 났는지 확인합니다. 녹음 중 🔊 막대가 움직여야 합니다."),
            .heading("마이크.m4a가 무음일 때"),
            .bullets([
                "시스템 설정 > 사운드 > 입력에서 기본 입력 장치를 확인합니다. 앱은 기본 입력 장치를 씁니다.",
                "장치가 음소거 상태가 아닌지 확인합니다.",
                "블루투스 스피커폰(Anker PowerConf 등)은 16kHz로 들어오는데 정상 지원합니다.",
            ]),
            .heading("회의를 감지하지 못할 때"),
            .bullets([
                "패널 위쪽 줄이 '회의 감지 꺼짐'이면 **설정**에서 회의 감지를 켭니다.",
                "설정에서 해당 회의 앱이 켜져 있는지 확인합니다. 브라우저로 들어간 회의는 **웹 브라우저**를 켜야 합니다.",
                "회의 앱이 마이크를 쓰는 동안에만 회의로 봅니다. 듣기만 하는 웨비나처럼 마이크를 열지 않는 회의는 감지되지 않으니 직접 녹음을 시작하세요.",
                "회의 앱이 업데이트되며 식별자가 바뀌면 감지되지 않을 수 있습니다(예: Teams는 예전에 `com.microsoft.teams`, 지금 `com.microsoft.teams2`). 이때는 앱의 감지 목록을 고쳐야 합니다.",
            ]),
            .heading("로그인해도 자동으로 뜨지 않을 때"),
            .text("**설정**의 '로그인할 때 자동 실행' 아래 안내를 확인합니다. 허용이 필요하면 **로그인 항목 설정 열기**를 눌러 '회의 녹음기'를 허용합니다. 앱을 옮겼다면 껐다가 다시 켭니다."),
            .heading("'○○ 저장 실패' 또는 '음성 전사 실패'가 뜰 때"),
            .text("음성 전사에 실패하면 오류 단계와 진단 기록 경로가 표시됩니다. 인식 결과(JSON), 실행 로그, failure.txt는 `~/Library/Logs/MeetingRecorder/Transcription`에 남습니다. 결과에는 회의 내용이 포함될 수 있으며, 점검을 마친 진단 폴더는 삭제해도 됩니다."),
            .text("패널에 이유가 함께 표시됩니다. 전사 문제라면 **구성 요소 상태**에서 빠진 파일이 있는지 확인합니다. '소리를 읽을 수 없는 파일입니다'가 뜨면 소리 트랙이 없거나 macOS가 읽지 못하는 형식입니다. QuickTime이나 ffmpeg로 m4a·wav로 바꾼 뒤 다시 고르세요."),
            .command("앱 기록(로그) 보기. zsh에는 이름이 같은 내장 명령이 있어 /usr/bin/log로 적습니다.",
                     "/usr/bin/log show --last 30m --style compact --predicate 'subsystem == \"local.cothe.MeetingRecorder\"'"),
            .command("자체 테스트: 6초 녹음하고 저장·전사까지 만든 뒤 종료합니다.", "open -n \(app) --args --selftest 6"),
        ]),
        HelpSection(id: "manage", title: "설치·관리", icon: "gearshape", blocks: [
            .heading("계속 쓰려면"),
            .bullets([
                "앱을 `/Applications`로 옮기면 편합니다. 빌드 결과(`\(project)/build/MeetingRecorder.app`)는 다시 빌드할 때마다 덮어써집니다. 옮긴 뒤 다시 빌드했다면 새로 복사해야 합니다.",
                "로그인할 때 자동 실행은 처음 실행 때 켜집니다. **설정**에서 끄고 켤 수 있고, 앱을 옮긴 뒤에는 껐다가 다시 켜야 새 위치로 등록됩니다.",
            ]),
            .heading("빌드"),
            .text("저장소를 내려받은 폴더에서 아래 명령을 실행하세요. build.sh는 개발 인증서(Apple Development)가 있으면 그것으로 서명하고, 없으면 임시 서명을 사용합니다. 빌드 전에 앱을 종료하세요."),
            .command("다시 빌드", "\(project)/build.sh"),
            .command("앱 아이콘 다시 만들기(tools/make_icon.swift의 그림을 바꾼 뒤)", "\(project)/make_icon.sh"),
        ]),
        HelpSection(id: "privacy", title: "녹음 예절·개인정보", icon: "hand.raised", blocks: [
            .bullets([
                "녹음하기 전에 참석자에게 동의를 받으세요.",
                "일반 회의 감지는 녹음을 **제안**합니다. 별도 옵션인 **전화 통화 감지 시 바로 녹음**을 켜면 확인 없이 시작합니다(기본 켜짐).",
                "회의 감지는 어떤 앱이 마이크를 쓰는지만 확인하며 소리를 듣지 않습니다.",
                "녹음과 전사는 선택한 저장 위치에 보관합니다. AI 회의록 작성과 비교를 요청하면 확인한 자료(화면 캡처 포함)가 선택한 Codex·Claude로 전달됩니다. 클라우드 동기화 폴더를 선택하면 해당 서비스가 동기화할 수 있습니다.",
                "회사 보안 정책상 녹음이 제한된 회의인지 확인하세요.",
            ]),
        ]),
        HelpSection(id: "others", title: "다른 앱과 비교", icon: "square.grid.2x2", blocks: [
            .text("녹음·전사·화자 구분은 맥에서 처리하고, 회의록 요약은 선택한 Codex·Claude를 사용합니다. 일정 연동과 공유 등을 제공하는 다른 서비스도 있습니다."),
            .bullets([
                "**티로(Tiro)** — 맥 앱이 시스템 오디오와 마이크를 녹음하고, 한국어 회의록 품질이 좋습니다. 클라우드 처리.",
                "**네이버웍스 클로바노트** — 회사가 네이버웍스를 쓰면 기업용으로 신청할 수 있고 관리자 보안 설정이 가능합니다.",
                "**Granola** — 메모와 전사를 합쳐 정리하는 맥 메뉴바 앱. 한국어 지원은 확인이 필요합니다.",
                "**MacWhisper** — 맥 안에서 처리하는 전사 앱. 유료 버전에 시스템 오디오 녹음이 있습니다.",
            ]),
        ]),
    ]
}
