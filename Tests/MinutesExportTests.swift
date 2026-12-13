import AppKit
import PDFKit
import Testing
@testable import MeetingRecorder

struct MinutesExportTests {
    private func withMinutes(_ body: (SavedRecording, URL, URL, Data) async throws -> Void) async throws {
        let fm = FileManager.default
        let temp = fm.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString, isDirectory: true)
        let root = temp.appendingPathComponent("녹음", isDirectory: true)
        let folder = root.appendingPathComponent("회의", isDirectory: true)
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: temp) }
        try Data([7]).write(to: folder.appendingPathComponent("전체.m4a"))
        let source = folder.appendingPathComponent(MeetingDocuments.minutesName)
        let content = """
        # 회의록
        ## 결정 사항
        - **일정** 확인 & 정리
        | 작업 | 담당자 | 기한 |
        | --- | --- | --- |
        | 초안 | 민지 | 내일 |

        """ + String(repeating: "- 검토 결과를 공유한다.\n", count: 120) + "마지막 문장"
        let original = Data(content.utf8)
        try original.write(to: source)
        try await body(RecordingStore.recording(in: folder), temp, root, original)
        #expect(try Data(contentsOf: source) == original)
    }

    @Test func pdfWordAndMarkdownPreserveText() async throws {
        try await withMinutes { recording, temp, root, original in
            let pdf = temp.appendingPathComponent("회의록.pdf")
            try await MinutesExport.pdf.write(recording, to: pdf, roots: [root])
            let document = try #require(PDFDocument(url: pdf))
            #expect(document.pageCount > 1)
            #expect(document.page(at: 0)?.string?.contains("민지") == true)
            #expect(document.page(at: document.pageCount - 1)?.string?.contains("마지막") == true)
            let word = temp.appendingPathComponent("회의록.docx")
            try await MinutesExport.docx.write(recording, to: word, roots: [root])
            let opened = try NSAttributedString(data: Data(contentsOf: word),
                options: [.documentType: NSAttributedString.DocumentType.officeOpenXML], documentAttributes: nil)
            #expect(opened.string.contains("확인 & 정리"))
            #expect(opened.string.contains("민지"))
            #expect(opened.string.contains("마지막 문장"))
            let md = temp.appendingPathComponent("회의록.md")
            try await MinutesExport.md.write(recording, to: md, roots: [root])
            #expect(try Data(contentsOf: md) == original)
        }
    }

    @Test func rejectOverwritesAndWritingIntoManagedFolders() async throws {
        try await withMinutes { recording, temp, root, _ in
            let file = temp.appendingPathComponent("기존.md")
            try Data([2]).write(to: file)
            let link = temp.appendingPathComponent("링크", isDirectory: true)
            try FileManager.default.createSymbolicLink(at: link, withDestinationURL: root)
            for url in [file, link.appendingPathComponent("새 파일.md"), recording.folder.appendingPathComponent("새 파일.md")] {
                await #expect(throws: RecordingError.self) {
                    try await MinutesExport.md.write(recording, to: url, roots: [root])
                }
            }
            #expect(try Data(contentsOf: file) == Data([2]))
        }
    }
}
