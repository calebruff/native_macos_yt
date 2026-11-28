import SwiftUI
import VelaCore

struct RootView: View {
    @Bindable var appState: AppState

    var body: some View {
        NavigationSplitView {
            sidebar
        } detail: {
            NavigationStack(path: $appState.navigationPath) {
                detailContent
                    .navigationDestination(for: WatchRoute.self) { route in
                        WatchView(appState: appState, route: route)
                    }
            }
        }
        .navigationSplitViewStyle(.balanced)
        .searchable(text: $appState.searchText, placement: .toolbar, prompt: "Поиск видео")
        .onSubmit(of: .search) {
            appState.submitSearch()
        }
        .onChange(of: appState.searchText) { _, newValue in
            if newValue.isEmpty && appState.submittedSearchQuery != nil {
                appState.submittedSearchQuery = nil
            }
        }
        .onChange(of: appState.navigationPath) { oldPath, newPath in
            if !oldPath.isEmpty && newPath.isEmpty {
                appState.playerEngine.stop()
            }
        }
        .toolbar {
            ToolbarItemGroup(placement: .automatic) {
                if let query = appState.submittedSearchQuery {
                    Button {
                        appState.clearSearch()
                    } label: {
                        Label("Сбросить поиск «\(query)»", systemImage: "xmark.circle")
                    }
                }

                Button {
                    Task { await appState.refreshActiveFeed() }
                } label: {
                    Label("Обновить", systemImage: "arrow.clockwise")
                }
                .help("Обновить (⌘R)")

                Menu {
                    if appState.auth.isAuthenticated {
                        Label("Аккаунт Google подключён", systemImage: "checkmark.circle.fill")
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
                    Label(
                        appState.auth.isAuthenticated ? "Аккаунт" : "Войти",
                        systemImage: appState.auth.isAuthenticated ? "person.crop.circle.fill" : "person.crop.circle"
                    )
                }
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

    private var sidebar: some View {
        List(selection: Binding(
            get: { appState.selectedDestination },
            set: { newValue in
                if let newValue {
                    appState.selectDestination(newValue)
                }
            }
        )) {
            Section {
                Label("Главная", systemImage: SidebarDestination.home.systemImage)
                    .tag(SidebarDestination.home)
                Label("Подписки", systemImage: SidebarDestination.subscriptions.systemImage)
                    .tag(SidebarDestination.subscriptions)
            }

            Section("Библиотека") {
                Label("История", systemImage: SidebarDestination.history.systemImage)
                    .tag(SidebarDestination.history)
                Label("Понравившиеся", systemImage: SidebarDestination.liked.systemImage)
                    .tag(SidebarDestination.liked)
                Label("Смотреть позже", systemImage: SidebarDestination.watchLater.systemImage)
                    .tag(SidebarDestination.watchLater)
            }

            if !appState.userPlaylists.isEmpty {
                Section("Плейлисты") {
                    ForEach(appState.userPlaylists) { playlist in
                        Label(playlist.title, systemImage: "list.bullet.rectangle")
                            .tag(SidebarDestination.playlist(playlist))
                    }
                }
            }
        }
        .listStyle(.sidebar)
        .navigationSplitViewColumnWidth(min: 205, ideal: 230, max: 270)
        .safeAreaInset(edge: .bottom) {
            sidebarFooter
        }
    }

    private var sidebarFooter: some View {
        HStack(spacing: 8) {
            Circle()
                .fill(appState.auth.isAuthenticated ? Color.green : Color.secondary.opacity(0.5))
                .frame(width: 8, height: 8)

            Text(appState.auth.isAuthenticated ? "Google подключён" : "Не выполнен вход")
                .font(.caption)
                .foregroundStyle(.secondary)

            Spacer()

            if !appState.auth.isAuthenticated {
                Button("Войти") {
                    appState.auth.isShowingLoginSheet = true
                }
                .buttonStyle(.borderless)
                .font(.caption.weight(.semibold))
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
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
