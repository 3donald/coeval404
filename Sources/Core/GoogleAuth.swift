import Foundation
import CryptoKit

/// Google sign-in for IMAP (OAuth 2.0 with PKCE, iOS client type, no client secret).
/// The person signs in on Google's own page; the app only keeps a refresh token in the Keychain.
enum GoogleAuth {
    static let scope = "https://mail.google.com/ openid email"

    struct Request {
        let url: URL
        let verifier: String
        let state: String
        let redirectURI: String
        let callbackScheme: String
    }

    struct Tokens {
        let accessToken: String
        let expiresIn: Int
        let refreshToken: String?
        let email: String?
    }

    /// "123-abc.apps.googleusercontent.com" -> "com.googleusercontent.apps.123-abc"
    static func callbackScheme(for clientID: String) -> String? {
        let id = clientID.trimmingCharacters(in: .whitespacesAndNewlines)
        let suffix = ".apps.googleusercontent.com"
        guard id.hasSuffix(suffix) else { return nil }
        let prefix = String(id.dropLast(suffix.count))
        guard !prefix.isEmpty, prefix.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "-" }) else { return nil }
        return "com.googleusercontent.apps." + prefix
    }

    static func isValidClientID(_ id: String) -> Bool { callbackScheme(for: id) != nil }

    static func randomURLSafe(_ bytes: Int) -> String {
        var data = Data(count: bytes)
        for i in 0..<bytes { data[i] = UInt8.random(in: 0...255) }
        return base64URL(data)
    }

    static func base64URL(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    static func challenge(for verifier: String) -> String {
        base64URL(Data(SHA256.hash(data: Data(verifier.utf8))))
    }

    static func makeRequest(clientID: String, loginHint: String?) -> Request? {
        let id = clientID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let scheme = callbackScheme(for: id) else { return nil }
        let verifier = randomURLSafe(48)
        let state = randomURLSafe(16)
        let redirect = scheme + ":/oauth2redirect"
        var c = URLComponents(string: "https://accounts.google.com/o/oauth2/v2/auth")!
        var q = [
            URLQueryItem(name: "client_id", value: id),
            URLQueryItem(name: "redirect_uri", value: redirect),
            URLQueryItem(name: "response_type", value: "code"),
            URLQueryItem(name: "scope", value: scope),
            URLQueryItem(name: "code_challenge", value: challenge(for: verifier)),
            URLQueryItem(name: "code_challenge_method", value: "S256"),
            URLQueryItem(name: "state", value: state),
            URLQueryItem(name: "access_type", value: "offline"),
            URLQueryItem(name: "prompt", value: "consent select_account"),
        ]
        if let hint = loginHint?.trimmingCharacters(in: .whitespacesAndNewlines), !hint.isEmpty {
            q.append(URLQueryItem(name: "login_hint", value: hint))
        }
        c.queryItems = q
        guard let url = c.url else { return nil }
        return Request(url: url, verifier: verifier, state: state, redirectURI: redirect, callbackScheme: scheme)
    }

    /// Reads the code from the callback URL and checks the state.
    static func code(from callback: URL, state: String) throws -> String {
        let items = URLComponents(url: callback, resolvingAgainstBaseURL: false)?.queryItems ?? []
        func value(_ n: String) -> String? { items.first { $0.name == n }?.value }
        if let err = value("error") {
            if err == "access_denied" { throw IMAPError.login("Google sign-in was cancelled.") }
            throw IMAPError.login("Google refused the sign-in (\(err)).")
        }
        guard value("state") == state else { throw IMAPError.login("Google sign-in answer did not match. Try again.") }
        guard let code = value("code"), !code.isEmpty else { throw IMAPError.login("Google did not send a sign-in code.") }
        return code
    }

    static func formBody(_ fields: [(String, String)]) -> Data {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        let s = fields.map { k, v in
            k + "=" + (v.addingPercentEncoding(withAllowedCharacters: allowed) ?? v)
        }.joined(separator: "&")
        return Data(s.utf8)
    }

    static func parseTokens(_ data: Data) throws -> Tokens {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw IMAPError.login("Google sent an answer that could not be read.")
        }
        if let err = json["error"] as? String {
            let desc = json["error_description"] as? String ?? err
            if err == "invalid_grant" {
                throw IMAPError.login("The Google sign-in has expired or was revoked. Sign in again in Accounts.")
            }
            throw IMAPError.login("Google: \(desc)")
        }
        guard let access = json["access_token"] as? String else { throw IMAPError.login("Google did not send an access token.") }
        let exp = (json["expires_in"] as? NSNumber)?.intValue ?? 3600
        let email = (json["id_token"] as? String).flatMap(emailFromIDToken)
        return Tokens(accessToken: access, expiresIn: exp, refreshToken: json["refresh_token"] as? String, email: email)
    }

    /// The email inside the id_token (a JWT). Google signed it and we got it straight from Google over TLS.
    static func emailFromIDToken(_ jwt: String) -> String? {
        let parts = jwt.split(separator: ".")
        guard parts.count >= 2 else { return nil }
        var b = String(parts[1]).replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        while b.count % 4 != 0 { b += "=" }
        guard let d = Data(base64Encoded: b),
              let obj = try? JSONSerialization.jsonObject(with: d) as? [String: Any] else { return nil }
        return obj["email"] as? String
    }

    static func post(_ fields: [(String, String)]) async throws -> Tokens {
        var req = URLRequest(url: URL(string: "https://oauth2.googleapis.com/token")!, timeoutInterval: 30)
        req.httpMethod = "POST"
        req.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        req.httpBody = formBody(fields)
        let data: Data
        do { (data, _) = try await URLSession.shared.data(for: req) } catch {
            throw IMAPError.login("Could not reach Google. Check the connection and retry.")
        }
        return try parseTokens(data)
    }

    static func exchange(code: String, request: Request, clientID: String) async throws -> Tokens {
        try await post([("code", code), ("client_id", clientID.trimmingCharacters(in: .whitespacesAndNewlines)),
                        ("redirect_uri", request.redirectURI), ("grant_type", "authorization_code"),
                        ("code_verifier", request.verifier)])
    }

    static func refresh(_ refreshToken: String, clientID: String) async throws -> Tokens {
        try await post([("client_id", clientID), ("refresh_token", refreshToken), ("grant_type", "refresh_token")])
    }

    /// SASL XOAUTH2 initial response, base64 encoded.
    static func xoauth2(email: String, accessToken: String) -> String {
        Data("user=\(email)\u{01}auth=Bearer \(accessToken)\u{01}\u{01}".utf8).base64EncodedString()
    }

    static func keychainKey(_ email: String) -> String { "google-refresh|" + email.lowercased() }
}

/// Keeps access tokens in memory and refreshes them when they expire.
actor GoogleTokens {
    static let shared = GoogleTokens()
    private var cache: [String: (token: String, until: Date)] = [:]

    func store(_ token: String, expiresIn: Int, for email: String) {
        cache[email.lowercased()] = (token, Date().addingTimeInterval(TimeInterval(max(60, expiresIn - 120))))
    }

    func forget(_ email: String) { cache[email.lowercased()] = nil }

    func accessToken(email: String, clientID: String) async throws -> String {
        if let c = cache[email.lowercased()], c.until > Date() { return c.token }
        guard let refresh = Keychain.get(GoogleAuth.keychainKey(email)) else {
            throw IMAPError.login("No Google sign-in saved for \(email). Sign in again in Accounts.")
        }
        let t = try await GoogleAuth.refresh(refresh, clientID: clientID)
        if let newRefresh = t.refreshToken { try? Keychain.set(newRefresh, for: GoogleAuth.keychainKey(email)) }
        store(t.accessToken, expiresIn: t.expiresIn, for: email)
        return t.accessToken
    }
}
