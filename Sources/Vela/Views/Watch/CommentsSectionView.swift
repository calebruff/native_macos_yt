import SwiftUI
import VelaCore
import VelaState

struct CommentsSectionView: View {
    let store: WatchStore
    let client: any InnerTubeService
    let commentsCountText: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 8) {
                Text("Комментарии")
                    .font(.title3.weight(.semibold))
                if let count = commentsCountText, !count.isEmpty {
                    Text(count)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
                Spacer()
            }

            if store.isLoadingComments && store.comments.isEmpty {
                HStack(spacing: 10) {
                    ProgressView()
                        .controlSize(.small)
                    Text("Загрузка комментариев…")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
                .padding(.vertical, 12)
            } else if let error = store.commentsError, store.comments.isEmpty {
                VStack(alignment: .leading, spacing: 8) {
                    Text(error)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                    Button("Повторить") {
                        Task { await store.loadInitialCommentsIfNeeded(using: client) }
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
            } else if store.comments.isEmpty {
                Text("Комментариев пока нет или они отключены.")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .padding(.vertical, 8)
            } else {
                LazyVStack(alignment: .leading, spacing: 18) {
                    ForEach(store.comments) { comment in
                        commentThreadRow(comment)
                    }
                }

                if store.commentsContinuation != nil {
                    HStack {
                        Spacer()
                        Button {
                            Task { await store.loadMoreComments(using: client) }
                        } label: {
                            if store.isLoadingMoreComments {
                                ProgressView()
                                    .controlSize(.small)
                                    .padding(.horizontal, 12)
                            } else {
                                Text("Загрузить ещё")
                            }
                        }
                        .buttonStyle(.bordered)
                        .disabled(store.isLoadingMoreComments)
                        Spacer()
                    }
                    .padding(.top, 6)
                }
            }
        }
        .onAppear {
            Task {
                await store.loadInitialCommentsIfNeeded(using: client)
            }
        }
    }

    @ViewBuilder
    private func commentThreadRow(_ comment: CommentItem) -> some View {
        CommentBodyRow(
            comment: comment,
            avatarSize: 34,
            repliesFooter: {
                if comment.repliesContinuation != nil {
                    let isExpanded = store.expandedReplies[comment.id] != nil
                    let isLoading = store.loadingRepliesFor.contains(comment.id)
                    Button {
                        Task {
                            await store.toggleReplies(for: comment, using: client)
                        }
                    } label: {
                        HStack(spacing: 4) {
                            if isLoading {
                                ProgressView().controlSize(.mini)
                            } else {
                                Image(systemName: isExpanded ? "chevron.up" : "chevron.down")
                            }
                            Text(replyLabel(for: comment, isExpanded: isExpanded))
                        }
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.tint)
                    }
                    .buttonStyle(.plain)
                }
            },
            nestedReplies: {
                if let replies = store.expandedReplies[comment.id], !replies.isEmpty {
                    VStack(alignment: .leading, spacing: 12) {
                        ForEach(replies) { reply in
                            CommentBodyRow(comment: reply, avatarSize: 26)
                        }
                    }
                    .padding(.top, 8)
                }
            }
        )
    }

    private func replyLabel(for comment: CommentItem, isExpanded: Bool) -> String {
        if isExpanded {
            return "Скрыть ответы"
        }
        if let count = comment.replyCountText, !count.isEmpty {
            return "Ответы (\(count))"
        }
        return "Показать ответы"
    }
}

private struct CommentBodyRow<RepliesFooter: View, NestedReplies: View>: View {
    let comment: CommentItem
    let avatarSize: CGFloat
    @ViewBuilder let repliesFooter: () -> RepliesFooter
    @ViewBuilder let nestedReplies: () -> NestedReplies

    init(
        comment: CommentItem,
        avatarSize: CGFloat,
        @ViewBuilder repliesFooter: @escaping () -> RepliesFooter = { EmptyView() },
        @ViewBuilder nestedReplies: @escaping () -> NestedReplies = { EmptyView() }
    ) {
        self.comment = comment
        self.avatarSize = avatarSize
        self.repliesFooter = repliesFooter
        self.nestedReplies = nestedReplies
    }

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            AvatarImageView(
                url: comment.authorAvatarURL,
                fallbackText: comment.authorName,
                size: avatarSize
            )

            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 6) {
                    Text(comment.authorName)
                        .font(.subheadline.weight(.semibold))
                        .padding(.horizontal, comment.authorIsCreator ? 7 : 0)
                        .padding(.vertical, comment.authorIsCreator ? 2 : 0)
                        .background {
                            if comment.authorIsCreator {
                                Capsule().fill(Color.accentColor.opacity(0.18))
                            }
                        }

                    if !comment.publishedText.isEmpty {
                        Text(comment.publishedText)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }

                Text(comment.contentText)
                    .font(.subheadline)
                    .lineSpacing(2)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)

                HStack(spacing: 14) {
                    if let likes = comment.likeCountText {
                        Label(likes, systemImage: "hand.thumbsup")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    repliesFooter()
                }
                .padding(.top, 2)

                nestedReplies()
            }
        }
    }
}
