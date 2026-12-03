import Foundation

enum IMAPError: LocalizedError {
    case parse(String)
    case server(String)
    case closed
    case timeout
    case login(String)

    var errorDescription: String? {
        switch self {
        case .parse(let s): return "Unexpected answer from the mail server (\(s))."
        case .server(let s): return s
        case .closed: return "The mail server closed the connection."
        case .timeout: return "The mail server did not answer in time. Check the connection and retry."
        case .login(let s): return s
        }
    }
}

/// One value of an IMAP response: atom, string (quoted or literal), parenthesized list or NIL.
enum IMAPValue: Equatable {
    case atom(String)
    case string(Data)
    case list([IMAPValue])
    case nilValue

    var text: String? {
        switch self {
        case .atom(let s): return s
        case .string(let d): return String(data: d, encoding: .utf8) ?? String(data: d, encoding: .isoLatin1)
        default: return nil
        }
    }

    var data: Data? {
        switch self {
        case .string(let d): return d
        case .atom(let s): return Data(s.utf8)
        default: return nil
        }
    }

    var items: [IMAPValue] {
        if case .list(let l) = self { return l }
        return []
    }

    var isString: Bool {
        if case .string = self { return true }
        return false
    }
}

struct IMAPParser {
    private let bytes: [UInt8]
    private var pos = 0

    init(_ data: Data) { bytes = [UInt8](data) }

    /// Parses every value of one complete response (literals included) until the end of the line.
    static func values(_ data: Data) throws -> [IMAPValue] {
        var p = IMAPParser(data)
        var out: [IMAPValue] = []
        while true {
            p.skipSpaces()
            if p.pos >= p.bytes.count || p.bytes[p.pos] == 0x0D || p.bytes[p.pos] == 0x0A { break }
            out.append(try p.parseValue())
        }
        return out
    }

    private mutating func skipSpaces() {
        while pos < bytes.count, bytes[pos] == 0x20 { pos += 1 }
    }

    mutating func parseValue() throws -> IMAPValue {
        skipSpaces()
        guard pos < bytes.count else { throw IMAPError.parse("end of data") }
        switch bytes[pos] {
        case 0x28: // (
            pos += 1
            var items: [IMAPValue] = []
            while true {
                skipSpaces()
                guard pos < bytes.count else { throw IMAPError.parse("open list") }
                if bytes[pos] == 0x29 { pos += 1; break }
                if bytes[pos] == 0x0D || bytes[pos] == 0x0A { throw IMAPError.parse("line break in list") }
                items.append(try parseValue())
            }
            return .list(items)
        case 0x22: // "
            pos += 1
            var out: [UInt8] = []
            while pos < bytes.count {
                let b = bytes[pos]
                if b == 0x5C, pos + 1 < bytes.count { out.append(bytes[pos + 1]); pos += 2; continue }
                if b == 0x22 { pos += 1; return .string(Data(out)) }
                out.append(b)
                pos += 1
            }
            throw IMAPError.parse("open string")
        case 0x7B: // {n}
            var end = pos + 1
            while end < bytes.count, bytes[end] != 0x7D { end += 1 }
            guard end < bytes.count else { throw IMAPError.parse("literal size") }
            let digits = String(decoding: bytes[(pos + 1)..<end], as: UTF8.self).replacingOccurrences(of: "+", with: "")
            guard let n = Int(digits) else { throw IMAPError.parse("literal size") }
            var start = end + 1
            if start < bytes.count, bytes[start] == 0x0D { start += 1 }
            if start < bytes.count, bytes[start] == 0x0A { start += 1 }
            guard start + n <= bytes.count else { throw IMAPError.parse("short literal") }
            pos = start + n
            return .string(Data(bytes[start..<(start + n)]))
        default:
            var out: [UInt8] = []
            var depth = 0
            while pos < bytes.count {
                let b = bytes[pos]
                if depth == 0 && (b == 0x20 || b == 0x28 || b == 0x29 || b == 0x0D || b == 0x0A) { break }
                if b == 0x5B { depth += 1 } else if b == 0x5D { depth = max(0, depth - 1) }
                out.append(b)
                pos += 1
            }
            guard !out.isEmpty else { throw IMAPError.parse("empty atom") }
            let s = String(decoding: out, as: UTF8.self)
            return s.uppercased() == "NIL" ? .nilValue : .atom(s)
        }
    }

    /// Length of the literal announced at the end of a line ("... {123}\r\n"), if any.
    static func literalLength(_ line: Data) -> Int? {
        let b = [UInt8](line.suffix(24))
        var end = b.count
        while end > 0, b[end - 1] == 0x0A || b[end - 1] == 0x0D { end -= 1 }
        guard end > 0, b[end - 1] == 0x7D else { return nil }
        var i = end - 2
        while i >= 0, b[i] != 0x7B {
            if !(b[i] >= 0x30 && b[i] <= 0x39) && b[i] != 0x2B { return nil }
            i -= 1
        }
        guard i >= 0 else { return nil }
        return Int(String(decoding: b[(i + 1)..<(end - 1)], as: UTF8.self).replacingOccurrences(of: "+", with: ""))
    }

    /// FETCH attributes of an untagged "* n FETCH (...)" response, keyed in upper case.
    static func fetchAttributes(_ values: [IMAPValue]) -> [String: IMAPValue]? {
        guard values.count >= 4, values[2].text?.uppercased() == "FETCH" else { return nil }
        let l = values[3].items
        var dict: [String: IMAPValue] = [:]
        var i = 0
        while i + 1 < l.count {
            if let k = l[i].text { dict[k.uppercased()] = l[i + 1] }
            i += 2
        }
        return dict
    }

    /// Attachment names found in a BODYSTRUCTURE.
    static func filenames(_ structure: IMAPValue) -> [String] {
        var out: [String] = []
        func walk(_ v: IMAPValue) {
            let l = v.items
            var i = 0
            while i < l.count {
                if let key = l[i].text?.uppercased(), ["NAME", "FILENAME", "NAME*", "FILENAME*"].contains(key),
                   i + 1 < l.count, l[i + 1].isString, let val = l[i + 1].text {
                    let n = key.hasSuffix("*") ? MIME.decodeRFC2231(val) : MIME.decodeEncodedWords(val)
                    if !n.isEmpty && !out.contains(n) { out.append(n) }
                    i += 2
                    continue
                }
                walk(l[i])
                i += 1
            }
        }
        walk(structure)
        return out
    }
}
