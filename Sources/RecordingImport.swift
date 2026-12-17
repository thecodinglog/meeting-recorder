import AVFoundation
import CryptoKit

/// 외부 입력을 앱 저장 위치에 보관해 재생·화자 확인·회의록 작성에 사용한다.
enum RecordingImport {
    private struct Origin: Codable {
        let source: String
        let signature: String
    }
    private static let originName = ".import.json"

    // 가져온 폴더의 이름이 바뀌어도 전체 녹음을 다시 스캔하지 않고 원본을 찾는다.
    private static func location(in root: URL, signature: String) -> URL {
        root.appendingPathComponent(".import-\(signature).json")
    }

    private static func locationForFolder(_ folder: URL) -> URL? {
        guard let data = try? RecordingInfo.readMetadata(folder.appendingPathComponent(originName)),
              let origin = try? JSONDecoder().decode(Origin.self, from: data),
              origin.signature.count == 64, origin.signature.allSatisfy(\.isHexDigit) else { return nil }
        return location(in: folder.deletingLastPathComponent(), signature: origin.signature)
    }

    static func rememberRenamedFolder(_ folder: URL) {
        guard let index = locationForFolder(folder) else { return }
        try? JSONEncoder().encode(folder.lastPathComponent).write(to: index, options: .atomic)
    }

    static func matchingLocation(for folder: URL) -> URL? {
        guard let index = locationForFolder(folder),
              let data = try? RecordingInfo.readMetadata(index),
              (try? JSONDecoder().decode(String.self, from: data)) == folder.lastPathComponent else { return nil }
        return index
    }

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
            let file = source.appendingPathComponent(name)
            if fm.fileExists(atPath: file.path) {
                let data = try RecordingInfo.readMetadata(file)
                stamps.append(data.base64EncodedString())
            }
        }
        let signature = SHA256.hash(data: Data(stamps.joined(separator: "\n").utf8))
            .map { String(format: "%02x", $0) }.joined()
        func matchesOriginal(_ saved: SavedRecording) -> Bool {
            let previousEdit = saved.editID == nil && (saved.mainOffset != (original?.mainOffset ?? 0) ||
                (saved.transcriptOutdated && original?.transcriptOutdated != true))
            return !previousEdit && saved.editID == original?.editID
        }
        if let data = try? RecordingInfo.readMetadata(location(in: root, signature: signature)),
           let name = try? JSONDecoder().decode(String.self, from: data),
           !name.isEmpty, !name.hasPrefix("."), !name.contains("/"), name != "백업" {
            let renamed = root.appendingPathComponent(name, isDirectory: true)
            if (try? renamed.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) == false,
               let details = try? RecordingInfo.readMetadata(renamed.appendingPathComponent(originName)),
               let origin = try? JSONDecoder().decode(Origin.self, from: details),
               origin.source == source.path, origin.signature == signature,
               let saved = try? RecordingStore.recording(in: renamed), matchesOriginal(saved) {
                return saved.folder
            }
        }
        let baseName = "가져오기-\(signature.prefix(24))"
        var destination = root.appendingPathComponent(baseName, isDirectory: true)
        var version = 1
        while fm.fileExists(atPath: destination.path) {
            let data = try RecordingInfo.readMetadata(destination.appendingPathComponent(originName))
            let origin = try JSONDecoder().decode(Origin.self, from: data)
            guard origin.source == source.path, origin.signature == signature else {
                throw RecordingError.invalid("가져오기 저장 위치가 다른 항목과 겹칩니다.")
            }
            let saved = try RecordingStore.recording(in: destination)
            // 원본을 다시 고르면 편집 전 분량을 가져온다. 편집본은 녹음 목록에서 직접 선택한다.
            if matchesOriginal(saved) { return destination }
            version += 1
            destination = root.appendingPathComponent("\(baseName)-\(version)", isDirectory: true)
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
            for name in [".tracks.json", RecordingBookmarks.fileName, RecordingRanges.fileName,
                         RecordingFavorite.fileName, MeetingMemo.fileName, ".meeting-project.json"] + MeetingDocuments.derivedNames {
                let file = source.appendingPathComponent(name)
                if fm.fileExists(atPath: file.path) { try fm.copyItem(at: file, to: stage.appendingPathComponent(name)) }
            }
            try MeetingCaptures.copy(from: source, to: stage)
            let info = RecordingInfo(title: original.title, audioFile: original.audio.lastPathComponent,
                                     createdAt: Date(), mainOffset: original.mainOffset,
                                     transcriptOutdated: original.transcriptOutdated, editID: original.editID)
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
        try Task.checkCancellation()
        try fm.moveItem(at: stage, to: destination)
        return destination
    }
}
