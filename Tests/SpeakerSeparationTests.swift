import Foundation
import Testing
@testable import MeetingRecorder

struct SpeakerSeparationTests {
    private func segments(_ count: Int) -> [Transcriber.Segment] {
        (0..<count).map { .init(start: Double($0), end: Double($0 + 1), speaker: "상대방", text: "발화") }
    }

    @Test func unknownIsNotPresentedAsAnotherPerson() throws {
        let result = Transcriber.SpeakerResult(labels: [1, 0, 2, 1], speakers: 2)
        let labeled = try Transcriber.applyingSpeakers(result, to: segments(4), name: "상대방")
        #expect(labeled.map(\.speaker) == ["상대방1", "상대방(미확인)", "상대방2", "상대방1"])
        #expect(labeled.map(\.text) == segments(4).map(\.text))
        #expect(labeled.map(\.start) == segments(4).map(\.start))
    }

    @Test func oneKnownSpeakerDoesNotHideUnknownSegments() throws {
        let labeled = try Transcriber.applyingSpeakers(.init(labels: [1, 0], speakers: 1), to: segments(2), name: "나")
        #expect(labeled.map(\.speaker) == ["나", "나(미확인)"])
        let unknown = try Transcriber.applyingSpeakers(.init(labels: [0, 0], speakers: 0), to: segments(2), name: "화자")
        #expect(unknown.allSatisfy { $0.speaker == "화자(미확인)" })
    }

    @Test func malformedResultsAreRejected() {
        for result in [Transcriber.SpeakerResult(labels: [1], speakers: 1),
                       .init(labels: [1, -1], speakers: 1), .init(labels: [1, 3], speakers: 2),
                       .init(labels: [1, 1], speakers: 2)] {
            #expect(throws: (any Error).self) {
                try Transcriber.applyingSpeakers(result, to: segments(2), name: "상대방")
            }
        }
    }

    @Test func unknownGroupCannotBeGivenOnePersonsName() throws {
        let labeled = try Transcriber.applyingSpeakers(.init(labels: [1, 0, 2], speakers: 2),
                                                       to: segments(3), name: "상대방")
        let document = TranscriptDocument(title: "회의", segments: labeled)
        #expect(document.speakerIDs == ["상대방1", "상대방2"])
        #expect(document.text().contains("상대방(미확인)"))
    }
}
