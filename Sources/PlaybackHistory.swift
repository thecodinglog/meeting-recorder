import CryptoKit
import Foundation

/// 이름을 바꿔도 같은 원음이면 이어 듣는다. 경로나 제목은 환경설정에 기록하지 않는다.
struct PlaybackHistory {
    private struct Entry: Codable {
        let key: String
        let seconds: Double
    }
    private static let storageKey = "recording.playbackPositions.v1"
    private static let limit = 256
    private let defaults: UserDefaults?
    private var entries: [Entry]
    private var key: String?
    private var pending: Double?
    private var lastSave = 0.0

    init(defaults: UserDefaults?) {
        self.defaults = defaults
        if let data = defaults?.data(forKey: Self.storageKey), data.count <= 64 * 1024,
           let saved = try? JSONDecoder().decode([Entry].self, from: data) {
            entries = Array(saved.suffix(Self.limit))
        } else {
            entries = []
        }
    }

    mutating func open(_ recording: SavedRecording, duration: Double) -> Double {
        close()
        guard defaults != nil, let file = RecordingSpace.File(recording.audio) else { return 0 }
        let identity = "\(file.number)|\(file.bytes)|\(file.modified.timeIntervalSinceReferenceDate.bitPattern)|\(recording.createdAt.timeIntervalSinceReferenceDate.bitPattern)|\(recording.editID?.uuidString ?? "")"
        key = Data(SHA256.hash(data: Data(identity.utf8))).base64EncodedString()
        lastSave = ProcessInfo.processInfo.systemUptime
        guard let entry = entries.last(where: { $0.key == key }), entry.seconds > 0,
              entry.seconds < duration - 0.3 else { return 0 }
        return entry.seconds
    }

    mutating func update(_ seconds: Double, duration: Double) {
        guard key != nil, seconds.isFinite else { return }
        pending = seconds >= duration - 0.3 ? 0 : max(0, seconds)
        if ProcessInfo.processInfo.systemUptime - lastSave >= 20 { flush() }
    }

    mutating func flush() {
        guard let defaults, let key, let pending else { return }
        self.pending = nil
        lastSave = ProcessInfo.processInfo.systemUptime
        guard (entries.last(where: { $0.key == key })?.seconds ?? 0) != pending else { return }
        entries.removeAll { $0.key == key }
        if pending > 0 { entries.append(Entry(key: key, seconds: pending)) }
        if entries.count > Self.limit { entries.removeFirst(entries.count - Self.limit) }
        if let data = try? JSONEncoder().encode(entries) { defaults.set(data, forKey: Self.storageKey) }
    }

    mutating func close() {
        flush()
        key = nil
    }
}
