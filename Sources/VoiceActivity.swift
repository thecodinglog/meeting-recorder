import Foundation

/// whisper-vad-speech-segments의 1/100초 단위 출력을 원음 기준 초로 변환한다.
struct VoiceActivity {
    let ranges: [Range<Double>]

    init?(_ output: String) {
        guard output.utf8.count <= 512 * 1_024 else { return nil }
        let lines = output.split(whereSeparator: \.isNewline)
        guard lines.count <= 4097, lines.first == "Detected \(lines.count - 1) speech segments:" else { return nil }
        var parsed: [Range<Double>] = []
        for (index, line) in lines.dropFirst().enumerated() {
            let prefix = "Speech segment \(index): start = "
            guard line.hasPrefix(prefix) else { return nil }
            let pair = line.dropFirst(prefix.count).components(separatedBy: ", end = ")
            guard pair.count == 2, let start = Double(pair[0]), let end = Double(pair[1]),
                  start >= 0, end.isFinite, end > start,
                  start / 100 >= (parsed.last?.lowerBound ?? 0),
                  end / 100 >= (parsed.last?.upperBound ?? 0) else { return nil }
            parsed.append((start / 100)..<(end / 100))
        }
        ranges = parsed
    }

    func overlaps(start: Double, end: Double) -> Bool {
        var low = 0, high = ranges.count
        while low < high {
            let mid = (low + high) / 2
            if ranges[mid].upperBound <= start { low = mid + 1 }
            else { high = mid }
        }
        return low < ranges.count && ranges[low].lowerBound < end && start < end
    }
}
