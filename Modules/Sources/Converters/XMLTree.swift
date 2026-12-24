import Foundation
import Observability

/// A small tree of an untrusted XML part. Names have no namespace prefix.
final class XMLNode {
    let name: String
    let attributes: [String: String]
    fileprivate(set) var children: [XMLNode] = []
    fileprivate(set) var text = ""
    /// Name of the nodes that hold the pieces of text between other nodes.
    static let textName = "#text"

    fileprivate init(name: String, attributes: [String: String]) {
        self.name = name
        self.attributes = attributes
    }

    func first(_ name: String) -> XMLNode? { children.first { $0.name == name } }
    func all(_ name: String) -> [XMLNode] { children.filter { $0.name == name } }
    var value: String? { attributes["val"] }
    /// The name of a relation, usually "r:id".
    var relation: String? { attributes.first { $0.key.hasSuffix(":id") }?.value ?? attributes["id"] }

    /// Presence means "on" unless the value says otherwise.
    func isOn(_ name: String) -> Bool {
        guard let node = first(name) else { return false }
        return !["0", "false", "off", "none"].contains(node.value ?? "1")
    }

    func count(_ name: String) -> Int { children.reduce(0) { $0 + ($1.name == name ? 1 : 0) + $1.count(name) } }

    func contains(_ names: Set<String>) -> Bool {
        children.contains { names.contains($0.name) || $0.contains(names) }
    }
}

enum XMLTree {
    static let maximumNodes = 3_000_000
    static let maximumDepth = 200

    static let header = "<?xml version=\"1.0\" encoding=\"UTF-8\" standalone=\"yes\"?>\n"

    static func escape(_ text: String) -> String {
        var result = ""
        for scalar in text.unicodeScalars {
            switch scalar {
            case "&": result += "&amp;"
            case "<": result += "&lt;"
            case ">": result += "&gt;"
            case "\"": result += "&quot;"
            case "\n", "\t": result.unicodeScalars.append(scalar)
            // Not allowed in XML at all.
            case _ where scalar.value < 0x20 || scalar.value == 0xFFFE || scalar.value == 0xFFFF: continue
            default: result.unicodeScalars.append(scalar)
            }
        }
        return result
    }

    /// With `keepsText` the order of texts and nodes is kept, which matters in the middle of a sentence.
    static func parse(_ data: Data, keepsText: Bool = false) throws -> XMLNode {
        try refuseDeclarations(data)
        let builder = Builder(keepsText: keepsText)
        let parser = XMLParser(data: data)
        parser.shouldResolveExternalEntities = false
        parser.externalEntityResolvingPolicy = .never
        parser.shouldProcessNamespaces = true
        parser.delegate = builder
        let isValid = parser.parse()
        if let failure = builder.failure { throw failure }
        guard isValid, let root = builder.root else { throw CodedError(.inputDamaged) }
        return root
    }

    /// Entities allow XXE and "billion laughs". Office files never need them, so any DOCTYPE is refused.
    /// Other encodings could hide one from this search and are refused as well.
    static func refuseDeclarations(_ data: Data) throws {
        guard !data.contains(0) else { throw CodedError(.inputArchiveUnsafe) }
        for mark in ["<!DOCTYPE", "<!ENTITY"] where data.range(of: Data(mark.utf8)) != nil {
            throw CodedError(.inputArchiveUnsafe)
        }
        let head = String(decoding: data.prefix(200), as: UTF8.self).lowercased()
        guard let range = head.range(of: "encoding"), let end = head.range(of: "?>"), range.lowerBound < end.lowerBound
        else { return }
        let encoding = head[range.upperBound..<end.lowerBound]
        guard ["utf-8", "us-ascii"].contains(where: { encoding.contains("\"\($0)\"") || encoding.contains("'\($0)'") })
        else { throw CodedError(.inputArchiveUnsafe) }
    }

    private final class Builder: NSObject, XMLParserDelegate {
        var root: XMLNode?
        var failure: (any Error)?
        private var stack: [XMLNode] = []
        private var count = 0
        private let keepsText: Bool

        init(keepsText: Bool) { self.keepsText = keepsText }

        func parser(
            _ parser: XMLParser, didStartElement name: String, namespaceURI: String?, qualifiedName: String?,
            attributes: [String: String]
        ) {
            count += 1
            guard count <= maximumNodes, stack.count < maximumDepth else {
                return stop(parser, CodedError(.inputArchiveUnsafe))
            }
            if count % 10_000 == 0, Task.isCancelled { return stop(parser, CancellationError()) }
            // "id" and "r:id" may stand next to each other. Then the second one keeps its prefix.
            let sorted = attributes.sorted { ($0.key.contains(":") ? 1 : 0, $0.key) < ($1.key.contains(":") ? 1 : 0, $1.key) }
            let node = XMLNode(name: name, attributes: sorted.reduce(into: [:]) { result, pair in
                let name = pair.key.split(separator: ":").last.map(String.init) ?? pair.key
                result[result[name] == nil ? name : pair.key] = pair.value
            })
            stack.last?.children.append(node)
            if root == nil { root = node }
            stack.append(node)
        }

        func parser(_ parser: XMLParser, didEndElement: String, namespaceURI: String?, qualifiedName: String?) {
            stack.removeLast()
        }

        func parser(_ parser: XMLParser, foundCharacters text: String) {
            guard let node = stack.last else { return }
            guard keepsText else { node.text += text; return }
            if node.children.last?.name != XMLNode.textName { node.children.append(XMLNode(name: XMLNode.textName, attributes: [:])) }
            node.children.last?.text += text
        }

        private func stop(_ parser: XMLParser, _ error: any Error) {
            failure = error
            parser.abortParsing()
        }
    }
}
