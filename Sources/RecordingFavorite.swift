import Darwin
import Foundation

/// 녹음과 함께 이동하는 작은 표시 파일이다. 녹음 폴더를 열 때 얻은 목록을 재사용한다.
enum RecordingFavorite {
    static let fileName = ".meeting-favorite"
    private static let marker = Data("MeetingRecorder.favorite.v1\n".utf8)

    static func isMarked(in files: [URL]) -> Bool {
        guard let file = files.first(where: { $0.lastPathComponent == fileName }),
              RecordingSpace.File(file)?.bytes == Int64(marker.count) else { return false }
        return (try? RecordingInfo.readMetadata(file)) == marker
    }

    static func set(_ enabled: Bool, for recording: SavedRecording) throws {
        let folder = recording.folder
        try DocumentTransaction.exclusively(in: folder) {
            guard recording.folderNumber != nil, !RecordingRecovery.isPending(in: folder),
                  try RecordingStore.recording(in: folder) == recording else {
                throw RecordingError.invalid("복구를 마치고 녹음 목록을 새로 고친 뒤 다시 시도하세요.")
            }
            guard recording.favorite != enabled else { return }
            let file = folder.appendingPathComponent(fileName)
            if enabled {
                try marker.write(to: file, options: .withoutOverwriting)
            } else {
                guard isMarked(in: [file]), unlink(file.path) == 0 else {
                    throw RecordingError.invalid("즐겨찾기 표시 파일을 확인하고 목록을 새로 고치세요.")
                }
            }
        }
    }

    /// 두 그룹 안에서는 최신순이나 검색 관련성 순서를 그대로 유지한다.
    static func pinnedFirst(_ rows: [RecordingSearchHit]) -> [RecordingSearchHit] {
        guard rows.contains(where: { $0.recording.favorite }) else { return rows }
        var ordered = rows.filter { $0.recording.favorite }
        ordered.reserveCapacity(rows.count)
        for row in rows where !row.recording.favorite { ordered.append(row) }
        return ordered
    }

    static func results(_ hits: [RecordingSearchHit], in items: [SavedRecording]) -> [RecordingSearchHit] {
        guard !hits.isEmpty else { return [] }
        let current = Dictionary(items.map { ($0.folder, $0) }, uniquingKeysWith: { first, _ in first })
        return pinnedFirst(hits.compactMap { hit in
            guard let item = current[hit.recording.folder] else { return nil }
            return RecordingSearchHit(recording: item, source: hit.source)
        })
    }

    /// 입력 배열이 같으면 작업 단계나 재생 상태가 바뀌어도 녹음 목록을 다시 정렬하지 않는다.
    final class Ordering {
        private var previous: [SavedRecording] = []
        private var matches: [RecordingSearchHit]?
        private var ordered: [RecordingSearchHit] = []

        func rows(_ items: [SavedRecording], matching hits: [RecordingSearchHit]?) -> [RecordingSearchHit] {
            guard items != previous || matches != hits else { return ordered }
            previous = items
            matches = hits
            ordered = hits.map { RecordingFavorite.results($0, in: items) }
                ?? RecordingFavorite.pinnedFirst(items.map { RecordingSearchHit(recording: $0, source: "") })
            return ordered
        }
    }
}
