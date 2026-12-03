import Foundation

struct MIMEAttachment {
    let name: String
    let data: Data
}

enum MIME {
    // MARK: text decoding

    static func encoding(for charset: String) -> String.Encoding {
        let cs = charset.trimmingCharacters(in: CharacterSet(charactersIn: "\" ")).lowercased()
        if cs.isEmpty || cs == "utf-8" || cs == "utf8" { return .utf8 }
        let cf = CFStringConvertIANACharSetNameToEncoding(cs as CFString)
        if cf == kCFStringEncodingInvalidId { return .isoLatin1 }
        return String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(cf))
    }

    static func string(_ data: Data, charset: String) -> String {
        String(data: data, encoding: encoding(for: charset))
            ?? String(data: data, encoding: .utf8)
            ?? String(decoding: data, as: UTF8.self)
    }

    /// Decodes RFC 2047 encoded words: =?utf-8?B?...?= and =?iso-8859-1?Q?...?=
    static func decodeEncodedWords(_ input: String) -> String {
        guard input.contains("=?") else { return input.trimmingCharacters(in: .whitespacesAndNewlines) }
        let pattern = "=\\?([^?]+)\\?([BbQq])\\?([^?]*)\\?="
        guard let re = try? NSRegularExpression(pattern: pattern) else { return input }
        // whitespace between two encoded words is dropped
        let joined = (try? NSRegularExpression(pattern: "\\?=\\s+=\\?"))?.stringByReplacingMatches(
            in: input, range: NSRange(input.startIndex..., in: input), withTemplate: "?==?") ?? input
        var result = ""
        var last = joined.startIndex
        for m in re.matches(in: joined, range: NSRange(joined.startIndex..., in: joined)) {
            guard let whole = Range(m.range, in: joined), let csR = Range(m.range(at: 1), in: joined),
                  let encR = Range(m.range(at: 2), in: joined), let txtR = Range(m.range(at: 3), in: joined) else { continue }
            result += joined[last..<whole.lowerBound]
            let charset = String(joined[csR]).components(separatedBy: "*").first ?? "utf-8"
            let text = String(joined[txtR])
            var data: Data?
            if joined[encR].uppercased() == "B" {
                data = Data(base64Encoded: text, options: .ignoreUnknownCharacters)
                    ?? Data(base64Encoded: text + String(repeating: "=", count: (4 - text.count % 4) % 4))
            } else {
                data = quotedPrintable(Data(text.replacingOccurrences(of: "_", with: " ").utf8), header: true)
            }
            result += data.map { string($0, charset: charset) } ?? text
            last = whole.upperBound
        }
        result += joined[last...]
        return result.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// RFC 2231 value: charset'lang'percent-encoded
    static func decodeRFC2231(_ value: String) -> String {
        let parts = value.components(separatedBy: "'")
        guard parts.count >= 3 else { return value.removingPercentEncoding ?? value }
        let charset = parts[0]
        let encoded = parts[2...].joined(separator: "'")
        var bytes = [UInt8]()
        var i = encoded.utf8.startIndex
        let u = encoded.utf8
        while i < u.endIndex {
            let c = u[i]
            if c == 0x25, let h1 = u.index(i, offsetBy: 1, limitedBy: u.endIndex), h1 < u.endIndex,
               let h2 = u.index(i, offsetBy: 2, limitedBy: u.endIndex), h2 < u.endIndex,
               let v = UInt8(String(decoding: [u[h1], u[h2]], as: UTF8.self), radix: 16) {
                bytes.append(v)
                i = u.index(i, offsetBy: 3)
            } else {
                bytes.append(c)
                i = u.index(after: i)
            }
        }
        return string(Data(bytes), charset: charset.isEmpty ? "utf-8" : charset)
    }

    static func quotedPrintable(_ data: Data, header: Bool = false) -> Data {
        let b = [UInt8](data)
        var out = [UInt8]()
        out.reserveCapacity(b.count)
        var i = 0
        func hex(_ c: UInt8) -> UInt8? {
            switch c {
            case 0x30...0x39: return c - 0x30
            case 0x41...0x46: return c - 0x41 + 10
            case 0x61...0x66: return c - 0x61 + 10
            default: return nil
            }
        }
        while i < b.count {
            let c = b[i]
            if c == 0x3D {
                if i + 1 < b.count, b[i + 1] == 0x0A { i += 2; continue }
                if i + 2 < b.count, b[i + 1] == 0x0D, b[i + 2] == 0x0A { i += 3; continue }
                if i + 2 < b.count, let h = hex(b[i + 1]), let l = hex(b[i + 2]) {
                    out.append(h << 4 | l)
                    i += 3
                    continue
                }
                if i + 1 == b.count { break }
            }
            out.append(c)
            i += 1
        }
        return Data(out)
    }

    // MARK: headers

    /// Splits a message (or part) into header bytes and body bytes.
    static func split(_ data: Data) -> (Data, Data) {
        if let r = data.range(of: Data([13, 10, 13, 10])) {
            return (Data(data[data.startIndex..<r.lowerBound]), Data(data[r.upperBound...]))
        }
        if let r = data.range(of: Data([10, 10])) {
            return (Data(data[data.startIndex..<r.lowerBound]), Data(data[r.upperBound...]))
        }
        return (data, Data())
    }

    /// Header fields in lower case, unfolded. First occurrence wins.
    static func headers(_ data: Data) -> [String: String] {
        let text = String(data: data, encoding: .utf8) ?? String(decoding: data, as: UTF8.self)
        var out: [String: String] = [:]
        var current: (String, String)?
        func flush() {
            if let (k, v) = current, out[k] == nil { out[k] = v.trimmingCharacters(in: .whitespaces) }
        }
        for raw in text.components(separatedBy: "\n") {
            let line = raw.hasSuffix("\r") ? String(raw.dropLast()) : raw
            if let f = line.first, f == " " || f == "\t" {
                if current != nil { current!.1 += " " + line.trimmingCharacters(in: .whitespaces) }
                continue
            }
            flush()
            current = nil
            if let colon = line.firstIndex(of: ":") {
                current = (String(line[..<colon]).lowercased().trimmingCharacters(in: .whitespaces),
                           String(line[line.index(after: colon)...]))
            }
        }
        flush()
        return out
    }

    /// "type/sub; key=value; key*=..." into the main value and its parameters (lower-case keys).
    static func parameters(_ value: String) -> (String, [String: String]) {
        var parts: [String] = []
        var cur = ""
        var inQuote = false
        for ch in value {
            if ch == "\"" { inQuote.toggle(); cur.append(ch); continue }
            if ch == ";" && !inQuote { parts.append(cur); cur = ""; continue }
            cur.append(ch)
        }
        parts.append(cur)
        let main = parts.first?.trimmingCharacters(in: .whitespaces).lowercased() ?? ""
        var raw: [String: String] = [:]
        for p in parts.dropFirst() {
            guard let eq = p.firstIndex(of: "=") else { continue }
            let k = p[..<eq].trimmingCharacters(in: .whitespaces).lowercased()
            var v = p[p.index(after: eq)...].trimmingCharacters(in: .whitespaces)
            if v.hasPrefix("\"") && v.hasSuffix("\"") && v.count >= 2 { v = String(v.dropFirst().dropLast()) }
            raw[k] = v
        }
        var params: [String: String] = [:]
        // RFC 2231 continuations: name*0*=..., name*1*=...
        var continued: [String: [(Int, String, Bool)]] = [:]
        for (k, v) in raw {
            let comps = k.components(separatedBy: "*")
            if comps.count >= 2, let idx = Int(comps[1]) {
                continued[comps[0], default: []].append((idx, v, k.hasSuffix("*")))
            } else if k.hasSuffix("*") {
                params[String(k.dropLast())] = decodeRFC2231(v)
            } else if params[k] == nil {
                params[k] = decodeEncodedWords(v)
            }
        }
        for (name, pieces) in continued {
            let sorted = pieces.sorted { $0.0 < $1.0 }
            let joined = sorted.map { $0.1 }.joined()
            params[name] = sorted.first?.2 == true ? decodeRFC2231(joined) : joined
        }
        return (main, params)
    }

    // MARK: attachments

    static func attachments(in message: Data) -> [MIMEAttachment] {
        var out: [MIMEAttachment] = []
        collect(message, depth: 0, into: &out)
        return out
    }

    private static func collect(_ part: Data, depth: Int, into out: inout [MIMEAttachment]) {
        guard depth < 12 else { return }
        let (head, body) = split(part)
        let h = headers(head)
        let (type, tparams) = parameters(h["content-type"] ?? "text/plain")
        if type.hasPrefix("multipart/"), let boundary = tparams["boundary"], !boundary.isEmpty {
            for sub in splitMultipart(body, boundary: boundary) {
                collect(sub, depth: depth + 1, into: &out)
            }
            return
        }
        let (disposition, dparams) = parameters(h["content-disposition"] ?? "")
        let name = dparams["filename"] ?? tparams["name"]
        guard let filename = name, !filename.isEmpty || disposition == "attachment" else { return }
        let enc = (h["content-transfer-encoding"] ?? "").trimmingCharacters(in: .whitespaces).lowercased()
        let data: Data
        switch enc {
        case "base64": data = Data(base64Encoded: body, options: .ignoreUnknownCharacters) ?? Data()
        case "quoted-printable": data = quotedPrintable(body)
        default: data = body
        }
        out.append(MIMEAttachment(name: filename.isEmpty ? "attachment" : filename, data: data))
    }

    static func splitMultipart(_ body: Data, boundary: String) -> [Data] {
        let delim = Data(("--" + boundary).utf8)
        var positions: [Range<Data.Index>] = []
        var search = body.startIndex..<body.endIndex
        while let r = body.range(of: delim, in: search) {
            let atLineStart = r.lowerBound == body.startIndex || body[body.index(before: r.lowerBound)] == 0x0A
            if atLineStart { positions.append(r) }
            search = r.upperBound..<body.endIndex
        }
        var parts: [Data] = []
        for (i, r) in positions.enumerated() {
            let after = r.upperBound
            if after + 1 < body.endIndex, body[after] == 0x2D, body[after + 1] == 0x2D { break } // closing --boundary--
            guard let lineEnd = body[after...].firstIndex(of: 0x0A) else { break }
            let start = body.index(after: lineEnd)
            var end = i + 1 < positions.count ? positions[i + 1].lowerBound : body.endIndex
            if end > start, body[body.index(before: end)] == 0x0A { end = body.index(before: end) }
            if end > start, body[body.index(before: end)] == 0x0D { end = body.index(before: end) }
            if end > start { parts.append(Data(body[start..<end])) }
        }
        return parts
    }

    // MARK: dates

    static func parseDate(_ s: String?) -> Date? {
        guard var s = s?.trimmingCharacters(in: .whitespaces), !s.isEmpty else { return nil }
        if let paren = s.firstIndex(of: "(") { s = String(s[..<paren]).trimmingCharacters(in: .whitespaces) }
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        for fmt in ["EEE, d MMM yyyy HH:mm:ss Z", "d MMM yyyy HH:mm:ss Z", "EEE, d MMM yyyy HH:mm Z",
                    "EEE, d MMM yy HH:mm:ss Z", "EEE, d MMM yyyy HH:mm:ss zzz"] {
            f.dateFormat = fmt
            if let d = f.date(from: s) { return d }
        }
        return nil
    }
}
