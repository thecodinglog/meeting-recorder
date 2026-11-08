import Foundation
import Testing
@testable import MeetingRecorder

struct SpeakerSeparationTests {
    @Test func sharedMicrophoneDoesNotClaimEverySpeakerIsMe() throws {
        #expect(Transcriber.speakerName(forTrack: "나", splitMicrophone: false) == "나")
        let name = Transcriber.speakerName(forTrack: "나", splitMicrophone: true)
        #expect(name == "현장 화자")
        #expect(Transcriber.speakerName(forTrack: "상대방", splitMicrophone: true) == "상대방")
        let labeled = try Transcriber.applyingSpeakers(.init(labels: [1, 2, 0], speakers: 2),
                                                       to: segments(3), name: name)
        #expect(labeled.map(\.speaker) == ["현장 화자1", "현장 화자2", "현장 화자(미확인)"])
        let echo = Transcriber.Segment(start: 1, end: 2, speaker: "현장 화자1", text: "동일한 문장입니다")
        let remote = Transcriber.Segment(start: 1, end: 2, speaker: "상대방1", text: echo.text)
        #expect(Transcriber.removeEcho([echo, remote]).map(\.speaker) == ["상대방1"])
    }

    @Test func microphoneIsOneSpeakerUnlessExplicitlyShared() {
        #expect(!Transcriber.shouldSplitTrack("나", splitMicrophone: false))
        #expect(Transcriber.shouldSplitTrack("나", splitMicrophone: true))
        #expect(Transcriber.shouldSplitTrack("상대방", splitMicrophone: false))
    }

    @Test func representativeSamplePrefersLongSpeechOverAnInterjection() {
        let document = TranscriptDocument(title: "회의", segments: [
            .init(start: 0, end: 0.3, speaker: "상대방1", text: "네"),
            .init(start: 20, end: 30, speaker: "상대방1", text: "설명"),
            .init(start: 40, end: 60, speaker: "상대방1", text: "다른 설명")])
        #expect(document.sample(for: "상대방1")?.start == 20)
        #expect(document.sample(for: "없는 화자") == nil)
    }

    @Test func existingDocumentsWithoutEngineMetadataStillLoad() throws {
        let data = Data(#"{"title":"회의","segments":[],"warnings":[]}"#.utf8)
        #expect(try JSONDecoder().decode(TranscriptDocument.self, from: data).speakerEngine == nil)
        #expect(try JSONDecoder().decode(TranscriptDocument.self, from: data).microphoneSeparation == nil)
    }

    @Test func resultRecordsWhetherMicrophoneSeparationWasDisabled() throws {
        let source = TranscriptDocument(title: "회의", segments: [], speakerEngine: "기존 ECAPA", microphoneSeparation: false)
        let decoded = try JSONDecoder().decode(TranscriptDocument.self, from: JSONEncoder().encode(source))
        #expect(decoded.microphoneSeparation == false)
    }

    @Test func engineChoiceIsExplicitAndDefaultsToECAPA() {
        let name = "SpeakerEngineTests.\(UUID())"
        let defaults = UserDefaults(suiteName: name)!
        defer { defaults.removePersistentDomain(forName: name) }
        #expect(SpeakerEngine.selected(in: defaults) == .ecapa)
        defaults.set("community1", forKey: "transcription.speakerEngine")
        #expect(SpeakerEngine.selected(in: defaults) == .community1)
        defaults.set("ecapa", forKey: "transcription.speakerEngine")
        #expect(SpeakerEngine.selected(in: defaults) == .ecapa)
    }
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
