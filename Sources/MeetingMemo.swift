import Foundation

/// 이 메모와 태그는 전사·화자·회의록과 분리해 녹음 폴더에 저장한다.
struct MeetingMemo: Codable, Equatable, Sendable {
    static let fileName = ".meeting-memo.json"
    static let textLimit = 4_000
    static let tagLimit = 20
    static let tagLength = 32
    private static let byteLimit = 64 * 1_024

    let text: String
    let tags: [String]
    var isEmpty: Bool { text.isEmpty && tags.isEmpty }
    var tagLine: String { tags.map { "#" + $0 }.joined(separator: " ") }
    var searchText: String { tagLine + "\n" + text }

    init() {
        text = ""
        tags = []
    }

    init(text: String, tagInput: String) throws {
        guard text.utf8.count <= Self.byteLimit, text.count <= Self.textLimit else {
            throw RecordingError.invalid("메모는 \(Self.textLimit)자까지 입력하세요.")
        }
        guard tagInput.utf8.count <= Self.byteLimit else {
            throw RecordingError.invalid("태그를 줄여 주세요.")
        }
        var seen = Set<String>()
        var tags = [String]()
        for token in tagInput.split(whereSeparator: { $0.isWhitespace || $0 == "," || $0 == "，" }) {
            let tag = String(token.drop(while: { $0 == "#" })).precomposedStringWithCanonicalMapping
            guard !tag.isEmpty else { continue }
            guard tag.count <= Self.tagLength else {
                throw RecordingError.invalid("태그 한 개는 \(Self.tagLength)자까지 입력하세요.")
            }
            if seen.insert(tag.lowercased()).inserted { tags.append(tag) }
            guard tags.count <= Self.tagLimit else {
                throw RecordingError.invalid("태그는 \(Self.tagLimit)개까지 입력하세요.")
            }
        }
        self.tags = tags
        self.text = text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func load(in folder: URL) throws -> Self {
        let file = folder.appendingPathComponent(fileName)
        guard FileManager.default.fileExists(atPath: file.path) else { return Self() }
        let data = try RecordingInfo.readMetadata(file)
        guard data.count <= byteLimit else { throw CocoaError(.fileReadCorruptFile) }
        let memo = try JSONDecoder().decode(Self.self, from: data)
        guard memo.text.count <= textLimit, memo.tags.count <= tagLimit,
              memo.tags.allSatisfy({ !$0.isEmpty && $0.count <= tagLength }) else {
            throw CocoaError(.fileReadCorruptFile)
        }
        return memo
    }

    static func open(in folder: URL) async throws -> Self {
        try Task.checkCancellation()
        return try load(in: folder)
    }

    func save(for recording: SavedRecording, replacing previous: Self) throws {
        let folder = recording.folder
        let data = try JSONEncoder().encode(self)
        guard data.count <= Self.byteLimit else { throw RecordingError.invalid("메모와 태그의 용량을 줄여 주세요.") }
        try DocumentTransaction.exclusively(in: folder) {
            guard recording.folderNumber != nil, !RecordingRecovery.isPending(in: folder),
                  try RecordingStore.recording(in: folder) == recording, try Self.load(in: folder) == previous else {
                throw RecordingError.invalid("녹음이나 메모가 변경됐습니다. 메모를 다시 불러온 뒤 수정하세요.")
            }
            try data.write(to: folder.appendingPathComponent(Self.fileName), options: .atomic)
        }
    }
}
