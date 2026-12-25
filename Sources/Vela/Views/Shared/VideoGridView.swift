import SwiftUI
import VelaCore
import VelaState

struct FeedTaskKey: Equatable {
    let source: FeedSource
    let isAuthenticated: Bool
    let generation: UInt64
    let isBootstrapping: Bool
}

struct VideoGridView: View {
    let store: FeedStore
    let client: any InnerTubeService
    var emptyTitle: String = "Видео не найдены"
    var emptyDescription: String = "Попробуйте обновить ленту или выбрать другой раздел."
    var emptySystemImage: String = "film.stack"
    var isExternallyLoading: Bool = false
    var openTabVideoIDs: Set<String> = []
    var savedToWatchLaterVideoIDs: Set<String> = []
    var watchLaterError: String? = nil
    var onDismissWatchLaterError: (() -> Void)? = nil
    let onSelectVideo: (VideoItem) -> Void
    let onOpenChannel: (ChannelSummary) -> Void
    let onWatchLater: (VideoItem) -> Void
    var onOpenInBackgroundTab: ((VideoItem) -> Void)? = nil

    private let columns = [
        GridItem(.adaptive(minimum: 275, maximum: 360), spacing: 18, alignment: .top)
    ]

    var body: some View {
        ScrollView {
            if (isExternallyLoading || store.isLoading || store.isLoadingMore) && store.items.isEmpty {
                skeletonGrid
            } else if let error = store.errorMessage, store.items.isEmpty {
                VStack(spacing: 14) {
                    ContentUnavailableView(
                        "Не удалось загрузить",
                        systemImage: "wifi.exclamationmark",
                        description: Text(error)
                    )
                    Button("Повторить") {
                        Task { await store.refresh(using: client, force: true) }
                    }
                    .buttonStyle(.bordered)
                    .tint(.primary)
                }
                .frame(maxWidth: .infinity, minHeight: 360)
                .padding()
            } else if store.items.isEmpty {
                VStack(spacing: 14) {
                    ContentUnavailableView(
                        emptyTitle,
                        systemImage: emptySystemImage,
                        description: Text(emptyDescription)
                    )
                    if let error = store.paginationErrorMessage {
                        Text(error).font(.caption).foregroundStyle(.secondary)
                    }
                    if store.continuation != nil {
                        Button(store.paginationErrorMessage == nil ? "Загрузить ещё" : "Повторить") {
                            Task { await store.loadMore(using: client) }
                        }
                        .buttonStyle(.bordered)
                        .tint(.primary)
                    }
                }
                .frame(maxWidth: .infinity, minHeight: 360)
                .padding()
            } else {
                if let watchLaterError {
                    HStack(spacing: 10) {
                        Image(systemName: "exclamationmark.triangle")
                            .foregroundStyle(.secondary)
                        Text(watchLaterError)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                        Spacer()
                        if let onDismissWatchLaterError {
                            Button {
                                onDismissWatchLaterError()
                            } label: {
                                Image(systemName: "xmark")
                                    .font(.caption2.weight(.semibold))
                                    .foregroundStyle(.secondary)
                            }
                            .buttonStyle(.plain)
                            .help("Скрыть")
                            .accessibilityLabel("Скрыть ошибку «Смотреть позже»")
                        }
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .background(
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .fill(Color.secondary.opacity(0.10))
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .strokeBorder(Color.primary.opacity(0.10), lineWidth: 1)
                    )
                    .padding(.horizontal, 20)
                    .padding(.top, 14)
                }

                if let refreshError = store.refreshErrorMessage {
                    HStack(spacing: 10) {
                        Image(systemName: "exclamationmark.triangle")
                            .foregroundStyle(.secondary)
                        Text(refreshError)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                        Spacer()
                        Button("Повторить") {
                            Task { await store.refresh(using: client, force: true) }
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .tint(.primary)
                        Button {
                            store.dismissRefreshError()
                        } label: {
                            Image(systemName: "xmark")
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(.secondary)
                        }
                        .buttonStyle(.plain)
                        .help("Скрыть")
                        .accessibilityLabel("Скрыть ошибку")
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .background(
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .fill(Color.secondary.opacity(0.10))
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .strokeBorder(Color.primary.opacity(0.10), lineWidth: 1)
                    )
                    .padding(.horizontal, 20)
                    .padding(.top, 14)
                }

                LazyVGrid(columns: columns, spacing: 24) {
                    ForEach(store.items) { video in
                        VideoCardView(
                            video: video,
                            isOpenInTab: openTabVideoIDs.contains(video.id),
                            isSavedToWatchLater: savedToWatchLaterVideoIDs.contains(video.id),
                            onSelect: { onSelectVideo(video) },
                            onOpenChannel: onOpenChannel,
                            onWatchLater: { onWatchLater(video) },
                            onOpenInBackgroundTab: onOpenInBackgroundTab.map { handler in { handler(video) } }
                        )
                        .onAppear {
                            Task {
                                await store.loadMoreIfNeeded(currentItem: video, using: client)
                            }
                        }
                    }
                }
                .padding(20)

                if store.isLoadingMore {
                    ProgressView()
                        .controlSize(.small)
                        .padding(.bottom, 24)
                } else if store.continuation != nil {
                    if let error = store.paginationErrorMessage {
                        Text(error).font(.caption).foregroundStyle(.secondary)
                    }
                    Button(store.paginationErrorMessage == nil ? "Загрузить ещё" : "Повторить") {
                        Task { await store.loadMore(using: client) }
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .padding(.bottom, 24)
                }
            }
        }
        .id(store.source)
        .scrollIndicators(.automatic)
    }

    private var skeletonGrid: some View {
        LazyVGrid(columns: columns, spacing: 24) {
            ForEach(0..<12, id: \.self) { _ in
                VStack(alignment: .leading, spacing: 10) {
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .fill(Color.secondary.opacity(0.14))
                        .aspectRatio(16.0 / 9.0, contentMode: .fit)

                    HStack(alignment: .top, spacing: 10) {
                        Circle()
                            .fill(Color.secondary.opacity(0.16))
                            .frame(width: 32, height: 32)
                        VStack(alignment: .leading, spacing: 6) {
                            RoundedRectangle(cornerRadius: 4)
                                .fill(Color.secondary.opacity(0.16))
                                .frame(height: 13)
                            RoundedRectangle(cornerRadius: 4)
                                .fill(Color.secondary.opacity(0.12))
                                .frame(width: 140, height: 11)
                        }
                    }
                }
            }
        }
        .padding(20)
        .redacted(reason: .placeholder)
    }
}
