import CoreGraphics
import SwiftUI
import VelaCore

struct RootView: View {
    @Bindable var appState: AppState
    @FocusState private var isSearchFocused: Bool
    @State private var isSearchHistoryPopoverVisible = false
    @State private var isHoveringSearchHistory = false

    var body: some View {
        NavigationSplitView {
            sidebar
        } detail: {
            NavigationStack(path: $appState.navigationPath) {
                detailContent
                    .navigationDestination(for: DetailRoute.self) { route in
                        switch route {
                        case .watch(let watchRoute):
                            WatchView(appState: appState, route: watchRoute)
                        case .playlist(let playlist):
                            LibraryFeedView(
                                appState: appState,
                                source: .playlist(playlist),
                                title: playlist.title,
                                requiresAuth: true
                            )
                        }
                    }
            }
            .overlay(alignment: .topTrailing) {
                if appState.isSearchExpanded && isSearchHistoryPopoverVisible {
                    SearchHistoryPopoverView(
                        queries: appState.searchHistory.filtered(by: appState.searchText),
                        hasAnyHistory: !appState.searchHistory.queries.isEmpty,
                        onSelectQuery: { query in
                            appState.submitSearch(query: query)
                            isSearchFocused = false
                            isSearchHistoryPopoverVisible = false
                        },
                        onRemoveQuery: { query in
                            appState.removeSearchHistoryItem(query)
                        },
                        onClearAll: {
                            appState.clearSearchHistory()
                        }
                    )
                    .padding(.top, 8)
                    .padding(.trailing, 16)
                    .onHover { hovering in
                        isHoveringSearchHistory = hovering
                    }
                    .transition(.opacity.combined(with: .move(edge: .top)))
                }
            }
        }
        .navigationSplitViewStyle(.balanced)
        .toolbar(removing: .title)
        .onChange(of: appState.searchFocusRequestID) { _, _ in
            if appState.isSearchExpanded {
                isSearchFocused = true
                withAnimation(.easeOut(duration: 0.14)) {
                    isSearchHistoryPopoverVisible = true
                }
            }
        }
        .onChange(of: appState.isSearchExpanded) { _, expanded in
            if !expanded {
                isSearchFocused = false
                isSearchHistoryPopoverVisible = false
            }
        }
        .onChange(of: isSearchFocused) { _, focused in
            if focused {
                withAnimation(.easeOut(duration: 0.14)) {
                    isSearchHistoryPopoverVisible = true
                }
            } else {
                Task { @MainActor in
                    try? await Task.sleep(for: .milliseconds(160))
                    if !isSearchFocused && !isHoveringSearchHistory {
                        withAnimation(.easeOut(duration: 0.14)) {
                            isSearchHistoryPopoverVisible = false
                        }
                    }
                }
            }
        }
        .onChange(of: appState.navigationPath) { oldPath, newPath in
            let hadWatch = oldPath.contains {
                if case .watch = $0 { return true }
                return false
            }
            let hasWatch = newPath.contains {
                if case .watch = $0 { return true }
                return false
            }
            if hadWatch && !hasWatch {
                appState.playerEngine.stop()
            }
        }
        .toolbar {
            ToolbarItem(placement: .navigation) {
                HStack(spacing: 10) {
                    Text(appState.currentScreenTitle)
                        .font(.headline)
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .frame(maxWidth: 380, alignment: .leading)

                    YouTubeBrandBadge(
                        isPremium: appState.auth.isAuthenticated && appState.accountInfo?.isPremium == true
                    )
                    .fixedSize()
                }
            }

            ToolbarItemGroup(placement: .automatic) {
                if let query = appState.submittedSearchQuery {
                    Button {
                        appState.clearSearch()
                    } label: {
                        Label("Сбросить поиск «\(query)»", systemImage: "xmark.circle")
                    }
                    .help("Сбросить результаты поиска")
                }

                collapsibleSearchControl

                Button {
                    Task { await appState.refreshActiveFeed() }
                } label: {
                    Label("Обновить", systemImage: "arrow.clockwise")
                }
                .help("Обновить (⌘R)")

                accountMenu
            }
        }
        .sheet(isPresented: Binding(
            get: { appState.auth.isShowingLoginSheet },
            set: { appState.auth.isShowingLoginSheet = $0 }
        )) {
            GoogleSignInSheet(authManager: appState.auth) {
                Task { await appState.onAuthenticated() }
            }
        }
        .task {
            await appState.bootstrap()
        }
    }

    @ViewBuilder
    private var collapsibleSearchControl: some View {
        if appState.isSearchExpanded {
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass")
                    .font(.caption)
                    .foregroundStyle(.secondary)

                TextField("Поиск видео…", text: $appState.searchText)
                    .textFieldStyle(.plain)
                    .font(.subheadline)
                    .frame(width: 200)
                    .focused($isSearchFocused)
                    .simultaneousGesture(
                        TapGesture().onEnded {
                            withAnimation(.easeOut(duration: 0.14)) {
                                isSearchHistoryPopoverVisible = true
                            }
                        }
                    )
                    .onSubmit {
                        appState.submitSearch()
                        isSearchFocused = false
                        isSearchHistoryPopoverVisible = false
                    }
                    .onExitCommand {
                        isSearchFocused = false
                        isSearchHistoryPopoverVisible = false
                        appState.collapseSearch()
                    }

                if !appState.searchText.isEmpty {
                    Button {
                        appState.clearSearch()
                        isSearchFocused = true
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                    .help("Очистить запрос")
                }

                Button {
                    isSearchFocused = false
                    isSearchHistoryPopoverVisible = false
                    appState.collapseSearch()
                } label: {
                    Image(systemName: "xmark")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .help("Свернуть поиск (Esc)")
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .background(
                Capsule()
                    .fill(Color.secondary.opacity(0.14))
            )
            .overlay(
                Capsule()
                    .strokeBorder(Color.primary.opacity(isSearchFocused ? 0.25 : 0.1), lineWidth: 1)
            )
        } else {
            Button {
                withAnimation(.easeOut(duration: 0.16)) {
                    appState.expandSearch()
                }
            } label: {
                Label("Поиск", systemImage: "magnifyingglass")
            }
            .help("Поиск видео (⌘F)")
        }
    }

    private var accountMenu: some View {
        Menu {
            if appState.auth.isAuthenticated {
                if let displayName = appState.accountInfo?.displayName, !displayName.isEmpty {
                    Label(displayName, systemImage: "person.crop.circle.fill")
                }
                if let handle = appState.accountInfo?.handle, !handle.isEmpty {
                    Text(handle)
                }
                if appState.accountInfo?.isPremium == true {
                    Label("YouTube Premium активен", systemImage: "checkmark.seal.fill")
                } else {
                    Label("Аккаунт Google подключён", systemImage: "checkmark.circle.fill")
                }
                Divider()
                Button("Сменить аккаунт…") {
                    appState.auth.isShowingLoginSheet = true
                }
                Button("Выйти из аккаунта", role: .destructive) {
                    Task { await appState.signOut() }
                }
            } else {
                Button("Войти через Google…") {
                    appState.auth.isShowingLoginSheet = true
                }
            }
        } label: {
            ToolbarAccountAvatarView(
                url: appState.accountInfo?.avatarURL,
                fallbackName: appState.accountInfo?.displayName,
                isAuthenticated: appState.auth.isAuthenticated
            )
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .help(appState.accountInfo?.displayName ?? (appState.auth.isAuthenticated ? "Аккаунт" : "Войти в Google"))
    }

    private var sidebar: some View {
        List(selection: Binding(
            get: { appState.selectedDestination },
            set: { newValue in
                if let newValue, newValue != appState.selectedDestination {
                    appState.handleSidebarDestinationActivated(newValue)
                }
            }
        )) {
            Section {
                sidebarRow(.home)
                sidebarRow(.subscriptions)
            }

            Section("Библиотека") {
                sidebarRow(.history)
                sidebarRow(.liked)
                sidebarRow(.watchLater)
                sidebarRow(.playlists)
            }

            if !appState.userPlaylists.isEmpty {
                Section("Мои плейлисты") {
                    ForEach(appState.userPlaylists) { playlist in
                        sidebarRow(.playlist(playlist))
                    }
                }
            }
        }
        .listStyle(.sidebar)
        .navigationSplitViewColumnWidth(min: 205, ideal: 230, max: 270)
    }

    private func sidebarRow(_ destination: SidebarDestination) -> some View {
        Label(destination.title, systemImage: destination.systemImage)
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
            .simultaneousGesture(
                TapGesture().onEnded {
                    appState.handleSidebarDestinationActivated(destination)
                }
            )
            .tag(destination)
    }

    @ViewBuilder
    private var detailContent: some View {
        if let query = appState.submittedSearchQuery, !query.isEmpty {
            LibraryFeedView(
                appState: appState,
                source: .search(query),
                title: "Поиск: \(query)",
                requiresAuth: false
            )
        } else {
            switch appState.selectedDestination {
            case .home:
                HomeView(appState: appState)
            case .subscriptions:
                SubscriptionsView(appState: appState)
            case .history:
                LibraryFeedView(
                    appState: appState,
                    source: .history,
                    title: "История просмотров",
                    requiresAuth: true
                )
            case .liked:
                LibraryFeedView(
                    appState: appState,
                    source: .liked,
                    title: "Понравившиеся видео",
                    requiresAuth: true
                )
            case .watchLater:
                LibraryFeedView(
                    appState: appState,
                    source: .watchLater,
                    title: "Смотреть позже",
                    requiresAuth: true
                )
            case .playlists:
                PlaylistsView(appState: appState)
            case .playlist(let playlist):
                LibraryFeedView(
                    appState: appState,
                    source: .playlist(playlist),
                    title: playlist.title,
                    requiresAuth: true
                )
            }
        }
    }
}

private struct YouTubeBrandBadge: View {
    let isPremium: Bool

    var body: some View {
        HStack(spacing: 5) {
            ZStack {
                RoundedRectangle(cornerRadius: 4.5, style: .continuous)
                    .fill(Color.red)
                    .frame(width: 22, height: 15)
                Image(systemName: "play.fill")
                    .font(.system(size: 8.5, weight: .bold))
                    .foregroundStyle(.white)
            }

            Text(isPremium ? "Premium" : "YouTube")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(.primary)
        }
        .help(isPremium ? "Активна подписка YouTube Premium" : "YouTube")
    }
}

private struct ToolbarAccountAvatarView: View {
    let url: URL?
    let fallbackName: String?
    let isAuthenticated: Bool

    @Environment(\.displayScale) private var displayScale
    @State private var cgImage: CGImage?

    var body: some View {
        Group {
            if isAuthenticated, let cgImage {
                Image(decorative: cgImage, scale: displayScale)
                    .renderingMode(.original)
                    .resizable()
                    .aspectRatio(contentMode: .fill)
                    .frame(width: 24, height: 24)
                    .clipShape(Circle())
                    .overlay(
                        Circle()
                            .strokeBorder(Color.primary.opacity(0.18), lineWidth: 0.75)
                    )
            } else if isAuthenticated, let fallbackName, let first = fallbackName.first {
                ZStack {
                    Circle()
                        .fill(Color.accentColor.opacity(0.2))
                    Text(String(first).uppercased())
                        .font(.system(size: 11, weight: .semibold, design: .rounded))
                        .foregroundStyle(.primary)
                }
                .frame(width: 24, height: 24)
            } else {
                Image(systemName: isAuthenticated ? "person.crop.circle.fill" : "person.crop.circle")
                    .font(.system(size: 16))
            }
        }
        .task(id: url) {
            cgImage = nil
            guard isAuthenticated, let url else { return }
            let targetPixels = max(64, Int(24 * max(1.0, displayScale) * 2))
            let loaded = await ThumbnailPipeline.shared.image(for: url, maxPixelSize: targetPixels)
            if !Task.isCancelled {
                cgImage = loaded
            }
        }
    }
}

private struct SearchHistoryPopoverView: View {
    let queries: [String]
    let hasAnyHistory: Bool
    let onSelectQuery: (String) -> Void
    let onRemoveQuery: (String) -> Void
    let onClearAll: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("История поиска")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                Spacer()
                if hasAnyHistory {
                    Button("Очистить") {
                        onClearAll()
                    }
                    .buttonStyle(.plain)
                    .font(.caption)
                    .foregroundStyle(.tint)
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)

            Divider()

            if queries.isEmpty {
                Text(hasAnyHistory ? "Нет совпадений в истории" : "Последние 10 запросов появятся здесь")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 14)
                    .frame(maxWidth: .infinity, alignment: .leading)
            } else {
                ScrollView {
                    VStack(spacing: 2) {
                        ForEach(queries, id: \.self) { query in
                            SearchHistoryRowView(
                                query: query,
                                onSelect: { onSelectQuery(query) },
                                onRemove: { onRemoveQuery(query) }
                            )
                        }
                    }
                    .padding(6)
                }
                .frame(maxHeight: 320)
            }
        }
        .frame(width: 310)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(Color(nsColor: .windowBackgroundColor))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.16), lineWidth: 1)
        )
        .shadow(color: .black.opacity(0.28), radius: 18, y: 6)
    }
}

private struct SearchHistoryRowView: View {
    let query: String
    let onSelect: () -> Void
    let onRemove: () -> Void

    @State private var isHovered = false

    var body: some View {
        HStack(spacing: 8) {
            Button(action: onSelect) {
                HStack(spacing: 8) {
                    Image(systemName: "clock.arrow.circlepath")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Text(query)
                        .font(.subheadline)
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    Spacer()
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if isHovered {
                Button(action: onRemove) {
                    Image(systemName: "xmark")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .padding(4)
                }
                .buttonStyle(.plain)
                .help("Удалить из истории")
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(isHovered ? Color.primary.opacity(0.08) : Color.clear)
        )
        .onHover { hovering in
            isHovered = hovering
        }
    }
}
