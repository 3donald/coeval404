import Foundation
import Security

struct MailAccount: Codable, Identifiable, Hashable {
    var email: String
    var host: String
    /// Set when the account signs in with Google instead of a password.
    var googleClientID: String? = nil
    var id: String { email.lowercased() }
    var usesGoogle: Bool { googleClientID != nil }
}

struct MailItem: Identifiable, Hashable {
    let account: String
    let host: String
    let folder: String
    let uid: String
    let size: Int
    let from: String
    let subject: String
    let date: Date?
    let files: [String]

    var id: String { "\(account.lowercased())|\(folder)|\(uid)" }

    var dateText: String {
        guard let date else { return "" }
        let f = DateFormatter()
        f.dateFormat = Calendar.current.isDate(date, equalTo: Date(), toGranularity: .year) ? "d MMM" : "d MMM yyyy"
        return f.string(from: date)
    }

    var sender: String {
        if let lt = from.firstIndex(of: "<") {
            let name = from[..<lt].trimmingCharacters(in: CharacterSet(charactersIn: "\" "))
            if !name.isEmpty { return name }
            return String(from[from.index(after: lt)...]).trimmingCharacters(in: CharacterSet(charactersIn: "<> "))
        }
        return from
    }
}

enum Keychain {
    private static let service = "Clean3000Mail"

    static func set(_ password: String, for account: String) throws {
        let base: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
                                   kSecAttrService as String: service,
                                   kSecAttrAccount as String: account.lowercased()]
        SecItemDelete(base as CFDictionary)
        var add = base
        add[kSecValueData as String] = Data(password.utf8)
        add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        let status = SecItemAdd(add as CFDictionary, nil)
        guard status == errSecSuccess else { throw IMAPError.server("Could not save the password (\(status)).") }
    }

    static func get(_ account: String) -> String? {
        let q: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
                                kSecAttrService as String: service,
                                kSecAttrAccount as String: account.lowercased(),
                                kSecReturnData as String: true,
                                kSecMatchLimit as String: kSecMatchLimitOne]
        var out: AnyObject?
        guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess, let d = out as? Data else { return nil }
        return String(data: d, encoding: .utf8)
    }

    static func delete(_ account: String) {
        let q: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
                                kSecAttrService as String: service,
                                kSecAttrAccount as String: account.lowercased()]
        SecItemDelete(q as CFDictionary)
    }
}

enum MailService {
    static func detectHost(for email: String) async -> String {
        let domain = email.split(separator: "@").last.map { String($0).lowercased() } ?? ""
        switch domain {
        case "gmail.com", "googlemail.com": return "imap.gmail.com"
        case "icloud.com", "me.com", "mac.com": return "imap.mail.me.com"
        case "outlook.com", "hotmail.com", "live.com", "hotmail.it", "outlook.it": return "outlook.office365.com"
        default: break
        }
        var mx = ""
        if let url = URL(string: "https://cloudflare-dns.com/dns-query?name=\(domain)&type=MX") {
            var req = URLRequest(url: url, timeoutInterval: 10)
            req.setValue("application/dns-json", forHTTPHeaderField: "Accept")
            if let (data, _) = try? await URLSession.shared.data(for: req) {
                mx = String(decoding: data, as: UTF8.self).lowercased()
            }
        }
        if mx.contains("google") { return "imap.gmail.com" }
        if mx.contains("outlook") || mx.contains("office365") { return "outlook.office365.com" }
        if mx.contains("icloud") { return "imap.mail.me.com" }
        if mx.contains("aruba") { return "imaps.aruba.it" }
        if mx.contains("zoho") { return "imap.zoho.eu" }
        return "imap." + domain
    }

    static func open(_ account: MailAccount, password: String? = nil) async throws -> IMAPClient {
        if let clientID = account.googleClientID {
            let token = try await GoogleTokens.shared.accessToken(email: account.email, clientID: clientID)
            let client = IMAPClient(host: account.host)
            try await client.connect(email: account.email, accessToken: token)
            return client
        }
        guard let pw = password ?? Keychain.get(account.email) else {
            throw IMAPError.login("No password saved for \(account.email). Remove the account and add it again.")
        }
        let client = IMAPClient(host: account.host)
        try await client.connect(email: account.email, password: pw)
        return client
    }

    static func scan(_ account: MailAccount, minMB: Int) async throws -> [MailItem] {
        let client = try await open(account)
        var items: [MailItem] = []
        do {
            let folders = try await client.folders()
            var targets: [(String, String)] = []
            if await client.isGmail {
                let all = folders.first { $0.has("\\All") }?.name ?? "INBOX"
                targets = [(all, "X-GM-RAW \"has:attachment larger:\(minMB)M\"")]
            } else {
                let skip = ["\\Noselect", "\\Trash", "\\Junk", "\\Drafts", "\\NonExistent"]
                targets = folders.filter { f in !skip.contains { f.has($0) } }
                    .map { ($0.name, "LARGER \(minMB * 1_048_576)") }
                if targets.isEmpty { targets = [("INBOX", "LARGER \(minMB * 1_048_576)")] }
            }
            for (folder, criteria) in targets {
                do { try await client.select(folder, readOnly: true) } catch { continue }
                let uids = try await client.search(criteria)
                for s in try await client.summaries(uids) {
                    items.append(MailItem(account: account.email, host: account.host, folder: folder, uid: s.uid,
                                          size: s.size, from: s.from, subject: s.subject.isEmpty ? "(no subject)" : s.subject,
                                          date: s.date, files: s.files))
                }
            }
        } catch {
            await client.logout()
            throw error
        }
        await client.logout()
        return items
    }

    static var saveRoot: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent("Clean3000", isDirectory: true)
    }

    static func safeName(_ s: String, limit: Int = 100) -> String {
        let bad = CharacterSet(charactersIn: "/\\:*?\"<>|").union(.controlCharacters)
        let cleaned = s.components(separatedBy: bad).joined(separator: "-").trimmingCharacters(in: CharacterSet(charactersIn: " ."))
        return String((cleaned.isEmpty ? "file" : cleaned).prefix(limit))
    }

    static func uniqueURL(_ url: URL) -> URL {
        var candidate = url
        var i = 2
        let ext = url.pathExtension
        let stem = url.deletingPathExtension().lastPathComponent
        while FileManager.default.fileExists(atPath: candidate.path) {
            let name = ext.isEmpty ? "\(stem) \(i)" : "\(stem) \(i).\(ext)"
            candidate = url.deletingLastPathComponent().appendingPathComponent(name)
            i += 1
        }
        return candidate
    }

    /// Saves the attachments of the given emails in Files > On My iPhone > Clean3000 Mail > Clean3000.
    static func save(_ items: [MailItem], accounts: [MailAccount]) async throws -> (saved: Int, failed: [String]) {
        var saved = 0
        var failed: [String] = []
        let groups = Dictionary(grouping: items) { "\($0.account.lowercased())|\($0.folder)" }
        for (_, group) in groups {
            guard let first = group.first, let account = accounts.first(where: { $0.id == first.account.lowercased() }) else { continue }
            let client = try await open(account)
            do {
                try await client.select(first.folder, readOnly: true)
                for item in group {
                    do {
                        let raw = try await client.fullMessage(item.uid)
                        let parts = MIME.attachments(in: raw)
                        let datePart = item.date.map { ISO8601DateFormatter.string(from: $0, timeZone: .current, formatOptions: [.withFullDate]) } ?? ""
                        let dir = saveRoot.appendingPathComponent(safeName(account.email), isDirectory: true)
                            .appendingPathComponent(safeName("\(datePart) \(item.subject)", limit: 80), isDirectory: true)
                        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                        for p in parts {
                            try p.data.write(to: uniqueURL(dir.appendingPathComponent(safeName(p.name))))
                            saved += 1
                        }
                    } catch {
                        failed.append(item.subject)
                    }
                }
            } catch {
                await client.logout()
                throw error
            }
            await client.logout()
        }
        return (saved, failed)
    }

    static func trash(_ items: [MailItem], accounts: [MailAccount]) async throws -> Set<String> {
        var done = Set<String>()
        let groups = Dictionary(grouping: items) { "\($0.account.lowercased())|\($0.folder)" }
        for (_, group) in groups {
            guard let first = group.first, let account = accounts.first(where: { $0.id == first.account.lowercased() }) else { continue }
            let client = try await open(account)
            do {
                let trash = try await client.folders().first { $0.has("\\Trash") }?.name
                try await client.select(first.folder, readOnly: false)
                try await client.moveToTrash(group.map(\.uid), trash: trash == first.folder ? nil : trash)
                group.forEach { done.insert($0.id) }
            } catch {
                await client.logout()
                throw error
            }
            await client.logout()
        }
        return done
    }

    static func emptyTrash(_ account: MailAccount) async throws -> Int {
        let client = try await open(account)
        do {
            guard let trash = try await client.folders().first(where: { $0.has("\\Trash") })?.name else {
                throw IMAPError.server("No Trash folder found for \(account.email).")
            }
            try await client.select(trash, readOnly: false)
            let n = try await client.deleteAll()
            await client.logout()
            return n
        } catch {
            await client.logout()
            throw error
        }
    }
}
