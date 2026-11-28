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
        LoginWebCleaner.clear()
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
        } catch {
            // Keep the session; a network error is not a logout.
        }
    }
}
