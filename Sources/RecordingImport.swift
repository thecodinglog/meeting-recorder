import AVFoundation
import CryptoKit

/// 외부 입력을 앱 저장 위치에 보관해 재생·화자 확인·회의록 작성에 사용한다.
enum RecordingImport {
    private struct Origin: Codable {
        let source: String
        let signature: String
    }
    private static let originName = ".import.json"

    static func prepare(_ source: URL, in root: URL, managedFolders: [URL]) async throws -> URL {
        let fm = FileManager.default
        let source = source.resolvingSymlinksInPath().standardizedFileURL
        let root = root.resolvingSymlinksInPath().standardizedFileURL
        let values = try source.resourceValues(forKeys: [.isDirectoryKey, .isRegularFileKey])
        let isFolder = values.isDirectory == true
        let compact = source.lastPathComponent.caseInsensitiveCompare(RecordingStore.compactAudioName) == .orderedSame
        let sourceFolder = isFolder ? source : source.deletingLastPathComponent()
        if isFolder || compact {
            let parent = sourceFolder.deletingLastPathComponent()
            if managedFolders.contains(where: { parent == $0.resolvingSymlinksInPath().standardizedFileURL }),
               sourceFolder.lastPathComponent != "백업", !sourceFolder.lastPathComponent.hasPrefix(".") {
                _ = try RecordingStore.recording(in: sourceFolder)
                return sourceFolder
            }
        }

        let original: SavedRecording?
        let inputs: [URL]
        if isFolder {
            guard let recording = try? RecordingStore.recording(in: source) else {
                throw RecordingError.invalid("녹음 파일이 있는 개별 녹음 폴더를 선택하세요.")
            }
            original = recording
            inputs = Array(Set([recording.audio] + RecordingStore.trackNames.map { source.appendingPathComponent($0) }))
                .filter { fm.fileExists(atPath: $0.path) }
        } else {
            guard values.isRegularFile == true, Transcriber.fileExtensions.contains(source.pathExtension.lowercased()) else {
                throw RecordingError.invalid("지원하는 음성·영상 파일을 선택하세요.")
            }
            original = nil
            inputs = [source]
        }
        // 같은 원본을 다시 고르거나 실패를 재시도하면 기존 가져오기 항목을 사용한다.
        // 원음이 수정되면 새 항목을 만들어 이전 회의록과 편집본을 보존한다.
        var stamps = [source.path]
        for file in inputs.sorted(by: { $0.path < $1.path }) {
            let value = try file.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
            stamps.append("\(file.lastPathComponent)|\(value.fileSize ?? 0)|\(value.contentModificationDate?.timeIntervalSince1970 ?? 0)")
        }
        for name in [RecordingInfo.fileName, ".tracks.json"] where isFolder {
            if let data = try? Data(contentsOf: source.appendingPathComponent(name)) {
                stamps.append(data.base64EncodedString())
            }
        }
        let signature = SHA256.hash(data: Data(stamps.joined(separator: "\n").utf8))
            .map { String(format: "%02x", $0) }.joined()
        let destination = root.appendingPathComponent("가져오기-\(signature.prefix(24))", isDirectory: true)
        if fm.fileExists(atPath: destination.path) {
            let origin = try JSONDecoder().decode(Origin.self, from: Data(contentsOf: destination.appendingPathComponent(originName)))
            guard origin.source == source.path, origin.signature == signature else {
                throw RecordingError.invalid("가져오기 저장 위치가 다른 항목과 겹칩니다.")
            }
            _ = try RecordingStore.recording(in: destination)
            return destination
        }
        // 외장 디스크가 빠졌을 때 같은 이름의 빈 저장 위치를 만들지 않는다.
        guard (try? root.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true else {
            throw RecordingError.invalid("녹음 저장 폴더를 찾지 못했습니다. 설정에서 저장 위치를 확인하세요.")
        }
        let stage = root.appendingPathComponent(".가져오기-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: stage, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: stage) }
        if let original {
            for input in inputs { try fm.copyItem(at: input, to: stage.appendingPathComponent(input.lastPathComponent)) }
            for name in [".tracks.json"] + MeetingDocuments.derivedNames {
                let file = source.appendingPathComponent(name)
                if fm.fileExists(atPath: file.path) { try fm.copyItem(at: file, to: stage.appendingPathComponent(name)) }
            }
            let info = RecordingInfo(title: original.title, audioFile: original.audio.lastPathComponent,
                                     createdAt: Date(), mainOffset: original.mainOffset,
                                     transcriptOutdated: original.transcriptOutdated)
            try JSONEncoder().encode(info).write(to: stage.appendingPathComponent(RecordingInfo.fileName), options: .atomic)
        } else {
            let audio = stage.appendingPathComponent("전체.m4a")
            if source.pathExtension.lowercased() == "m4a" {
                try fm.copyItem(at: source, to: audio)
                _ = try await RecordingStore.duration(audio)
            } else {
                let asset = AVURLAsset(url: source)
                guard let export = AVAssetExportSession(asset: asset, presetName: AVAssetExportPresetAppleM4A) else {
                    throw RecordingError.invalid("이 파일의 오디오를 가져올 수 없습니다.")
                }
                try await export.export(to: audio, as: .m4a)
                _ = try await RecordingStore.duration(audio)
            }
            let info = RecordingInfo(title: source.deletingPathExtension().lastPathComponent,
                                     audioFile: audio.lastPathComponent, createdAt: Date())
            try JSONEncoder().encode(info).write(to: stage.appendingPathComponent(RecordingInfo.fileName), options: .atomic)
        }
        try JSONEncoder().encode(Origin(source: source.path, signature: signature))
            .write(to: stage.appendingPathComponent(originName), options: .atomic)
        try fm.moveItem(at: stage, to: destination)
        return destination
    }
}
