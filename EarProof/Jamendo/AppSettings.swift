import Foundation
import Observation

@MainActor @Observable
final class AppSettings {
    private(set) var clientID: String? = Keychain.get()
    private(set) var clientSecret: String? = Keychain.get("clientSecret")
    /// The Jamendo ID in effect: a user-entered ID always wins over the built-in one.
    var effectiveClientID: String? {
        if let c = clientID, !c.isEmpty { return c }
        return Self.defaultClientID
    }

    /// Built-in ID (non-commercial Jamendo app), injected from the git-ignored Secrets.xcconfig.
    static var defaultClientID: String? {
        let v = (Bundle.main.object(forInfoDictionaryKey: "JamendoClientID") as? String)?.trimmingCharacters(in: .whitespaces)
        return (v?.isEmpty == false) ? v : nil
    }

    /// Stored in the Keychain. Jamendo's public tracks API only needs the client ID;
    /// the secret is kept for features that need authenticated requests.
    func setClientSecret(_ secret: String?) {
        let t = secret?.trimmingCharacters(in: .whitespacesAndNewlines)
        Keychain.set(t, account: "clientSecret")
        clientSecret = (t?.isEmpty == false) ? t : nil
    }

    func setClientID(_ id: String?) {
        let t = id?.trimmingCharacters(in: .whitespacesAndNewlines)
        Keychain.set(t)
        clientID = (t?.isEmpty == false) ? t : nil
    }

}
