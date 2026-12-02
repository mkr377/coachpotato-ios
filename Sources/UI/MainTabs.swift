import SwiftUI
import UIKit

// MARK: - Authenticated Poster Loader (Fixes Douban 403 Hotlink Protection)

final class PosterImageLoader {
    static let shared = PosterImageLoader()
    private let cache = NSCache<NSString, UIImage>()
    private let session: URLSession
    private let ua = "Mozilla/5.0 (iPhone; CPU iPhone OS 17_5 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.5 Mobile/15E148 Safari/604.1"

    private init() {
        cache.countLimit = 200
        let cfg = URLSessionConfiguration.default
        cfg.timeoutIntervalForRequest = 12
        cfg.httpMaximumConnectionsPerHost = 12
        self.session = URLSession(configuration: cfg)
    }

    func load(urlString: String) async -> UIImage? {
        var normalized = urlString.trimmingCharacters(in: .whitespacesAndNewlines)
        if normalized.hasPrefix("//") { normalized = "https:\(normalized)" }
        guard !normalized.isEmpty else { return nil }
        if let hit = cache.object(forKey: normalized as NSString) { return hit }
        guard let url = URL(string: normalized) else { return nil }
        var req = URLRequest(url: url)
        req.setValue(ua, forHTTPHeaderField: "User-Agent")
        req.setValue("image/webp,image/apng,image/*,*/*;q=0.8", forHTTPHeaderField: "Accept")
        let host = (url.host ?? "").lowercased()
        if host.contains("douban") {
            req.setValue("https://m.douban.com/", forHTTPHeaderField: "Referer")
        }
        do {
            let (data, resp) = try await session.data(for: req)
            if let http = resp as? HTTPURLResponse, !(200...299).contains(http.statusCode) { return nil }
            if let img = UIImage(data: data) {
                cache.setObject(img, forKey: normalized as NSString)
                return img
            }
        } catch {}
        return nil
    }
}

struct RemotePosterImage: View {
    let urlString: String
    let titleName: String
    @State private var image: UIImage?
    @State private var loaded = false

    var body: some View {
        ZStack {
            Color(red: 0.93, green: 0.94, blue: 0.96)
            if let image {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFill()
            } else {
                Image(systemName: "film")
                    .font(.title3)
                    .foregroundStyle(.secondary.opacity(0.45))
            }
        }
        .clipped()
        .task(id: "\(urlString)|\(titleName)") {
            guard !loaded else { return }
            if !urlString.isEmpty, let img = await PosterImageLoader.shared.load(urlString: urlString) {
                await MainActor.run { self.image = img; self.loaded = true }
                return
            }
            if let fallback = await CatalogService.shared.fetchDoubanPoster(title: titleName),
               let img = await PosterImageLoader.shared.load(urlString: fallback) {
                await MainActor.run { self.image = img; self.loaded = true }
            }
        }
    }
}

// MARK: - Poster Card (Matches Android 3-Column Clean Style)

struct PosterCardView: View {
    let title: MediaTitle

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            RemotePosterImage(urlString: title.cover, titleName: title.name)
                .aspectRatio(0.71, contentMode: .fit)
                .clipShape(RoundedRectangle(cornerRadius: 10))

            Text(title.name)
                .font(.system(size: 14, weight: .medium))
                .lineLimit(1)
                .foregroundStyle(.primary)

            Text(title.note.isEmpty ? "点击找源" : title.note)
                .font(.system(size: 12))
                .lineLimit(1)
                .foregroundStyle(.secondary)
        }
    }
}

// MARK: - Home Tab (Android-Matched Top Search Capsule + Channel Pills + 3-Col Grid)

struct HomeTabView: View {
    let onOpenSearch: (String) -> Void
    @EnvironmentObject var library: LibraryStore
    @State private var channel: CatalogService.HotChannel = .tv
    @State private var items: [MediaTitle] = []
    @State private var loading = false
    @State private var errorMsg = ""
    @State private var searchText = ""
    @State private var showHistory = false

    private let gridColumns = [GridItem(.adaptive(minimum: 106, maximum: 170), spacing: 12)]

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                // Top search capsule + history icon (same as Android)
                HStack(spacing: 10) {
                    HStack(spacing: 8) {
                        Image(systemName: "magnifyingglass")
                            .font(.system(size: 15))
                            .foregroundStyle(.secondary)
                        TextField("搜索电影、电视剧", text: $searchText)
                            .font(.system(size: 15))
                            .submitLabel(.search)
                            .onSubmit {
                                let q = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
                                if !q.isEmpty {
                                    onOpenSearch(q)
                                    searchText = ""
                                }
                            }
                        if !searchText.isEmpty {
                            Button { searchText = "" } label: {
                                Image(systemName: "xmark.circle.fill")
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 9)
                    .background(Color(red: 0.95, green: 0.96, blue: 0.97))
                    .clipShape(Capsule())

                    Button {
                        showHistory = true
                    } label: {
                        Image(systemName: "clock.arrow.circlepath")
                            .font(.system(size: 20))
                            .foregroundStyle(.primary)
                            .frame(width: 36, height: 36)
                    }
                }
                .padding(.horizontal, 14)
                .padding(.top, 8)
                .padding(.bottom, 8)

                // Channel pills (matches Android)
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(CatalogService.HotChannel.allCases) { c in
                            let selected = (c == channel)
                            Button {
                                channel = c
                            } label: {
                                Text(c.rawValue)
                                    .font(.system(size: 14, weight: selected ? .semibold : .regular))
                                    .padding(.horizontal, 16)
                                    .padding(.vertical, 7)
                                    .background(selected ? Color(red: 0.87, green: 0.95, blue: 0.99) : Color(red: 0.95, green: 0.96, blue: 0.97))
                                    .foregroundStyle(selected ? brandBlue : .primary)
                                    .clipShape(Capsule())
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.horizontal, 14)
                    .padding(.bottom, 8)
                }

                Divider()

                if loading && items.isEmpty {
                    Spacer()
                    ProgressView("正在加载热门片单…")
                    Spacer()
                } else if !errorMsg.isEmpty && items.isEmpty {
                    Spacer()
                    VStack(spacing: 10) {
                        Text(errorMsg).font(.footnote).foregroundStyle(.secondary)
                        Button("重试") { Task { await loadFeed() } }
                            .buttonStyle(.borderedProminent)
                    }
                    Spacer()
                } else {
                    ScrollView {
                        LazyVGrid(columns: gridColumns, spacing: 14) {
                            ForEach(items) { item in
                                Button {
                                    onOpenSearch(item.name)
                                } label: {
                                    PosterCardView(title: item)
                                }
                                .buttonStyle(.plain)
                            }
                        }
                        .padding(.horizontal, 14)
                        .padding(.vertical, 12)
                    }
                    .refreshable { await loadFeed() }
                }
            }
            .background(Color(.systemBackground))
            .navigationBarHidden(true)
            .navigationDestination(isPresented: $showHistory) {
                HistoryListView(onOpenSearch: onOpenSearch)
            }
        }
        .task(id: channel) { await loadFeed() }
    }

    private func loadFeed() async {
        loading = true
        errorMsg = ""
        do {
            let list = try await CatalogService.shared.fetchDoubanHot(channel: channel)
            await MainActor.run { items = list; loading = false }
        } catch {
            await MainActor.run { errorMsg = error.localizedDescription; loading = false }
        }
    }
}

// MARK: - Aggregate Multi-Source Search Screen (Android-Matched Compact Expandable Rows)

struct SearchResultsScreen: View {
    let initialQuery: String
    @EnvironmentObject var library: LibraryStore
    @Environment(\.dismiss) private var dismiss

    @State private var query = ""
    @State private var buckets: [SourceSearchBucket] = []
    @State private var searching = false
    @State private var searchTask: Task<Void, Never>?
    @State private var activePlayer: PlayerLaunch?

    private var passedCount: Int { buckets.filter(\.verified).count }
    private var doneCount: Int { buckets.filter { $0.status != "检索中…" && $0.status != "首集测速中…" && $0.status != "等待中" }.count }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                // Header with Back + Search Capsule
                HStack(spacing: 8) {
                    Button {
                        searchTask?.cancel()
                        dismiss()
                    } label: {
                        Image(systemName: "chevron.left")
                            .font(.system(size: 18, weight: .semibold))
                            .foregroundStyle(.primary)
                            .frame(width: 34, height: 34)
                    }

                    HStack(spacing: 6) {
                        Image(systemName: "magnifyingglass").font(.system(size: 14)).foregroundStyle(.secondary)
                        TextField("搜索片名", text: $query)
                            .font(.system(size: 15))
                            .submitLabel(.search)
                            .onSubmit { startSearch(query) }
                        if !query.isEmpty {
                            Button { query = "" } label: {
                                Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
                            }
                        }
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .background(Color(red: 0.95, green: 0.96, blue: 0.97))
                    .clipShape(Capsule())

                    Button(searching ? "停止" : "搜索") {
                        if searching {
                            searchTask?.cancel(); searching = false
                        } else {
                            startSearch(query)
                        }
                    }
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(brandBlue)
                    .padding(.horizontal, 6)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 8)

                // Summary bar (matches Android)
                HStack {
                    Text("\(doneCount)/\(buckets.count) · \(searching ? "检索中" : "检索完成") · \(passedCount) 个来源首集通过")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                    Spacer()
                }
                .padding(.horizontal, 16)
                .padding(.bottom, 8)

                Divider()

                // Compact source cards (whole row click to expand, collapsed by default)
                ScrollView {
                    LazyVStack(spacing: 8) {
                        ForEach(buckets.indices, id: \.self) { idx in
                            let b = buckets[idx]
                            VStack(spacing: 0) {
                                Button {
                                    if !b.items.isEmpty {
                                        withAnimation(.easeInOut(duration: 0.16)) {
                                            buckets[idx].expanded.toggle()
                                        }
                                    }
                                } label: {
                                    HStack(spacing: 10) {
                                        VStack(alignment: .leading, spacing: 3) {
                                            Text(b.source.name)
                                                .font(.system(size: 15, weight: .semibold))
                                                .foregroundStyle(.primary)
                                            Text(b.speedText.isEmpty ? b.status : "\(b.status) · \(b.speedText)")
                                                .font(.system(size: 12))
                                                .foregroundStyle(b.verified ? brandBlue : (b.error.isEmpty ? .secondary : Color(red: 0.71, green: 0.14, blue: 0.09)))
                                        }
                                        Spacer()
                                        if !b.items.isEmpty {
                                            Image(systemName: b.expanded ? "chevron.up" : "chevron.down")
                                                .font(.system(size: 13, weight: .medium))
                                                .foregroundStyle(.secondary)
                                        }
                                    }
                                    .padding(.horizontal, 14)
                                    .padding(.vertical, 12)
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)

                                if b.expanded {
                                    Divider().padding(.horizontal, 14)
                                    VStack(spacing: 0) {
                                        ForEach(b.items) { item in
                                            Button {
                                                activePlayer = PlayerLaunch(
                                                    title: item,
                                                    source: b.source,
                                                    initialLines: [],
                                                    initialLineIndex: 0,
                                                    initialEpisodeIndex: 0,
                                                    startSeconds: 0,
                                                    isOffline: false
                                                )
                                            } label: {
                                                HStack(spacing: 10) {
                                                    RemotePosterImage(urlString: item.cover, titleName: item.name)
                                                        .frame(width: 44, height: 60)
                                                        .clipShape(RoundedRectangle(cornerRadius: 6))
                                                    VStack(alignment: .leading, spacing: 3) {
                                                        Text(item.name)
                                                            .font(.system(size: 14, weight: .medium))
                                                            .foregroundStyle(.primary)
                                                            .lineLimit(1)
                                                        if !item.note.isEmpty {
                                                            Text(item.note)
                                                                .font(.system(size: 12))
                                                                .foregroundStyle(.secondary)
                                                                .lineLimit(1)
                                                        }
                                                    }
                                                    Spacer()
                                                    Image(systemName: "play.circle.fill")
                                                        .font(.system(size: 22))
                                                        .foregroundStyle(brandBlue)
                                                }
                                                .padding(.horizontal, 14)
                                                .padding(.vertical, 9)
                                                .contentShape(Rectangle())
                                            }
                                            .buttonStyle(.plain)
                                        }
                                    }
                                }
                            }
                            .background(Color(red: 0.96, green: 0.97, blue: 0.98))
                            .clipShape(RoundedRectangle(cornerRadius: 12))
                        }
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 10)
                }
            }
            .background(Color(.systemBackground))
            .navigationBarHidden(true)
            .fullScreenCover(item: $activePlayer) { launch in
                PlayerScreen(launch: launch)
            }
        }
        .onAppear {
            query = initialQuery
            startSearch(initialQuery)
        }
        .onDisappear { searchTask?.cancel() }
    }

    private func startSearch(_ raw: String) {
        let keyword = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !keyword.isEmpty else { return }
        library.addSearchHistory(keyword)
        searchTask?.cancel()
        let enabled = library.sources.filter(\.enabled)
        buckets = enabled.map { SourceSearchBucket(source: $0, status: "检索中…") }
        searching = true

        searchTask = Task {
            await withTaskGroup(of: Void.self) { group in
                for src in enabled {
                    group.addTask {
                        do {
                            let found = try await CatalogService.shared.search(source: src, keyword: keyword)
                            if Task.isCancelled { return }
                            if found.isEmpty {
                                await updateBucket(src.id) { $0.status = "无结果" }
                                return
                            }
                            await updateBucket(src.id) { b in
                                b.items = found
                                b.status = "首集测速中…"
                            }
                            let lines = try await CatalogService.shared.fetchLines(source: src, item: found[0])
                            guard let firstEp = lines.first?.episodes.first else {
                                await updateBucket(src.id) { $0.status = "无直链" }
                                return
                            }
                            let bps = try await CatalogService.shared.probeSpeed(mediaUrl: firstEp.url)
                            await updateBucket(src.id) { b in
                                b.verified = true
                                b.status = "首集通过"
                                b.speedText = TextFormat.speed(bps)
                            }
                        } catch {
                            if Task.isCancelled { return }
                            await updateBucket(src.id) { b in
                                b.error = error.localizedDescription
                                b.status = "首集失败"
                            }
                        }
                    }
                }
            }
            await MainActor.run {
                buckets.sort { a, b in
                    if a.verified != b.verified { return a.verified }
                    if a.items.isEmpty != b.items.isEmpty { return !a.items.isEmpty }
                    return a.source.name < b.source.name
                }
                searching = false
            }
        }
    }

    @MainActor
    private func updateBucket(_ id: String, mutate: (inout SourceSearchBucket) -> Void) {
        if let idx = buckets.firstIndex(where: { $0.id == id }) {
            mutate(&buckets[idx])
        }
    }
}

// MARK: - Favorites Tab (Matches Android)

struct FavoritesTabView: View {
    let onOpenSearch: (String) -> Void
    @EnvironmentObject var library: LibraryStore
    private let gridColumns = [GridItem(.adaptive(minimum: 106, maximum: 170), spacing: 12)]

    var body: some View {
        NavigationStack {
            Group {
                if library.favorites.isEmpty {
                    VStack(spacing: 10) {
                        Image(systemName: "bookmark").font(.system(size: 40)).foregroundStyle(.secondary)
                        Text("暂无收藏").font(.headline)
                        Text("在播放页点击收藏图标，即可把剧集加入这里。").font(.footnote).foregroundStyle(.secondary)
                    }
                } else {
                    ScrollView {
                        LazyVGrid(columns: gridColumns, spacing: 14) {
                            ForEach(library.favorites) { item in
                                Button {
                                    onOpenSearch(item.name)
                                } label: {
                                    PosterCardView(title: item)
                                }
                                .buttonStyle(.plain)
                            }
                        }
                        .padding(14)
                    }
                }
            }
            .navigationTitle("收藏")
            .navigationBarTitleDisplayMode(.inline)
        }
    }
}

// MARK: - Profile Tab (Matches Android: 观看历史 / 离线下载 / 片源管理 / WebDAV 同步)

struct ProfileTabView: View {
    let onOpenSearch: (String) -> Void
    @EnvironmentObject var library: LibraryStore
    @EnvironmentObject var downloader: DownloadEngine
    @State private var showDavSheet = false
    @State private var syncing = false

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 6) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("coachpotato")
                            .font(.system(size: 26, weight: .bold))
                        Text("1.0.0 · Universal")
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                    }
                    .padding(.horizontal, 20)
                    .padding(.top, 18)
                    .padding(.bottom, 16)

                    NavigationLink {
                        HistoryListView(onOpenSearch: onOpenSearch)
                    } label: {
                        profileRow(icon: "clock.arrow.circlepath", title: "观看历史", trailing: library.history.isEmpty ? "" : "\(library.history.count)")
                    }
                    .buttonStyle(.plain)

                    NavigationLink {
                        DownloadsManageView()
                    } label: {
                        let cnt = downloader.tasks.count
                        profileRow(icon: "arrow.down.to.line", title: cnt > 0 ? "离线下载 (\(cnt))" : "离线下载", trailing: "")
                    }
                    .buttonStyle(.plain)

                    NavigationLink {
                        SourcesManageView()
                    } label: {
                        profileRow(icon: "server.rack", title: "片源管理", trailing: "\(library.sources.filter(\.enabled).count)/\(library.sources.count)")
                    }
                    .buttonStyle(.plain)

                    Button {
                        showDavSheet = true
                    } label: {
                        HStack(spacing: 14) {
                            Image(systemName: "icloud")
                                .font(.system(size: 19))
                                .foregroundStyle(brandBlue)
                                .frame(width: 26)
                            Text("WebDAV 同步")
                                .font(.system(size: 16))
                                .foregroundStyle(.primary)
                            if library.davConfig.enabled {
                                Text("已开启")
                                    .font(.system(size: 11, weight: .medium))
                                    .foregroundStyle(brandBlue)
                                    .padding(.horizontal, 8)
                                    .padding(.vertical, 3)
                                    .background(Color(red: 0.87, green: 0.95, blue: 0.99))
                                    .clipShape(Capsule())
                            }
                            Spacer()
                            Image(systemName: "chevron.right")
                                .font(.system(size: 13))
                                .foregroundStyle(.tertiary)
                        }
                        .padding(.horizontal, 20)
                        .padding(.vertical, 15)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)

                    if library.davConfig.enabled {
                        Button {
                            Task { await runSync() }
                        } label: {
                            HStack {
                                Text(syncing ? "正在同步…" : "立即同步 · \(library.davStatus)")
                                    .font(.system(size: 13))
                                    .foregroundStyle(brandBlue)
                                if syncing { ProgressView().scaleEffect(0.8) }
                            }
                            .padding(.horizontal, 60)
                            .padding(.vertical, 4)
                        }
                        .disabled(syncing)
                    }
                }
            }
            .background(Color(.systemBackground))
            .navigationBarHidden(true)
            .sheet(isPresented: $showDavSheet) { WebDavSettingsSheet() }
        }
    }

    private func profileRow(icon: String, title: String, trailing: String) -> some View {
        HStack(spacing: 14) {
            Image(systemName: icon)
                .font(.system(size: 19))
                .foregroundStyle(brandBlue)
                .frame(width: 26)
            Text(title)
                .font(.system(size: 16))
                .foregroundStyle(.primary)
            Spacer()
            if !trailing.isEmpty {
                Text(trailing)
                    .font(.system(size: 13))
                    .foregroundStyle(.secondary)
            }
            Image(systemName: "chevron.right")
                .font(.system(size: 13))
                .foregroundStyle(.tertiary)
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 15)
        .contentShape(Rectangle())
    }

    private func runSync() async {
        syncing = true
        do {
            let res = try await CatalogService.shared.syncWebDav(
                config: library.davConfig,
                favorites: library.favorites,
                history: library.history
            )
            await MainActor.run {
                library.favorites = res.favorites
                library.history = res.history
                library.davStatus = "同步成功"
                syncing = false
            }
        } catch {
            await MainActor.run {
                library.davStatus = "同步失败：\(error.localizedDescription)"
                syncing = false
            }
        }
    }
}

// MARK: - Offline Downloads Management View (Inside Profile)

struct DownloadsManageView: View {
    @EnvironmentObject var downloader: DownloadEngine
    @State private var activePlayer: PlayerLaunch?

    var body: some View {
        Group {
            if downloader.tasks.isEmpty {
                VStack(spacing: 10) {
                    Image(systemName: "arrow.down.to.line").font(.system(size: 40)).foregroundStyle(.secondary)
                    Text("暂无离线下载任务").font(.headline)
                    Text("在播放页点击「下载」可缓存单集或批量选集，下载中即可「边下边播」。")
                        .font(.footnote).foregroundStyle(.secondary).multilineTextAlignment(.center)
                        .padding(.horizontal, 32)
                }
            } else {
                ScrollView {
                    LazyVStack(spacing: 10) {
                        ForEach(downloader.tasks) { t in
                            VStack(alignment: .leading, spacing: 8) {
                                Text("\(t.titleName) · \(t.episodeName)")
                                    .font(.system(size: 15, weight: .semibold))
                                Text(statusLine(t))
                                    .font(.system(size: 12))
                                    .foregroundStyle(t.status == "failed" ? Color(red: 0.71, green: 0.14, blue: 0.09) : .secondary)

                                if t.status == "downloading" || t.status == "queued" {
                                    ProgressView(value: min(100, max(0, t.progress)), total: 100)
                                        .tint(brandBlue)
                                }

                                HStack(spacing: 8) {
                                    if t.status == "done" {
                                        Button("离线播放") { openTask(t, isLive: false) }
                                            .buttonStyle(.borderedProminent)
                                    } else if t.status == "downloading" {
                                        Button("边下边播") { openTask(t, isLive: true) }
                                            .buttonStyle(.borderedProminent)
                                        Button("取消") { downloader.cancel(t.id) }
                                            .buttonStyle(.bordered)
                                    } else if t.status == "queued" {
                                        Button("取消") { downloader.cancel(t.id) }
                                            .buttonStyle(.bordered)
                                    } else {
                                        Button("重试续传") { downloader.retry(t.id) }
                                            .buttonStyle(.borderedProminent)
                                    }
                                    Spacer()
                                    Button("删除", role: .destructive) { downloader.remove(t.id, deleteFile: true) }
                                        .buttonStyle(.bordered)
                                }
                                .font(.system(size: 13))
                            }
                            .padding(14)
                            .background(Color(red: 0.96, green: 0.97, blue: 0.98))
                            .clipShape(RoundedRectangle(cornerRadius: 12))
                        }
                    }
                    .padding(14)
                }
            }
        }
        .navigationTitle("离线下载")
        .navigationBarTitleDisplayMode(.inline)
        .fullScreenCover(item: $activePlayer) { launch in
            PlayerScreen(launch: launch)
        }
    }

    private func statusLine(_ t: DownloadTaskItem) -> String {
        switch t.status {
        case "queued": return "排队等待下载…"
        case "downloading":
            var parts = ["下载中 \(Int(t.progress.rounded()))%"]
            if t.totalUnits > 0 { parts.append("\(t.doneUnits)/\(t.totalUnits)") }
            if t.bytes > 0 { parts.append(TextFormat.bytes(t.bytes)) }
            let spd = TextFormat.speed(t.bytesPerSecond)
            if !spd.isEmpty { parts.append(spd) }
            return parts.joined(separator: " · ")
        case "done": return "已完成 · \(TextFormat.bytes(t.bytes))"
        case "canceled": return "已取消（保留断点，点重试可续传）"
        default: return "失败：\(t.error.isEmpty ? "未知错误" : t.error)"
        }
    }

    private func openTask(_ t: DownloadTaskItem, isLive: Bool) {
        guard let url = downloader.streamURL(for: t.id) else { return }
        let playStr = url.isFileURL ? url.path : url.absoluteString
        let ep = MediaEpisode(name: t.episodeName, url: playStr)
        let title = MediaTitle(
            key: "offline:\(TextFormat.titleKey(t.titleName))",
            name: t.titleName,
            cover: t.cover,
            note: isLive ? "边下边播" : "离线视频",
            summary: "",
            sourceName: isLive ? "边下边播" : "本地离线"
        )
        let line = MediaLine(name: isLive ? "本地缓存流" : "本地离线", episodes: [ep])
        activePlayer = PlayerLaunch(
            title: title,
            source: nil,
            initialLines: [line],
            initialLineIndex: 0,
            initialEpisodeIndex: 0,
            startSeconds: 0,
            isOffline: true
        )
    }
}

struct HistoryListView: View {
    let onOpenSearch: (String) -> Void
    @EnvironmentObject var library: LibraryStore
    var body: some View {
        List(library.history) { rec in
            Button { onOpenSearch(rec.title.name) } label: {
                HStack(spacing: 12) {
                    RemotePosterImage(urlString: rec.title.cover, titleName: rec.title.name)
                        .frame(width: 48, height: 66)
                        .clipShape(RoundedRectangle(cornerRadius: 6))
                    VStack(alignment: .leading, spacing: 4) {
                        Text(rec.title.name).font(.subheadline.weight(.medium)).foregroundStyle(.primary)
                        Text("\(rec.episodeName) · 已看 \(TextFormat.clock(rec.seconds))")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
        }
        .navigationTitle("观看历史")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if !library.history.isEmpty {
                Button("清空", role: .destructive) { library.clearHistory() }
            }
        }
    }
}

struct SourcesManageView: View {
    @EnvironmentObject var library: LibraryStore
    var body: some View {
        List(library.sources) { src in
            Toggle(isOn: Binding(
                get: { src.enabled },
                set: { _ in library.toggleSource(src) }
            )) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(src.name).font(.subheadline.weight(.medium))
                    Text(src.api).font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                }
            }
        }
        .navigationTitle("片源管理")
        .navigationBarTitleDisplayMode(.inline)
    }
}

struct WebDavSettingsSheet: View {
    @EnvironmentObject var library: LibraryStore
    @Environment(\.dismiss) private var dismiss
    @State private var cfg = WebDavConfig()

    var body: some View {
        NavigationStack {
            Form {
                Toggle("开启 WebDAV 同步", isOn: $cfg.enabled)
                TextField("服务器目录 URL", text: $cfg.url).textInputAutocapitalization(.never).autocorrectionDisabled()
                TextField("用户名", text: $cfg.username).textInputAutocapitalization(.never).autocorrectionDisabled()
                SecureField("密码 / 应用专用密码", text: $cfg.password)
            }
            .navigationTitle("WebDAV 配置")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") { library.saveDavConfig(cfg); dismiss() }
                }
            }
            .onAppear { cfg = library.davConfig }
        }
    }
}
