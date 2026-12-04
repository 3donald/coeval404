import SwiftUI

@MainActor
final class AppModel: ObservableObject {
    @Published var accounts: [MailAccount] = []
    @Published var items: [MailItem] = []
    @Published var minMB = 5
    @Published var accountFilter: String? = nil
    @Published var selected: Set<String> = []
    @Published var busy: String?
    @Published var toast: String?
    @Published var toastIsError = false
    @Published var lastScan: Date?

    private let accountsKey = "accounts.v1"
    let demo = ProcessInfo.processInfo.arguments.contains("-demo")

    init() {
        if let d = UserDefaults.standard.data(forKey: accountsKey),
           let a = try? JSONDecoder().decode([MailAccount].self, from: d) {
            accounts = a
        }
        if demo { loadDemo() }
    }

    var visibleItems: [MailItem] {
        items.filter { accountFilter == nil || $0.account.lowercased() == accountFilter }
            .sorted { $0.size > $1.size }
    }

    var selectedItems: [MailItem] { items.filter { selected.contains($0.id) } }
    var selectedSize: Int { selectedItems.reduce(0) { $0 + $1.size } }

    func show(_ text: String, error: Bool = false) {
        toast = text
        toastIsError = error
        let current = text
        Task {
            try? await Task.sleep(nanoseconds: error ? 7_000_000_000 : 4_000_000_000)
            if self.toast == current { self.toast = nil }
        }
    }

    private func persist() {
        if let d = try? JSONEncoder().encode(accounts) { UserDefaults.standard.set(d, forKey: accountsKey) }
    }

    private func run(_ message: String, _ work: () async throws -> Void) async {
        busy = message
        do { try await work() } catch { show(error.localizedDescription, error: true) }
        busy = nil
    }

    func addAccount(email: String, password: String, host: String) async {
        let mail = email.trimmingCharacters(in: .whitespacesAndNewlines)
        guard mail.contains("@"), !password.isEmpty else {
            show("Write the email address and the App Password.", error: true)
            return
        }
        await run("Checking the login...") {
            var h = host.trimmingCharacters(in: .whitespacesAndNewlines)
            if h.isEmpty { h = await MailService.detectHost(for: mail) }
            let pw = h == "imap.gmail.com" ? password.replacingOccurrences(of: " ", with: "") : password
            let account = MailAccount(email: mail, host: h)
            let client = try await MailService.open(account, password: pw)
            await client.logout()
            try Keychain.set(pw, for: mail)
            accounts.removeAll { $0.id == account.id }
            accounts.append(account)
            persist()
            show("\(mail) added.")
        }
    }

    // MARK: Google sign-in

    private let clientIDsKey = "google.clientIDs"

    func savedClientID(for email: String) -> String {
        let domain = email.split(separator: "@").last.map { String($0).lowercased() } ?? ""
        let map = UserDefaults.standard.dictionary(forKey: clientIDsKey) as? [String: String] ?? [:]
        return map[domain] ?? map.values.first ?? ""
    }

    private func rememberClientID(_ id: String, for email: String) {
        let domain = email.split(separator: "@").last.map { String($0).lowercased() } ?? ""
        var map = UserDefaults.standard.dictionary(forKey: clientIDsKey) as? [String: String] ?? [:]
        map[domain] = id
        UserDefaults.standard.set(map, forKey: clientIDsKey)
    }

    /// `authenticate` opens Google's page (ASWebAuthenticationSession) and returns the callback URL.
    func addGoogleAccount(email: String, clientID: String,
                          authenticate: (URL, String) async throws -> URL) async {
        let hint = email.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let id = clientID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard GoogleAuth.isValidClientID(id), let request = GoogleAuth.makeRequest(clientID: id, loginHint: hint) else {
            show("Paste the Client ID from Google Cloud. It ends with .apps.googleusercontent.com", error: true)
            return
        }
        let callback: URL
        do {
            callback = try await authenticate(request.url, request.callbackScheme)
        } catch {
            let ns = error as NSError
            if ns.domain == "com.apple.AuthenticationServices.WebAuthenticationSession" && ns.code == 1 { return } // closed by the user
            show(error.localizedDescription, error: true)
            return
        }
        await run("Checking the Google sign-in...") {
            let code = try GoogleAuth.code(from: callback, state: request.state)
            let tokens = try await GoogleAuth.exchange(code: code, request: request, clientID: id)
            guard let mail = (tokens.email ?? (hint.isEmpty ? nil : hint))?.lowercased() else {
                throw IMAPError.login("Google did not say which account signed in. Write the email and retry.")
            }
            if !hint.isEmpty && mail != hint {
                throw IMAPError.login("You signed in as \(mail), but the email field says \(hint). Retry and pick the right account on Google.")
            }
            guard let refresh = tokens.refreshToken else {
                throw IMAPError.login("Google did not allow offline access. Remove Clean3000 Mail from myaccount.google.com/permissions and sign in again.")
            }
            await GoogleTokens.shared.store(tokens.accessToken, expiresIn: tokens.expiresIn, for: mail)
            var account = MailAccount(email: mail, host: "imap.gmail.com")
            account.googleClientID = id
            let client = try await MailService.open(account)
            await client.logout()
            try Keychain.set(refresh, for: GoogleAuth.keychainKey(mail))
            Keychain.delete(mail)
            rememberClientID(id, for: mail)
            accounts.removeAll { $0.id == account.id }
            accounts.append(account)
            persist()
            show("\(mail) signed in with Google.")
        }
    }

    func removeAccount(_ account: MailAccount) {
        Keychain.delete(account.email)
        Keychain.delete(GoogleAuth.keychainKey(account.email))
        Task { await GoogleTokens.shared.forget(account.email) }
        accounts.removeAll { $0.id == account.id }
        items.removeAll { $0.account.lowercased() == account.id }
        selected = selected.filter { id in items.contains { $0.id == id } }
        if accountFilter == account.id { accountFilter = nil }
        persist()
    }

    func scan() async {
        if demo { loadDemo(); return }
        guard !accounts.isEmpty else {
            show("Add an account first, in the Accounts tab.", error: true)
            return
        }
        let targets = accounts.filter { accountFilter == nil || $0.id == accountFilter }
        await run("Searching emails over \(minMB) MB...") {
            var found: [MailItem] = []
            var errors: [String] = []
            for a in targets {
                busy = "Searching \(a.email)..."
                do { found += try await MailService.scan(a, minMB: minMB) } catch { errors.append(error.localizedDescription) }
            }
            items = found
            selected = []
            lastScan = Date()
            if !errors.isEmpty { show(errors.joined(separator: "\n"), error: true) }
            else if found.isEmpty { show("No emails over \(minMB) MB.") }
        }
    }

    func save(_ list: [MailItem]) async -> Bool {
        var ok = false
        await run("Saving attachments...") {
            let r = try await MailService.save(list, accounts: accounts)
            if r.failed.isEmpty {
                ok = true
                show("\(r.saved) attachments saved in Files > On My iPhone > Clean3000 Mail.")
            } else {
                show("Not saved: " + r.failed.prefix(4).joined(separator: ", "), error: true)
            }
        }
        return ok
    }

    func trash(_ list: [MailItem], saveFirst: Bool) async {
        if saveFirst {
            guard await save(list) else { return }
        }
        await run("Moving to the Trash...") {
            let done = try await MailService.trash(list, accounts: accounts)
            items.removeAll { done.contains($0.id) }
            selected.subtract(done)
            show("\(done.count) emails moved to the Trash. Use Empty Trash in Accounts to free the space now.")
        }
    }

    func emptyTrash(_ account: MailAccount) async {
        await run("Emptying the Trash of \(account.email)...") {
            let n = try await MailService.emptyTrash(account)
            show("\(n) emails deleted for good.")
        }
    }

    private func loadDemo() {
        if accounts.isEmpty {
            accounts = [MailAccount(email: "donald.gjoka@coeval-magazine.com", host: "imap.gmail.com", googleClientID: "demo.apps.googleusercontent.com"),
                        MailAccount(email: "donald@conforma-magazine.com", host: "imap.gmail.com", googleClientID: "demo.apps.googleusercontent.com")]
        }
        let now = Date()
        func d(_ days: Double) -> Date { now.addingTimeInterval(-days * 86_400) }
        items = [
            MailItem(account: "donald.gjoka@coeval-magazine.com", host: "", folder: "All", uid: "1", size: 24_800_000,
                     from: "Studio Jam <hello@studiojam.it>", subject: "Issue 4 final print files", date: d(21), files: ["COEVAL-Issue4-print.pdf"]),
            MailItem(account: "donald.gjoka@coeval-magazine.com", host: "", folder: "All", uid: "2", size: 22_100_000,
                     from: "Press office <press@brand.com>", subject: "Lookbook FW27 high res", date: d(29), files: ["Lookbook-FW27.zip"]),
            MailItem(account: "donald@conforma-magazine.com", host: "", folder: "All", uid: "3", size: 19_600_000,
                     from: "Gazmend <gaz@studiojam.it>", subject: "Conforma Issue 02 layout v3", date: d(34), files: ["Conforma02-v3.pdf", "cover.tif"]),
            MailItem(account: "donald.gjoka@coeval-magazine.com", host: "", folder: "All", uid: "4", size: 18_300_000,
                     from: "Eva <eva@example.com>", subject: "Video backstage show", date: d(36), files: ["backstage.mov"]),
            MailItem(account: "donald.gjoka@coeval-magazine.com", host: "", folder: "All", uid: "5", size: 15_000_000,
                     from: "Alessio <alessio@example.com>", subject: "Event photos selection", date: d(43), files: ["01.jpg", "02.jpg", "03.jpg"]),
            MailItem(account: "donald@conforma-magazine.com", host: "", folder: "All", uid: "6", size: 11_200_000,
                     from: "Brand team <team@brand.com>", subject: "Contract and deck", date: d(46), files: ["Deck.pptx", "Contract.pdf"]),
        ]
        selected = ["donald.gjoka@coeval-magazine.com|All|1", "donald.gjoka@coeval-magazine.com|All|2", "donald.gjoka@coeval-magazine.com|All|4"]
        lastScan = now.addingTimeInterval(-120)
    }
}
