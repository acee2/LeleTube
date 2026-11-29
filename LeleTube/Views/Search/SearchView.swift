import SwiftUI
import YouTubeKit

@MainActor
final class SearchViewModel: ObservableObject {
    @Published var query = ""
    @Published var suggestions: [String] = []
    @Published var results: [any YTSearchResult] = []
    @Published var loading = false
    @Published var error: String?
    @Published var submitted = false
    private var response: SearchResponse?
    private var loadingMore = false
    private var suggestTask: Task<Void, Never>?

    func queryChanged() {
        submitted = false
        suggestTask?.cancel()
        let q = query.trimmingCharacters(in: .whitespaces)
        guard !q.isEmpty else { suggestions = recent(); return }
        suggestTask = Task {
            try? await Task.sleep(nanoseconds: 200_000_000)
            guard !Task.isCancelled else { return }
            if let r = try? await AutoCompletionResponse.sendThrowingRequest(youtubeModel: AppState.shared.model, data: [.query: q]) {
                if !Task.isCancelled { suggestions = r.autoCompletionEntries }
            }
        }
    }

    func search(_ text: String? = nil) async {
        if let text { query = text }
        let q = query.trimmingCharacters(in: .whitespaces)
        guard !q.isEmpty else { return }
        saveRecent(q)
        submitted = true
        loading = true
        error = nil
        results = []
        do {
            let r = try await SearchResponse.sendThrowingRequest(youtubeModel: AppState.shared.model, data: [.query: q])
            response = r
            results = r.results
        } catch {
            self.error = error.localizedDescription
        }
        loading = false
    }

    func loadMore(index: Int) async {
        guard !loadingMore, index >= results.count - 4, var r = response, r.continuationToken != nil else { return }
        loadingMore = true
        defer { loadingMore = false }
        if let c = try? await r.fetchContinuationThrowing(youtubeModel: AppState.shared.model) {
            r.mergeContinuation(c)
            response = r
            results.append(contentsOf: c.results)
        }
    }

    // Recent searches
    private let recentKey = "recentSearches"
    func recent() -> [String] { UserDefaults.standard.stringArray(forKey: recentKey) ?? [] }
    private func saveRecent(_ q: String) {
        var list = recent().filter { $0.lowercased() != q.lowercased() }
        list.insert(q, at: 0)
        UserDefaults.standard.set(Array(list.prefix(20)), forKey: recentKey)
    }
}

struct SearchView: View {
    @StateObject private var vm = SearchViewModel()
    @FocusState private var focused: Bool

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                HStack {
                    Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                    TextField("Search LeleTube", text: $vm.query)
                        .focused($focused)
                        .submitLabel(.search)
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                        .onSubmit { Task { await vm.search() } }
                        .onChange(of: vm.query) { _ in vm.queryChanged() }
                    if !vm.query.isEmpty {
                        Button { vm.query = ""; focused = true } label: {
                            Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
                        }
                    }
                }
                .padding(.horizontal, 14).padding(.vertical, 11)
                .glassCapsule(interactive: true)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)

            if !vm.submitted {
                List {
                    ForEach(vm.query.isEmpty ? vm.recent() : vm.suggestions, id: \.self) { s in
                        Button {
                            focused = false
                            Task { await vm.search(s) }
                        } label: {
                            HStack {
                                Image(systemName: vm.query.isEmpty ? "clock.arrow.circlepath" : "magnifyingglass")
                                    .foregroundStyle(.secondary)
                                Text(s)
                                Spacer()
                                Image(systemName: "arrow.up.left").foregroundStyle(.secondary)
                            }
                        }
                        .foregroundStyle(.primary)
                        .listRowBackground(Color.clear)
                    }
                }
                .listStyle(.plain)
                .scrollContentBackground(.hidden)
            } else {
                ScrollView {
                    LazyVStack(spacing: 0) {
                        if let e = vm.error { ErrorView(message: e) { Task { await vm.search() } } }
                        if vm.loading { SkeletonFeed(count: 2) }
                        ForEach(Array(vm.results.enumerated()), id: \.offset) { i, r in
                            ResultLink(result: r)
                                .transition(.opacity.combined(with: .offset(y: 10)))
                                .task { await vm.loadMore(index: i) }
                        }
                    }
                }
                .scrollDismissesKeyboard(.immediately)
            }
        }
        .background(LeleBackground())
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            if !vm.submitted { focused = true; vm.queryChanged() }
        }
    }
}
