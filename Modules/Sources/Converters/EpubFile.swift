import FileSecurity
import Foundation
import Observability

enum EpubFile {
    static let kind = "application/epub+zip"
    /// Fonts may be scrambled in a way that everybody can undo. Anything else is a protected book.
    private static let harmless = ["http://www.idpf.org/2008/embedding", "http://ns.adobe.com/pdf/enc#RC"]

    static func read(_ url: URL, limits: Limits) throws -> Document {
        let handle: FileHandle
        do { handle = try FileHandle(forReadingFrom: url) } catch { throw CodedError(.inputDamaged) }
        let archive = try ZipArchive(handle, limits: limits)
        if archive.contains("META-INF/rights.xml") { throw CodedError(.inputProtected) }
        if let data = try archive.read("META-INF/encryption.xml") {
            for node in try XMLTree.parse(data).all("EncryptedData") {
                guard harmless.contains(node.first("EncryptionMethod")?.attributes["Algorithm"] ?? "") else { throw CodedError(.inputProtected) }
            }
        }
        guard let container = try archive.read("META-INF/container.xml"),
              let path = try XMLTree.parse(container).first("rootfiles")?.first("rootfile")?.attributes["full-path"],
              let data = try archive.read(path) else { throw CodedError(.inputDamaged) }
        let package = try XMLTree.parse(data)
        var items: [String: (path: String, isPage: Bool)] = [:]
        for item in package.first("manifest")?.all("item") ?? [] {
            guard let id = item.attributes["id"], let target = item.attributes["href"] else { continue }
            let isPage = ["application/xhtml+xml", "text/html"].contains(item.attributes["media-type"] ?? "")
            items[id] = (resolve(target, from: path), isPage)
        }
        var result = Document()
        var (images, hasDropped) = (0, false)
        var seen: Set<String> = []
        for entry in package.first("spine")?.all("itemref") ?? [] {
            try Task.checkCancellation()
            guard let item = entry.attributes["idref"].flatMap({ items[$0] }), item.isPage, seen.insert(item.path).inserted, let page = try archive.read(item.path) else {
                hasDropped = true
                continue
            }
            var reader = HTMLReader(try HTMLReader.text(page))
            try reader.run()
            let chapter = reader.result
            images += reader.images
            hasDropped = hasDropped || reader.hasDropped
            result.blocks += chapter.blocks
        }
        if images > 0 { result.notices.append(.imagesDropped(images)) }
        if hasDropped { result.notices.append(.contentDropped) }
        return result
    }

    /// Only a name to look up inside the archive, never a place on the disk.
    private static func resolve(_ target: String, from base: String) -> String {
        let target = String(target.prefix { $0 != "#" }).removingPercentEncoding ?? target
        var parts = base.split(separator: "/").dropLast().map(String.init)
        for part in target.split(separator: "/") {
            if part == ".." { _ = parts.popLast() } else if part != "." { parts.append(String(part)) }
        }
        return parts.joined(separator: "/")
    }

    static func write(_ document: Document) throws -> Data {
        // Every main heading starts a chapter.
        var chapters: [[Block]] = [[]]
        for block in document.blocks {
            if case .heading(1, _) = block, chapters.last?.isEmpty == false { chapters.append([]) }
            chapters[chapters.count - 1].append(block)
        }
        let title = HTMLWriter.title(document)
        func page(_ title: String, _ body: String) -> String {
            XMLTree.header + "<!DOCTYPE html>\n<html xmlns=\"http://www.w3.org/1999/xhtml\" xmlns:epub=\"http://www.idpf.org/2007/ops\">\n<head><title>\(XMLTree.escape(title))</title><link rel=\"stylesheet\" type=\"text/css\" href=\"style.css\"/></head>\n<body>\n\(body)</body>\n</html>\n"
        }
        let names = chapters.enumerated().map { index, blocks in
            let name = HTMLWriter.title(Document(blocks: blocks))
            return name.isEmpty ? "\(index + 1)" : name
        }
        let numbers = chapters.indices.map { $0 + 1 }
        let now = Date.now.formatted(.iso8601)
        var zip = ZipWriter()
        // Has to be the first entry and readable without unpacking.
        try zip.add("mimetype", Data(kind.utf8), isStored: true)
        try zip.add("META-INF/container.xml", XMLTree.header + "<container version=\"1.0\" xmlns=\"urn:oasis:names:tc:opendocument:xmlns:container\"><rootfiles><rootfile full-path=\"OEBPS/content.opf\" media-type=\"application/oebps-package+xml\"/></rootfiles></container>")
        try zip.add("OEBPS/content.opf", XMLTree.header + "<package xmlns=\"http://www.idpf.org/2007/opf\" version=\"3.0\" unique-identifier=\"id\"><metadata xmlns:dc=\"http://purl.org/dc/elements/1.1/\"><dc:identifier id=\"id\">urn:uuid:\(UUID().uuidString.lowercased())</dc:identifier><dc:title>\(XMLTree.escape(title))</dc:title><dc:language>und</dc:language><meta property=\"dcterms:modified\">\(now)</meta></metadata><manifest><item id=\"nav\" href=\"nav.xhtml\" media-type=\"application/xhtml+xml\" properties=\"nav\"/><item id=\"style\" href=\"style.css\" media-type=\"text/css\"/>"
            + numbers.map { "<item id=\"c\($0)\" href=\"chapter\($0).xhtml\" media-type=\"application/xhtml+xml\"/>" }.joined()
            + "</manifest><spine>" + numbers.map { "<itemref idref=\"c\($0)\"/>" }.joined() + "</spine></package>")
        try zip.add("OEBPS/nav.xhtml", page(title, "<nav epub:type=\"toc\"><ol>\n"
            + zip2(numbers, names).map { "<li><a href=\"chapter\($0).xhtml\">\(XMLTree.escape($1))</a></li>\n" }.joined() + "</ol></nav>\n"))
        try zip.add("OEBPS/style.css", "table{border-collapse:collapse}td{border:1px solid #999;padding:.3em}pre{white-space:pre-wrap}")
        for (number, blocks) in zip2(numbers, chapters) {
            try Task.checkCancellation()
            try zip.add("OEBPS/chapter\(number).xhtml", page(names[number - 1], HTMLWriter.body(blocks)))
        }
        return zip.finish()
    }

    /// `zip` is the name of the archive above.
    private static func zip2<A, B>(_ first: [A], _ second: [B]) -> Zip2Sequence<[A], [B]> { zip(first, second) }
}
