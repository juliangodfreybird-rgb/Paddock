import Foundation

enum ValveKeyValues {
    case string(String)
    case object([String: ValveKeyValues])

    private static let tokenizer = try! NSRegularExpression(pattern: #"//[^\r\n]*|"(?:\\.|[^"\\])*"|[{}]|[^\s{}"]+"#)
    private static let escapes = try! NSRegularExpression(pattern: #"\\([\\"])"#)

    var text: String? {
        if case .string(let text) = self { return text }
        return nil
    }

    var fields: [String: ValveKeyValues]? {
        if case .object(let fields) = self { return fields }
        return nil
    }

    static func read(_ url: URL) -> [String: ValveKeyValues]? {
        guard let contents = try? String(contentsOf: url, encoding: .utf8) else { return nil }
        let range = NSRange(contents.startIndex..<contents.endIndex, in: contents)
        let tokens = tokenizer.matches(in: contents, range: range).compactMap { match -> Substring? in
            guard let range = Range(match.range, in: contents) else { return nil }
            let token = contents[range]
            return token.hasPrefix("//") ? nil : token
        }
        var cursor = tokens.startIndex
        return parse(tokens, cursor: &cursor, depth: 0)
    }

    private static func parse(
        _ tokens: [Substring], cursor: inout Int, depth: Int
    ) -> [String: ValveKeyValues]? {
        guard depth <= 32 else { return nil }
        var fields: [String: ValveKeyValues] = [:]
        while cursor < tokens.count {
            let key = tokens[cursor]
            cursor += 1
            if key == "}" { return depth > 0 ? fields : nil }
            guard key != "{", cursor < tokens.count else { return nil }

            let value = tokens[cursor]
            cursor += 1
            switch value {
            case "{":
                guard let nested = parse(tokens, cursor: &cursor, depth: depth + 1) else { return nil }
                fields[decode(key).lowercased()] = .object(nested)
            case "}": return nil
            default: fields[decode(key).lowercased()] = .string(decode(value))
            }
        }
        return depth == 0 ? fields : nil
    }

    private static func decode(_ token: Substring) -> String {
        guard token.first == "\"" else { return String(token) }
        let text = String(token.dropFirst().dropLast())
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        return escapes.stringByReplacingMatches(in: text, range: range, withTemplate: "$1")
    }
}
