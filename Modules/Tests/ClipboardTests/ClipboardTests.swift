import AppKit
import FileSecurity
import Observability
import Testing
@testable import Clipboard

/// Uses private pasteboards. The user's clipboard is never touched.
@Suite struct ClipboardTests {
    private func with(_ body: (NSPasteboard) throws -> Void) rethrows {
        // withUniqueName() can return the same name twice when tests run in parallel.
        let pasteboard = NSPasteboard(name: .init(UUID().uuidString))
        defer { pasteboard.releaseGlobally() }
        pasteboard.clearContents()
        try body(pasteboard)
    }

    @Test func filesComeFirst() throws {
        try with { pasteboard in
            let files = [URL(filePath: "/tmp/a.png"), URL(filePath: "/tmp/folder", directoryHint: .isDirectory)]
            pasteboard.writeObjects(files.map { $0 as NSURL })
            let content = try ClipboardReader.read(pasteboard)
            #expect(content == .files(files))
        }
    }

    @Test func imagesKeepTheirBytes() throws {
        try with { pasteboard in
            pasteboard.setData(Data([1, 2, 3]), forType: .png)
            pasteboard.setString("caption", forType: .string)
            let content = try ClipboardReader.read(pasteboard)
            #expect(content == .data(Data([1, 2, 3]), .png))
        }
        try with { pasteboard in
            pasteboard.setData(Data([4]), forType: .tiff)
            let content = try ClipboardReader.read(pasteboard)
            #expect(content == .data(Data([4]), .tiff))
        }
    }

    /// A web address is text like any other and is never opened.
    @Test func textAndLinksAreText() throws {
        try with { pasteboard in
            pasteboard.writeObjects([try #require(NSURL(string: "https://example.com/x.png"))])
            pasteboard.setString("https://example.com/x.png", forType: .string)
            let content = try ClipboardReader.read(pasteboard)
            #expect(content == .data(Data("https://example.com/x.png".utf8), .txt))
        }
    }

    @Test(arguments: ["org.nspasteboard.ConcealedType", "org.nspasteboard.TransientType"])
    func confidentialContentIsRefused(type: String) {
        with { pasteboard in
            pasteboard.setString("password", forType: .string)
            pasteboard.setString("", forType: .init(type))
            #expect(throws: CodedError(.pasteConcealed)) { try ClipboardReader.read(pasteboard) }
        }
    }

    @Test func emptyAndHugeContentIsRefused() {
        with { pasteboard in
            #expect(throws: CodedError(.pasteEmpty)) { try ClipboardReader.read(pasteboard) }
            pasteboard.setString("  \n", forType: .string)
            #expect(throws: CodedError(.pasteEmpty)) { try ClipboardReader.read(pasteboard) }
            pasteboard.clearContents()
            pasteboard.setString("12345", forType: .string)
            var limits = Limits()
            limits.textBytes = 4
            #expect(throws: CodedError(.inputTooLarge)) { try ClipboardReader.read(pasteboard, limits: limits) }
        }
    }

    @Test func ownFormatIsOfferedExceptForTIFF() {
        #expect(ClipboardReader.outputs(for: .png).first == .png)
        #expect(ClipboardReader.outputs(for: .txt) == [.txt, .pdf, .docx, .md, .rtf, .html, .epub])
        #expect(!ClipboardReader.outputs(for: .tiff).contains(.tiff) && ClipboardReader.outputs(for: .tiff).contains(.png))
    }
}
