import AppKit
import CoreGraphics
import SwiftUI
import VelaCore
import VelaPlayback
import VelaState

struct RootView: View {
    @Bindable var appState: AppState
    @FocusState private var isSearchFocused: Bool
    @State private var columnVisibility: NavigationSplitViewVisibility = .all
    @State private var isSearchHistoryPopoverVisible = false
    @State private var isHoveringSearchHistory = false
    @State private var searchHistoryDismissTask: Task<Void, Never>?
    @State private var authSheetMode: GoogleAuthSheetMode = .signIn

    private var isSidebarCollapsed: Bool {
        columnVisibility == .detailOnly
    }

    var body: some View {
        NavigationSplitView(columnVisibility: $columnVisibility) {
            sidebar
        } detail: {
            detailShell {
                NavigationStack(path: $appState.navigationPath) {
                    detailContent
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .navigationDestination(for: DetailRoute.self) { route in
                            detailDestinationView(for: route)
                                .frame(maxWidth: .infinity, maxHeight: .infinity)
                        }
                }
            }
        }
        .navigationSplitViewStyle(.balanced)
        .onChange(of: appState.searchFocusRequestID) { _, _ in
            if appState.isSearchExpanded {
                isSearchFocused = true
                showSearchHistoryPopoverIfAvailable()
            }
        }
        .onChange(of: appState.isSearchExpanded) { _, expanded in
            if !expanded {
                isSearchFocused = false
                hideSearchHistoryPopover(animated: false)
            }
        }
        .onChange(of: isSearchFocused) { _, focused in
            if focused {
                showSearchHistoryPopoverIfAvailable()
            } else {
                scheduleSearchHistoryPopoverDismiss()
            }
        }
        .onChange(of: isHoveringSearchHistory) { _, hovering in
            if hovering {
                searchHistoryDismissTask?.cancel()
                searchHistoryDismissTask = nil
            } else if !isSearchFocused {
                hideSearchHistoryPopover()
            }
        }
        .onDisappear {
            searchHistoryDismissTask?.cancel()
            searchHistoryDismissTask = nil
        }
        .sheet(
            isPresented: Binding(
                get: { appState.auth.isShowingLoginSheet },
                set: { appState.auth.isShowingLoginSheet = $0 }
            ),
            onDismiss: {
                authSheetMode = .signIn
                Task { await appState.syncSessionCookiesIfNeeded() }
            }
        ) {
            GoogleSignInSheet(
                authManager: appState.auth,
                mode: authSheetMode
            ) {
                Task { await appState.onAuthenticated() }
            }
        }
        .sheet(isPresented: Binding(
            get: { appState.updater.isShowingSheet },
            set: { appState.updater.isShowingSheet = $0 }
        )) {
            UpdateSheetView(updater: appState.updater)
        }
        .task {
            await appState.bootstrap()
        }
    }

    @ViewBuilder
    private func detailDestinationView(for route: DetailRoute) -> some View {
        switch route {
        case .playlist(let playlist):
            let resolvedPlaylist = appState.userPlaylists.first(where: { $0.id == playlist.id }) ?? playlist
            LibraryFeedView(
                appState: appState,
                source: .playlist(resolvedPlaylist),
                title: resolvedPlaylist.title,
                requiresAuth: true
            )
        }
    }

    private func showSearchHistoryPopoverIfAvailable() {
        searchHistoryDismissTask?.cancel()
        searchHistoryDismissTask = nil
        guard !appState.searchHistory.queries.isEmpty else { return }
        withAnimation(.easeOut(duration: 0.14)) {
            isSearchHistoryPopoverVisible = true
        }
    }

    private func hideSearchHistoryPopover(animated: Bool = true) {
        searchHistoryDismissTask?.cancel()
        searchHistoryDismissTask = nil
        isHoveringSearchHistory = false
        if animated {
            withAnimation(.easeOut(duration: 0.14)) {
                isSearchHistoryPopoverVisible = false
            }
        } else {
            isSearchHistoryPopoverVisible = false
        }
    }

    private func scheduleSearchHistoryPopoverDismiss() {
        searchHistoryDismissTask?.cancel()
        searchHistoryDismissTask = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(160))
            guard !Task.isCancelled else { return }
            searchHistoryDismissTask = nil
            if !isSearchFocused && !isHoveringSearchHistory {
                hideSearchHistoryPopover()
            }
        }
    }

    @ViewBuilder
    private func detailShell<Content: View>(
        @ViewBuilder _ content: () -> Content
    ) -> some View {
        HStack(spacing: 0) {
            if isSidebarCollapsed {
                CompactSidebarRailView(
                    selectedDestination: appState.selectedDestination,
                    onSelect: { destination in
                        appState.handleSidebarDestinationActivated(destination)
                    }
                )
                Divider()
            }

            VStack(spacing: 0) {
                if !appState.openVideoTabs.isEmpty {
                    VideoTabStripView(appState: appState)
                    Divider()
                }

                ZStack {
                    let showingVideoTab = (appState.activeVideoTab != nil)
                    let shouldParkActivePlayerInBackground = appState.activePlayerTabID != nil
                        && appState.activeVideoTabID != appState.activePlayerTabID
                        && !appState.playerEngine.isPictureInPictureActive

                    if shouldParkActivePlayerInBackground, let embedEngine = appState.embedPlayerEngine {
                        VelaPlayerView(engine: embedEngine, isParkedInBackground: true)
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                            .opacity(0.001)
                            .allowsHitTesting(false)
                            .accessibilityHidden(true)
                    }

                    content()
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .opacity(showingVideoTab ? 0 : 1)
                        .allowsHitTesting(!showingVideoTab)
                        .accessibilityHidden(showingVideoTab)

                    if let activeTab = appState.activeVideoTab {
                        WatchView(appState: appState, tab: activeTab)
                            .id(activeTab.id)
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                            .background(Color(nsColor: .windowBackgroundColor))
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .navigationTitle(appState.currentScreenTitle)
        .overlay(alignment: .topTrailing) {
            searchHistoryOverlay
        }
        .toolbar {
            detailToolbarContent
        }
    }

    @ViewBuilder
    private var searchHistoryOverlay: some View {
        let filteredHistory = appState.searchHistory.filtered(by: appState.searchText)
        if appState.isSearchExpanded,
           isSearchHistoryPopoverVisible,
           !appState.searchHistory.queries.isEmpty,
           !filteredHistory.isEmpty {
            SearchHistoryPopoverView(
                queries: filteredHistory,
                onSelectQuery: { query in
                    appState.submitSearch(query: query)
                    isSearchFocused = false
                    hideSearchHistoryPopover(animated: false)
                },
                onRemoveQuery: { query in
                    appState.removeSearchHistoryItem(query)
                },
                onClearAll: {
                    appState.clearSearchHistory()
                    hideSearchHistoryPopover(animated: false)
                }
            )
            .padding(.top, 8)
            .padding(.trailing, 16)
            .onHover { hovering in
                isHoveringSearchHistory = hovering
            }
            .onDisappear {
                isHoveringSearchHistory = false
            }
            .transition(.opacity.combined(with: .move(edge: .top)))
        }
    }

    @ToolbarContentBuilder
    private var detailToolbarContent: some ToolbarContent {
        ToolbarItem(placement: .automatic) {
            YouTubeBrandBadge(
                isPremium: appState.auth.isAuthenticated && appState.accountInfo?.isPremium == true
            )
        }
        .sharedBackgroundVisibility(.hidden)

        ToolbarSpacer(.flexible)

        ToolbarItemGroup(placement: .primaryAction) {
            collapsibleSearchControl

            Button {
                Task { await appState.refreshActiveFeed() }
            } label: {
                Label("Обновить", systemImage: "arrow.clockwise")
                    .opacity(appState.isActiveFeedRefreshing ? 0.45 : 1.0)
            }
            .help("Обновить (⌘R)")
        }

        ToolbarItem(placement: .primaryAction) {
            accountMenu
        }
        .sharedBackgroundVisibility(.hidden)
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
                            showSearchHistoryPopoverIfAvailable()
                        }
                    )
                    .onSubmit {
                        appState.submitSearch()
                        isSearchFocused = false
                        hideSearchHistoryPopover(animated: false)
                    }
                    .onExitCommand {
                        isSearchFocused = false
                        hideSearchHistoryPopover(animated: false)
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
                    hideSearchHistoryPopover(animated: false)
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
            .padding(.leading, 10)
            .padding(.trailing, 4)
            .padding(.vertical, 2)
        } else {
            Button {
                withAnimation(.easeOut(duration: 0.16)) {
                    appState.activateSearch()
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
                    authSheetMode = .switchAccount
                    appState.auth.isShowingLoginSheet = true
                }
                Button("Выйти из аккаунта", role: .destructive) {
                    Task { await appState.signOut() }
                }
            } else {
                Button("Войти через Google…") {
                    authSheetMode = .signIn
                    appState.auth.isShowingLoginSheet = true
                }
            }
            Divider()
            Toggle(isOn: Binding(
                get: { appState.isAdBlockEnabled },
                set: { appState.setAdBlockEnabled($0) }
            )) {
                Label("Блокировка рекламы", systemImage: appState.isAdBlockEnabled ? "shield.fill" : "shield.slash")
            }
            if appState.isAdBlockUsingPremiumDefault {
                Text("Отключено по умолчанию (Premium)")
            }
            SettingsLink {
                Label("Настройки…", systemImage: "gearshape")
            }
            Divider()
            Button("Проверить обновления…") {
                appState.checkForUpdates()
            }
        } label: {
            accountMenuLabel
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .help(appState.accountInfo?.displayName ?? (appState.auth.isAuthenticated ? "Аккаунт" : "Войти в Google"))
    }

    @ViewBuilder
    private var accountMenuLabel: some View {
        if let avatarImage = ToolbarAvatarFactory.makeImage(
            cgImage: appState.accountAvatarImage,
            fallbackName: appState.accountInfo?.displayName,
            isAuthenticated: appState.auth.isAuthenticated
        ) {
            Image(nsImage: avatarImage)
                .renderingMode(.original)
        } else {
            Image(systemName: appState.auth.isAuthenticated ? "person.crop.circle.fill" : "person.crop.circle")
                .symbolRenderingMode(.monochrome)
                .foregroundStyle(.primary)
                .font(.system(size: 16))
        }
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

            if appState.auth.isAuthenticated && !appState.userPlaylists.isEmpty {
                Section {
                    if appState.isSidebarPlaylistsExpanded {
                        ForEach(appState.userPlaylists) { playlist in
                            sidebarRow(.playlist(playlist))
                        }
                    }
                } header: {
                    Button {
                        withAnimation(.easeInOut(duration: 0.16)) {
                            appState.isSidebarPlaylistsExpanded.toggle()
                        }
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: "chevron.right")
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(.secondary)
                                .rotationEffect(.degrees(appState.isSidebarPlaylistsExpanded ? 90 : 0))
                                .animation(.easeInOut(duration: 0.16), value: appState.isSidebarPlaylistsExpanded)

                            Text("Мои плейлисты")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.secondary)

                            Spacer()

                            Text("\(appState.userPlaylists.count)")
                                .font(.caption2.monospacedDigit())
                                .foregroundStyle(.tertiary)
                        }
                        .padding(.vertical, 2)
                        .padding(.trailing, 8)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }
        }
        .listStyle(.sidebar)
        .listItemTint(.fixed(.primary))
        .navigationSplitViewColumnWidth(min: 205, ideal: 230, max: 270)
    }

    private func sidebarRow(_ destination: SidebarDestination) -> some View {
        Label {
            Text(destination.title)
        } icon: {
            Image(systemName: destination.systemImage)
                .symbolRenderingMode(.monochrome)
                .foregroundStyle(.primary)
        }
        .listItemTint(.fixed(.primary))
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
                let resolvedPlaylist = appState.userPlaylists.first(where: { $0.id == playlist.id }) ?? playlist
                LibraryFeedView(
                    appState: appState,
                    source: .playlist(resolvedPlaylist),
                    title: resolvedPlaylist.title,
                    requiresAuth: true
                )
            }
        }
    }
}

private struct YouTubeBrandBadge: View {
    let isPremium: Bool

    var body: some View {
        HStack(spacing: 6) {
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
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .background(
            Capsule()
                .fill(Color.primary.opacity(0.08))
        )
        .overlay(
            Capsule()
                .strokeBorder(Color.primary.opacity(0.12), lineWidth: 0.75)
        )
        .fixedSize()
        .help(isPremium ? "Активна подписка YouTube Premium" : "YouTube")
    }
}

private enum ToolbarAvatarFactory {
    private struct CacheKey: Equatable {
        let imageID: ObjectIdentifier?
        let fallbackName: String?
        let isAuthenticated: Bool
    }

    @MainActor private static var cachedKey: CacheKey?
    @MainActor private static var cachedImage: NSImage?

    @MainActor
    static func makeImage(cgImage: CGImage?, fallbackName: String?, isAuthenticated: Bool) -> NSImage? {
        guard isAuthenticated else {
            cachedKey = nil
            cachedImage = nil
            return nil
        }

        let key = CacheKey(
            imageID: cgImage.map(ObjectIdentifier.init),
            fallbackName: fallbackName,
            isAuthenticated: isAuthenticated
        )
        if cachedKey == key, let cachedImage {
            return cachedImage
        }

        let size = NSSize(width: 26, height: 26)
        var result: NSImage?

        if let cgImage {
            let image = NSImage(size: size, flipped: false) { rect in
                guard let ctx = NSGraphicsContext.current?.cgContext else { return false }
                let insetRect = rect.insetBy(dx: 1, dy: 1)
                let clipPath = CGPath(ellipseIn: insetRect, transform: nil)
                ctx.saveGState()
                ctx.addPath(clipPath)
                ctx.clip()

                let imgW = CGFloat(cgImage.width)
                let imgH = CGFloat(cgImage.height)
                let scale = max(insetRect.width / max(1, imgW), insetRect.height / max(1, imgH))
                let drawW = imgW * scale
                let drawH = imgH * scale
                let drawRect = CGRect(
                    x: insetRect.midX - drawW * 0.5,
                    y: insetRect.midY - drawH * 0.5,
                    width: drawW,
                    height: drawH
                )
                ctx.draw(cgImage, in: drawRect)
                ctx.restoreGState()

                ctx.setStrokeColor(CGColor(gray: 0.5, alpha: 0.38))
                ctx.setLineWidth(0.75)
                ctx.strokeEllipse(in: insetRect)
                return true
            }
            image.isTemplate = false
            result = image
        } else if let firstChar = fallbackName?.trimmingCharacters(in: .whitespacesAndNewlines).first {
            let initial = String(firstChar).uppercased()
            let image = NSImage(size: size, flipped: false) { rect in
                guard let ctx = NSGraphicsContext.current?.cgContext else { return false }
                let insetRect = rect.insetBy(dx: 1, dy: 1)
                ctx.setFillColor(CGColor(red: 0.38, green: 0.42, blue: 0.48, alpha: 0.38))
                ctx.fillEllipse(in: insetRect)
                ctx.setStrokeColor(CGColor(gray: 0.5, alpha: 0.35))
                ctx.setLineWidth(0.75)
                ctx.strokeEllipse(in: insetRect)

                let attrs: [NSAttributedString.Key: Any] = [
                    .font: NSFont.systemFont(ofSize: 12, weight: .semibold),
                    .foregroundColor: NSColor.labelColor
                ]
                let str = NSAttributedString(string: initial, attributes: attrs)
                let strSize = str.size()
                let textPoint = NSPoint(
                    x: insetRect.midX - strSize.width * 0.5,
                    y: insetRect.midY - strSize.height * 0.5
                )
                str.draw(at: textPoint)
                return true
            }
            image.isTemplate = false
            result = image
        }

        cachedKey = key
        cachedImage = result
        return result
    }
}

private struct SearchHistoryPopoverView: View {
    let queries: [String]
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
                Button("Очистить") {
                    onClearAll()
                }
                .buttonStyle(.plain)
                .font(.caption)
                .foregroundStyle(.primary)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)

            Divider()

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

private struct CompactSidebarRailView: View {
    let selectedDestination: SidebarDestination
    let onSelect: (SidebarDestination) -> Void

    var body: some View {
        let destinations = SidebarDestination.compactSidebarDestinations
        let primaryDestinations = Array(destinations.prefix(2))
        let libraryDestinations = Array(destinations.dropFirst(2))

        VStack(spacing: 4) {
            ForEach(primaryDestinations) { destination in
                CompactSidebarRailButton(
                    destination: destination,
                    isSelected: selectedDestination == destination,
                    onSelect: { onSelect(destination) }
                )
            }

            Divider()
                .padding(.vertical, 6)
                .padding(.horizontal, 6)

            ForEach(libraryDestinations) { destination in
                CompactSidebarRailButton(
                    destination: destination,
                    isSelected: isDestinationSelected(destination),
                    onSelect: { onSelect(destination) }
                )
            }

            Spacer(minLength: 0)
        }
        .padding(.top, 8)
        .padding(.horizontal, 8)
        .frame(width: 56)
        .frame(maxHeight: .infinity)
        .background(
            Color(nsColor: .windowBackgroundColor)
                .ignoresSafeArea(.container, edges: .top)
        )
    }

    private func isDestinationSelected(_ destination: SidebarDestination) -> Bool {
        if selectedDestination == destination {
            return true
        }
        if case .playlists = destination, case .playlist = selectedDestination {
            return true
        }
        return false
    }
}

private struct CompactSidebarRailButton: View {
    let destination: SidebarDestination
    let isSelected: Bool
    let onSelect: () -> Void

    @State private var isHovered = false

    private var tooltipText: String {
        if let hint = destination.keyboardShortcutHint {
            return "\(destination.title) (\(hint))"
        }
        return destination.title
    }

    var body: some View {
        Button(action: onSelect) {
            Image(systemName: destination.systemImage)
                .symbolRenderingMode(.monochrome)
                .font(.system(size: 16.5, weight: isSelected ? .semibold : .regular))
                .foregroundStyle(.primary)
                .frame(width: 40, height: 34)
                .background(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(backgroundColor)
                )
                .contentShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        }
        .buttonStyle(.plain)
        .help(tooltipText)
        .accessibilityLabel(destination.title)
        .onHover { hovering in
            isHovered = hovering
        }
    }

    private var backgroundColor: Color {
        if isSelected {
            return Color.primary.opacity(0.14)
        }
        if isHovered {
            return Color.primary.opacity(0.07)
        }
        return .clear
    }
}

private struct VideoTabStripView: View {
    let appState: AppState
    @State private var isBrowseHovered = false

    var body: some View {
        let isBrowseSelected = (appState.activeVideoTabID == nil)

        HStack(spacing: 8) {
            Button {
                appState.selectBrowseTab()
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: appState.browseTabIcon)
                        .font(.system(size: 11.5, weight: isBrowseSelected ? .semibold : .regular))
                    Text(appState.browseTabTitle)
                        .font(.caption.weight(isBrowseSelected ? .semibold : .medium))
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
                .foregroundStyle(isBrowseSelected ? .primary : .secondary)
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .frame(maxWidth: 180)
                .background(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(browseBackgroundColor(isSelected: isBrowseSelected))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .strokeBorder(
                            isBrowseSelected ? Color.primary.opacity(0.14) : Color.clear,
                            lineWidth: 0.75
                        )
                )
            }
            .buttonStyle(.plain)
            .onHover { hovering in
                isBrowseHovered = hovering
            }
            .help("Вернуться к разделу «\(appState.browseTabTitle)»")

            Divider()
                .frame(height: 16)

            ScrollViewReader { proxy in
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        ForEach(appState.openVideoTabs) { tab in
                            VideoTabChipView(appState: appState, tab: tab)
                                .id(tab.id)
                        }
                    }
                    .padding(.vertical, 1)
                }
                .onChange(of: appState.activeVideoTabID) { _, newID in
                    guard let newID else { return }
                    withAnimation(.easeOut(duration: 0.16)) {
                        proxy.scrollTo(newID, anchor: .center)
                    }
                }
            }

            if appState.openVideoTabs.count >= 2 {
                Button {
                    appState.closeAllVideoTabs()
                } label: {
                    Text("Закрыть все")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                }
                .buttonStyle(.plain)
                .help("Закрыть все открытые вкладки видео")
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(Color(nsColor: .windowBackgroundColor))
    }

    private func browseBackgroundColor(isSelected: Bool) -> Color {
        if isSelected {
            return Color.primary.opacity(0.12)
        }
        if isBrowseHovered {
            return Color.primary.opacity(0.06)
        }
        return Color.clear
    }
}

private struct VideoTabChipView: View {
    let appState: AppState
    let tab: VideoTab

    @State private var isHovered = false

    var body: some View {
        let isSelected = (appState.activeVideoTabID == tab.id)
        let isLoaded = appState.isTabLoadedInPlayer(tab.id)
        let isPiP = appState.isTabInPictureInPicture(tab.id)
        let currentTime = appState.effectiveTime(for: tab)
        let duration = appState.effectiveDuration(for: tab)
        let progress = duration > 0 ? min(1.0, max(0.0, currentTime / duration)) : 0

        HStack(spacing: 6) {
            tabStatusIcon(isLoaded: isLoaded, isPiP: isPiP)
                .frame(width: 14, height: 14)

            Text(tab.video.title.isEmpty ? "Видео" : tab.video.title)
                .font(.caption.weight(isSelected ? .semibold : .regular))
                .foregroundStyle(isSelected ? .primary : .secondary)
                .lineLimit(1)
                .truncationMode(.tail)

            if currentTime >= 1 || duration > 0 {
                Text(VideoTab.formatTimestamp(currentTime))
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.tertiary)
            }

            Spacer(minLength: 0)

            Button {
                appState.closeVideoTab(tab.id)
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 9.5, weight: .bold))
                    .foregroundStyle(.secondary)
                    .frame(width: 16, height: 16)
                    .background(
                        Circle()
                            .fill(isHovered ? Color.primary.opacity(0.09) : Color.clear)
                    )
            }
            .buttonStyle(.plain)
            .opacity(isHovered || isSelected ? 1 : 0.55)
            .help(isSelected ? "Закрыть вкладку (⌘W)" : "Закрыть вкладку")
            .accessibilityLabel("Закрыть вкладку")
        }
        .padding(.leading, 9)
        .padding(.trailing, 6)
        .padding(.vertical, 5)
        .frame(minWidth: 110, maxWidth: 235, alignment: .leading)
        .overlay(alignment: .bottomLeading) {
            if progress > 0.01 {
                GeometryReader { proxy in
                    Rectangle()
                        .fill(Color.red.opacity(0.85))
                        .frame(width: proxy.size.width * progress, height: 2)
                }
                .frame(height: 2)
            }
        }
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(chipBackgroundColor(isSelected: isSelected))
        )
        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(
                    isSelected ? Color.primary.opacity(0.16) : Color.primary.opacity(0.07),
                    lineWidth: 0.75
                )
        )
        .contentShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        .accessibilityElement(children: .contain)
        .accessibilityLabel(tab.video.title.isEmpty ? "Вкладка видео" : tab.video.title)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .overlay {
            MiddleClickCaptureView {
                appState.closeVideoTab(tab.id)
            }
        }
        .onTapGesture {
            appState.selectVideoTab(tab.id)
        }
        .onHover { hovering in
            withAnimation(.easeOut(duration: 0.12)) {
                isHovered = hovering
            }
        }
        .help(tabTooltipText)
        .contextMenu {
            Button("Перейти к вкладке", systemImage: "play.rectangle") {
                appState.selectVideoTab(tab.id)
            }
            Button("Закрыть вкладку", systemImage: "xmark") {
                appState.closeVideoTab(tab.id)
            }
            if appState.openVideoTabs.count >= 2 {
                Divider()
                Button("Закрыть все вкладки", role: .destructive) {
                    appState.closeAllVideoTabs()
                }
            }
        }
    }

    @ViewBuilder
    private func tabStatusIcon(isLoaded: Bool, isPiP: Bool) -> some View {
        if isPiP {
            Image(systemName: "pip.fill")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(.primary)
        } else if isLoaded && (appState.playerEngine.state == .loading || appState.playerEngine.state == .buffering) {
            ProgressView()
                .controlSize(.mini)
        } else if isLoaded && appState.playerEngine.state == .playing {
            Image(systemName: "play.fill")
                .font(.system(size: 10.5, weight: .semibold))
                .foregroundStyle(Color.accentColor)
        } else if isLoaded {
            Image(systemName: "pause.fill")
                .font(.system(size: 10.5, weight: .semibold))
                .foregroundStyle(.primary)
        } else {
            Image(systemName: "play.rectangle")
                .font(.system(size: 11, weight: .regular))
                .foregroundStyle(.secondary)
        }
    }

    private func chipBackgroundColor(isSelected: Bool) -> Color {
        if isSelected {
            return Color.primary.opacity(0.12)
        }
        if isHovered {
            return Color.primary.opacity(0.06)
        }
        return Color.primary.opacity(0.03)
    }

    private var tabTooltipText: String {
        let base = tab.video.channelName.isEmpty
            ? tab.video.title
            : "\(tab.video.title) — \(tab.video.channelName)"
        if appState.isTabLoadedInPlayer(tab.id) {
            return "\(base) (активный плеер)"
        }
        return base
    }
}
