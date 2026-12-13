import Foundation
import Testing
@testable import MeetingRecorder

struct RecordingRangeTests {
    private struct Fixture {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        var folder: URL { root.appendingPathComponent("시험") }
        var file: URL { folder.appendingPathComponent(RecordingRanges.fileName) }

        init() throws {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        }

        @discardableResult
        func save(_ item: RecordingRange) throws -> [RecordingRange] {
            try RecordingRanges.updating(item, in: folder, duration: 10)
        }

        func remove() { try? FileManager.default.removeItem(at: root) }
    }

    @Test func overlappingRangesCanBeEditedAndRemovedIndividually() throws {
        let test = try Fixture()
        defer { test.remove() }
        let point = RecordingBookmark(time: 2, note: "질문")
        try RecordingBookmarks.save([point], in: test.folder)
        #expect(try RecordingRanges.read(in: test.folder).isEmpty)
        let first = RecordingRange(name: "결론", start: 2, end: 7)
        var other = RecordingRange(name: "논의", start: 1, end: 4)
        try test.save(first)
        #expect(try test.save(other) == [other, first])
        other.name = "  후속 일정  "
        other.start = 3.25
        other.end = 8
        let updated = try test.save(other)
        #expect(updated.map(\.name) == ["결론", "후속 일정"])
        #expect(updated.map(\.id) == [first.id, other.id])
        #expect(try RecordingRanges.read(in: test.folder) == updated)
        let kept = try RecordingRanges.updating(first, removing: true, in: test.folder, duration: 10)
        #expect(kept.map(\.id) == [other.id])
        #expect(try RecordingBookmarks.read(in: test.folder) == [point])
    }

    @Test func trimsBothEdgesAndShiftsAgainOnNextEdit() throws {
        let test = try Fixture()
        defer { test.remove() }
        let ranges = [
            RecordingRange(name: "이전", start: 0, end: 2),
            RecordingRange(name: "앞", start: 1, end: 4),
            RecordingRange(name: "가운데", start: 3, end: 7),
            RecordingRange(name: "끝", start: 8, end: 10),
            RecordingRange(name: "짧아진 구간", start: 8.75, end: 10),
            RecordingRange(name: "이후", start: 9, end: 10)
        ]
        for item in ranges { try test.save(item) }
        try RecordingRanges.trim(in: test.folder, start: 2, end: 9)
        let first = try RecordingRanges.read(in: test.folder)
        #expect(first.map(\.id) == ranges[1...3].map(\.id))
        #expect(first.map(\.start) == [0, 1, 6])
        #expect(first.map(\.end) == [2, 5, 7])
        try RecordingRanges.trim(in: test.folder, start: 1, end: 5)
        let second = try RecordingRanges.read(in: test.folder)
        #expect(second.map(\.name) == ["앞", "가운데"])
        #expect(second.map(\.start) == [0, 0])
        #expect(second.map(\.end) == [1, 4])
    }

    @Test func validatesLoopLimitsAndRejectsUnplayableWritesWithoutChangingFile() throws {
        let test = try Fixture()
        defer { test.remove() }
        let exact = RecordingRange(name: "반복", start: 9.5, end: 10)
        #expect(exact.contains(9.5))
        #expect(!exact.contains(10))
        #expect(!exact.contains(.nan))
        #expect(exact.playable(in: 10) == exact)
        #expect(exact.playable(in: 9.95) == nil)
        #expect(RecordingRange(name: "끝", start: 8, end: 11).playable(in: 10)?.end == 10)
        try test.save(exact)
        let before = try Data(contentsOf: test.file)
        for item in [
            RecordingRange(name: "   ", start: 0, end: 1),
            RecordingRange(name: String(repeating: "가", count: 101), start: 0, end: 1),
            RecordingRange(name: "가\n나", start: 0, end: 1),
            RecordingRange(name: "시작", start: -1, end: 1),
            RecordingRange(name: "짧은 구간", start: 0, end: 0.49),
            RecordingRange(name: "역순", start: 3, end: 1),
            RecordingRange(name: "끝", start: 3, end: 11),
            RecordingRange(name: "시작", start: .nan, end: 1),
            RecordingRange(name: "끝", start: 0, end: .infinity)
        ] {
            #expect(throws: RecordingError.self) { try test.save(item) }
        }
        #expect(try Data(contentsOf: test.file) == before)
    }

    @Test func damagedOrOversizedMetadataIsNeverOverwritten() throws {
        let test = try Fixture()
        defer { test.remove() }
        let valid = RecordingRange(name: "요약", start: 0, end: 2)
        let duplicate = try JSONEncoder().encode([valid, valid])
        for data in [duplicate, Data([0]), Data(count: 1_024 * 1_024 + 1)] {
            try data.write(to: test.file)
            #expect(throws: (any Error).self) { try test.save(valid) }
            #expect(throws: (any Error).self) { try RecordingRanges.trim(in: test.folder, start: 0, end: 1) }
            #expect(try Data(contentsOf: test.file) == data)
        }
    }

    @Test func capturedPointsAndDraggedHandlesKeepBoundsOrdered() {
        var bounds = RecordingRangeBounds()
        #expect(bounds.capture(starting: false, at: 2, duration: 10) == false)
        #expect(bounds.capture(starting: true, at: 9.9, duration: 10) == false)
        #expect(bounds.capture(starting: true, at: 2, duration: 10) == true)
        #expect(bounds.capture(starting: false, at: 2.1, duration: 10) == false)
        #expect(bounds.capture(starting: false, at: 5, duration: 10) == true)
        bounds.move(starting: true, to: 9, duration: 10)
        #expect(bounds.start == 4.5)
        bounds.move(starting: false, to: 1, duration: 10)
        #expect(bounds.end == 5)
        bounds.move(starting: false, to: 99, duration: 10)
        #expect(bounds.end == 10)
        bounds.move(starting: true, to: 3.14, duration: 10)
        #expect(bounds.start == 3.1)
        #expect(bounds.capture(starting: false, at: 6, duration: 10) == true)
        #expect(bounds.capture(starting: true, at: 8, duration: 10) == true)
        #expect(bounds.start == 8 && bounds.end == nil)
    }

    @Test func externalRecordingImportCopiesRangesWithoutModifyingOriginal() async throws {
        let test = try Fixture()
        defer { test.remove() }
        let target = test.root.appendingPathComponent("보관함")
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: false)
        try Data([1]).write(to: test.folder.appendingPathComponent("전체.m4a"))
        let original = RecordingRange(name: "주요 내용", start: 1, end: 3)
        try test.save(original)
        let copy = try await RecordingImport.prepare(test.folder, in: target, managedFolders: [target])
        #expect(try RecordingRanges.read(in: copy) == [original])
        _ = try RecordingRanges.updating(original, removing: true, in: copy, duration: 10)
        #expect(try RecordingRanges.read(in: test.folder) == [original])
    }
}
