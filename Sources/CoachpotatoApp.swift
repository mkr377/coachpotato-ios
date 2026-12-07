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
    @Published var foundCount: Int = 0
    @Published var stopGoal: Int = 5
    @Published var isLocked: Bool = false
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
            foundCount = 0
            isLocked = false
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

    func resumeHistoryRecord(_ rec: WatchRecord, catalogItem: MediaTitle? = nil, library: LibraryStore) {
        dismissKeyboard()
        var target = rec.title
        if let cat = catalogItem {
            if target.cover.isEmpty { target.cover = cat.cover }
            if target.summary.isEmpty { target.summary = cat.summary }
            if target.countries.isEmpty { target.countries = cat.countries }
            if target.actors.isEmpty { target.actors = cat.actors }
            if target.note.isEmpty { target.note = cat.note }
        }
        let savedSrc = library.findSource(api: target.sourceApi, name: target.sourceName)
        let enabled = library.sources.filter(\.enabled)
        guard savedSrc != nil || !enabled.isEmpty else {
            showToast("暂无已启用的播放源，请在「我的 → 源管理」启用")
            return
        }

        runId &+= 1
        let myRunId = runId
        searchTask?.cancel()
        self.foundCount = 0
        self.stopGoal = 1
        self.isLocked = false
        let initMsg = savedSrc != nil ? "正在从 \(savedSrc!.name) 恢复播放…" : "原片源未启用，正在自动切换可用片源…"
        withAnimation(.easeOut(duration: 0.18)) {
            loadingItem = target
            statusText = initMsg
        }

        let wantEpKey = TextFormat.titleKey(rec.episodeName)
        let wantLineKey = TextFormat.titleKey(rec.lineName)

        func matchPosition(in lines: [MediaLine]) -> (lineIndex: Int, episodeIndex: Int, startSeconds: Double) {
            var targetLine = 0
            var targetEp = 0
            var targetSec = rec.seconds
            if !wantLineKey.isEmpty,
               let li = lines.firstIndex(where: { TextFormat.titleKey($0.name) == wantLineKey }) {
                targetLine = li
            }
            if !wantEpKey.isEmpty {
                if let ei = lines[targetLine].episodes.firstIndex(where: { TextFormat.titleKey($0.name) == wantEpKey }) {
                    targetEp = ei
                } else {
                    outer: for (li, l) in lines.enumerated() {
                        for (ei, ep) in l.episodes.enumerated() {
                            if TextFormat.titleKey(ep.name) == wantEpKey {
                                targetLine = li; targetEp = ei
                                break outer
                            }
                        }
                    }
                }
            } else {
                targetSec = 0
            }
            return (targetLine, targetEp, targetSec)
        }

        searchTask = Task {
            // Step 1: try saved history source and verify stream connectivity before entering player
            if let src = savedSrc {
                if let fetched = try? await CatalogService.shared.fetchLines(source: src, item: target),
                   !fetched.isEmpty, !Task.isCancelled {
                    let pos = matchPosition(in: fetched)
                    let probeUrl = fetched[pos.lineIndex].episodes[pos.episodeIndex].url
                    if (try? await CatalogService.shared.probeSpeed(mediaUrl: probeUrl)) != nil, !Task.isCancelled {
                        await MainActor.run {
                            guard self.runId == myRunId else { return }
                            self.foundCount = 1
                            self.isLocked = true
                            self.statusText = "线路已就位 · 即将开映"
                        }
                        try? await Task.sleep(nanoseconds: 240_000_000)
                        await MainActor.run {
                            guard self.runId == myRunId else { return }
                            withAnimation(.easeIn(duration: 0.15)) {
                                self.loadingItem = nil
                                self.statusText = ""
                                self.isLocked = false
                            }
                            self.activePlayer = PlayerLaunch(
                                title: target,
                                source: src,
                                initialLines: fetched,
                                initialLineIndex: pos.lineIndex,
                                initialEpisodeIndex: pos.episodeIndex,
                                startSeconds: pos.startSeconds,
                                isOffline: false,
                                resumeEpisodeName: rec.episodeName,
                                resumeLineName: rec.lineName,
                                catalogItem: catalogItem
                            )
                        }
                        return
                    }
                }
                if Task.isCancelled { return }
                await MainActor.run {
                    guard self.runId == myRunId else { return }
                    self.statusText = "原片源（\(src.name)）连接异常，正在自动切换可用片源…"
                }
            }

            // Step 2: seamless cross-source fallback outside player with projector overlay
            if let fallback = await CatalogService.shared.findWorkingFallback(
                titleName: target.name,
                excludeApi: savedSrc?.api ?? "",
                sources: library.sources
            ), !Task.isCancelled {
                var merged = fallback.title
                if merged.cover.isEmpty { merged.cover = target.cover }
                if merged.summary.isEmpty { merged.summary = target.summary }
                if merged.countries.isEmpty { merged.countries = target.countries }
                if merged.actors.isEmpty { merged.actors = target.actors }
                if merged.note.isEmpty { merged.note = target.note }
                let pos = matchPosition(in: fallback.lines)
                await MainActor.run {
                    guard self.runId == myRunId else { return }
                    self.foundCount = 1
                    self.isLocked = true
                    self.statusText = "已切换至 \(fallback.source.name) · 即将开映"
                }
                try? await Task.sleep(nanoseconds: 260_000_000)
                await MainActor.run {
                    guard self.runId == myRunId else { return }
                    withAnimation(.easeIn(duration: 0.15)) {
                        self.loadingItem = nil
                        self.statusText = ""
                        self.isLocked = false
                    }
                    self.activePlayer = PlayerLaunch(
                        title: merged,
                        source: fallback.source,
                        initialLines: fallback.lines,
                        initialLineIndex: pos.lineIndex,
                        initialEpisodeIndex: pos.episodeIndex,
                        startSeconds: pos.startSeconds,
                        isOffline: false,
                        resumeEpisodeName: rec.episodeName,
                        resumeLineName: fallback.lines[pos.lineIndex].name,
                        catalogItem: catalogItem
                    )
                }
                return
            }

            if Task.isCancelled { return }
            await MainActor.run {
                guard self.runId == myRunId else { return }
                withAnimation(.easeIn(duration: 0.15)) {
                    self.loadingItem = nil
                    self.statusText = ""
                    self.isLocked = false
                }
                self.showToast("暂未找到「\(target.name)」的可用播放源")
            }
        }
    }

    func startDirectPlay(for item: MediaTitle, library: LibraryStore) {
        dismissKeyboard()
        // If watch history already has a record for this title, resume via unified projector overlay + fallback
        let wk = TextFormat.titleKey(item.name)
        if let rec = library.history.first(where: { TextFormat.titleKey($0.title.name) == wk }) {
            resumeHistoryRecord(rec, catalogItem: item, library: library)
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
        self.foundCount = 0
        self.stopGoal = stopGoal > 0 ? stopGoal : 5
        self.isLocked = false
        withAnimation(.easeOut(duration: 0.18)) {
            loadingItem = item
            statusText = "正在手摇寻源测速… (0\(goalLabel))"
        }

        struct VerifiedCandidate {
            let title: MediaTitle
            let source: VideoSource
            let lines: [MediaLine]
            let lineIndex: Int
            let bps: Double
        }

        searchTask = Task {
            let keyword = item.name
            let targetKey = TextFormat.titleKey(keyword)
            var candidates: [VerifiedCandidate] = []
            var goodCount = 0
            let goodSpeedBps: Double = 150 * 1024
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
                            if Task.isCancelled || lines.isEmpty { return nil }
                            var merged = picked
                            if merged.cover.isEmpty { merged.cover = item.cover }
                            if merged.summary.isEmpty { merged.summary = item.summary }
                            if merged.countries.isEmpty { merged.countries = item.countries }
                            if merged.actors.isEmpty { merged.actors = item.actors }
                            if merged.note.isEmpty { merged.note = item.note }
                            for (li, line) in lines.prefix(3).enumerated() {
                                if Task.isCancelled { return nil }
                                guard let firstEp = line.episodes.first else { continue }
                                do {
                                    let bps = try await CatalogService.shared.probeSpeed(mediaUrl: firstEp.url)
                                    if Task.isCancelled { return nil }
                                    return VerifiedCandidate(title: merged, source: src, lines: lines, lineIndex: li, bps: bps)
                                } catch {
                                    continue
                                }
                            }
                            return nil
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
                        if cand.bps >= goodSpeedBps { goodCount += 1 }
                        let count = goodCount > 0 ? goodCount : candidates.count
                        await MainActor.run {
                            if self.runId == myRunId {
                                self.foundCount = count
                                self.statusText = "正在手摇寻源测速… (已就绪 \(count)\(goalLabel))"
                            }
                        }
                        if stopGoal > 0 && (goodCount >= stopGoal || candidates.count >= stopGoal * 2) {
                            group.cancelAll()
                            break
                        }
                    }
                    enqueueNext()
                }
            }

            if let best = candidates.max(by: { $0.bps < $1.bps }) {
                await MainActor.run {
                    guard self.runId == myRunId else { return }
                    self.isLocked = true
                    self.statusText = "最优线路已就位 · 即将开映"
                }
                try? await Task.sleep(nanoseconds: 360_000_000)
                await MainActor.run {
                    guard self.runId == myRunId else { return }
                    self.searchTask = nil
                    withAnimation(.easeIn(duration: 0.16)) {
                        self.loadingItem = nil
                        self.statusText = ""
                        self.isLocked = false
                    }
                    self.activePlayer = PlayerLaunch(
                        title: best.title,
                        source: best.source,
                        initialLines: best.lines,
                        initialLineIndex: best.lineIndex,
                        initialEpisodeIndex: 0,
                        startSeconds: 0,
                        isOffline: false,
                        catalogItem: item
                    )
                }
            } else {
                await MainActor.run {
                    guard self.runId == myRunId else { return }
                    self.searchTask = nil
                    withAnimation(.easeIn(duration: 0.16)) {
                        self.loadingItem = nil
                        self.statusText = ""
                        self.isLocked = false
                    }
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

            // Centered 60fps Ice-Blue Accordion-Bellows Cinematograph loading card
            if let loading = directPlay.loadingItem {
                let dotTotal = max(3, min(6, directPlay.stopGoal))
                ZStack {
                    Color(red: 0xF5 / 255.0, green: 0xFA / 255.0, blue: 0xFE / 255.0)
                        .opacity(0.42)
                        .ignoresSafeArea()
                        .onTapGesture { directPlay.cancel() }

                    VStack(spacing: 0) {
                        BellowsProjectorView(isLocked: directPlay.isLocked)
                            .frame(width: 276, height: 128)

                        Text(loading.name)
                            .font(.system(size: 14, weight: .bold))
                            .foregroundStyle(Color(red: 0x14 / 255.0, green: 0x24 / 255.0, blue: 0x2F / 255.0))
                            .lineLimit(1)
                            .padding(.top, 10)

                        Text(directPlay.statusText.isEmpty ? "正在手摇寻源测速…" : directPlay.statusText)
                            .font(.system(size: 12, weight: directPlay.isLocked ? .semibold : .regular))
                            .foregroundStyle(
                                directPlay.isLocked
                                    ? brandBlue
                                    : Color(red: 0x4D / 255.0, green: 0x63 / 255.0, blue: 0x72 / 255.0)
                            )
                            .lineLimit(1)
                            .padding(.top, 4)

                        HStack(spacing: 8) {
                            ForEach(0..<dotTotal, id: \.self) { idx in
                                let lit = directPlay.isLocked || idx < directPlay.foundCount
                                let cur = !directPlay.isLocked && idx == directPlay.foundCount
                                Circle()
                                    .fill(
                                        lit
                                            ? Color(red: 0x00 / 255.0, green: 0x7B / 255.0, blue: 0xA7 / 255.0)
                                            : (cur
                                                ? Color(red: 0x38 / 255.0, green: 0xC7 / 255.0, blue: 0xE8 / 255.0)
                                                : Color(red: 0xD5 / 255.0, green: 0xE3 / 255.0, blue: 0xEC / 255.0))
                                    )
                                    .frame(width: cur ? 8 : (lit ? 7 : 6), height: cur ? 8 : (lit ? 7 : 6))
                            }
                        }
                        .frame(height: 12)
                        .padding(.top, 10)
                        .padding(.bottom, 12)

                        Button {
                            directPlay.cancel()
                        } label: {
                            Text("取消")
                                .font(.system(size: 12, weight: .semibold))
                                .foregroundStyle(brandBlue)
                                .padding(.horizontal, 24)
                                .padding(.vertical, 6)
                                .background(Color(red: 0xED / 255.0, green: 0xF7 / 255.0, blue: 0xFD / 255.0))
                                .clipShape(Capsule())
                        }
                        .buttonStyle(.plain)
                    }
                    .padding(.horizontal, 18)
                    .padding(.vertical, 16)
                    .frame(width: 312)
                    .background(Color.white.opacity(0.98))
                    .clipShape(RoundedRectangle(cornerRadius: 22))
                    .overlay(
                        RoundedRectangle(cornerRadius: 22)
                            .stroke(Color(red: 0xDA / 255.0, green: 0xE6 / 255.0, blue: 0xEF / 255.0), lineWidth: 1)
                    )
                    .shadow(color: Color(red: 0x14 / 255.0, green: 0x24 / 255.0, blue: 0x2F / 255.0).opacity(0.14), radius: 16, y: 6)
                }
                .transition(.opacity.combined(with: .scale(scale: 0.96)))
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
