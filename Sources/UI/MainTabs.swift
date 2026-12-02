import SwiftUI
import UIKit

// MARK: - Authenticated Poster Loader (Fixes Douban 403 Hotlink Protection)

final class PosterImageLoader {
    static let shared = PosterImageLoader()
    private let cache = NSCache<NSString, UIImage>()
    private let session: URLSession
    private let ua = "Mozilla/5.0 (iPhone; CPU iPhone OS 17_5 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.5 Mobile/15E148 Safari/604.1"

    private init() {
        cache.countLimit = 240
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

struct PosterCardView: View {
    let title: MediaTitle
    var subtitleOverride: String? = nil

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            RemotePosterImage(urlString: title.cover, titleName: title.name)
                .aspectRatio(0.71, contentMode: .fit)
                .clipShape(RoundedRectangle(cornerRadius: 10))

            Text(title.name)
                .font(.system(size: 14, weight: .medium))
                .lineLimit(2)
                .multilineTextAlignment(.leading)
                .foregroundStyle(.primary)

            Text(subtitleOverride ?? (title.note.isEmpty ? "点击查看" : title.note))
                .font(.system(size: 12))
                .lineLimit(1)
                .foregroundStyle(.secondary)
        }
    }
}

// MARK: - 1. Home Tab (Android 1:1: Search Capsule + Dropdown Channel/Area/Year + Paginated Grid)

struct HomeTabView: View {
    @EnvironmentObject var library: LibraryStore
    @State private var path = NavigationPath()
    @State private var channel: CatalogService.HotChannel = .tv
    @State private var area: String = "全部地区"
    @State private var year: String = "全部年份"
    @State private var items: [MediaTitle] = []
    @State private var nextStart = 0
    @State private var hasMore = true
    @State private var loading = false
    @State private var loadingMore = false
    @State private var errorMsg = ""
    @State private var searchText = ""
    @FocusState private var searchFocused: Bool

    private let gridColumns = [GridItem(.adaptive(minimum: 106, maximum: 170), spacing: 12)]

    private var filterKey: String { "\(channel.kind)|\(area)|\(year)" }

    var body: some View {
        NavigationStack(path: $path) {
            ZStack(alignment: .top) {
                VStack(spacing: 0) {
                    // Top Search Bar + History Icon (Android 1:1)
                    HStack(spacing: 10) {
                        HStack(spacing: 8) {
                            Image(systemName: "magnifyingglass")
                                .font(.system(size: 15))
                                .foregroundStyle(.secondary)
                            TextField("搜索电影、电视剧", text: $searchText)
                                .font(.system(size: 15))
                                .focused($searchFocused)
                                .submitLabel(.search)
                                .onSubmit { submitSearch() }
                            if !searchText.isEmpty {
                                Button { searchText = "" } label: {
                                    Image(systemName: "xmark.circle.fill")
                                        .foregroundStyle(.secondary)
                                }
                            }
                        }
                        .padding(.horizontal, 14)
                        .padding(.vertical, 9)
                        .background(searchFocused ? Color(red: 0.91, green: 0.96, blue: 0.99) : Color(red: 0.95, green: 0.96, blue: 0.97))
                        .clipShape(Capsule())

                        if searchFocused {
                            Button("搜索") { submitSearch() }
                                .font(.system(size: 15, weight: .semibold))
                                .foregroundStyle(brandBlue)
                        } else {
                            Button {
                                path.append(AppRoute.history)
                            } label: {
                                Image(systemName: "clock.arrow.circlepath")
                                    .font(.system(size: 20))
                                    .foregroundStyle(.primary)
                                    .frame(width: 36, height: 36)
                            }
                        }
                    }
                    .padding(.horizontal, 14)
                    .padding(.top, 6)
                    .padding(.bottom, 4)

                    // Android 1:1 Dropdown Filter Bar: Channel (bold 20pt) + Area + Year
                    HStack(spacing: 10) {
                        Menu {
                            ForEach(CatalogService.HotChannel.allCases) { c in
                                Button {
                                    channel = c
                                } label: {
                                    Label(c.rawValue, systemImage: c == channel ? "checkmark" : "")
                                }
                            }
                        } label: {
                            HStack(spacing: 4) {
                                Text(channel.rawValue)
                                    .font(.system(size: 20, weight: .bold))
                                    .foregroundStyle(.primary)
                                Image(systemName: "chevron.down")
                                    .font(.system(size: 13, weight: .semibold))
                                    .foregroundStyle(.primary)
                            }
                            .padding(.vertical, 8)
                        }

                        Menu {
                            ForEach(CatalogService.hotAreas, id: \.self) { a in
                                Button {
                                    area = a
                                } label: {
                                    Label(a, systemImage: a == area ? "checkmark" : "")
                                }
                            }
                        } label: {
                            let active = area != "全部地区"
                            HStack(spacing: 3) {
                                Text(area)
                                    .font(.system(size: 15, weight: active ? .semibold : .regular))
                                    .foregroundStyle(active ? brandBlue : .secondary)
                                Image(systemName: "chevron.down")
                                    .font(.system(size: 11, weight: .semibold))
                                    .foregroundStyle(active ? brandBlue : .secondary)
                            }
                            .padding(.vertical, 8)
                            .padding(.horizontal, 4)
                        }

                        Menu {
                            ForEach(CatalogService.hotYears, id: \.self) { y in
                                Button {
                                    year = y
                                } label: {
                                    Label(y, systemImage: y == year ? "checkmark" : "")
                                }
                            }
                        } label: {
                            let active = year != "全部年份"
                            HStack(spacing: 3) {
                                Text(year)
                                    .font(.system(size: 15, weight: active ? .semibold : .regular))
                                    .foregroundStyle(active ? brandBlue : .secondary)
                                Image(systemName: "chevron.down")
                                    .font(.system(size: 11, weight: .semibold))
                                    .foregroundStyle(active ? brandBlue : .secondary)
                            }
                            .padding(.vertical, 8)
                            .padding(.horizontal, 4)
                        }

                        Spacer()
                    }
                    .padding(.horizontal, 16)

                    HStack {
                        Text("豆瓣热门")
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                        Spacer()
                        if !items.isEmpty {
                            Text("已加载 \(items.count) 部")
                                .font(.system(size: 11))
                                .foregroundStyle(.tertiary)
                        }
                    }
                    .padding(.horizontal, 16)
                    .padding(.bottom, 6)

                    if loading && items.isEmpty {
                        Spacer()
                        ProgressView("正在加载豆瓣热门片单…")
                        Spacer()
                    } else if !errorMsg.isEmpty && items.isEmpty {
                        Spacer()
                        VStack(spacing: 10) {
                            Text(errorMsg).font(.footnote).foregroundStyle(.secondary)
                            Button("重试") { Task { await reloadHot() } }
                                .buttonStyle(.borderedProminent)
                        }
                        Spacer()
                    } else {
                        ScrollView {
                            LazyVGrid(columns: gridColumns, spacing: 14) {
                                ForEach(Array(items.enumerated()), id: \.element.id) { idx, item in
                                    Button {
                                        searchFocused = false
                                        path.append(AppRoute.detail(item))
                                    } label: {
                                        PosterCardView(title: item)
                                    }
                                    .buttonStyle(.plain)
                                    .onAppear {
                                        if idx >= items.count - 6 && hasMore && !loadingMore {
                                            Task { await loadMoreHot() }
                                        }
                                    }
                                }
                            }
                            .padding(.horizontal, 16)
                            .padding(.top, 4)

                            if loadingMore {
                                ProgressView("正在加载更多…")
                                    .font(.caption)
                                    .padding(.vertical, 16)
                            } else if !hasMore && !items.isEmpty {
                                Text("已到底 · \(items.count) 部")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .padding(.vertical, 16)
                            }
                        }
                        .refreshable { await reloadHot() }
                    }
                }

                // Search History Overlay when search bar is focused
                if searchFocused && !library.searchHistory.isEmpty {
                    VStack(alignment: .leading, spacing: 0) {
                        HStack {
                            Text("搜索历史").font(.caption.bold()).foregroundStyle(.secondary)
                            Spacer()
                            Button("清空") { library.clearSearchHistory() }.font(.caption).foregroundStyle(brandBlue)
                        }
                        .padding(.horizontal, 16).padding(.vertical, 10)
                        Divider()
                        ScrollView {
                            LazyVStack(alignment: .leading, spacing: 0) {
                                ForEach(library.searchHistory, id: \.self) { word in
                                    Button {
                                        searchText = word
                                        submitSearch()
                                    } label: {
                                        HStack {
                                            Image(systemName: "clock").font(.caption).foregroundStyle(.secondary)
                                            Text(word).font(.subheadline).foregroundStyle(.primary)
                                            Spacer()
                                        }
                                        .padding(.horizontal, 16).padding(.vertical, 11)
                                        .contentShape(Rectangle())
                                    }
                                    .buttonStyle(.plain)
                                    Divider().padding(.leading, 16)
                                }
                            }
                        }
                        .frame(maxHeight: 240)
                    }
                    .background(Color(.systemBackground))
                    .clipShape(RoundedRectangle(cornerRadius: 12))
                    .shadow(color: .black.opacity(0.12), radius: 10, y: 4)
                    .padding(.horizontal, 14)
                    .padding(.top, 54)
                }
            }
            .background(Color(.systemBackground))
            .navigationBarHidden(true)
            .appDestinations()
        }
        .task(id: filterKey) { await reloadHot() }
    }

    private func submitSearch() {
        let q = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return }
        searchFocused = false
        library.addSearchHistory(q)
        searchText = ""
        path.append(AppRoute.posterSearch(q))
    }

    private func reloadHot() async {
        loading = true
        errorMsg = ""
        nextStart = 0
        hasMore = true
        do {
            let page = try await CatalogService.shared.fetchDoubanHot(channel: channel, area: area, year: year, start: 0)
            await MainActor.run {
                items = page.items
                nextStart = page.nextStart
                hasMore = page.hasMore
                loading = false
            }
        } catch {
            await MainActor.run { errorMsg = error.localizedDescription; loading = false }
        }
    }

    private func loadMoreHot() async {
        guard !loadingMore && hasMore else { return }
        loadingMore = true
        do {
            let page = try await CatalogService.shared.fetchDoubanHot(channel: channel, area: area, year: year, start: nextStart)
            await MainActor.run {
                var seen = Set(items.map(\.id))
                var added = 0
                for it in page.items where seen.insert(it.id).inserted {
                    items.append(it)
                    added += 1
                }
                nextStart = page.nextStart
                hasMore = page.hasMore && added > 0
                loadingMore = false
            }
        } catch {
            await MainActor.run { loadingMore = false }
        }
    }
}

// MARK: - 2. Catalog Detail Screen (Android 1:1: Poster + Meta + 开始播放 + 加入收藏 + 简介)

struct CatalogDetailScreen: View {
    let item: MediaTitle
    @EnvironmentObject var library: LibraryStore
    @State private var intro: String = ""
    @State private var countries: String = ""
    @State private var actors: String = ""
    @State private var loadingMeta = false

    private var displayIntro: String { !intro.isEmpty ? intro : item.summary }
    private var displayCountries: String { !countries.isEmpty ? countries : item.countries }
    private var displayActors: String { !actors.isEmpty ? actors : item.actors }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                // Header: 116x168 Poster + Title + Metadata
                HStack(alignment: .top, spacing: 18) {
                    RemotePosterImage(urlString: item.cover, titleName: item.name)
                        .frame(width: 116, height: 168)
                        .clipShape(RoundedRectangle(cornerRadius: 12))

                    VStack(alignment: .leading, spacing: 8) {
                        Text(item.name)
                            .font(.system(size: 22, weight: .bold))
                            .foregroundStyle(.primary)

                        if !item.note.isEmpty {
                            Text(item.note)
                                .font(.system(size: 14))
                                .foregroundStyle(.secondary)
                        }

                        if !displayCountries.isEmpty {
                            Text("制片国家/地区：\(displayCountries)")
                                .font(.system(size: 13))
                                .foregroundStyle(.secondary)
                        }

                        if !displayActors.isEmpty {
                            Text("主演：\(displayActors)")
                                .font(.system(size: 13))
                                .foregroundStyle(.secondary)
                                .lineLimit(3)
                        }
                    }
                    Spacer(minLength: 0)
                }

                // Primary CTA: 开始播放 -> Aggregate Source Search
                NavigationLink(value: AppRoute.aggregateSearch(item.name)) {
                    Text("开始播放")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(.white)
                        .frame(maxWidth: .infinity)
                        .frame(height: 50)
                        .background(brandBlue)
                        .clipShape(Capsule())
                }
                .padding(.top, 20)

                // Secondary CTA: 加入收藏 / 取消收藏
                Button {
                    library.toggleFavorite(item)
                } label: {
                    let saved = library.isFavorite(item)
                    Text(saved ? "取消收藏" : "加入收藏")
                        .font(.system(size: 16, weight: .medium))
                        .foregroundStyle(saved ? .secondary : brandBlue)
                        .frame(maxWidth: .infinity)
                        .frame(height: 50)
                        .background(Color(red: 0.95, green: 0.96, blue: 0.97))
                        .clipShape(Capsule())
                }
                .padding(.top, 10)

                // Synopsis Section
                Text("简介")
                    .font(.system(size: 18, weight: .bold))
                    .padding(.top, 22)
                    .padding(.bottom, 8)

                Text(displayIntro.isEmpty ? (loadingMeta ? "正在读取简介…" : "暂无简介") : displayIntro)
                    .font(.system(size: 15))
                    .foregroundStyle(.secondary)
                    .lineSpacing(5)
            }
            .padding(20)
        }
        .background(Color(.systemBackground))
        .navigationTitle("影视详情")
        .navigationBarTitleDisplayMode(.inline)
        .task {
            let doubanId = item.key.hasPrefix("douban:") ? String(item.key.dropFirst(7)) : item.remoteId
            guard !doubanId.isEmpty, doubanId.allSatisfy(\.isNumber) else { return }
            loadingMeta = true
            let meta = await CatalogService.shared.fetchDoubanMeta(doubanId: doubanId)
            await MainActor.run {
                if !meta.intro.isEmpty { intro = meta.intro }
                if !meta.countries.isEmpty { countries = meta.countries }
                if !meta.actors.isEmpty { actors = meta.actors }
                loadingMeta = false
            }
        }
    }
}

// MARK: - 3. Poster Search Screen (Android 1:1: Search -> Poster Grid -> Detail -> Aggregate Sources)

struct PosterSearchScreen: View {
    let initialQuery: String
    @EnvironmentObject var library: LibraryStore
    @State private var query = ""
    @State private var posters: [MediaTitle] = []
    @State private var pending = 0
    @State private var totalSources = 0
    @State private var searchTask: Task<Void, Never>?

    private let gridColumns = [GridItem(.adaptive(minimum: 106, maximum: 170), spacing: 12)]

    var body: some View {
        VStack(spacing: 0) {
            // Top inline search bar
            HStack(spacing: 8) {
                HStack(spacing: 6) {
                    Image(systemName: "magnifyingglass").font(.system(size: 14)).foregroundStyle(.secondary)
                    TextField("搜索片名", text: $query)
                        .font(.system(size: 15))
                        .submitLabel(.search)
                        .onSubmit { startPosterSearch(query) }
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

                Button("搜索") { startPosterSearch(query) }
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(brandBlue)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 8)

            HStack {
                Text(pending > 0 ? "正在汇总海报 \(totalSources - pending)/\(totalSources) · 已找到 \(posters.count) 部" : "已找到 \(posters.count) 部相关影视")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                Spacer()
                if !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    NavigationLink(value: AppRoute.aggregateSearch(query)) {
                        Text("直接找源 ›")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(brandBlue)
                    }
                }
            }
            .padding(.horizontal, 16)
            .padding(.bottom, 8)

            Divider()

            if posters.isEmpty && pending > 0 {
                Spacer()
                ProgressView("正在搜索全网片源…")
                Spacer()
            } else if posters.isEmpty {
                Spacer()
                VStack(spacing: 10) {
                    Text("未找到相关影视").font(.headline)
                    Button("重试") { startPosterSearch(query) }.buttonStyle(.borderedProminent)
                }
                Spacer()
            } else {
                ScrollView {
                    LazyVGrid(columns: gridColumns, spacing: 14) {
                        ForEach(posters) { item in
                            NavigationLink(value: AppRoute.detail(item)) {
                                PosterCardView(title: item)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(16)
                }
            }
        }
        .background(Color(.systemBackground))
        .navigationTitle("搜索结果")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            if query.isEmpty {
                query = initialQuery
                startPosterSearch(initialQuery)
            }
        }
        .onDisappear { searchTask?.cancel() }
    }

    private func startPosterSearch(_ raw: String) {
        let keyword = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !keyword.isEmpty else { return }
        library.addSearchHistory(keyword)
        searchTask?.cancel()
        let enabled = library.sources.filter(\.enabled)
        posters = []
        totalSources = enabled.count
        pending = enabled.count

        searchTask = Task {
            let matchKey = TextFormat.titleKey(keyword)
            await withTaskGroup(of: [MediaTitle].self) { group in
                for src in enabled {
                    group.addTask {
                        (try? await CatalogService.shared.search(source: src, keyword: keyword)) ?? []
                    }
                }
                var byKey: [String: MediaTitle] = [:]
                for await batch in group {
                    if Task.isCancelled { return }
                    for item in batch {
                        let k = TextFormat.titleKey(item.name)
                        guard !k.isEmpty else { continue }
                        if var existing = byKey[k] {
                            if existing.cover.isEmpty && !item.cover.isEmpty { existing.cover = item.cover }
                            if existing.summary.isEmpty && !item.summary.isEmpty { existing.summary = item.summary }
                            byKey[k] = existing
                        } else {
                            var clean = item
                            clean.key = "search:\(k)"
                            byKey[k] = clean
                        }
                    }
                    let sorted = byKey.values.sorted { a, b in
                        let ae = TextFormat.titleKey(a.name) == matchKey
                        let be = TextFormat.titleKey(b.name) == matchKey
                        if ae != be { return ae }
                        return a.name.count < b.name.count
                    }
                    await MainActor.run {
                        posters = sorted
                        pending = max(0, pending - 1)
                    }
                }
            }
            await MainActor.run { pending = 0 }
        }
    }
}

// MARK: - 4. Aggregate Source Search Screen (Android 1:1 Compact Expandable Source Rows)

struct AggregateSearchScreen: View {
    let initialQuery: String
    @EnvironmentObject var library: LibraryStore
    @State private var query = ""
    @State private var buckets: [SourceSearchBucket] = []
    @State private var searching = false
    @State private var searchTask: Task<Void, Never>?
    @State private var activePlayer: PlayerLaunch?

    private var passedCount: Int { buckets.filter(\.verified).count }
    private var doneCount: Int { buckets.filter { $0.status != "检索中…" && $0.status != "首集测速中…" && $0.status != "等待中" }.count }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Text("\(doneCount)/\(buckets.count) · \(searching ? "检索中" : "检索完成") · \(passedCount) 个来源首集通过")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                Spacer()
                if searching {
                    Button("停止") { searchTask?.cancel(); searching = false }
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(brandBlue)
                } else {
                    Button("重测") { startSearch(query) }
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(brandBlue)
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)

            Divider()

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
        .navigationTitle(initialQuery)
        .navigationBarTitleDisplayMode(.inline)
        .fullScreenCover(item: $activePlayer) { launch in
            PlayerScreen(launch: launch)
        }
        .onAppear {
            if query.isEmpty {
                query = initialQuery
                startSearch(initialQuery)
            }
        }
        .onDisappear { searchTask?.cancel() }
    }

    private func startSearch(_ raw: String) {
        let keyword = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !keyword.isEmpty else { return }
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

// MARK: - 5. Favorites Tab (Android 1:1: Cloud Sync Bar + Quick Unfollow X + Watch Progress)

struct FavoritesTabView: View {
    @EnvironmentObject var library: LibraryStore
    @State private var path = NavigationPath()
    @State private var syncing = false

    private let gridColumns = [GridItem(.adaptive(minimum: 106, maximum: 170), spacing: 12)]

    var body: some View {
        NavigationStack(path: $path) {
            VStack(spacing: 0) {
                HStack {
                    Text(library.davConfig.enabled ? "WebDAV · \(library.davStatus)" : "本机收藏（可在我的开启 WebDAV 同步）")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                    Spacer()
                    if library.davConfig.enabled {
                        Button {
                            Task { await syncNow() }
                        } label: {
                            HStack(spacing: 4) {
                                Image(systemName: "arrow.triangle.2.circlepath")
                                Text(syncing ? "同步中" : "同步")
                            }
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(brandBlue)
                        }
                        .disabled(syncing)
                    }
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 8)

                Divider()

                if library.favorites.isEmpty {
                    Spacer()
                    VStack(spacing: 10) {
                        Image(systemName: "bookmark").font(.system(size: 40)).foregroundStyle(.secondary)
                        Text("暂无收藏").font(.headline)
                        Text("在影视详情或播放页点击「加入收藏」即可保存到这里。").font(.footnote).foregroundStyle(.secondary)
                    }
                    Spacer()
                } else {
                    ScrollView {
                        LazyVGrid(columns: gridColumns, spacing: 14) {
                            ForEach(library.favorites) { item in
                                ZStack(alignment: .topTrailing) {
                                    Button {
                                        path.append(AppRoute.detail(item))
                                    } label: {
                                        PosterCardView(title: item, subtitleOverride: watchSummary(for: item))
                                    }
                                    .buttonStyle(.plain)

                                    Button {
                                        library.toggleFavorite(item)
                                    } label: {
                                        Image(systemName: "xmark")
                                            .font(.system(size: 10, weight: .bold))
                                            .foregroundStyle(.secondary)
                                            .frame(width: 24, height: 24)
                                            .background(Color.white.opacity(0.9))
                                            .clipShape(Circle())
                                    }
                                    .padding(6)
                                }
                            }
                        }
                        .padding(16)
                    }
                }
            }
            .background(Color(.systemBackground))
            .navigationTitle("收藏")
            .navigationBarTitleDisplayMode(.inline)
            .appDestinations()
        }
    }

    private func watchSummary(for item: MediaTitle) -> String? {
        let wk = TextFormat.titleKey(item.name)
        guard let rec = library.history.first(where: { TextFormat.titleKey($0.title.name) == wk }) else { return nil }
        return "\(rec.episodeName) · 看到 \(TextFormat.clock(rec.seconds))"
    }

    private func syncNow() async {
        syncing = true
        do {
            let res = try await CatalogService.shared.syncWebDav(config: library.davConfig, favorites: library.favorites, history: library.history)
            await MainActor.run {
                library.favorites = res.favorites
                library.history = res.history
                library.davStatus = "同步成功"
                syncing = false
            }
        } catch {
            await MainActor.run { library.davStatus = "同步失败"; syncing = false }
        }
    }
}

// MARK: - 6. Profile Tab (Android 1:1)

struct ProfileTabView: View {
    @EnvironmentObject var library: LibraryStore
    @EnvironmentObject var downloader: DownloadEngine
    @State private var path = NavigationPath()
    @State private var showDavSheet = false
    @State private var syncing = false

    var body: some View {
        NavigationStack(path: $path) {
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

                    NavigationLink(value: AppRoute.history) {
                        profileRow(icon: "clock.arrow.circlepath", title: "观看历史", trailing: library.history.isEmpty ? "" : "\(library.history.count)")
                    }
                    .buttonStyle(.plain)

                    NavigationLink(value: AppRoute.downloads) {
                        let cnt = downloader.tasks.count
                        profileRow(icon: "arrow.down.to.line", title: cnt > 0 ? "离线下载 (\(cnt))" : "离线下载", trailing: "")
                    }
                    .buttonStyle(.plain)

                    NavigationLink(value: AppRoute.sources) {
                        profileRow(icon: "server.rack", title: "片源管理", trailing: "\(library.sources.filter(\.enabled).count)/\(library.sources.count)")
                    }
                    .buttonStyle(.plain)

                    Button { showDavSheet = true } label: {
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
                        Button { Task { await runSync() } } label: {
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
            .appDestinations()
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
                Text(trailing).font(.system(size: 13)).foregroundStyle(.secondary)
            }
            Image(systemName: "chevron.right").font(.system(size: 13)).foregroundStyle(.tertiary)
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 15)
        .contentShape(Rectangle())
    }

    private func runSync() async {
        syncing = true
        do {
            let res = try await CatalogService.shared.syncWebDav(config: library.davConfig, favorites: library.favorites, history: library.history)
            await MainActor.run {
                library.favorites = res.favorites
                library.history = res.history
                library.davStatus = "同步成功"
                syncing = false
            }
        } catch {
            await MainActor.run { library.davStatus = "同步失败：\(error.localizedDescription)"; syncing = false }
        }
    }
}

// MARK: - Downloads, History, Sources, WebDAV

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
    @EnvironmentObject var library: LibraryStore
    var body: some View {
        List(library.history) { rec in
            NavigationLink(value: AppRoute.aggregateSearch(rec.title.name)) {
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
