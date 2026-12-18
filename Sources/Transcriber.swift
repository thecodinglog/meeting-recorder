import AVFoundation
import OSLog

/// 선택한 오디오를 whisper-cli로 전사하고 목소리로 화자를 구분한다.
enum Transcriber {
    private static let paths = TranscriptionPaths()
    static let whisperPath = paths.whisperPath
    static let vadPath = URL(fileURLWithPath: whisperPath).deletingLastPathComponent()
        .appendingPathComponent("whisper-vad-speech-segments").path
    static let modelsFolder = paths.modelsFolder
    static let modelPath = modelsFolder.appendingPathComponent("ggml-large-v3-turbo.bin").path
    static let vadModelPath = modelsFolder.appendingPathComponent("ggml-silero-v5.1.2.bin").path
    static let crispasrPath = paths.crispasrPath
    static let cohereModelPath = modelsFolder.appendingPathComponent("cohere-transcribe-2-q8_0.gguf").path

    /// 인식 엔진마다 꼭 있어야 하는 실행 파일과 모델
    static func requiredFiles(_ engine: TranscriptionEngine) -> [String] {
        engine == .cohere ? [crispasrPath, cohereModelPath] : [whisperPath, modelPath]
    }

    /// 이어하기 기록을 무효로 만드는 파일. Whisper는 결과를 거르는 음성 감지 도구도 포함한다.
    static func fingerprintFiles(_ engine: TranscriptionEngine) -> [String] {
        engine == .cohere ? requiredFiles(engine) : requiredFiles(engine) + [vadPath, vadModelPath]
    }

    static func isAvailable(_ engine: TranscriptionEngine) -> Bool {
        let files = requiredFiles(engine)
        return FileManager.default.isExecutableFile(atPath: files[0]) && FileManager.default.fileExists(atPath: files[1])
    }

    // 화자 분리: 앱 전용 가상환경과 로컬 ECAPA 모델을 쓴다.
    static let pythonPath = paths.pythonPath
    static let speakerModelPath = modelsFolder.appendingPathComponent("speaker-ecapa-voxceleb/embedding_model.ckpt").path
    static let diarizeScript = Bundle.main.url(forResource: "diarize", withExtension: "py")?.path ?? ""
    static let communityScript = Bundle.main.url(forResource: "community1", withExtension: "py")?.path ?? ""

    static var canUseCommunity: Bool {
        FileManager.default.isExecutableFile(atPath: paths.communityPythonPath)
            && FileManager.default.fileExists(atPath: paths.communityModelFolder.appendingPathComponent("config.yaml").path)
            && FileManager.default.fileExists(atPath: communityScript)
    }

    static func canUse(_ engine: SpeakerEngine) -> Bool {
        engine == .community1 ? canUseCommunity : canUseECAPA
    }

    static let transcriptName = MeetingDocuments.transcriptName

    static let whisperThreads = ProcessBudget.workerThreads
    private static let offsetsName = ".tracks.json"

    struct Segment: Codable, Equatable {
        var start: Double
        var end: Double
        var speaker: String
        var text: String
    }

    enum Failure: LocalizedError {
        case missing(String)
        case whisper(String)
        case cohere(String)

        var errorDescription: String? {
            switch self {
            case .missing(let path): "필요한 파일이 없습니다: \(path)"
            case .whisper(let detail): "whisper-cli 실행 실패: \(detail)"
            case .cohere(let detail): "crispasr(Cohere) 실행 실패: \(detail)"
            }
        }
    }

    /// 파일을 직접 골랐을 때 읽을 수 있는 형식(음성·영상)
    static let fileExtensions = ["m4a", "mp3", "wav", "aac", "aiff", "aif", "caf", "flac", "mp4", "mov", "m4v"]

    /// 설정에서 고른 인식 엔진을 쓸 수 있는지
    static var isAvailable: Bool { isAvailable(.selected()) }

    static var canSplitSpeakers: Bool {
        canUseCommunity || canUseECAPA
    }

    private static var canUseECAPA: Bool {
        FileManager.default.isExecutableFile(atPath: pythonPath)
            && [speakerModelPath, diarizeScript].allSatisfy { FileManager.default.fileExists(atPath: $0) }
    }

    /// 트랙별 시작 시각 차이(초)를 남겨 두어, 트랙 자르기와 전체 파일 복구에 사용한다.
    static func saveOffsets(_ tracks: [Track], in folder: URL) {
        guard let origin = tracks.map(\.startTime).min() else { return }
        var offsets: [String: Double] = [:]
        for track in tracks {
            offsets[track.url.lastPathComponent] = CMTimeSubtract(track.startTime, origin).seconds
        }
        if let data = try? JSONEncoder().encode(offsets) {
            try? data.write(to: folder.appendingPathComponent(offsetsName))
        }
    }

    static func transcribe(folder: URL, track: TranscriptionTrack = .full,
                           speakerEngine: SpeakerEngine = .ecapa, maxSpeakers: Int? = nil,
                           checkpoint: URL? = nil, asr: TranscriptionEngine = .selected(),
                           progress: @escaping @Sendable (String) async -> Void = { _ in }) async throws -> URL {
        guard let recording = try? RecordingStore.recording(in: folder) else {
            throw RecordingError.invalid("녹음 파일이 있는 개별 녹음 폴더를 선택하세요.")
        }
        let input = try TranscriptionInput(file: recording.audio, recording: recording, track: track,
                                           engine: speakerEngine, maxSpeakers: maxSpeakers, asr: asr)
        return try await recording.withTranscriptionAudio(track) { audio, offset in
            try await transcribe(file: audio, speakerEngine: speakerEngine, maxSpeakers: maxSpeakers,
                                 recording: recording, track: track, offset: offset, input: input,
                                 checkpoint: checkpoint, asr: asr, progress: progress)
        }
    }

    /// 직접 고른 파일은 파일 이름으로, 녹음 폴더는 녹음 제목으로 전사를 저장한다.
    static func transcribe(file: URL, speakerEngine: SpeakerEngine = .ecapa, maxSpeakers: Int? = nil,
                           recording: SavedRecording? = nil, track: TranscriptionTrack = .full, offset: Double = 0,
                           input: TranscriptionInput? = nil, checkpoint: URL? = nil,
                           asr: TranscriptionEngine = .selected(),
                           progress: @escaping @Sendable (String) async -> Void = { _ in }) async throws -> URL {
        let input = try input ?? TranscriptionInput(file: file, recording: recording, track: track,
                                                    engine: speakerEngine, maxSpeakers: maxSpeakers, asr: asr)
        let output = try await TranscriptionDiagnostics.run(source: recording?.folder ?? file) { diagnostic in
            for path in requiredFiles(asr) where !FileManager.default.fileExists(atPath: path) {
                throw Failure.missing(path)
            }
            let work = diagnostic.work

            let wav = work.appendingPathComponent("화자.wav")
            diagnostic.stage = "음성 추출 (\(file.lastPathComponent))"
            await progress("전사할 음성 준비 중")
            try await RecordingAudio.writeMono(file, to: wav, sampleRate: 16_000)
            try input.validate()
            var segments = try await TranscriptionCheckpoint.recognize(wav: wav, input: input, offset: offset,
                checkpoint: checkpoint, diagnostic: diagnostic, progress: progress) { audio in
                asr == .cohere ? try await runCohere(audio, speaker: "화자", diagnostic: diagnostic)
                    : try await runWhisper(audio, speaker: "화자", diagnostic: diagnostic)
            }
            try Task.checkCancellation()
            if canUse(speakerEngine), segments.count > 1 {
                await progress("전체 화자 구분 중")
                segments = await splitSpeakers(segments, wav: wav, name: "화자", diagnostic: diagnostic,
                                               maxSpeakers: maxSpeakers, engine: speakerEngine)
            }

            let lines = merge(segments)
            try Task.checkCancellation()
            try input.validate()
            if let recording {
                let document = TranscriptDocument(title: recording.title, segments: lines, warnings: diagnostic.warnings,
                                                  speakerEngine: canUse(speakerEngine) ? speakerEngine.title : "화자 구분 없음",
                                                  track: track, transcriptionModel: asr.title)
                diagnostic.stage = "전사 저장"
                return try MeetingDocuments.saveTranscript(document, in: recording.folder, offset: offset)
            }
            let legend = lines.contains { $0.speaker != "화자" }
                ? "화자 번호는 목소리로 나눠 먼저 말한 순서대로 붙임(틀릴 수 있음)"
                : "화자 구분 없음"
            let output = file.deletingLastPathComponent()
                .appendingPathComponent("\(file.deletingPathExtension().lastPathComponent) 전사.txt")
            diagnostic.stage = "전사 저장"
            try render(lines, title: file.lastPathComponent,
                       legend: ([legend] + diagnostic.warnings).joined(separator: "\n"))
                .write(to: output, atomically: true, encoding: .utf8)
            audioLog.info("파일 회의록 작성 완료: 발화 \(lines.count, privacy: .public)개")
            return output
        }
        if let checkpoint, let attrs = try? FileManager.default.attributesOfItem(atPath: checkpoint.path),
           attrs[.type] as? FileAttributeType == .typeRegular {
            unlink(checkpoint.path)
        }
        return output
    }

    // MARK: - whisper

    // whisper-cli의 내장 VAD는 -t와 별개로 여러 스레드를 쓴다. 감지와 인식을 한 번에 하나씩 실행한다.
    private static func detectSpeech(_ wav: URL, diagnostic: TranscriptionDiagnostics) async throws -> VoiceActivity? {
        guard FileManager.default.fileExists(atPath: vadModelPath) else { return nil }
        if FileManager.default.isExecutableFile(atPath: vadPath) {
            diagnostic.stage = "음성 구간 감지"
            let result = try await LocalCommand.run(executable: URL(fileURLWithPath: vadPath),
                arguments: ["-np", "-t", String(whisperThreads), "-vm", vadModelPath, "-f", wav.path],
                environment: ProcessInfo.processInfo.environment, timeout: 600,
                errorLog: diagnostic.work.appendingPathComponent("vad.log"))
            if result.status == 0, let speech = VoiceActivity(result.text) { return speech }
        }
        let warning = "음성 감지를 사용할 수 없어 무음 구간을 포함해 전사했습니다."
        if !diagnostic.warnings.contains(warning) { diagnostic.warnings.append(warning) }
        return nil
    }

    private static func runWhisper(_ wav: URL, speaker: String, diagnostic: TranscriptionDiagnostics) async throws -> [Segment] {
        let work = diagnostic.work
        let base = work.appendingPathComponent(speaker)
        let logURL = work.appendingPathComponent("\(speaker).log")
        // 이번 구간에 결과가 없을 때 직전 구간의 JSON을 다시 읽지 않도록 한다.
        let json = base.appendingPathExtension("json")
        if FileManager.default.fileExists(atPath: json.path) { try FileManager.default.removeItem(at: json) }
        let speech = try await detectSpeech(wav, diagnostic: diagnostic)
        if speech?.ranges.isEmpty == true { return [] }
        diagnostic.stage = "음성 인식 실행 (\(speaker))"

        // -mc 0: 앞 구간 문장을 다음 구간의 힌트로 넘기지 않는다. 같은 문장을 수십 번 반복해 적는 오류가 사라지고
        // 2배 빨라진다(194초 음성 기준 40초 → 19초, 정답 대비 글자 오류 0%).
        let arguments = [
            "-m", modelPath, "-f", wav.path, "-l", "ko", "-mc", "0",
            "-oj", "-of", base.path, "-np",
            "-t", String(whisperThreads),
        ]
        try JSONEncoder().encode([whisperPath] + arguments)
            .write(to: work.appendingPathComponent("\(speaker).command.json"))

        let result = try await LocalCommand.run(executable: URL(fileURLWithPath: whisperPath),
            arguments: arguments, environment: ProcessInfo.processInfo.environment, timeout: 6 * 3600, errorLog: logURL)
        guard result.status == 0 else {
            throw Failure.whisper(String(decoding: result.stderr.suffix(600), as: UTF8.self)
                .trimmingCharacters(in: .whitespacesAndNewlines))
        }

        diagnostic.stage = "음성 인식 결과 읽기 (\(speaker).json)"
        guard (try json.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0) <= 16 * 1_024 * 1_024 else {
            throw RecordingError.invalid("전사 결과가 너무 큽니다. 녹음을 나누어 전사하세요.")
        }
        let data = try Data(contentsOf: json)
        let segments = try decodeWhisper(data, speaker: speaker)
        if String(data: data, encoding: .utf8) == nil {
            try diagnostic.retainWarning("음성 인식 결과의 잘못된 문자를 �로 표시했습니다. 해당 구간은 원음을 확인해 주세요.")
        }
        guard let speech else { return segments }
        return segments.filter { speech.overlaps(start: $0.start, end: $0.end) }
    }

    static func decodeWhisper(_ data: Data, speaker: String) throws -> [Segment] {
        struct Output: Decodable {
            struct Item: Decodable {
                struct Offsets: Decodable { let from: Int; let to: Int }
                let offsets: Offsets
                let text: String
            }
            let transcription: [Item]
        }
        // UTF-8 바이트 오류만 대체한다. JSON 구조·필드 오류는 여전히 실패로 처리한다.
        let readable = String(data: data, encoding: .utf8) == nil ? Data(String(decoding: data, as: UTF8.self).utf8) : data
        return try JSONDecoder().decode(Output.self, from: readable).transcription.compactMap { item in
            let text = item.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { return nil }
            return Segment(
                start: Double(item.offsets.from) / 1000, end: Double(item.offsets.to) / 1000,
                speaker: speaker, text: text)
        }
    }

    // MARK: - Cohere Transcribe 2 (CrispASR)

    private static func runCohere(_ wav: URL, speaker: String, diagnostic: TranscriptionDiagnostics) async throws -> [Segment] {
        let work = diagnostic.work
        let base = work.appendingPathComponent(speaker)
        let logURL = work.appendingPathComponent("\(speaker).log")
        let json = base.appendingPathExtension("json")
        if FileManager.default.fileExists(atPath: json.path) { try FileManager.default.removeItem(at: json) }
        diagnostic.stage = "음성 인식 실행 (\(speaker), Cohere)"

        // 모델 안내대로 앞에 음성 감지를 두지 않는다(오류율이 오르고 느려짐). 무음 조각은 CrispASR가 건너뛴다.
        // -ojf: Cohere는 최대 35초를 한 조각으로 돌려주므로, 단어별 시각을 받아 문장 단위로 다시 나눈다.
        let arguments = [
            "-m", cohereModelPath, "-f", wav.path, "-l", "ko",
            "-ojf", "-of", base.path, "-np",
            "-t", String(whisperThreads),
        ]
        try JSONEncoder().encode([crispasrPath] + arguments)
            .write(to: work.appendingPathComponent("\(speaker).command.json"))

        let result = try await LocalCommand.run(executable: URL(fileURLWithPath: crispasrPath),
            arguments: arguments, environment: ProcessInfo.processInfo.environment, timeout: 6 * 3600, errorLog: logURL)
        guard result.status == 0 else {
            throw Failure.cohere(String(decoding: result.stderr.suffix(600), as: UTF8.self)
                .trimmingCharacters(in: .whitespacesAndNewlines))
        }

        diagnostic.stage = "음성 인식 결과 읽기 (\(speaker).json)"
        guard FileManager.default.fileExists(atPath: json.path) else { return [] }
        guard (try json.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0) <= 16 * 1_024 * 1_024 else {
            throw RecordingError.invalid("전사 결과가 너무 큽니다. 녹음을 나누어 전사하세요.")
        }
        let data = try Data(contentsOf: json)
        let segments = try decodeCohere(data, speaker: speaker)
        if String(data: data, encoding: .utf8) == nil {
            try diagnostic.retainWarning("음성 인식 결과의 잘못된 문자를 �로 표시했습니다. 해당 구간은 원음을 확인해 주세요.")
        }
        return segments
    }

    /// CrispASR JSON을 읽는다. 단어 시각이 있으면 문장 끝, 0.8초 이상 쉰 곳, 15초마다 나눈다.
    static func decodeCohere(_ data: Data, speaker: String) throws -> [Segment] {
        struct Offsets: Decodable { let from: Int; let to: Int }
        struct Word: Decodable { let text: String; let offsets: Offsets }
        struct Item: Decodable { let offsets: Offsets; let text: String; let words: [Word]? }
        struct Output: Decodable { let transcription: [Item] }

        let readable = String(data: data, encoding: .utf8) == nil ? Data(String(decoding: data, as: UTF8.self).utf8) : data
        var segments: [Segment] = []
        for item in try JSONDecoder().decode(Output.self, from: readable).transcription {
            let words = (item.words ?? []).filter { !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            guard !words.isEmpty else {
                let text = item.text.trimmingCharacters(in: .whitespacesAndNewlines)
                if !text.isEmpty {
                    segments.append(Segment(start: Double(item.offsets.from) / 1000,
                                            end: Double(max(item.offsets.from, item.offsets.to)) / 1000,
                                            speaker: speaker, text: text))
                }
                continue
            }
            // 단어 목록은 띄어 쓴 두 말을 한 단어로 합치기도 한다("IT 단" → "IT단"). 공백을 빼고 원문과 맞춰 보며
            // 단어 위치를 찾아 원문의 띄어쓰기를 그대로 쓴다. 어긋난 단어는 조금 앞까지 찾아보고, 못 찾으면 그 단어만 건너뛴다.
            let source = item.text
            func skipSpaces(_ index: inout String.Index) {
                while index < source.endIndex, source[index].isWhitespace { index = source.index(after: index) }
            }
            func match(_ letters: [Character], at start: String.Index) -> String.Index? {
                var index = start
                for character in letters {
                    skipSpaces(&index)
                    guard index < source.endIndex, source[index] == character else { return nil }
                    index = source.index(after: index)
                }
                return index
            }
            var cursor = source.startIndex
            var located: [Range<String.Index>?] = []
            for word in words {
                let letters = word.text.filter { !$0.isWhitespace }.map { $0 }
                var probe = cursor
                var found: Range<String.Index>?
                for _ in 0..<40 {
                    skipSpaces(&probe)
                    guard probe < source.endIndex else { break }
                    if let end = match(letters, at: probe) { found = probe..<end; break }
                    probe = source.index(after: probe)
                }
                if let found { cursor = found.upperBound }
                located.append(found)
            }
            var current: [Word] = []
            var currentStart = 0
            func flush() {
                guard let first = current.first, let last = current.last else { return }
                let text: String
                if let head = located[currentStart], let tail = located[currentStart + current.count - 1] {
                    text = String(source[head.lowerBound..<tail.upperBound]).trimmingCharacters(in: .whitespacesAndNewlines)
                } else {
                    text = current.map { $0.text.trimmingCharacters(in: .whitespacesAndNewlines) }.joined(separator: " ")
                }
                currentStart += current.count
                segments.append(Segment(start: Double(first.offsets.from) / 1000,
                                        end: Double(max(first.offsets.from, last.offsets.to)) / 1000,
                                        speaker: speaker, text: text))
                current = []
            }
            for word in words {
                if let previous = current.last, let first = current.first,
                   word.offsets.from - previous.offsets.to >= 800 || word.offsets.from - first.offsets.from >= 15_000 {
                    flush()
                }
                current.append(word)
                let token = word.text.trimmingCharacters(in: .whitespacesAndNewlines)
                if let end = token.last, ".?!。？！".contains(end) { flush() }
            }
            flush()
        }
        return segments
    }

    // MARK: - 화자 분리

    /// 조각을 목소리별로 묶어 "화자1", "화자2"…로 바꾼다.
    /// 불확실한 결과는 새 인물로 늘리지 않고 미확인으로 남긴다.
    private static func splitSpeakers(_ segments: [Segment], wav: URL, name: String,
                                      diagnostic: TranscriptionDiagnostics, maxSpeakers: Int? = nil,
                                      engine: SpeakerEngine) async -> [Segment] {
        do {
            diagnostic.stage = "화자 구분 (\(name))"
            let input = diagnostic.work.appendingPathComponent("\(name).segments.json")
            let spans = segments.map { ["start": $0.start, "end": $0.end] }
            try JSONSerialization.data(withJSONObject: spans).write(to: input)

            let community = engine == .community1
            let script = community ? communityScript : diarizeScript
            let model = community ? paths.communityModelFolder.path : speakerModelPath
            let python = community ? paths.communityPythonPath : pythonPath
            var arguments = [script, wav.path, input.path, model]
            if let maxSpeakers { arguments += ["--max-speakers", String(max(1, maxSpeakers))] }
            let output = try await LocalCommand.run(executable: URL(fileURLWithPath: python),
                arguments: arguments,
                environment: ProcessInfo.processInfo.environment, timeout: 1800)
            guard output.status == 0 else { throw Failure.missing("\(community ? "Community-1" : "ECAPA") 종료 코드 \(output.status)") }
            let result = try JSONDecoder().decode(SpeakerResult.self, from: output.stdout)
            let labeled = try applyingSpeakers(result, to: segments, name: name)
            diagnostic.warnings += (result.warnings ?? []).map { "\(name): \($0)" }
            audioLog.info("\(name) \(result.speakers, privacy: .public)명으로 분리")
            return labeled
        } catch {
            audioLog.error("화자 분리 실패: \(error.localizedDescription, privacy: .public)")
            diagnostic.warnings.append("\(name) 화자 구분에 실패해 화자를 나누지 않았습니다.")
            return segments
        }
    }

    struct SpeakerResult: Decodable {
        let labels: [Int]
        let speakers: Int
        var warnings: [String]? = nil
    }

    static func applyingSpeakers(_ result: SpeakerResult, to segments: [Segment], name: String) throws -> [Segment] {
        guard result.labels.count == segments.count, result.speakers >= 0,
              result.labels.allSatisfy({ $0 >= 0 && $0 <= result.speakers }),
              Set(result.labels.filter { $0 > 0 }).count == result.speakers else {
            throw Failure.missing("화자 구분 결과 형식 오류")
        }
        return zip(segments, result.labels).map { segment, label in
            var segment = segment
            segment.speaker = label == 0 ? "\(name)(미확인)"
                : result.speakers == 1 ? name : "\(name)\(label)"
            return segment
        }
    }

    // MARK: - 정리

    /// 시간순으로 놓고, 같은 사람이 이어서 말한 조각은 한 줄로 붙인다.
    private static func merge(_ segments: [Segment]) -> [Segment] {
        var lines: [Segment] = []
        for segment in segments.sorted(by: { $0.start < $1.start }) {
            if var last = lines.last, last.speaker == segment.speaker,
               segment.start - last.end < 2, last.text.count + segment.text.count < 300 {
                last.text += " " + segment.text
                last.end = max(last.end, segment.end)
                lines[lines.count - 1] = last
            } else {
                lines.append(segment)
            }
        }
        return lines
    }

    private static func render(_ lines: [Segment], title: String, legend: String) -> String {
        var text = "전사 · \(title)\n\(legend)\n\n"
        if lines.isEmpty { text += "(알아들을 수 있는 말소리가 없었습니다)\n" }
        for line in lines {
            let s = Int(line.start)
            text += String(format: "[%02d:%02d:%02d] ", s / 3600, s / 60 % 60, s % 60)
            text += "\(line.speaker): \(line.text)\n"
        }
        return text
    }
}
