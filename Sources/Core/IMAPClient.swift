import Foundation
import Network

/// TLS connection to an IMAP server that reads whole responses, literals included.
final class IMAPConnection {
    private let connection: NWConnection
    private let queue = DispatchQueue(label: "clean3000.imap")
    private var buffer = Data()
    private let timeout: TimeInterval

    init(host: String, port: UInt16 = 993, timeout: TimeInterval = 60) {
        self.timeout = timeout
        connection = NWConnection(host: NWEndpoint.Host(host), port: NWEndpoint.Port(rawValue: port) ?? 993, using: .tls)
    }

    func open() async throws {
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            var done = false
            let finish: (Error?) -> Void = { err in
                guard !done else { return }
                done = true
                if let err { cont.resume(throwing: err) } else { cont.resume() }
            }
            connection.stateUpdateHandler = { state in
                switch state {
                case .ready: finish(nil)
                case .failed(let e): finish(e)
                case .waiting(let e): finish(e)
                case .cancelled: finish(IMAPError.closed)
                default: break
                }
            }
            queue.asyncAfter(deadline: .now() + timeout) { finish(IMAPError.timeout) }
            connection.start(queue: queue)
        }
    }

    func close() {
        connection.cancel()
    }

    func send(_ text: String) async throws {
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            connection.send(content: Data(text.utf8), completion: .contentProcessed { err in
                if let err { cont.resume(throwing: err) } else { cont.resume() }
            })
        }
    }

    private func receiveChunk() async throws -> Data {
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Data, Error>) in
            var done = false
            let watchdog = DispatchWorkItem { [weak self] in
                guard !done else { return }
                self?.connection.cancel()
            }
            queue.asyncAfter(deadline: .now() + timeout, execute: watchdog)
            connection.receive(minimumIncompleteLength: 1, maximumLength: 1 << 17) { data, _, isComplete, error in
                watchdog.cancel()
                guard !done else { return }
                done = true
                if let data, !data.isEmpty { cont.resume(returning: data); return }
                if let error {
                    if case .posix(let code) = error, code == .ECANCELED { cont.resume(throwing: IMAPError.timeout); return }
                    cont.resume(throwing: error)
                    return
                }
                cont.resume(throwing: isComplete ? IMAPError.closed : IMAPError.timeout)
            }
        }
    }

    private func readLine() async throws -> Data {
        while true {
            if let r = buffer.range(of: Data([13, 10])) {
                let line = Data(buffer[buffer.startIndex..<r.upperBound])
                buffer = Data(buffer[r.upperBound...])
                return line
            }
            buffer.append(try await receiveChunk())
        }
    }

    private func readBytes(_ n: Int) async throws -> Data {
        while buffer.count < n { buffer.append(try await receiveChunk()) }
        let out = Data(buffer.prefix(n))
        buffer = Data(buffer.dropFirst(n))
        return out
    }

    /// One full server response: a line plus any literal it announces, repeated until the line ends.
    func readResponse() async throws -> Data {
        var out = Data()
        while true {
            let line = try await readLine()
            out.append(line)
            if let n = IMAPParser.literalLength(line) {
                out.append(try await readBytes(n))
            } else {
                return out
            }
        }
    }
}

struct IMAPFolder {
    let name: String
    let flags: [String]

    func has(_ flag: String) -> Bool { flags.contains { $0.caseInsensitiveCompare(flag) == .orderedSame } }
}

struct MailSummary {
    let uid: String
    let size: Int
    let from: String
    let subject: String
    let date: Date?
    let files: [String]
}

/// The few IMAP commands Clean3000 Mail needs.
actor IMAPClient {
    let host: String
    private let connection: IMAPConnection
    private var counter = 0
    private(set) var capabilities: Set<String> = []

    var isGmail: Bool { host.lowercased() == "imap.gmail.com" }

    init(host: String) {
        self.host = host
        connection = IMAPConnection(host: host)
    }

    static func quote(_ s: String) -> String {
        "\"" + s.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") + "\""
    }

    func connect(email: String, password: String) async throws {
        try await connection.open()
        _ = try await connection.readResponse() // greeting
        do {
            try await command("LOGIN \(Self.quote(email)) \(Self.quote(password))")
        } catch IMAPError.server(let text) {
            let hint = isGmail ? " For Google accounts use Sign in with Google, or an App Password from myaccount.google.com/apppasswords." : ""
            throw IMAPError.login("Login refused for \(email).\(hint) (\(text))")
        }
        try await loadCapabilities()
    }

    /// Google sign-in: SASL XOAUTH2 with the access token.
    func connect(email: String, accessToken: String) async throws {
        try await connection.open()
        _ = try await connection.readResponse() // greeting
        do {
            try await command("AUTHENTICATE XOAUTH2 " + GoogleAuth.xoauth2(email: email, accessToken: accessToken), answerContinuation: true)
        } catch IMAPError.server(let text) {
            throw IMAPError.login("Google refused the mail login for \(email). Check that IMAP is on for this account and sign in again in Accounts. (\(text))")
        }
        try await loadCapabilities()
    }

    private func loadCapabilities() async throws {
        let caps = try await command("CAPABILITY")
        for line in caps {
            let words = String(decoding: line, as: UTF8.self).uppercased().split(separator: " ")
            if words.count > 1, words[1] == "CAPABILITY" { capabilities.formUnion(words.dropFirst(2).map(String.init)) }
        }
    }

    func logout() async {
        _ = try? await command("LOGOUT")
        connection.close()
    }

    @discardableResult
    func command(_ cmd: String, answerContinuation: Bool = false) async throws -> [Data] {
        counter += 1
        let tag = "C\(counter)"
        try await connection.send(tag + " " + cmd + "\r\n")
        var untagged: [Data] = []
        let prefix = Data((tag + " ").utf8)
        while true {
            let resp = try await connection.readResponse()
            if resp.starts(with: prefix) {
                let text = String(decoding: resp, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
                let rest = text.dropFirst(prefix.count)
                if rest.uppercased().hasPrefix("OK") { return untagged }
                throw IMAPError.server(String(rest.drop { $0 != " " }).trimmingCharacters(in: .whitespaces))
            }
            if resp.first == UInt8(ascii: "+") {
                // XOAUTH2 failures arrive as a "+" challenge; an empty line makes the server send the final NO.
                guard answerContinuation else { throw IMAPError.server("The server asked for more data.") }
                try await connection.send("\r\n")
                continue
            }
            untagged.append(resp)
        }
    }

    func folders() async throws -> [IMAPFolder] {
        let lines = try await command("LIST \"\" \"*\"")
        return lines.compactMap { line in
            guard let v = try? IMAPParser.values(line), v.count >= 5, v[1].text?.uppercased() == "LIST",
                  let name = v[4].text else { return nil }
            return IMAPFolder(name: name, flags: v[2].items.compactMap { $0.text })
        }
    }

    func select(_ folder: String, readOnly: Bool) async throws {
        try await command("\(readOnly ? "EXAMINE" : "SELECT") \(Self.quote(folder))")
    }

    func search(_ criteria: String) async throws -> [String] {
        let lines = try await command("UID SEARCH " + criteria)
        var out: [String] = []
        for line in lines {
            let words = String(decoding: line, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines).split(separator: " ")
            if words.count >= 2, words[1].uppercased() == "SEARCH" { out += words.dropFirst(2).map(String.init) }
        }
        return out
    }

    func summaries(_ uids: [String]) async throws -> [MailSummary] {
        var out: [MailSummary] = []
        for chunk in uids.chunked(100) {
            let lines = try await command("UID FETCH \(chunk.joined(separator: ",")) (UID RFC822.SIZE BODYSTRUCTURE BODY.PEEK[HEADER.FIELDS (FROM SUBJECT DATE)])")
            for line in lines {
                guard let v = try? IMAPParser.values(line), let a = IMAPParser.fetchAttributes(v),
                      let uid = a["UID"]?.text else { continue }
                let headerKey = a.keys.first { $0.hasPrefix("BODY[HEADER") }
                let h = MIME.headers(headerKey.flatMap { a[$0]?.data } ?? Data())
                out.append(MailSummary(
                    uid: uid,
                    size: Int(a["RFC822.SIZE"]?.text ?? "") ?? 0,
                    from: MIME.decodeEncodedWords(h["from"] ?? ""),
                    subject: MIME.decodeEncodedWords(h["subject"] ?? ""),
                    date: MIME.parseDate(h["date"]),
                    files: a["BODYSTRUCTURE"].map(IMAPParser.filenames) ?? []))
            }
        }
        return out
    }

    func fullMessage(_ uid: String) async throws -> Data {
        let lines = try await command("UID FETCH \(uid) (BODY.PEEK[])")
        for line in lines {
            if let v = try? IMAPParser.values(line), let a = IMAPParser.fetchAttributes(v),
               let body = a["BODY[]"]?.data {
                return body
            }
        }
        throw IMAPError.server("Message not found on the server.")
    }

    func moveToTrash(_ uids: [String], trash: String?) async throws {
        for chunk in uids.chunked(200) {
            let set = chunk.joined(separator: ",")
            if let trash {
                if capabilities.contains("MOVE") {
                    try await command("UID MOVE \(set) \(Self.quote(trash))")
                } else {
                    try await command("UID COPY \(set) \(Self.quote(trash))")
                    try await command("UID STORE \(set) +FLAGS.SILENT (\\Deleted)")
                    try await command("EXPUNGE")
                }
            } else {
                try await command("UID STORE \(set) +FLAGS.SILENT (\\Deleted)")
                try await command("EXPUNGE")
            }
        }
    }

    func deleteAll() async throws -> Int {
        let uids = try await search("ALL")
        for chunk in uids.chunked(500) {
            try await command("UID STORE \(chunk.joined(separator: ",")) +FLAGS.SILENT (\\Deleted)")
        }
        if !uids.isEmpty { try await command("EXPUNGE") }
        return uids.count
    }
}

extension Array {
    func chunked(_ size: Int) -> [[Element]] {
        stride(from: 0, to: count, by: size).map { Array(self[$0..<Swift.min($0 + size, count)]) }
    }
}
