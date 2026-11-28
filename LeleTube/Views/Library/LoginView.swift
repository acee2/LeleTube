import SwiftUI
import WebKit

/// Google sign-in in a web view. When YouTube's auth cookies appear we grab them and close.
struct LoginView: View {
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject var app: AppState
    @State private var loading = true

    var body: some View {
        NavigationStack {
            ZStack {
                LoginWebView(loading: $loading) { cookies in
                    app.login(with: cookies)
                    dismiss()
                }
                if loading { ProgressView() }
            }
            .navigationTitle("Sign in")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
            }
            .safeAreaInset(edge: .bottom) {
                Text("You sign in directly on Google's page. LeleTube only keeps the session cookies on this iPhone.")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .padding(8)
                    .frame(maxWidth: .infinity)
                    .background(.bar)
            }
        }
    }
}

struct LoginWebView: UIViewRepresentable {
    @Binding var loading: Bool
    let onCookies: (String) -> Void

    static let loginURL = URL(string: "https://accounts.google.com/ServiceLogin?service=youtube&uilel=3&passive=true&continue=https%3A%2F%2Fwww.youtube.com%2Fsignin%3Faction_handle_signin%3Dtrue%26app%3Dm%26next%3Dhttps%253A%252F%252Fm.youtube.com%252F&hl=it")!

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeUIView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .default()
        let web = WKWebView(frame: .zero, configuration: config)
        // A plain Safari user agent: Google refuses sign-in from "embedded" browsers.
        web.customUserAgent = "Mozilla/5.0 (iPhone; CPU iPhone OS 17_6 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.6 Mobile/15E148 Safari/604.1"
        web.navigationDelegate = context.coordinator
        web.load(URLRequest(url: Self.loginURL))
        context.coordinator.startPolling(web)
        return web
    }

    func updateUIView(_ uiView: WKWebView, context: Context) {}

    static func dismantleUIView(_ uiView: WKWebView, coordinator: Coordinator) {
        coordinator.timer?.invalidate()
    }

    @MainActor
    final class Coordinator: NSObject, WKNavigationDelegate {
        let parent: LoginWebView
        var timer: Timer?
        private var done = false

        init(_ parent: LoginWebView) { self.parent = parent }

        func startPolling(_ web: WKWebView) {
            timer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self, weak web] _ in
                Task { @MainActor in
                    guard let self, let web else { return }
                    self.checkCookies(web)
                }
            }
        }

        func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
            parent.loading = true
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            parent.loading = false
            checkCookies(webView)
        }

        func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
            parent.loading = false
        }

        private func checkCookies(_ web: WKWebView) {
            guard !done else { return }
            // Only accept once we've landed back on YouTube (sign-in finished).
            guard let host = web.url?.host, host.hasSuffix("youtube.com") else { return }
            web.configuration.websiteDataStore.httpCookieStore.getAllCookies { [weak self] cookies in
                guard let self, !self.done else { return }
                let yt = cookies.filter { $0.domain.hasSuffix("youtube.com") }
                let names = Set(yt.map(\.name))
                guard names.contains("SAPISID"), names.contains("__Secure-1PSID") || names.contains("__Secure-3PSID") else { return }
                self.done = true
                self.timer?.invalidate()
                // De-duplicate by name, keep everything (YouTube needs more than the 3 auth cookies at times).
                var seen = Set<String>()
                let header = yt.filter { seen.insert($0.name).inserted }
                    .map { "\($0.name)=\($0.value)" }
                    .joined(separator: "; ")
                Task { @MainActor in self.parent.onCookies(header) }
            }
        }
    }
}
