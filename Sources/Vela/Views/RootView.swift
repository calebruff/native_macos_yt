import AppKit
import CoreGraphics
import SwiftUI
import VelaCore
import VelaState

struct RootView: View {
    @Bindable var appState: AppState
    @FocusState private var isSearchFocused: Bool
    @State private var columnVisibility: NavigationSplitViewVisibility = .all
    @State private var isSearchHistoryPopoverVisible = false
    @State private var isHoveringSearchHistory = false

    private var isSidebarCollapsed: Bool {
        columnVisibility == .detailOnly
    }

    var body: some View {
        NavigationSplitView(columnVisibility: $columnVisibility) {
            sidebar
        } detail: {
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
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            .overlay(alignment: .topTrailing) {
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
                            isSearchHistoryPopoverVisible = false
                        },
                        onRemoveQuery: { query in
                            appState.removeSearchHistoryItem(query)
                        },
                        onClearAll: {
                            appState.clearSearchHistory()
                            isSearchHistoryPopoverVisible = false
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
            .toolbar {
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
        }
        .navigationSplitViewStyle(.balanced)
        .onChange(of: appState.searchFocusRequestID) { _, _ in
            if appState.isSearchExpanded {
                isSearchFocused = true
                if !appState.searchHistory.queries.isEmpty {
                    withAnimation(.easeOut(duration: 0.14)) {
                        isSearchHistoryPopoverVisible = true
                    }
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
                if !appState.searchHistory.queries.isEmpty {
                    withAnimation(.easeOut(duration: 0.14)) {
                        isSearchHistoryPopoverVisible = true
                    }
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
            if hadWatch && !hasWatch && !appState.playerEngine.isPictureInPictureActive {
                appState.playerEngine.stop()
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
                            guard !appState.searchHistory.queries.isEmpty else { return }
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
            .padding(.leading, 10)
            .padding(.trailing, 4)
            .padding(.vertical, 2)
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
    @MainActor
    static func makeImage(cgImage: CGImage?, fallbackName: String?, isAuthenticated: Bool) -> NSImage? {
        guard isAuthenticated else { return nil }

        let size = NSSize(width: 26, height: 26)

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
            return image
        }

        if let firstChar = fallbackName?.trimmingCharacters(in: .whitespacesAndNewlines).first {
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
            return image
        }

        return nil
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
                    isSelected: selectedDestination == destination,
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
