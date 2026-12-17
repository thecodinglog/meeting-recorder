import Foundation

/// 예전 버전이 녹음 폴더에 남긴 중요 구간 파일. 기능은 제거했지만
/// 녹음 이동·가져오기·백업 복원이 이 파일 때문에 실패하지 않도록 이름만 남긴다.
enum RecordingRanges {
    static let fileName = ".important-ranges.json"
}
