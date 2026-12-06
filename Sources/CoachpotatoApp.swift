import SwiftUI
import UIKit

let brandBlue = Color(red: 0.0, green: 115.0 / 255.0, blue: 155.0 / 255.0) // #00739B

// Keep iOS interactive edge-swipe back gesture active when navigation bars are hidden
extension UINavigationController: UIGestureRecognizerDelegate {
    override open func viewDidLoad() {
        super.viewDidLoad()
        interactivePopGestureRecognizer?.delegate = self
    }

    public func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        viewControllers.count > 1
    }
}

func dismissKeyboard() {
    UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
}

enum AppRoute: Hashable {
    case detail(MediaTitle)
    case posterSearch(String)
    case aggregateSearch(String)
    case history
    case downloads
    case sources
    case ruleRepository
}

@MainActor
final class DirectPlayCoordinator: ObservableObject {
    @Published var loadingItem: MediaTitle?
    @Published var statusText: String = ""
    @Published var errorToast: String?
    @Published var activePlayer: PlayerLaunch?
    @Published var pendingChangeSourceQuery: String?

    private var searchTask: Task<Void, Never>?
    private var toastTask: Task<Void, Never>?
    private var runId: Int = 0

    func cancel() {
        runId &+= 1
        searchTask?.cancel()
        searchTask = nil
        withAnimation(.easeIn(duration: 0.16)) {
            loadingItem = nil
            statusText = ""
        }
    }

    func showToast(_ message: String) {
        toastTask?.cancel()
        withAnimation(.easeOut(duration: 0.18)) {
            errorToast = message
        }
        toastTask = Task {
            try? await Task.sleep(nanoseconds: 2_500_000_000)
            if !Task.isCancelled {
                await MainActor.run {
                    withAnimation(.easeIn(duration: 0.18)) {
                        self.errorToast = nil
                    }
                }
            }
        }
    }

    func startDirectPlay(for item: MediaTitle, library: LibraryStore) {
        dismissKeyboard()
        // If watch history already has a valid source for this title, resume directly
        let wk = TextFormat.titleKey(item.name)
        if let rec = library.history.first(where: { TextFormat.titleKey($0.title.name) == wk }),
           let src = library.findSource(api: rec.title.sourceApi, name: rec.title.sourceName) {
            var target = rec.title
            if target.cover.isEmpty { target.cover = item.cover }
            if target.summary.isEmpty { target.summary = item.summary }
            if target.countries.isEmpty { target.countries = item.countries }
            if target.actors.isEmpty { target.actors = item.actors }
            if target.note.isEmpty { target.note = item.note }
            activePlayer = PlayerLaunch(
                title: target,
                source: src,
                initialLines: [],
                initialLineIndex: 0,
                initialEpisodeIndex: 0,
                startSeconds: rec.seconds,
                isOffline: false,
                resumeEpisodeName: rec.episodeName,
                resumeLineName: rec.lineName,
                catalogItem: item
            )
            return
        }

        let enabled = library.sources.filter(\.enabled)
        guard !enabled.isEmpty else {
            showToast("暂无已启用的播放源，请在「我的 → 源管理」启用")
            return
        }

        runId &+= 1
        let myRunId = runId
        searchTask?.cancel()
        let stopGoal = library.searchStopCount // 0 = unlimited
        let goalLabel = stopGoal > 0 ? "/\(stopGoal)" : ""
        withAnimation(.easeOut(duration: 0.18)) {
            loadingItem = item
            statusText = "正在加载资源… (0\(goalLabel))"
        }

        struct VerifiedCandidate {
            let title: MediaTitle
            let source: VideoSource
            let lines: [MediaLine]
            let bps: Double
        }

        searchTask = Task {
            let keyword = item.name
            let targetKey = TextFormat.titleKey(keyword)
            var candidates: [VerifiedCandidate] = []
            let maxConcurrent = 4
            var nextIdx = 0

            await withTaskGroup(of: VerifiedCandidate?.self) { group in
                func enqueueNext() {
                    guard nextIdx < enabled.count else { return }
                    let src = enabled[nextIdx]
                    nextIdx += 1
                    group.addTask {
                        if Task.isCancelled { return nil }
                        do {
                            let found = try await CatalogService.shared.search(source: src, keyword: keyword)
                            if Task.isCancelled || found.isEmpty { return nil }
                            let picked = found.first(where: { TextFormat.titleKey($0.name) == targetKey }) ?? found[0]
                            let lines = try await CatalogService.shared.fetchLines(source: src, item: picked)
                            if Task.isCancelled { return nil }
                            guard let firstEp = lines.first?.episodes.first else { return nil }
                            let bps = (try? await CatalogService.shared.probeSpeed(mediaUrl: firstEp.url)) ?? 0
                            if Task.isCancelled { return nil }
                            var merged = picked
                            if merged.cover.isEmpty { merged.cover = item.cover }
                            if merged.summary.isEmpty { merged.summary = item.summary }
                            if merged.countries.isEmpty { merged.countries = item.countries }
                            if merged.actors.isEmpty { merged.actors = item.actors }
                            if merged.note.isEmpty { merged.note = item.note }
                            return VerifiedCandidate(title: merged, source: src, lines: lines, bps: bps)
                        } catch {
                            return nil
                        }
                    }
                }

                for _ in 0..<min(maxConcurrent, enabled.count) {
                    enqueueNext()
                }

                while let result = await group.next() {
                    if Task.isCancelled { break }
                    let stillMine = await MainActor.run { self.runId == myRunId }
                    if !stillMine {
                        group.cancelAll()
                        break
                    }
                    if let cand = result {
                        candidates.append(cand)
                        let count = candidates.count
                        await MainActor.run {
                            if self.runId == myRunId {
                                self.statusText = "正在加载资源… (已找到 \(count)\(goalLabel) 个可用源)"
                            }
                        }
                        if stopGoal > 0 && count >= stopGoal {
                            group.cancelAll()
                            break
                        }
                    }
                    enqueueNext()
                }
            }

            await MainActor.run {
                guard self.runId == myRunId else { return }
                self.searchTask = nil
                withAnimation(.easeIn(duration: 0.16)) {
                    self.loadingItem = nil
                    self.statusText = ""
                }
                if let best = candidates.max(by: { $0.bps < $1.bps }) {
                    self.activePlayer = PlayerLaunch(
                        title: best.title,
                        source: best.source,
                        initialLines: best.lines,
                        initialLineIndex: 0,
                        initialEpisodeIndex: 0,
                        startSeconds: 0,
                        isOffline: false,
                        catalogItem: item
                    )
                } else {
                    self.showToast("暂未找到「\(item.name)」的可用播放源")
                }
            }
        }
    }
}

@main
struct CoachpotatoApp: App {
    @StateObject private var library = LibraryStore()
    @StateObject private var directPlay = DirectPlayCoordinator()

    var body: some Scene {
        WindowGroup {
            RootTabView()
                .environmentObject(library)
                .environmentObject(directPlay)
                .tint(brandBlue)
                .preferredColorScheme(.light)
        }
    }
}

struct RootTabView: View {
    @EnvironmentObject var library: LibraryStore
    @EnvironmentObject var directPlay: DirectPlayCoordinator
    @Environment(\.scenePhase) private var scenePhase
    @State private var selectedTab = 0
    @State private var homeResetToken = UUID()
    @State private var favResetToken = UUID()
    @State private var profileResetToken = UUID()
    @State private var lastAutoSync: Date = .distantPast

    var body: some View {
        ZStack {
            VStack(spacing: 0) {
                ZStack {
                    HomeTabView(resetToken: homeResetToken, isActiveTab: selectedTab == 0)
                        .opacity(selectedTab == 0 ? 1 : 0)
                        .allowsHitTesting(selectedTab == 0)

                    FavoritesTabView(resetToken: favResetToken, isActiveTab: selectedTab == 1)
                        .opacity(selectedTab == 1 ? 1 : 0)
                        .allowsHitTesting(selectedTab == 1)

                    ProfileTabView(resetToken: profileResetToken)
                        .opacity(selectedTab == 2 ? 1 : 0)
                        .allowsHitTesting(selectedTab == 2)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)

                AndroidBottomNavBar(selectedTab: selectedTab) { tapped in
                    dismissKeyboard()
                    if selectedTab == tapped {
                        // Tapping active tab resets its navigation stack to root (matches Android home()/library()/profile())
                        if tapped == 0 { homeResetToken = UUID() }
                        else if tapped == 1 { favResetToken = UUID() }
                        else { profileResetToken = UUID() }
                    } else {
                        if tapped == 0 { homeResetToken = UUID() }
                        else if tapped == 1 { favResetToken = UUID() }
                        else { profileResetToken = UUID() }
                        withAnimation(.easeOut(duration: 0.15)) {
                            selectedTab = tapped
                        }
                    }
                }
            }
            .background(Color.white.ignoresSafeArea())
            .ignoresSafeArea(edges: .bottom)

            // Non-blocking floating resource loading indicator while selecting fastest source
            if let loading = directPlay.loadingItem {
                VStack {
                    Spacer()
                    HStack(spacing: 12) {
                        ProgressView()
                            .tint(.white)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(loading.name)
                                .font(.system(size: 13, weight: .semibold))
                                .foregroundStyle(.white)
                                .lineLimit(1)
                            Text(directPlay.statusText.isEmpty ? "正在加载资源…" : directPlay.statusText)
                                .font(.system(size: 12))
                                .foregroundStyle(Color.white.opacity(0.86))
                                .lineLimit(1)
                        }
                        Spacer(minLength: 4)
                        Button {
                            directPlay.cancel()
                        } label: {
                            Text("取消")
                                .font(.system(size: 12, weight: .semibold))
                                .foregroundStyle(.white)
                                .padding(.horizontal, 10)
                                .padding(.vertical, 6)
                                .background(Color.white.opacity(0.20))
                                .clipShape(Capsule())
                        }
                        .buttonStyle(.plain)
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 12)
                    .background(Color.black.opacity(0.84))
                    .clipShape(RoundedRectangle(cornerRadius: 14))
                    .shadow(color: .black.opacity(0.24), radius: 10, y: 4)
                    .padding(.horizontal, 20)
                    .padding(.bottom, 76)
                }
                .transition(.move(edge: .bottom).combined(with: .opacity))
                .zIndex(90)
            }

            if let toast = directPlay.errorToast {
                VStack {
                    Spacer()
                    Text(toast)
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 10)
                        .background(Color.black.opacity(0.84))
                        .clipShape(Capsule())
                        .padding(.bottom, 84)
                }
                .allowsHitTesting(false)
                .transition(.opacity)
                .zIndex(95)
            }
        }
        .fullScreenCover(item: $directPlay.activePlayer) { launch in
            PlayerScreen(
                launch: launch,
                onClose: { directPlay.activePlayer = nil },
                onChangeSource: { workName in
                    directPlay.activePlayer = nil
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
                        directPlay.pendingChangeSourceQuery = workName
                    }
                }
            )
            .environmentObject(library)
        }
        .onChange(of: scenePhase) { phase in
            if phase == .active {
                autoSyncIfNeeded(force: false)
            } else if phase == .background {
                syncOnBackgroundExit()
            }
        }
        .onAppear {
            autoSyncIfNeeded(force: true)
        }
    }

    private func autoSyncIfNeeded(force: Bool) {
        guard library.davConfig.enabled,
              !library.davConfig.url.isEmpty,
              !LibraryStore.isDavBackedOff,
              force || Date().timeIntervalSince(lastAutoSync) >= 180 else { return }
        lastAutoSync = Date()
        let cfg = library.davConfig
        let favs = library.favorites
        let hist = library.history
        let clearedAt = library.historyClearedAt
        let delFavs = library.deletedFavorites
        Task {
            if let res = try? await CatalogService.shared.syncWebDav(
                config: cfg,
                favorites: favs,
                history: hist,
                historyClearedAt: clearedAt,
                deletedFavorites: delFavs
            ) {
                await MainActor.run {
                    library.applySync(favorites: res.favorites, history: res.history)
                    library.davStatus = ""
                }
            }
        }
    }

    private func syncOnBackgroundExit() {
        guard library.davConfig.enabled,
              !library.davConfig.url.isEmpty,
              !LibraryStore.isDavBackedOff else { return }
        lastAutoSync = Date()
        let cfg = library.davConfig
        let favs = library.favorites
        let hist = library.history
        let clearedAt = library.historyClearedAt
        let delFavs = library.deletedFavorites
        var bgId: UIBackgroundTaskIdentifier = .invalid
        bgId = UIApplication.shared.beginBackgroundTask(withName: "CoachpotatoExitSync") {
            if bgId != .invalid {
                UIApplication.shared.endBackgroundTask(bgId)
                bgId = .invalid
            }
        }
        Task {
            if let res = try? await CatalogService.shared.syncWebDav(
                config: cfg,
                favorites: favs,
                history: hist,
                historyClearedAt: clearedAt,
                deletedFavorites: delFavs
            ) {
                await MainActor.run {
                    library.applySync(favorites: res.favorites, history: res.history)
                    library.davStatus = ""
                }
            }
            await MainActor.run {
                if bgId != .invalid {
                    UIApplication.shared.endBackgroundTask(bgId)
                    bgId = .invalid
                }
            }
        }
    }
}

extension View {
    func appDestinations() -> some View {
        self.navigationDestination(for: AppRoute.self) { route in
            switch route {
            case .detail(let item):
                CatalogDetailScreen(item: item)
            case .posterSearch(let keyword):
                PosterSearchScreen(initialQuery: keyword)
            case .aggregateSearch(let keyword):
                AggregateSearchScreen(initialQuery: keyword)
            case .history:
                HistoryListView()
            case .downloads:
                DownloadsManageView()
            case .sources:
                SourcesManageView()
            case .ruleRepository:
                RuleRepositoryView()
            }
        }
    }
}
