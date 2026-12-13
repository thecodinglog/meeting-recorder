import Foundation

/// 회의록 본문·작성 정보·이전 버전을 한 번에 교체한다. 녹음 목록에서는 이 파일을 읽지 않는다.
struct MeetingMinutesHistory: Sendable {
    static let fileName = ".meeting-minutes-history.json"
    static let limit = 10
    static let maxMiB = 4

    struct Version: Codable, Identifiable, Sendable {
        var id = UUID()
        let text: String
        let metadata: MeetingDocuments.MinutesMetadata
    }

    let current: Version?
    let previous: [Version]
    private let folder: URL
    private let stamps: [Stamp?]

    private struct Stamp: Equatable, Sendable {
        let number: UInt64?
        let size: Int?
        let modified: Date?

        init?(_ file: URL) throws {
            guard FileManager.default.fileExists(atPath: file.path) else { return nil }
            let values = try FileManager.default.attributesOfItem(atPath: file.path)
            guard values[.type] as? FileAttributeType == .typeRegular else {
                throw RecordingError.invalid("회의록 파일의 형식을 확인하세요. \(file.lastPathComponent)")
            }
            number = values[.systemFileNumber] as? UInt64
            size = values[.size] as? Int
            modified = values[.modificationDate] as? Date
        }
    }

    private static func stamps(in folder: URL) throws -> [Stamp?] {
        try [MeetingDocuments.minutesName, MeetingDocuments.metadataName, fileName, RecordingInfo.fileName]
            .map { try Stamp(folder.appendingPathComponent($0)) }
    }

    static func load(in folder: URL) throws -> Self {
        try DocumentTransaction.repair(in: folder)
        let stamps = try Self.stamps(in: folder)
        let previous: [Version]
        if stamps[2] != nil {
            let data = try MeetingDocuments.read(folder.appendingPathComponent(fileName), maxMiB: maxMiB)
            previous = try JSONDecoder().decode([Version].self, from: data)
            guard previous.count <= limit, Set(previous.map(\.id)).count == previous.count else {
                throw RecordingError.invalid("이전 회의록 파일을 확인하세요.")
            }
        } else {
            previous = []
        }
        var current: Version?
        if let stamp = stamps[0] {
            let data = try MeetingDocuments.read(folder.appendingPathComponent(MeetingDocuments.minutesName), maxMiB: maxMiB)
            guard let text = String(data: data, encoding: .utf8) else {
                throw RecordingError.invalid("현재 회의록의 문자 인코딩을 확인하세요.")
            }
            let metadata: MeetingDocuments.MinutesMetadata
            if stamps[1] != nil {
                let file = folder.appendingPathComponent(MeetingDocuments.metadataName)
                metadata = try JSONDecoder().decode(MeetingDocuments.MinutesMetadata.self, from: RecordingInfo.readMetadata(file))
            } else {
                metadata = .init(fingerprint: "", provider: "", model: "", createdAt: stamp.modified ?? Date())
            }
            current = Version(text: text, metadata: metadata)
        }
        return Self(current: current, previous: previous, folder: folder, stamps: stamps)
    }

    static func save(_ text: String, metadata: MeetingDocuments.MinutesMetadata, in folder: URL) throws -> URL {
        try load(in: folder).commit(Version(text: text, metadata: metadata))
    }

    static func open(in folder: URL) async throws -> Self {
        try Task.checkCancellation()
        return try load(in: folder)
    }

    func restore(_ id: UUID, recording: SavedRecording) async throws -> URL {
        guard recording.folder == folder, !recording.transcriptOutdated,
              let version = previous.first(where: { $0.id == id }) else {
            throw RecordingError.invalid("복원할 회의록을 다시 선택하세요.")
        }
        return try commit(version, recording: recording)
    }

    private func commit(_ version: Version, recording: SavedRecording? = nil) throws -> URL {
        try Task.checkCancellation()
        let maxBytes = Self.maxMiB * 1_024 * 1_024
        guard !version.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              version.text.utf8.count <= maxBytes else {
            throw RecordingError.invalid("회의록이 비어 있거나 \(Self.maxMiB) MiB를 초과합니다.")
        }
        let encoder = JSONEncoder()
        let metadata = try encoder.encode(version.metadata)
        guard metadata.count <= 1_024 * 1_024 else { throw RecordingError.invalid("회의록 작성 정보가 너무 큽니다.") }

        // 각 버전을 한 번씩만 인코딩해 보관 용량을 넘기기 전에 멈춘다.
        var older = previous.filter { $0.id != version.id }
        if let current { older.insert(current, at: 0) }
        var archive = Data("[".utf8)
        for (index, item) in older.prefix(Self.limit).enumerated() {
            try Task.checkCancellation()
            let data = try encoder.encode(item)
            guard archive.count + data.count + 2 <= maxBytes else {
                if index == 0 {
                    throw RecordingError.invalid("현재 회의록이 보관 한도를 넘어 새 회의록을 저장할 수 없습니다.")
                }
                break
            }
            if index > 0 { archive.append(0x2c) }
            archive.append(data)
        }
        archive.append(0x5d)
        try DocumentTransaction.save([(MeetingDocuments.minutesName, Data(version.text.utf8)),
                                      (MeetingDocuments.metadataName, metadata),
                                      (Self.fileName, archive)], in: folder) {
            try Task.checkCancellation()
            let conflict = RecordingError.invalid("녹음이나 회의록이 변경되었습니다. 다시 열어 확인하세요.")
            guard try Self.stamps(in: folder) == stamps, !RecordingRecovery.isPending(in: folder) else { throw conflict }
            if let recording, try RecordingStore.recording(in: folder) != recording { throw conflict }
        }
        return folder.appendingPathComponent(MeetingDocuments.minutesName)
    }
}

enum MeetingMinutesPreview {
    /// 각 줄의 위치를 한 번만 방문한다. 같은 줄이 반복되면 앞에서부터 짝을 맞춘다.
    static func changes(from previous: String, to current: String) throws -> String {
        let limit = 20_000
        let old = previous.split(maxSplits: limit, omittingEmptySubsequences: false, whereSeparator: \.isNewline)
        let new = current.split(maxSplits: limit, omittingEmptySubsequences: false, whereSeparator: \.isNewline)
        guard old.count <= limit, new.count <= limit else {
            return "2만 줄을 초과하는 회의록은 버전별 본문에서 확인하세요."
        }
        var positions: [Substring: [Int]] = [:]
        for index in old.indices.reversed() { positions[old[index], default: []].append(index) }
        var cursor = 0, added = 0, result = ""
        for (index, line) in new.enumerated() {
            try Task.checkCancellation()
            var match = positions[line]?.popLast()
            while let i = match, i < cursor { match = positions[line]?.popLast() }
            if let i = match {
                for j in cursor..<i { result += "− \(j + 1)   \(old[j])\n" }
                for j in added..<index { result += "+ \(j + 1)   \(new[j])\n" }
                cursor = i + 1
                added = index + 1
            }
        }
        for j in cursor..<old.endIndex { result += "− \(j + 1)   \(old[j])\n" }
        for j in added..<new.endIndex { result += "+ \(j + 1)   \(new[j])\n" }
        return result.isEmpty ? "본문에 변경된 내용이 없습니다." : result
    }

    static func pages(for text: String, comparingWith current: String?) async throws -> [String] {
        try Task.checkCancellation()
        let preview = try current.map { try changes(from: text, to: $0) } ?? text
        var pages: [String] = []
        var remaining = preview[...]
        while !remaining.isEmpty {
            try Task.checkCancellation()
            var page = remaining.prefix(6_000)
            if page.endIndex != remaining.endIndex, let end = page.suffix(2_000).lastIndex(where: \.isNewline) {
                page = page[...end]
            }
            pages.append(String(page))
            remaining = remaining[page.endIndex...]
        }
        return pages
    }
}
