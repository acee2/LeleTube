import Foundation
import SwiftUI
import YouTubeKit

/// Shared YouTube client + account state.
@MainActor
final class AppState: ObservableObject {
    static let shared = AppState()

    let model: YouTubeModel

    @Published private(set) var isLoggedIn: Bool = false
    @Published var accountName: String?
    @Published var accountHandle: String?
    @Published var accountAvatar: URL?
    @Published var accountChannelId: String?

    private init() {
        model = YouTubeModel()
        model.selectedLocale = AppState.currentLocale()
        if let saved = Keychain.load(key: Keychain.cookiesKey), !saved.isEmpty {
            applyCookies(saved)
        }
    }

    static func currentLocale() -> String {
        let lang = Locale.current.language.languageCode?.identifier ?? "en"
        let region = Locale.current.region?.identifier ?? (lang == "it" ? "IT" : "US")
        return "\(lang)-\(region)"
    }

    func applyCookies(_ cookies: String) {
        model.cookies = cookies
        model.alwaysUseCookies = true
        isLoggedIn = true
        Task { await refreshAccount() }
    }

    func login(with cookies: String) {
        Keychain.save(key: Keychain.cookiesKey, value: cookies)
        applyCookies(cookies)
    }

    func logout() {
        Keychain.delete(key: Keychain.cookiesKey)
        model.cookies = ""
        model.alwaysUseCookies = false
        isLoggedIn = false
        accountName = nil
        accountHandle = nil
        accountAvatar = nil
        accountChannelId = nil
        LoginWebCleaner.clear()
    }

    /// Turns "@handle" into "UC…" by reading the channel page.
    static func resolveChannelId(handle: String, cookies: String) async -> String? {
        let h = handle.hasPrefix("@") ? handle : "@" + handle
        guard let encoded = h.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed),
              let url = URL(string: "https://www.youtube.com/\(encoded)") else { return nil }
        var req = URLRequest(url: url)
        req.setValue("Mozilla/5.0 (iPhone; CPU iPhone OS 17_6 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.6 Mobile/15E148 Safari/604.1", forHTTPHeaderField: "User-Agent")
        req.setValue("CONSENT=YES+1; SOCS=CAI; " + cookies, forHTTPHeaderField: "Cookie")
        guard let (data, _) = try? await URLSession.shared.data(for: req),
              let html = String(data: data, encoding: .utf8) else { return nil }
        for pattern in ["\"externalId\":\"(UC[0-9A-Za-z_-]{22})\"", "\"channelId\":\"(UC[0-9A-Za-z_-]{22})\"", "channel/(UC[0-9A-Za-z_-]{22})"] {
            if let re = try? NSRegularExpression(pattern: pattern),
               let m = re.firstMatch(in: html, range: NSRange(html.startIndex..., in: html)),
               let r = Range(m.range(at: 1), in: html) {
                return String(html[r])
            }
        }
        return nil
    }

    func refreshAccount() async {
        guard isLoggedIn else { return }
        do {
            let info = try await AccountInfosResponse.sendThrowingRequest(youtubeModel: model, data: [:])
            if info.isDisconnected {
                // Cookies expired.
                logout()
                return
            }
            accountName = info.name
            accountHandle = info.channelHandle
            accountAvatar = info.avatar.last?.url
            if accountChannelId == nil, let handle = info.channelHandle {
                accountChannelId = await Self.resolveChannelId(handle: handle, cookies: model.cookies)
            }
        } catch {
            // Keep the session; a network error is not a logout.
        }
    }
}
