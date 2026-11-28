import SwiftUI
import YouTubeKit

@MainActor
final class CommentsViewModel: ObservableObject {
    @Published var comments: [YTComment] = []
    @Published var loading = false
    @Published var error: String?
    @Published var sortingModes: [VideoCommentsResponse.SortingMode] = []
    private var response: VideoCommentsResponse?
    private var loadingMore = false
    var creationToken: String? { response?.commentCreationToken }

    func load(token: String?) async {
        guard let token else { error = String(localized: "Comments are turned off."); return }
        loading = true
        error = nil
        do {
            let r = try await VideoCommentsResponse.sendThrowingRequest(youtubeModel: AppState.shared.model, data: [.continuation: token])
            response = r
            comments = r.results
            sortingModes = r.sortingModes
        } catch {
            self.error = error.localizedDescription
        }
        loading = false
    }

    func loadMore(index: Int) async {
        guard !loadingMore, index >= comments.count - 3, var r = response, r.continuationToken != nil else { return }
        loadingMore = true
        defer { loadingMore = false }
        if let c = try? await r.fetchContinuationThrowing(youtubeModel: AppState.shared.model) {
            r.mergeContinuation(c)
            response = r
            comments.append(contentsOf: c.results)
        }
    }

    func post(text: String) async -> Bool {
        guard let token = response?.commentCreationToken else { return false }
        do {
            _ = try await CreateCommentResponse.sendThrowingRequest(youtubeModel: AppState.shared.model, data: [.params: token, .text: text])
            return true
        } catch {
            self.error = error.localizedDescription
            return false
        }
    }
}

struct CommentsSheet: View {
    let token: String?
    let count: String?
    @StateObject private var vm = CommentsViewModel()
    @EnvironmentObject var app: AppState
    @Environment(\.dismiss) private var dismiss
    @State private var newComment = ""

    var body: some View {
        NavigationStack {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    if vm.loading { LoadingView() }
                    if let e = vm.error { Text(e).foregroundStyle(.secondary).padding() }
                    if !vm.sortingModes.isEmpty {
                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack {
                                ForEach(vm.sortingModes, id: \.token) { mode in
                                    Button(mode.label) { Task { await vm.load(token: mode.token) } }
                                        .font(.subheadline.weight(.medium))
                                        .padding(.horizontal, 12).padding(.vertical, 6)
                                        .background(mode.isSelected ? Color.white : Color.white.opacity(0.12), in: Capsule())
                                        .foregroundStyle(mode.isSelected ? Color.black : Color.white)
                                }
                            }
                            .padding(.horizontal)
                        }
                        .padding(.bottom, 8)
                    }
                    ForEach(Array(vm.comments.enumerated()), id: \.offset) { i, c in
                        CommentRow(comment: c)
                            .task { await vm.loadMore(index: i) }
                    }
                }
            }
            .safeAreaInset(edge: .bottom) {
                if app.isLoggedIn, vm.creationToken != nil {
                    HStack {
                        TextField("Add a comment…", text: $newComment, axis: .vertical)
                            .lineLimit(1...4)
                            .padding(10)
                            .background(Color.white.opacity(0.1), in: RoundedRectangle(cornerRadius: 18))
                        Button {
                            let text = newComment
                            Task {
                                if await vm.post(text: text) {
                                    newComment = ""
                                    await vm.load(token: token)
                                }
                            }
                        } label: {
                            Image(systemName: "paperplane.fill")
                        }
                        .disabled(newComment.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }
                    .padding(10)
                    .background(.bar)
                }
            }
            .navigationTitle(Text("Comments") + Text(count.map { "  \($0)" } ?? "").foregroundColor(.secondary))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Close") { dismiss() } } }
        }
        .task { await vm.load(token: token) }
    }
}

struct CommentRow: View {
    let comment: YTComment
    @State private var replies: [YTComment] = []
    @State private var showReplies = false
    @State private var liked: Bool = false
    @EnvironmentObject var app: AppState

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .top, spacing: 10) {
                Avatar(url: comment.sender?.thumbnails.smallest, size: 32)
                VStack(alignment: .leading, spacing: 4) {
                    Text([comment.sender?.name ?? comment.sender?.handle, comment.timePosted].compactMap { $0 }.joined(separator: " · "))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Text(comment.text)
                        .font(.subheadline)
                        .textSelection(.enabled)
                    HStack(spacing: 16) {
                        Button {
                            guard app.isLoggedIn else { return }
                            Task {
                                try? await comment.commentAction(youtubeModel: AppState.shared.model, action: liked ? .removeLike : .like)
                                liked.toggle()
                            }
                        } label: {
                            Label(comment.likesCount ?? "", systemImage: (liked || comment.likeState == .liked) ? "hand.thumbsup.fill" : "hand.thumbsup")
                        }
                        if comment.isLikedByVideoCreator == true {
                            Image(systemName: "heart.fill").foregroundStyle(.pink)
                        }
                    }
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .padding(.top, 2)

                    if let n = comment.totalRepliesNumber, !n.isEmpty, comment.actionsParams[.repliesContinuation] != nil {
                        Button {
                            showReplies.toggle()
                            if showReplies && replies.isEmpty {
                                Task {
                                    if let r = try? await comment.fetchRepliesContinuation(youtubeModel: AppState.shared.model) {
                                        replies = r.results
                                    }
                                }
                            }
                        } label: {
                            Label(n, systemImage: showReplies ? "chevron.up" : "chevron.down")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(Color.accentColor)
                        }
                        .padding(.top, 4)
                    }
                    if showReplies {
                        ForEach(Array(replies.enumerated()), id: \.offset) { _, r in
                            CommentRow(comment: r)
                        }
                    }
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
        }
    }
}
