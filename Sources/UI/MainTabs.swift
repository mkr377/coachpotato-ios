import SwiftUI
import UIKit
import UniformTypeIdentifiers

// MARK: - Authenticated Poster Loader (Fixes Douban 403 Hotlink Protection)

final class PosterImageLoader {
    static let shared = PosterImageLoader()
    private let cache = NSCache<NSString, UIImage>()
    private let session: URLSession
    private let doubanArtUA = "Mozilla/5.0 (Linux; Android) Coachpotato/0.5.10"
    private let defaultUA = "Coachpotato/0.5.10"

    private init() {
        cache.countLimit = 240
        let cfg = URLSessionConfiguration.default
        cfg.timeoutIntervalForRequest = 8
        cfg.httpMaximumConnectionsPerHost = 12
        self.session = URLSession(configuration: cfg, delegate: PermissiveMediaTLSDelegate.shared, delegateQueue: nil)
    }

    func load(urlString: String) async -> UIImage? {
        var normalized = urlString.trimmingCharacters(in: .whitespacesAndNewlines)
        if normalized.hasPrefix("//") { normalized = "https:\(normalized)" }
        else if normalized.hasPrefix("http://") { normalized = "https://" + normalized.dropFirst(7) }
        guard !normalized.isEmpty else { return nil }
        if let hit = cache.object(forKey: normalized as NSString) { return hit }
        guard let url = URL(string: normalized) else { return nil }
        var req = URLRequest(url: url)
        let host = (url.host ?? "").lowercased()
        if host == "doubanio.com" || host.hasSuffix(".doubanio.com") {
            req.setValue("https://movie.douban.com/", forHTTPHeaderField: "Referer")
            req.setValue(doubanArtUA, forHTTPHeaderField: "User-Agent")
        } else {
            req.setValue(defaultUA, forHTTPHeaderField: "User-Agent")
        }
        req.setValue("image/webp,image/apng,image/*,*/*;q=0.8", forHTTPHeaderField: "Accept")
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
    var preferDouban: Bool = false
    @EnvironmentObject var library: LibraryStore
    @State private var image: UIImage?
    @State private var loadedKey = ""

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
                    .foregroundStyle(.secondary.opacity(0.4))
            }
        }
        .clipped()
        .task(id: "\(urlString)|\(titleName)|\(preferDouban)") {
            let key = "\(urlString)|\(titleName)|\(preferDouban)"
            if loadedKey == key && image != nil { return }
            var candidates: [String] = []
            if !urlString.isEmpty { candidates.append(urlString) }
            let cached = library.cachedCover(forTitleName: titleName)
            if !cached.isEmpty && !candidates.contains(cached) { candidates.append(cached) }
            var loadedFromUrl = ""
            for c in candidates {
                if let img = await PosterImageLoader.shared.load(urlString: c) {
                    await MainActor.run { self.image = img; self.loadedKey = key }
                    loadedFromUrl = c
                    if c != urlString {
                        await MainActor.run { library.updateCover(forTitleName: titleName, cover: c) }
                    }
                    break
                }
            }
            if loadedFromUrl.isEmpty {
                if let fallback = await CatalogService.shared.repairPoster(title: titleName, sources: library.sources),
                   let img = await PosterImageLoader.shared.load(urlString: fallback) {
                    await MainActor.run {
                        self.image = img
                        self.loadedKey = key
                        library.updateCover(forTitleName: titleName, cover: fallback)
                    }
                }
            } else if preferDouban && !loadedFromUrl.lowercased().contains("doubanio.com") {
                if let douban = await CatalogService.shared.fetchDoubanPoster(title: titleName),
                   let img = await PosterImageLoader.shared.load(urlString: douban) {
                    await MainActor.run {
                        self.image = img
                        self.loadedKey = key
                        library.updateCover(forTitleName: titleName, cover: douban)
                    }
                }
            }
        }
    }
}

struct MarqueeText: View {
    let text: String
    var font: Font = .system(size: 12)
    var color: Color = .secondary

    @State private var textWidth: CGFloat = 0
    @State private var containerWidth: CGFloat = 0
    @State private var animate = false

    private let gap: CGFloat = 28
    private var shouldScroll: Bool { textWidth > containerWidth + 2 && containerWidth > 10 }

    var body: some View {
        GeometryReader { geo in
            ZStack(alignment: .leading) {
                if shouldScroll {
                    HStack(spacing: gap) {
                        label
                        label
                    }
                    .fixedSize(horizontal: true, vertical: false)
                    .offset(x: animate ? -(textWidth + gap) : 0)
                    .animation(
                        animate
                            ? .linear(duration: max(4.0, Double(textWidth + gap) / 36.0)).repeatForever(autoreverses: false)
                            : .default,
                        value: animate
                    )
                } else {
                    label
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
            }
            .onAppear {
                containerWidth = geo.size.width
                restartIfNeeded()
            }
            .onChange(of: geo.size.width) { newW in
                containerWidth = newW
                restartIfNeeded()
            }
            .onChange(of: text) { _ in
                animate = false
                restartIfNeeded()
            }
        }
        .frame(height: 16)
        .clipped()
        .background(
            label
                .fixedSize(horizontal: true, vertical: false)
                .background(
                    GeometryReader { tg in
                        Color.clear
                            .onAppear {
                                textWidth = tg.size.width
                                restartIfNeeded()
                            }
                            .onChange(of: tg.size.width) { newW in
                                textWidth = newW
                                restartIfNeeded()
                            }
                    }
                )
                .hidden()
        )
    }

    private var label: some View {
        Text(text)
            .font(font)
            .foregroundStyle(color)
            .lineLimit(1)
    }

    private func restartIfNeeded() {
        animate = false
        guard textWidth > containerWidth + 2 && containerWidth > 10 else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
            if textWidth > containerWidth + 2 {
                animate = true
            }
        }
    }
}

struct SubPageHeader<Trailing: View>: View {
    let title: String
    @ViewBuilder let trailing: () -> Trailing

    init(_ title: String, @ViewBuilder trailing: @escaping () -> Trailing = { EmptyView() }) {
        self.title = title
        self.trailing = trailing
    }

    var body: some View {
        HStack(alignment: .center) {
            Text(title)
                .font(.system(size: 20, weight: .bold))
                .foregroundStyle(.primary)
                .lineLimit(1)
            Spacer()
            trailing()
        }
        .padding(.horizontal, 16)
        .frame(height: 52)
        .background(Color(.systemBackground))
    }
}

struct PosterCardView: View {
    let title: MediaTitle
    var subtitleOverride: String? = nil
    var marqueeSubtitle: Bool = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            RemotePosterImage(urlString: title.cover, titleName: title.name, preferDouban: marqueeSubtitle)
                .aspectRatio(0.71, contentMode: .fit)
                .clipShape(RoundedRectangle(cornerRadius: 10))

            Text(title.name)
                .font(.system(size: 14))
                .lineLimit(2, reservesSpace: true)
                .multilineTextAlignment(.leading)
                .foregroundStyle(.primary)
                .padding(.top, 8)

            let sub = subtitleOverride ?? title.note
            if marqueeSubtitle {
                MarqueeText(text: sub, font: .system(size: 12), color: .secondary)
                    .padding(.top, 3)
            } else {
                Text(sub)
                    .font(.system(size: 12))
                    .lineLimit(1)
                    .foregroundStyle(.secondary)
                    .padding(.top, 3)
            }
        }
    }
}

// MARK: - 1. Home Tab (Android 1:1)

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
    @State private var anchorFrames: [String: CGRect] = [:]
    @State private var activeDropdown: AnchorDropdownState?

    private let gridColumns = [GridItem(.adaptive(minimum: 106, maximum: 170), spacing: 12)]
    private var filterKey: String { "\(channel.kind)|\(area)|\(year)" }

    var body: some View {
        NavigationStack(path: $path) {
            GeometryReader { rootGeo in
                ZStack(alignment: .top) {
                    VStack(spacing: 0) {
                        // Search capsule + History icon
                        HStack(spacing: 10) {
                            HStack(spacing: 8) {
                                Image(systemName: "magnifyingglass")
                                    .font(.system(size: 15))
                                    .foregroundStyle(.secondary)
                                TextField("搜索电影、电视剧", text: $searchText)
                                    .font(.system(size: 14))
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
                                    .foregroundStyle(.primary)
                            } else {
                                Button { path.append(AppRoute.history) } label: {
                                    Image(systemName: "clock.arrow.circlepath")
                                        .font(.system(size: 20))
                                        .foregroundStyle(.primary)
                                        .frame(width: 36, height: 36)
                                }
                            }
                        }
                        .padding(.horizontal, 12)
                        .padding(.top, 6)
                        .padding(.bottom, 2)

                        // Android 1:1 Custom Dropdown Filter Row
                        HStack(spacing: 10) {
                            Button {
                                searchFocused = false
                                if activeDropdown != nil { activeDropdown = nil; return }
                                activeDropdown = AnchorDropdownState(
                                    items: CatalogService.HotChannel.allCases.map { AnchorDropdownItem($0.rawValue) },
                                    selectedId: channel.rawValue,
                                    anchorFrame: anchorFrames["hot-channel"] ?? .zero,
                                    minWidth: 168,
                                    maxHeight: 0,
                                    alignTrailing: false
                                ) { picked in
                                    if let c = CatalogService.HotChannel(rawValue: picked) { channel = c }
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
                            .buttonStyle(.plain)
                            .trackDropdownAnchor("hot-channel", in: .named("home-root"))

                            Button {
                                searchFocused = false
                                if activeDropdown != nil { activeDropdown = nil; return }
                                activeDropdown = AnchorDropdownState(
                                    items: CatalogService.hotAreas.map { AnchorDropdownItem($0) },
                                    selectedId: area,
                                    anchorFrame: anchorFrames["hot-area"] ?? .zero,
                                    minWidth: 132,
                                    maxHeight: 344,
                                    alignTrailing: false
                                ) { picked in area = picked }
                            } label: {
                                let active = area != "全部地区"
                                HStack(spacing: 3) {
                                    Text(area)
                                        .font(.system(size: 15))
                                        .foregroundStyle(active ? brandBlue : .secondary)
                                    Image(systemName: "chevron.down")
                                        .font(.system(size: 11, weight: .semibold))
                                        .foregroundStyle(active ? brandBlue : .secondary)
                                }
                                .padding(.vertical, 8)
                                .padding(.horizontal, 4)
                            }
                            .buttonStyle(.plain)
                            .trackDropdownAnchor("hot-area", in: .named("home-root"))

                            Button {
                                searchFocused = false
                                if activeDropdown != nil { activeDropdown = nil; return }
                                activeDropdown = AnchorDropdownState(
                                    items: CatalogService.hotYears.map { AnchorDropdownItem($0) },
                                    selectedId: year,
                                    anchorFrame: anchorFrames["hot-year"] ?? .zero,
                                    minWidth: 132,
                                    maxHeight: 344,
                                    alignTrailing: false
                                ) { picked in year = picked }
                            } label: {
                                let active = year != "全部年份"
                                HStack(spacing: 3) {
                                    Text(year)
                                        .font(.system(size: 15))
                                        .foregroundStyle(active ? brandBlue : .secondary)
                                    Image(systemName: "chevron.down")
                                        .font(.system(size: 11, weight: .semibold))
                                        .foregroundStyle(active ? brandBlue : .secondary)
                                }
                                .padding(.vertical, 8)
                                .padding(.horizontal, 4)
                            }
                            .buttonStyle(.plain)
                            .trackDropdownAnchor("hot-year", in: .named("home-root"))

                            Spacer()
                        }
                        .padding(.horizontal, 16)

                        HStack {
                            Text("豆瓣热门")
                                .font(.system(size: 12))
                                .foregroundStyle(.secondary)
                            Spacer()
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
                            .scrollDismissesKeyboard(.immediately)
                            .refreshable { await reloadHot() }
                        }
                    }

                    // Tap anywhere outside the search bar/history dropdown to blur & dismiss keyboard
                    if searchFocused {
                        Color.black.opacity(0.001)
                            .padding(.top, 52)
                            .contentShape(Rectangle())
                            .onTapGesture {
                                searchFocused = false
                                dismissKeyboard()
                            }
                    }

                    // Search history dropdown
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
                        .padding(.top, 52)
                    }

                    if let dd = activeDropdown {
                        AnchorDropdownOverlay(state: dd, containerSize: rootGeo.size) {
                            activeDropdown = nil
                        }
                    }
                }
                .coordinateSpace(name: "home-root")
                .onPreferenceChange(AnchorFramePreferenceKey.self) { anchorFrames = $0 }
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

// MARK: - 2. Catalog Detail Screen (Android 1:1)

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
        VStack(spacing: 0) {
            SubPageHeader("影视详情")
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                HStack(alignment: .top, spacing: 18) {
                    RemotePosterImage(urlString: item.cover, titleName: item.name)
                        .frame(width: 116, height: 168)
                        .clipShape(RoundedRectangle(cornerRadius: 12))

                    VStack(alignment: .leading, spacing: 6) {
                        Text(item.name)
                            .font(.system(size: 22, weight: .bold))
                            .foregroundStyle(.primary)

                        if !item.note.isEmpty {
                            Text(item.note)
                                .font(.system(size: 14))
                                .foregroundStyle(.secondary)
                                .padding(.top, 2)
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

                // Primary blue pill CTA: 开始播放
                NavigationLink(value: AppRoute.aggregateSearch(item.name)) {
                    Text("开始播放")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(.white)
                        .frame(maxWidth: .infinity)
                        .frame(height: 50)
                        .background(brandBlue)
                        .clipShape(Capsule())
                }
                .padding(.top, 18)

                // Clean text button: 加入收藏 / 取消收藏 (matches Android)
                Button {
                    library.toggleFavorite(item)
                } label: {
                    let saved = library.isFavorite(item)
                    Text(saved ? "取消收藏" : "加入收藏")
                        .font(.system(size: 16, weight: .medium))
                        .foregroundStyle(brandBlue)
                        .frame(maxWidth: .infinity)
                        .frame(height: 48)
                }

                Text("简介")
                    .font(.system(size: 18, weight: .bold))
                    .padding(.top, 16)
                    .padding(.bottom, 8)

                Text(displayIntro.isEmpty ? (loadingMeta ? "正在读取简介…" : "暂无简介") : displayIntro)
                    .font(.system(size: 15))
                    .foregroundStyle(.secondary)
                    .lineSpacing(4)
            }
            .padding(20)
            }
        }
        .background(Color(.systemBackground))
        .navigationBarHidden(true)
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

// MARK: - 3. Poster Search Screen (Android 1:1)

struct PosterSearchScreen: View {
    let initialQuery: String
    @EnvironmentObject var library: LibraryStore
    @State private var query = ""
    @State private var posters: [MediaTitle] = []
    @State private var pending = 0
    @State private var totalSources = 0
    @State private var searchTask: Task<Void, Never>?
    @State private var showEditAlert = false
    @State private var editDraft = ""

    private let gridColumns = [GridItem(.adaptive(minimum: 106, maximum: 170), spacing: 12)]

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            SubPageHeader("搜索结果")
            // Android 1:1 header: Bold keyword + "修改搜索词" button
            HStack(alignment: .center) {
                Text(query)
                    .font(.system(size: 21, weight: .bold))
                    .lineLimit(2)
                    .foregroundStyle(.primary)
                Spacer()
                Button("修改搜索词") {
                    editDraft = query
                    showEditAlert = true
                }
                .font(.system(size: 14, weight: .medium))
                .foregroundStyle(brandBlue)
            }
            .padding(.horizontal, 16)
            .padding(.top, 8)
            .padding(.bottom, 4)

            Text(progressText)
                .font(.system(size: 13))
                .foregroundStyle(.secondary)
                .padding(.horizontal, 16)
                .padding(.bottom, 10)

            if posters.isEmpty && pending > 0 {
                Spacer()
                HStack { Spacer(); ProgressView(); Spacer() }
                Spacer()
            } else if posters.isEmpty {
                Button("重试") { startPosterSearch(query) }
                    .font(.system(size: 15, weight: .medium))
                    .foregroundStyle(brandBlue)
                    .frame(maxWidth: .infinity)
                    .frame(height: 48)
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
                    .padding(.horizontal, 16)
                    .padding(.top, 4)
                    .padding(.bottom, 20)
                }
            }
        }
        .background(Color(.systemBackground))
        .navigationBarHidden(true)
        .alert("修改搜索词", isPresented: $showEditAlert) {
            TextField("输入片名", text: $editDraft)
            Button("取消", role: .cancel) {}
            Button("搜索") {
                let q = editDraft.trimmingCharacters(in: .whitespacesAndNewlines)
                if !q.isEmpty {
                    query = q
                    startPosterSearch(q)
                }
            }
        }
        .onAppear {
            if query.isEmpty {
                query = initialQuery
                startPosterSearch(initialQuery)
            }
        }
        .onDisappear { searchTask?.cancel() }
    }

    private var progressText: String {
        let base = "搜索进度 \(totalSources - pending)/\(totalSources)"
        if posters.isEmpty && pending > 0 { return base }
        if posters.isEmpty { return "\(base) · 暂未取得结果" }
        return "\(base) · 找到 \(posters.count) 部相关作品"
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
                            clean.note = item.note.replacingOccurrences(of: "\(item.sourceName) · ", with: "")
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

// MARK: - 4. Aggregate Source Search Screen (Android 1:1 Clean Rows + More Menu + Stop Count)

struct AggregateSearchScreen: View {
    let initialQuery: String
    @EnvironmentObject var library: LibraryStore
    @State private var query = ""
    @State private var buckets: [SourceSearchBucket] = []
    @State private var searching = false
    @State private var searchTask: Task<Void, Never>?
    @State private var activePlayer: PlayerLaunch?
    @State private var showEditAlert = false
    @State private var editDraft = ""
    @State private var errorAlertTitle = ""
    @State private var errorAlertMsg = ""
    @State private var showErrorAlert = false

    private var passedCount: Int { buckets.filter(\.verified).count }
    private var doneCount: Int { buckets.filter { $0.status != "检索中" && $0.status != "检测首集" && $0.status != "等待中" }.count }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            SubPageHeader("播放来源")
            Text("已启用 \(library.sources.filter(\.enabled).count) 个片源")
                .font(.system(size: 13))
                .foregroundStyle(.secondary)
                .padding(.horizontal, 20)
                .padding(.top, 8)

            Text("搜索进度 \(doneCount)/\(buckets.count) · \(searching ? "检索中" : "检索完成")\n\(passedCount) 个来源首集通过")
                .font(.system(size: 13))
                .foregroundStyle(.secondary)
                .padding(.horizontal, 20)
                .padding(.top, 4)

            Button {
                if searching {
                    searchTask?.cancel()
                    searching = false
                } else {
                    editDraft = query
                    showEditAlert = true
                }
            } label: {
                Text(searching ? "停止搜索" : "修改搜索词")
                    .font(.system(size: 15, weight: .medium))
                    .foregroundStyle(brandBlue)
                    .frame(maxWidth: .infinity)
                    .frame(height: 44)
            }

            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    Text("播放来源")
                        .font(.system(size: 23, weight: .bold))
                        .padding(.top, 6)
                    Text(query)
                        .font(.system(size: 13))
                        .foregroundStyle(.secondary)
                        .padding(.top, 4)
                        .padding(.bottom, 10)

                    LazyVStack(spacing: 10) {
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
                                                .font(.system(size: 16, weight: .semibold))
                                                .foregroundStyle(.primary)
                                            Text(b.speedText.isEmpty ? b.status : "\(b.status) · \(b.speedText)")
                                                .font(.system(size: 13))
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
                                .contextMenu {
                                    Button("重新搜索") { retrySingle(b.source) }
                                    if !b.error.isEmpty {
                                        Button("错误详情") {
                                            errorAlertTitle = b.source.name
                                            errorAlertMsg = b.error
                                            showErrorAlert = true
                                        }
                                    }
                                }

                                if b.expanded && !b.items.isEmpty {
                                    Divider().padding(.horizontal, 14)
                                    VStack(spacing: 0) {
                                        ForEach(b.items) { item in
                                            Button {
                                                let wk = TextFormat.titleKey(item.name)
                                                let rec = library.history.first { TextFormat.titleKey($0.title.name) == wk }
                                                activePlayer = PlayerLaunch(
                                                    title: item,
                                                    source: b.source,
                                                    initialLines: [],
                                                    initialLineIndex: 0,
                                                    initialEpisodeIndex: 0,
                                                    startSeconds: rec?.seconds ?? 0,
                                                    isOffline: false,
                                                    resumeEpisodeName: rec?.episodeName ?? "",
                                                    resumeLineName: rec?.lineName ?? ""
                                                )
                                            } label: {
                                                HStack(spacing: 12) {
                                                    RemotePosterImage(urlString: item.cover, titleName: item.name)
                                                        .frame(width: 46, height: 62)
                                                        .clipShape(RoundedRectangle(cornerRadius: 7))
                                                    VStack(alignment: .leading, spacing: 4) {
                                                        Text(item.name)
                                                            .font(.system(size: 15, weight: .medium))
                                                            .foregroundStyle(.primary)
                                                            .lineLimit(1)
                                                        if !item.note.isEmpty {
                                                            Text(item.note)
                                                                .font(.system(size: 13))
                                                                .foregroundStyle(.secondary)
                                                                .lineLimit(1)
                                                        }
                                                    }
                                                    Spacer()
                                                    Image(systemName: "play.circle.fill")
                                                        .font(.system(size: 26))
                                                        .foregroundStyle(brandBlue)
                                                }
                                                .padding(.horizontal, 14)
                                                .padding(.vertical, 10)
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
                }
                .padding(.horizontal, 20)
                .padding(.bottom, 24)
            }
        }
        .background(Color(.systemBackground))
        .navigationBarHidden(true)
        .fullScreenCover(item: $activePlayer) { launch in
            PlayerScreen(launch: launch)
        }
        .alert("修改搜索词", isPresented: $showEditAlert) {
            TextField("输入片名", text: $editDraft)
            Button("取消", role: .cancel) {}
            Button("搜索") {
                let q = editDraft.trimmingCharacters(in: .whitespacesAndNewlines)
                if !q.isEmpty { query = q; startSearch(q) }
            }
        }
        .alert(errorAlertTitle, isPresented: $showErrorAlert) {
            Button("关闭", role: .cancel) {}
        } message: {
            Text(errorAlertMsg)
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
        let stopGoal = library.searchStopCount
        buckets = enabled.map { SourceSearchBucket(source: $0, status: "检索中") }
        searching = true

        searchTask = Task {
            await withTaskGroup(of: Void.self) { group in
                for src in enabled {
                    group.addTask {
                        await runOneSource(src, keyword: keyword, stopGoal: stopGoal)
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

    private func retrySingle(_ src: VideoSource) {
        Task {
            await updateBucket(src.id) { b in b.status = "检索中"; b.speedText = ""; b.error = ""; b.verified = false; b.items = [] }
            await runOneSource(src, keyword: query, stopGoal: 0)
        }
    }

    private func runOneSource(_ src: VideoSource, keyword: String, stopGoal: Int) async {
        do {
            let found = try await CatalogService.shared.search(source: src, keyword: keyword)
            if Task.isCancelled { return }
            if found.isEmpty {
                await updateBucket(src.id) { $0.status = "无结果" }
                return
            }
            await updateBucket(src.id) { b in b.items = found; b.status = "检测首集" }
            let lines = try await CatalogService.shared.fetchLines(source: src, item: found[0])
            guard let firstEp = lines.first?.episodes.first else {
                await updateBucket(src.id) { $0.status = "首集失败" }
                return
            }
            let bps = try await CatalogService.shared.probeSpeed(mediaUrl: firstEp.url)
            await updateBucket(src.id) { b in
                b.verified = true
                b.status = "首集通过"
                b.speedText = TextFormat.speed(bps)
            }
            if stopGoal > 0 {
                let reached = await MainActor.run { buckets.filter(\.verified).count >= stopGoal }
                if reached {
                    await MainActor.run {
                        searchTask?.cancel()
                        searching = false
                    }
                }
            }
        } catch {
            if Task.isCancelled { return }
            await updateBucket(src.id) { b in
                b.error = error.localizedDescription
                b.status = "首集失败"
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

// MARK: - 5. Favorites Tab (Android 1:1)

struct FavoritesTabView: View {
    @EnvironmentObject var library: LibraryStore
    @State private var path = NavigationPath()
    @State private var syncing = false
    @State private var activePlayer: PlayerLaunch?
    @State private var showDavSheet = false

    private let gridColumns = [GridItem(.adaptive(minimum: 106, maximum: 170), spacing: 12)]

    private var visibleDavStatus: String {
        let s = library.davStatus.trimmingCharacters(in: .whitespacesAndNewlines)
        if s == "已开启" { return "" }
        return s
    }

    var body: some View {
        NavigationStack(path: $path) {
            VStack(spacing: 0) {
                // Match Android followCloudBar: no "收藏" header, no "已开启", consistent sync button
                HStack(spacing: 8) {
                    Text(visibleDavStatus)
                        .font(.system(size: 13))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                    Spacer()
                    Button {
                        if library.davConfig.enabled {
                            Task { await syncNow() }
                        } else {
                            showDavSheet = true
                        }
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: "arrow.triangle.2.circlepath")
                                .font(.system(size: 15, weight: .medium))
                            Text(syncing ? "同步中" : "同步")
                                .font(.system(size: 14, weight: .medium))
                        }
                        .foregroundStyle(brandBlue)
                        .padding(.horizontal, 12)
                        .frame(height: 44)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .disabled(syncing)
                }
                .padding(.leading, 16)
                .padding(.trailing, 8)
                .padding(.top, 4)
                .padding(.bottom, 2)

                if library.favorites.isEmpty {
                    Spacer()
                    Text("暂无收藏")
                        .font(.system(size: 16))
                        .foregroundStyle(.secondary)
                    Spacer()
                } else {
                    ScrollView {
                        LazyVGrid(columns: gridColumns, spacing: 14) {
                            ForEach(library.favorites) { item in
                                ZStack(alignment: .topTrailing) {
                                    Button {
                                        openFavorite(item)
                                    } label: {
                                        PosterCardView(
                                            title: item,
                                            subtitleOverride: watchSummary(for: item) ?? (item.note.isEmpty ? "点击播放" : item.note),
                                            marqueeSubtitle: true
                                        )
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
                                    .padding(5)
                                }
                            }
                        }
                        .padding(.horizontal, 16)
                        .padding(.vertical, 8)
                    }
                }
            }
            .background(Color(.systemBackground))
            .navigationBarHidden(true)
            .sheet(isPresented: $showDavSheet) { WebDavSettingsSheet() }
            .fullScreenCover(item: $activePlayer) { launch in
                PlayerScreen(launch: launch)
            }
            .appDestinations()
        }
    }

    private func openFavorite(_ item: MediaTitle) {
        let wk = TextFormat.titleKey(item.name)
        if let rec = library.history.first(where: { TextFormat.titleKey($0.title.name) == wk }) {
            if let src = library.findSource(api: rec.title.sourceApi, name: rec.title.sourceName) {
                var target = rec.title
                if target.cover.isEmpty { target.cover = item.cover }
                activePlayer = PlayerLaunch(
                    title: target,
                    source: src,
                    initialLines: [],
                    initialLineIndex: 0,
                    initialEpisodeIndex: 0,
                    startSeconds: rec.seconds,
                    isOffline: false,
                    resumeEpisodeName: rec.episodeName,
                    resumeLineName: rec.lineName
                )
                return
            }
            path.append(AppRoute.aggregateSearch(rec.title.name))
            return
        }
        path.append(AppRoute.detail(item))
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
                library.applySync(favorites: res.favorites, history: res.history)
                library.davStatus = "同步成功"
                syncing = false
            }
        } catch {
            await MainActor.run { library.davStatus = error.localizedDescription; syncing = false }
        }
    }
}

// MARK: - 6. Profile Tab (Android 1:1 Clean Minimal Style)

struct ProfileTabView: View {
    @EnvironmentObject var library: LibraryStore
    @EnvironmentObject var downloader: DownloadEngine
    @State private var path = NavigationPath()
    @State private var showDavSheet = false
    @State private var syncing = false

    var body: some View {
        NavigationStack(path: $path) {
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    Text("coachpotato")
                        .font(.system(size: 24, weight: .bold))
                        .padding(.top, 20)
                    Text("1.0.0")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                        .padding(.top, 4)
                        .padding(.bottom, 22)

                    NavigationLink(value: AppRoute.history) {
                        profileRow(icon: "clock.arrow.circlepath", title: "观看历史")
                    }
                    .buttonStyle(.plain)

                    NavigationLink(value: AppRoute.downloads) {
                        let cnt = downloader.tasks.count
                        profileRow(icon: "arrow.down.to.line", title: cnt > 0 ? "离线下载 (\(cnt))" : "离线下载")
                    }
                    .buttonStyle(.plain)

                    NavigationLink(value: AppRoute.sources) {
                        profileRow(icon: "server.rack", title: "片源管理")
                    }
                    .buttonStyle(.plain)

                    Button { showDavSheet = true } label: {
                        HStack(spacing: 12) {
                            Image(systemName: "icloud")
                                .font(.system(size: 20))
                                .foregroundStyle(brandBlue)
                                .frame(width: 24)
                            Text("WebDAV 同步")
                                .font(.system(size: 16))
                                .foregroundStyle(.primary)
                            Spacer()
                        }
                        .frame(height: 54)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)

                    let statusText = syncing ? "正在同步…" : (library.davStatus == "已开启" ? "" : library.davStatus)
                    if !statusText.isEmpty {
                        Button {
                            if library.davConfig.enabled { Task { await runSync() } }
                            else { showDavSheet = true }
                        } label: {
                            Text(statusText)
                                .font(.system(size: 13))
                                .foregroundStyle(.secondary)
                                .padding(.leading, 36)
                        }
                        .buttonStyle(.plain)
                        .disabled(syncing)
                    }
                }
                .padding(.horizontal, 20)
            }
            .background(Color(.systemBackground))
            .navigationBarHidden(true)
            .sheet(isPresented: $showDavSheet) { WebDavSettingsSheet() }
            .appDestinations()
        }
    }

    private func profileRow(icon: String, title: String) -> some View {
        HStack(spacing: 12) {
            Image(systemName: icon)
                .font(.system(size: 20))
                .foregroundStyle(brandBlue)
                .frame(width: 24)
            Text(title)
                .font(.system(size: 16))
                .foregroundStyle(.primary)
            Spacer()
        }
        .frame(height: 54)
        .contentShape(Rectangle())
    }

    private func runSync() async {
        syncing = true
        do {
            let res = try await CatalogService.shared.syncWebDav(config: library.davConfig, favorites: library.favorites, history: library.history)
            await MainActor.run {
                library.applySync(favorites: res.favorites, history: res.history)
                library.davStatus = "同步成功"
                syncing = false
            }
        } catch {
            await MainActor.run { library.davStatus = error.localizedDescription; syncing = false }
        }
    }
}

// MARK: - Downloads, History, Sources (Android 1:1)

struct DownloadsManageView: View {
    @EnvironmentObject var downloader: DownloadEngine
    @State private var activePlayer: PlayerLaunch?

    var body: some View {
        VStack(spacing: 0) {
            SubPageHeader("离线下载")
            if downloader.tasks.isEmpty {
                Spacer()
                VStack(spacing: 10) {
                    Text("暂无离线下载任务，可在播放页点击“下载”缓存单集或批量选集。")
                        .font(.system(size: 14))
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 28)
                }
                Spacer()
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
                                        Button("重试") { downloader.retry(t.id) }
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
                    .padding(16)
                }
            }
        }
        .background(Color(.systemBackground))
        .navigationBarHidden(true)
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
        case "canceled": return "已取消"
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
    @State private var activePlayer: PlayerLaunch?
    @State private var fallbackQuery: String?
    @State private var anchorFrames: [String: CGRect] = [:]
    @State private var activeDropdown: AnchorDropdownState?
    @State private var showClearAlert = false

    private let gridColumns = [GridItem(.adaptive(minimum: 106, maximum: 170), spacing: 12)]

    var body: some View {
        GeometryReader { rootGeo in
            ZStack(alignment: .topLeading) {
                VStack(spacing: 0) {
                    SubPageHeader("观看历史") {
                        Button {
                            if activeDropdown != nil { activeDropdown = nil; return }
                            activeDropdown = AnchorDropdownState(
                                items: [AnchorDropdownItem(id: "clear", label: "清空观看历史")],
                                selectedId: "",
                                anchorFrame: anchorFrames["history-more"] ?? .zero,
                                minWidth: 144,
                                maxHeight: 160,
                                alignTrailing: true
                            ) { picked in
                                if picked == "clear" {
                                    showClearAlert = true
                                }
                            }
                        } label: {
                            Image(systemName: "ellipsis")
                                .font(.system(size: 18, weight: .semibold))
                                .foregroundStyle(.primary)
                                .frame(width: 44, height: 44)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .trackDropdownAnchor("history-more", in: .named("history-root"))
                    }

                    if library.history.isEmpty {
                        Spacer()
                        Text("暂无观看记录").font(.system(size: 16)).foregroundStyle(.secondary)
                        Spacer()
                    } else {
                        ScrollView {
                            LazyVGrid(columns: gridColumns, spacing: 14) {
                                ForEach(library.history) { rec in
                                    Button {
                                        openHistoryRecord(rec)
                                    } label: {
                                        PosterCardView(
                                            title: rec.title,
                                            subtitleOverride: "\(rec.episodeName) · 看到 \(TextFormat.clock(rec.seconds))",
                                            marqueeSubtitle: true
                                        )
                                    }
                                    .buttonStyle(.plain)
                                }
                            }
                            .padding(.horizontal, 16)
                            .padding(.vertical, 8)
                        }
                    }
                }

                if let dd = activeDropdown {
                    AnchorDropdownOverlay(state: dd, containerSize: rootGeo.size) {
                        activeDropdown = nil
                    }
                }
            }
            .coordinateSpace(name: "history-root")
            .onPreferenceChange(AnchorFramePreferenceKey.self) { anchorFrames = $0 }
        }
        .background(Color(.systemBackground))
        .navigationBarHidden(true)
        .fullScreenCover(item: $activePlayer) { launch in
            PlayerScreen(launch: launch)
        }
        .navigationDestination(isPresented: Binding(
            get: { fallbackQuery != nil },
            set: { if !$0 { fallbackQuery = nil } }
        )) {
            if let q = fallbackQuery {
                AggregateSearchScreen(initialQuery: q)
            }
        }
        .alert("清空观看历史？", isPresented: $showClearAlert) {
            Button("取消", role: .cancel) {}
            Button("清空", role: .destructive) { library.clearHistory() }
        }
    }

    private func openHistoryRecord(_ rec: WatchRecord) {
        if let src = library.findSource(api: rec.title.sourceApi, name: rec.title.sourceName) {
            activePlayer = PlayerLaunch(
                title: rec.title,
                source: src,
                initialLines: [],
                initialLineIndex: 0,
                initialEpisodeIndex: 0,
                startSeconds: rec.seconds,
                isOffline: false,
                resumeEpisodeName: rec.episodeName,
                resumeLineName: rec.lineName
            )
            return
        }
        fallbackQuery = rec.title.name
    }
}

struct SourcesManageView: View {
    @EnvironmentObject var library: LibraryStore
    @State private var anchorFrames: [String: CGRect] = [:]
    @State private var activeDropdown: AnchorDropdownState?
    @State private var removeTarget: VideoSource?
    @State private var showFileImporter = false
    @State private var showManualImport = false
    @State private var manualName = ""
    @State private var manualInput = ""
    @State private var importReport = ""
    @State private var importing = false

    private let stopOptions = ["1", "2", "3", "5", "8", "10", "15", "不限"]
    private var stopLabel: String { library.searchStopCount <= 0 ? "不限" : "\(library.searchStopCount)" }
    private var repoCount: Int { LibraryStore.bundledSources().count }

    private var orderedSources: [VideoSource] {
        library.sources.sorted { a, b in
            if a.enabled != b.enabled { return a.enabled }
            return a.name < b.name
        }
    }

    var body: some View {
        GeometryReader { rootGeo in
            ZStack(alignment: .topLeading) {
                VStack(spacing: 0) {
                    SubPageHeader("片源管理")
                    ScrollView {
                    VStack(alignment: .leading, spacing: 0) {
                        // 1. 浏览规则库
                        NavigationLink(value: AppRoute.ruleRepository) {
                            Text("浏览规则库 · \(repoCount) 条")
                                .font(.system(size: 15, weight: .medium))
                                .foregroundStyle(brandBlue)
                                .frame(maxWidth: .infinity)
                                .frame(height: 50)
                        }
                        .buttonStyle(.plain)

                        // 2. 可用源搜索停止个数（安卓同款向下展开浮层）
                        HStack {
                            Text("可用源搜索停止个数")
                                .font(.system(size: 15))
                                .foregroundStyle(.primary)
                            Spacer()
                            Button {
                                if activeDropdown != nil { activeDropdown = nil; return }
                                activeDropdown = AnchorDropdownState(
                                    items: stopOptions.map { AnchorDropdownItem($0) },
                                    selectedId: stopLabel,
                                    anchorFrame: anchorFrames["stop-count"] ?? .zero,
                                    minWidth: 96,
                                    maxHeight: 344,
                                    alignTrailing: true
                                ) { picked in
                                    library.setSearchStopCount(picked == "不限" ? 0 : (Int(picked) ?? 5))
                                }
                            } label: {
                                HStack(spacing: 4) {
                                    Text(stopLabel)
                                    Image(systemName: "chevron.down").font(.system(size: 11, weight: .semibold))
                                }
                                .font(.system(size: 15))
                                .foregroundStyle(brandBlue)
                                .padding(.horizontal, 10)
                                .frame(height: 46)
                            }
                            .buttonStyle(.plain)
                            .trackDropdownAnchor("stop-count", in: .named("sources-root"))
                        }
                        .padding(.horizontal, 8)
                        .padding(.vertical, 2)

                        // 3. 片源列表（启用排前，干净白底 + 开关 + 移除）
                        LazyVStack(spacing: 0) {
                            ForEach(orderedSources) { src in
                                HStack(spacing: 8) {
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(src.name)
                                            .font(.system(size: 16))
                                            .foregroundStyle(.primary)
                                            .lineLimit(1)
                                        Text(URL(string: src.api)?.host ?? src.api)
                                            .font(.system(size: 12))
                                            .foregroundStyle(.secondary)
                                            .lineLimit(1)
                                    }
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .padding(.vertical, 12)

                                    Toggle("", isOn: Binding(
                                        get: { src.enabled },
                                        set: { _ in library.toggleSource(src) }
                                    ))
                                    .labelsHidden()
                                    .tint(brandBlue)

                                    Button("移除") { removeTarget = src }
                                        .font(.system(size: 14, weight: .medium))
                                        .foregroundStyle(brandBlue)
                                        .frame(width: 48, height: 44)
                                }
                                .padding(.horizontal, 8)
                            }
                        }

                        // 4. 导入按钮（与安卓 1:1）
                        Button { showFileImporter = true } label: {
                            Text("从 JSON 文件导入")
                                .font(.system(size: 15, weight: .medium))
                                .foregroundStyle(brandBlue)
                                .frame(maxWidth: .infinity)
                                .frame(height: 50)
                        }
                        .buttonStyle(.plain)
                        .padding(.top, 8)

                        Button {
                            manualName = ""; manualInput = ""
                            showManualImport = true
                        } label: {
                            Text(importing ? "正在导入…" : "导入规则 / 采集接口")
                                .font(.system(size: 15, weight: .medium))
                                .foregroundStyle(brandBlue)
                                .frame(maxWidth: .infinity)
                                .frame(height: 50)
                        }
                        .buttonStyle(.plain)
                        .disabled(importing)

                        if !importReport.isEmpty {
                            Text(importReport)
                                .font(.system(size: 13))
                                .foregroundStyle(.secondary)
                                .padding(.horizontal, 8)
                                .padding(.top, 12)
                                .textSelection(.enabled)
                        }
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 12)
                    }
                }

                if let dd = activeDropdown {
                    AnchorDropdownOverlay(state: dd, containerSize: rootGeo.size) {
                        activeDropdown = nil
                    }
                }
            }
            .coordinateSpace(name: "sources-root")
            .onPreferenceChange(AnchorFramePreferenceKey.self) { anchorFrames = $0 }
        }
        .background(Color(.systemBackground))
        .navigationBarHidden(true)
        .alert("移除 \(removeTarget?.name ?? "")？", isPresented: Binding(
            get: { removeTarget != nil },
            set: { if !$0 { removeTarget = nil } }
        )) {
            Button("取消", role: .cancel) { removeTarget = nil }
            Button("移除", role: .destructive) {
                if let target = removeTarget { library.removeSource(target) }
                removeTarget = nil
            }
        } message: {
            Text("已存的收藏和历史仍保留片源信息。")
        }
        .fileImporter(isPresented: $showFileImporter, allowedContentTypes: [.json, .plainText]) { result in
            if case .success(let url) = result {
                let accessed = url.startAccessingSecurityScopedResource()
                defer { if accessed { url.stopAccessingSecurityScopedResource() } }
                if let data = try? Data(contentsOf: url), let raw = String(data: data, encoding: .utf8) {
                    let parsed = CatalogService.shared.parseSourcesJSON(raw)
                    let added = library.installSources(parsed.sources)
                    var lines = ["本地文件导入：新增 \(added) 条（识别 \(parsed.sources.count) 条，跳过 \(parsed.skipped.count) 条）"]
                    lines.append(contentsOf: parsed.skipped.prefix(6))
                    importReport = lines.joined(separator: "\n")
                } else {
                    importReport = "无法读取所选文件内容"
                }
            }
        }
        .sheet(isPresented: $showManualImport) {
            NavigationStack {
                Form {
                    TextField("名称（直接填写采集接口时使用）", text: $manualName)
                    Section("粘贴 HTTPS 配置地址、采集接口或 JSON") {
                        TextEditor(text: $manualInput)
                            .frame(minHeight: 140)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                    }
                }
                .navigationTitle("导入影视源")
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) { Button("取消") { showManualImport = false } }
                    ToolbarItem(placement: .confirmationAction) {
                        Button("导入") {
                            let name = manualName.trimmingCharacters(in: .whitespacesAndNewlines)
                            let input = manualInput.trimmingCharacters(in: .whitespacesAndNewlines)
                            showManualImport = false
                            guard !input.isEmpty else { return }
                            importing = true
                            Task {
                                do {
                                    let res = try await CatalogService.shared.importSources(rawInput: input, customName: name)
                                    await MainActor.run {
                                        let added = library.installSources(res.sources)
                                        var lines = ["导入完成：新增 \(added) 条（识别 \(res.sources.count) 条，跳过 \(res.skipped.count) 条）"]
                                        lines.append(contentsOf: res.skipped.prefix(6))
                                        importReport = lines.joined(separator: "\n")
                                        importing = false
                                    }
                                } catch {
                                    await MainActor.run {
                                        importReport = "导入失败：\(error.localizedDescription)"
                                        importing = false
                                    }
                                }
                            }
                        }
                        .disabled(manualInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }
                }
            }
        }
    }
}

struct RuleRepositoryView: View {
    @EnvironmentObject var library: LibraryStore
    private let catalog = LibraryStore.bundledSources()

    private var installedApis: Set<String> { Set(library.sources.map(\.api)) }
    private var missingCount: Int { catalog.filter { !installedApis.contains($0.api) }.count }

    var body: some View {
        VStack(spacing: 0) {
            SubPageHeader("规则库")
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                Button {
                    _ = library.installSources(catalog)
                } label: {
                    Text(missingCount == 0 ? "所有规则已安装" : "一键安装所有 · \(missingCount) 条待安装")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(.white)
                        .frame(maxWidth: .infinity)
                        .frame(height: 50)
                        .background(missingCount == 0 ? Color.secondary.opacity(0.45) : brandBlue)
                        .clipShape(Capsule())
                }
                .disabled(missingCount == 0)
                .padding(.bottom, 12)

                ForEach(catalog) { src in
                    let installed = installedApis.contains(src.api)
                    HStack {
                        VStack(alignment: .leading, spacing: 3) {
                            Text(src.name).font(.system(size: 16))
                            Text("\(URL(string: src.api)?.host ?? src.api)\nJSON API · 搜索与分集")
                                .font(.system(size: 12))
                                .foregroundStyle(.secondary)
                        }
                        .padding(.vertical, 10)
                        Spacer()
                        Button(installed ? "已安装" : "安装") {
                            library.installSource(src)
                        }
                        .font(.system(size: 14, weight: .medium))
                        .foregroundStyle(installed ? .secondary : brandBlue)
                        .disabled(installed)
                        .frame(width: 72, height: 44)
                    }
                }
            }
            .padding(16)
            }
        }
        .background(Color(.systemBackground))
        .navigationBarHidden(true)
    }
}

struct WebDavSettingsSheet: View {
    @EnvironmentObject var library: LibraryStore
    @Environment(\.dismiss) private var dismiss
    @State private var cfg = WebDavConfig()
    @State private var testing = false
    @State private var testFeedback = ""

    var body: some View {
        NavigationStack {
            Form {
                Toggle("开启 WebDAV 同步", isOn: $cfg.enabled)
                TextField("服务器目录 URL（如 https://dav.jianguoyun.com/dav/）", text: $cfg.url)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                TextField("用户名（邮箱/账号）", text: $cfg.username)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                SecureField("应用专用密码", text: $cfg.password)

                if cfg.enabled {
                    Section {
                        Button {
                            testAndSave()
                        } label: {
                            HStack {
                                Text(testing ? "正在同步验证…" : "保存并立即同步")
                                    .foregroundStyle(brandBlue)
                                if testing { Spacer(); ProgressView() }
                            }
                        }
                        .disabled(testing)
                    }
                }

                if !testFeedback.isEmpty {
                    Section("同步状态") {
                        Text(testFeedback)
                            .font(.footnote)
                            .foregroundStyle(testFeedback.hasPrefix("同步成功") ? brandBlue : .red)
                    }
                }
            }
            .navigationTitle("WebDAV 同步")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") { library.saveDavConfig(cfg); dismiss() }
                }
            }
            .onAppear { cfg = library.davConfig }
        }
    }

    private func testAndSave() {
        library.saveDavConfig(cfg)
        testing = true
        testFeedback = ""
        Task {
            do {
                let res = try await CatalogService.shared.syncWebDav(config: cfg, favorites: library.favorites, history: library.history)
                await MainActor.run {
                    library.applySync(favorites: res.favorites, history: res.history)
                    library.davStatus = "同步成功"
                    testFeedback = "同步成功（收藏 \(res.favorites.count) 条 · 历史 \(res.history.count) 条）"
                    testing = false
                }
            } catch {
                await MainActor.run {
                    library.davStatus = error.localizedDescription
                    testFeedback = error.localizedDescription
                    testing = false
                }
            }
        }
    }
}
