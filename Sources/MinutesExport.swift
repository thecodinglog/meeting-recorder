import AppKit
import CoreText
import UniformTypeIdentifiers

enum MinutesExport: String, CaseIterable, Sendable {
    case pdf, docx, md

    var label: String {
        switch self {
        case .pdf: "PDF"
        case .docx: "Word (.docx)"
        case .md: "Markdown (.md)"
        }
    }

    @MainActor
    func chooseDestination(for recording: SavedRecording) -> URL? {
        let panel = NSSavePanel()
        panel.title = "회의록 내보내기"
        panel.message = "녹음 저장 위치 밖에 새 파일로 저장하세요."
        panel.nameFieldStringValue = "\(recording.title.replacingOccurrences(of: "/", with: "-")) 회의록.\(rawValue)"
        if let type = UTType(filenameExtension: rawValue) { panel.allowedContentTypes = [type] }
        return panel.runModal() == .OK ? panel.url : nil
    }

    func write(_ recording: SavedRecording, to destination: URL, roots: Set<URL>) async throws {
        let manager = FileManager.default
        let parent = destination.deletingLastPathComponent().resolvingSymlinksInPath().standardizedFileURL
        guard destination.isFileURL, destination.pathExtension.lowercased() == rawValue,
              !roots.contains(where: { parent.path == $0.path || parent.path.hasPrefix($0.path + "/") }),
              !manager.fileExists(atPath: destination.path) else {
            throw RecordingError.invalid("녹음 저장 위치 밖에 새 이름으로 저장하세요. 기존 파일은 유지합니다.")
        }
        guard roots.contains(recording.folder.deletingLastPathComponent()),
              try RecordingStore.recording(in: recording.folder) == recording else {
            throw RecordingError.invalid("녹음이 변경됐습니다. 목록을 새로 고친 뒤 다시 시도하세요.")
        }
        let data = try RecordingInfo.readMetadata(recording.folder.appendingPathComponent(MeetingDocuments.minutesName))
        guard let text = String(data: data, encoding: .utf8), !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw RecordingError.invalid("저장된 회의록에 내용이 없습니다.")
        }
        try Task.checkCancellation()
        let temporary = parent.appendingPathComponent(".\(UUID().uuidString).\(rawValue)")
        defer { try? manager.removeItem(at: temporary) }
        if self == .md {
            try data.write(to: temporary, options: .withoutOverwriting)
        } else {
            guard data.count <= 256 * 1_024, text.utf8.lazy.filter({ $0 == 10 }).prefix(5_000).count < 5_000 else {
                throw RecordingError.invalid("긴 회의록은 Markdown으로 저장하세요. PDF와 Word는 256 KiB, 5천 줄까지 지원합니다.")
            }
            try autoreleasepool {
                let document = try Self.formatted(text)
                if self == .pdf {
                    try Self.renderPDF(document, to: temporary)
                } else {
                    let word = try document.data(from: NSRange(location: 0, length: document.length),
                        documentAttributes: [.documentType: NSAttributedString.DocumentType.officeOpenXML])
                    guard word.starts(with: [0x50, 0x4b, 0x03, 0x04]) else { throw CocoaError(.fileWriteUnknown) }
                    try word.write(to: temporary, options: .withoutOverwriting)
                }
            }
        }
        try Task.checkCancellation()
        try manager.moveItem(at: temporary, to: destination)
    }

    // 회의록의 제목·목록·표를 인쇄용으로 정리한다. 문서에 포함된 외부 리소스는 불러오지 않는다.
    private static func formatted(_ text: String) throws -> NSAttributedString {
        let output = NSMutableAttributedString()
        let accent = NSColor(srgbRed: 0.10, green: 0.28, blue: 0.53, alpha: 1)
        let ink = NSColor(srgbRed: 0.10, green: 0.15, blue: 0.22, alpha: 1)
        var inTable = false
        for line in text.split(whereSeparator: \.isNewline) {
            try Task.checkCancellation()
            var value = line.trimmingCharacters(in: .whitespaces)
            if value.isEmpty { continue }
            let prefix = value.prefix(while: { $0 == "#" })
            let level = value.dropFirst(prefix.count).first == " " ? prefix.count : 0
            let table = value.hasPrefix("|") && value.hasSuffix("|") && value.count > 2
            let bullet = ["* ", "- ", "+ "].contains(String(value.prefix(2)))
            if level > 0 {
                value = String(value.dropFirst(level + 1))
            } else if table {
                if value.allSatisfy({ "|-: \t".contains($0) }) { continue }
                value = value.dropFirst().dropLast().split(separator: "|", omittingEmptySubsequences: false)
                    .map { $0.trimmingCharacters(in: .whitespaces) }.joined(separator: "   ·   ")
            } else if bullet {
                value = "•  " + value.dropFirst(2)
            }
            let heading = level > 0 || (table && !inTable)
            inTable = table
            let style = NSMutableParagraphStyle()
            style.paragraphSpacingBefore = level > 0 && output.length > 0 ? 12 : 0
            style.paragraphSpacing = table ? 5 : 7
            style.lineSpacing = 3
            if bullet { style.headIndent = 13 }
            let size: CGFloat = level == 1 ? 22 : level > 0 ? 15 : table ? 10.5 : 11.5
            output.append(NSAttributedString(string: value.replacingOccurrences(of: "**", with: "") + "\n",
                attributes: [.font: NSFont.systemFont(ofSize: size, weight: heading ? .bold : .regular),
                             .foregroundColor: heading ? accent : ink, .paragraphStyle: style]))
        }
        guard output.length > 0 else { throw RecordingError.invalid("인쇄할 회의록 내용이 없습니다.") }
        return output
    }

    private static func renderPDF(_ document: NSAttributedString, to url: URL) throws {
        var page = CGRect(x: 0, y: 0, width: 595, height: 842)
        guard let context = CGContext(url as CFURL, mediaBox: &page, nil) else { throw CocoaError(.fileWriteUnknown) }
        defer { context.closePDF() }
        let area = CGPath(rect: page.insetBy(dx: 48, dy: 60), transform: nil)
        let typesetter = CTFramesetterCreateWithAttributedString(document)
        var start = 0
        var pageNumber = 1
        while start < document.length {
            try Task.checkCancellation()
            start = try autoreleasepool {
                let frame = CTFramesetterCreateFrame(typesetter, CFRange(location: start, length: 0), area, nil)
                let count = CTFrameGetVisibleStringRange(frame).length
                guard count > 0 else { throw RecordingError.invalid("페이지에 내용을 배치할 수 없습니다.") }
                context.beginPDFPage(nil)
                context.textMatrix = .identity
                CTFrameDraw(frame, context)
                let footer = NSAttributedString(string: "회의록    /    \(pageNumber)",
                    attributes: [.font: NSFont.systemFont(ofSize: 9), .foregroundColor: NSColor.gray])
                context.textPosition = CGPoint(x: 48, y: 31)
                CTLineDraw(CTLineCreateWithAttributedString(footer), context)
                context.endPDFPage()
                return start + count
            }
            pageNumber += 1
        }
    }
}
