import SwiftUI
import UIKit
import UniformTypeIdentifiers

// MARK: - Authenticated Poster Loader (1:1 Android readArtwork + Permissive TLS)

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
        var raw = urlString.trimmingCharacters(in: .whitespacesAndNewlines)
        if let hintRange = raw.range(of: "@(?:Referer|User-Agent|Cookie)=", options: [.regularExpression, .caseInsensitive]) {
            raw = String(raw[..<hintRange.lowerBound])
        }
        if raw.hasPrefix("//") { raw = "https:\(raw)" }
        else if raw.hasPrefix("http://") { raw = "https://" + raw.dropFirst(7) }
        guard !raw.isEmpty else { return nil }
        if let hit = cache.object(forKey: raw as NSString) { return hit }
        guard let url = URL(string: raw) else { return nil }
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
                cache.setObject(img, forKey: raw as NSString)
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
            posterPlaceholderColor
            if let image {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFill()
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
    var color: Color = secondaryColor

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

/// Exact Android `MainActivity.contextHeader` (height 56, left 16, right 8, 20sp Bold INK)
struct SubPageHeader<Trailing: View>: View {
    let title: String
    @ViewBuilder let trailing: () -> Trailing

    init(_ title: String, @ViewBuilder trailing: @escaping () -> Trailing = { EmptyView() }) {
        self.title = title
        self.trailing = trailing
    }

    var body: some View {
        HStack(alignment: .center, spacing: 0) {
            Text(title)
                .font(.system(size: 20, weight: .bold))
                .foregroundStyle(inkColor)
                .lineLimit(1)
            Spacer()
            trailing()
        }
        .padding(.leading, 16)
        .padding(.trailing, 8)
        .frame(height: 56)
        .background(appBgColor)
    }
}

/// Exact Android `posterCard` (1:1.4 portrait ratio, 10pt radius, 2-line reserved 14pt INK title, 12pt SECONDARY caption)
struct PosterCardView: View {
    let title: MediaTitle
    var subtitleOverride: String? = nil
    var marqueeSubtitle: Bool = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Color.clear
                .aspectRatio(1.0 / 1.4, contentMode: .fit)
                .overlay(
                    RemotePosterImage(urlString: title.cover, titleName: title.name, preferDouban: marqueeSubtitle)
                )
                .clipShape(RoundedRectangle(cornerRadius: 10))

            Text(title.name)
                .font(.system(size: 14))
                .lineLimit(2, reservesSpace: true)
                .multilineTextAlignment(.leading)
                .foregroundStyle(inkColor)
                .padding(.top, 8)

            let sub = subtitleOverride ?? title.note
            if marqueeSubtitle {
                MarqueeText(text: sub, font: .system(size: 12), color: secondaryColor)
                    .padding(.top, 3)
                    .padding(.bottom, 8)
            } else {
                Text(sub)
                    .font(.system(size: 12))
                    .lineLimit(1)
                    .foregroundStyle(secondaryColor)
                    .padding(.top, 3)
                    .padding(.bottom, 8)
            }
        }
    }
}

// MARK: - Search History Wrapping Chips (1:1 Android updateSearchHistoryOverlay)

struct SearchHistoryChipsCard: View {
    let items: [String]
    let containerWidth: CGFloat
    let onSelect: (String) -> Void
    let onRemove: (String) -> Void
    let onClear: () -> Void

    private var rows: [[String]] {
        let maxW = max(180, containerWidth - 24 - 28)
        let font = UIFont.systemFont(ofSize: 13)
        var result: [[String]] = []
        var cur: [String] = []
        var usedW: CGFloat = 0
        for term in items {
            let disp = term.count > 14 ? String(term.prefix(14)) + "…" : term
            let textW = (disp as NSString).size(withAttributes: [.font: font]).width
            let chipW = ceil(textW) + 46
            if cur.isEmpty || usedW + chipW <= maxW {
                cur.append(term)
                usedW += chipW + 8
            } else {
                result.append(cur)
                cur = [term]
                usedW = chipW + 8
            }
        }
        if !cur.isEmpty { result.append(cur) }
        return result
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("最近搜索")
                    .font(.system(size: 13, weight: .bold))
                    .foregroundStyle(secondaryColor)
                Spacer()
                Button("清空", action: onClear)
                    .font(.system(size: 13))
                    .foregroundStyle(secondaryColor)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 4)
                    .buttonStyle(.plain)
            }
            .padding(.bottom, 8)

            ScrollView(.vertical, showsIndicators: false) {
                VStack(alignment: .leading, spacing: 8) {
                    ForEach(Array(rows.enumerated()), id: \.offset) { _, row in
                        HStack(spacing: 8) {
                            ForEach(row, id: \.self) { term in
                                let disp = term.count > 14 ? String(term.prefix(14)) + "…" : term
                                HStack(spacing: 0) {
                                    Button {
                                        onSelect(term)
                                    } label: {
                                        Text(disp)
                                            .font(.system(size: 13))
                                            .foregroundStyle(inkColor)
                                            .lineLimit(1)
                                    }
                                    .buttonStyle(.plain)

                                    Button {
                                        onRemove(term)
                                    } label: {
                                        Text("×")
                                            .font(.system(size: 15))
                                            .foregroundStyle(secondaryColor)
                                            .padding(.leading, 6)
                                            .padding(.trailing, 2)
                                    }
                                    .buttonStyle(.plain)
                                }
                                .padding(.leading, 12)
                                .padding(.trailing, 8)
                                .padding(.vertical, 6)
                                .background(chipBgColor)
                                .clipShape(RoundedRectangle(cornerRadius: 16))
                            }
                            Spacer(minLength: 0)
                        }
                    }
                }
            }
            .frame(maxHeight: 220)
        }
        .padding(.horizontal, 14)
        .padding(.top, 12)
        .padding(.bottom, 10)
        .background(surfaceBgColor)
        .clipShape(RoundedRectangle(cornerRadius: 12))
        .overlay(
            RoundedRectangle(cornerRadius: 12)
                .stroke(borderStrokeColor, lineWidth: 1)
        )
        .shadow(color: .black.opacity(0.10), radius: 10, y: 4)
    }
}

// MARK: - 1. Home Tab ("推荐" — Exact Android 1:1)

struct HomeTabView: View {
    let resetToken: UUID
    let isActiveTab: Bool
    @EnvironmentObject var library: LibraryStore
    @EnvironmentObject var directPlay: DirectPlayCoordinator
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
    @State private var anchorFrames = AnchorFrameStore()
    @State private var activeDropdown: AnchorDropdownState?
    @State private var scrollTopTick = 0

    private var filterKey: String { "\(channel.kind)|\(area)|\(year)" }
    private var searchHint: String {
        guard let first = items.first?.name, !first.isEmpty else { return "搜索电影、电视剧" }
        let base = first.components(separatedBy: CharacterSet(charactersIn: "· ")).first ?? first
        return String(base.prefix(12))
    }

    var body: some View {
        NavigationStack(path: $path) {
            GeometryReader { rootGeo in
                let cols = androidPosterGridColumns(width: rootGeo.size.width)
                let showFooter = loadingMore || !errorMsg.isEmpty || (!hasMore && !items.isEmpty)

                ZStack(alignment: .topLeading) {
                    VStack(spacing: 0) {
                        // 1:1 Android searchHeader (height 56, horizontal padding 8)
                        HStack(spacing: 0) {
                            HStack(spacing: 0) {
                                ZStack(alignment: searchFocused ? .leading : .center) {
                                    if searchText.isEmpty {
                                        Text(searchHint)
                                            .font(.system(size: 14))
                                            .foregroundStyle(secondaryColor)
                                            .lineLimit(1)
                                    }
                                    TextField("", text: $searchText)
                                        .font(.system(size: 14))
                                        .foregroundStyle(inkColor)
                                        .multilineTextAlignment(searchFocused ? .leading : .center)
                                        .focused($searchFocused)
                                        .submitLabel(.search)
                                        .onSubmit { submitSearch() }
                                }
                                .frame(maxWidth: .infinity)
                                .frame(height: 40)

                                if !(searchFocused && searchText.isEmpty) {
                                    Button {
                                        if searchFocused {
                                            searchText = ""
                                        } else {
                                            submitSearch()
                                        }
                                    } label: {
                                        AndroidIcons.searchInlineIcon(
                                            showClear: searchFocused && !searchText.isEmpty,
                                            active: searchFocused
                                        )
                                    }
                                    .buttonStyle(NeutralPressButtonStyle(cornerRadius: 8))
                                } else {
                                    Spacer().frame(width: 12)
                                }
                            }
                            .padding(.leading, 16)
                            .frame(height: 40)
                            .background(searchFocused ? pillActiveColor : pillInactiveColor)
                            .clipShape(Capsule())
                            .padding(.vertical, 4)

                            Button {
                                if searchFocused {
                                    submitSearch()
                                } else {
                                    path.append(AppRoute.history)
                                }
                            } label: {
                                Group {
                                    if searchFocused {
                                        Text("搜索")
                                            .font(.system(size: 16))
                                            .foregroundStyle(inkColor)
                                    } else {
                                        AndroidIcons.history(size: 24, color: brandBlue)
                                    }
                                }
                                .frame(width: 60, height: 48)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(NeutralPressButtonStyle(cornerRadius: 8))
                            .padding(.leading, 8)
                        }
                        .padding(.horizontal, 8)
                        .frame(height: 56)

                        // 1:1 Android channels() filter bar (height 56, horizontal padding 8)
                        HStack(spacing: 0) {
                            Button {
                                searchFocused = false
                                dismissKeyboard()
                                if activeDropdown != nil { activeDropdown = nil; return }
                                activeDropdown = AnchorDropdownState(
                                    items: CatalogService.HotChannel.allCases.map { AnchorDropdownItem($0.rawValue) },
                                    selectedId: channel.rawValue,
                                    anchorFrame: anchorFrames["hot-channel"],
                                    minWidth: 168,
                                    maxHeight: 0,
                                    alignTrailing: false
                                ) { picked in
                                    if let c = CatalogService.HotChannel(rawValue: picked) { channel = c }
                                }
                            } label: {
                                HStack(spacing: 6) {
                                    Text(channel.rawValue)
                                        .font(.system(size: 20, weight: .bold))
                                        .foregroundStyle(inkColor)
                                    AndroidIcons.chevronDown(size: 20, color: inkColor)
                                }
                                .padding(.horizontal, 8)
                                .frame(height: 56)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(NeutralPressButtonStyle(cornerRadius: 6))
                            .trackDropdownAnchor("hot-channel", in: .named("home-root"), store: anchorFrames)

                            Button {
                                searchFocused = false
                                dismissKeyboard()
                                if activeDropdown != nil { activeDropdown = nil; return }
                                activeDropdown = AnchorDropdownState(
                                    items: CatalogService.hotAreas.map { AnchorDropdownItem($0) },
                                    selectedId: area,
                                    anchorFrame: anchorFrames["hot-area"],
                                    minWidth: 132,
                                    maxHeight: 344,
                                    alignTrailing: false
                                ) { picked in area = picked }
                            } label: {
                                let col = area == "全部地区" ? secondaryColor : brandBlue
                                HStack(spacing: 3) {
                                    Text(area)
                                        .font(.system(size: 15))
                                        .foregroundStyle(col)
                                    AndroidIcons.chevronDown(size: 16, color: col)
                                }
                                .padding(.leading, 8)
                                .padding(.trailing, 6)
                                .frame(height: 56)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(NeutralPressButtonStyle(cornerRadius: 6))
                            .padding(.leading, 4)
                            .trackDropdownAnchor("hot-area", in: .named("home-root"), store: anchorFrames)

                            Button {
                                searchFocused = false
                                dismissKeyboard()
                                if activeDropdown != nil { activeDropdown = nil; return }
                                activeDropdown = AnchorDropdownState(
                                    items: CatalogService.hotYears.map { AnchorDropdownItem($0) },
                                    selectedId: year,
                                    anchorFrame: anchorFrames["hot-year"],
                                    minWidth: 132,
                                    maxHeight: 344,
                                    alignTrailing: false
                                ) { picked in year = picked }
                            } label: {
                                let col = year == "全部年份" ? secondaryColor : brandBlue
                                HStack(spacing: 3) {
                                    Text(year)
                                        .font(.system(size: 15))
                                        .foregroundStyle(col)
                                    AndroidIcons.chevronDown(size: 16, color: col)
                                }
                                .padding(.leading, 8)
                                .padding(.trailing, 6)
                                .frame(height: 56)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(NeutralPressButtonStyle(cornerRadius: 6))
                            .padding(.leading, 2)
                            .trackDropdownAnchor("hot-year", in: .named("home-root"), store: anchorFrames)

                            Spacer(minLength: 0)
                        }
                        .padding(.horizontal, 8)

                        HStack {
                            Text("豆瓣热门")
                                .font(.system(size: 12))
                                .foregroundStyle(secondaryColor)
                            Spacer()
                        }
                        .padding(.horizontal, 16)
                        .padding(.bottom, 8)

                        if loading && items.isEmpty {
                            Spacer()
                            VStack(spacing: 20) {
                                ProgressView()
                                Text("正在加载豆瓣热门片单…")
                                    .font(.system(size: 15))
                                    .foregroundStyle(secondaryColor)
                            }
                            Spacer()
                        } else if !errorMsg.isEmpty && items.isEmpty {
                            Spacer()
                            VStack(spacing: 12) {
                                Text("加载失败")
                                    .font(.system(size: 16, weight: .bold))
                                    .foregroundStyle(inkColor)
                                Text(errorMsg)
                                    .font(.system(size: 13))
                                    .foregroundStyle(secondaryColor)
                                    .multilineTextAlignment(.center)
                                    .padding(.horizontal, 24)
                                AndroidTextButton(title: "重试") {
                                    Task { await reloadHot() }
                                }
                            }
                            Spacer()
                        } else {
                            ZStack(alignment: .bottom) {
                                ScrollViewReader { scrollProxy in
                                    ScrollView {
                                        Color.clear
                                            .frame(height: 0)
                                            .id("home-grid-top")
                                        LazyVGrid(columns: cols, spacing: 12) {
                                            ForEach(Array(items.enumerated()), id: \.element.id) { idx, item in
                                                PosterCardView(title: item)
                                                    .contentShape(Rectangle())
                                                    .onLongPressGesture(minimumDuration: 0.45, maximumDistance: 12) {
                                                        searchFocused = false
                                                        dismissKeyboard()
                                                        directPlay.showPosterPreview(for: item, library: library)
                                                    }
                                                    .onTapGesture {
                                                        searchFocused = false
                                                        dismissKeyboard()
                                                        directPlay.startDirectPlay(for: item, library: library)
                                                    }
                                                    .onAppear {
                                                        if idx >= items.count - 6 && hasMore && !loadingMore {
                                                            Task { await loadMoreHot() }
                                                        }
                                                    }
                                            }
                                        }
                                        .padding(.horizontal, 16)
                                        .padding(.top, 4)
                                        .padding(.bottom, showFooter ? 36 : 8)
                                    }
                                    .scrollDismissesKeyboard(.immediately)
                                    .refreshable { await reloadHot() }
                                    .onChange(of: filterKey) { _ in
                                        scrollProxy.scrollTo("home-grid-top", anchor: .top)
                                    }
                                    .onChange(of: scrollTopTick) { _ in
                                        scrollProxy.scrollTo("home-grid-top", anchor: .top)
                                    }
                                    .onChange(of: resetToken) { _ in
                                        withAnimation(.easeOut(duration: 0.2)) {
                                            scrollProxy.scrollTo("home-grid-top", anchor: .top)
                                        }
                                    }
                                }

                                if showFooter {
                                    Text(loadingMore ? "正在加载更多…" : (!errorMsg.isEmpty ? "加载失败 · 重试" : "已到底 · \(items.count) 部"))
                                        .font(.system(size: 12))
                                        .foregroundStyle(secondaryColor)
                                        .frame(maxWidth: .infinity)
                                        .frame(height: 32)
                                        .background(footerBgColor)
                                        .onTapGesture {
                                            if !errorMsg.isEmpty {
                                                Task { await loadMoreHot() }
                                            }
                                        }
                                }
                            }
                        }
                    }

                    // Tap anywhere outside search bar / history card to blur & hide keyboard
                    if searchFocused {
                        Color.black.opacity(0.001)
                            .padding(.top, 56)
                            .contentShape(Rectangle())
                            .onTapGesture {
                                searchFocused = false
                                dismissKeyboard()
                            }
                    }

                    // 1:1 Android Search History Wrapping Chips Popup
                    if searchFocused && !library.searchHistory.isEmpty {
                        SearchHistoryChipsCard(
                            items: library.searchHistory,
                            containerWidth: rootGeo.size.width,
                            onSelect: { term in
                                searchText = term
                                submitSearch()
                            },
                            onRemove: { term in
                                library.removeSearchHistory(term)
                            },
                            onClear: {
                                library.clearSearchHistory()
                            }
                        )
                        .padding(.horizontal, 12)
                        .padding(.top, 56)
                    }

                    if let dd = activeDropdown {
                        AnchorDropdownOverlay(state: dd, containerSize: rootGeo.size) {
                            activeDropdown = nil
                        }
                    }
                }
                .coordinateSpace(name: "home-root")
            }
            .background(appBgColor)
            .navigationBarHidden(true)
            .appDestinations()
        }
        .onChange(of: resetToken) { _ in
            searchFocused = false
            searchText = ""
            if !path.isEmpty { path = NavigationPath() }
        }
        .onChange(of: directPlay.pendingChangeSourceQuery) { q in
            guard isActiveTab, let q, !q.isEmpty else { return }
            directPlay.pendingChangeSourceQuery = nil
            path.append(AppRoute.aggregateSearch(q))
        }
        .task(id: filterKey) { await reloadHot() }
    }

    private func submitSearch() {
        var q = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        if q.isEmpty && searchHint != "搜索电影、电视剧" {
            q = searchHint
        }
        guard !q.isEmpty else {
            searchFocused = true
            return
        }
        searchFocused = false
        dismissKeyboard()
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
                scrollTopTick += 1
            }
        } catch {
            await MainActor.run { errorMsg = error.localizedDescription; loading = false }
        }
    }

    private func loadMoreHot() async {
        guard !loadingMore && hasMore else { return }
        loadingMore = true
        errorMsg = ""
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
            await MainActor.run { errorMsg = error.localizedDescription; loadingMore = false }
        }
    }
}

// MARK: - 2. Catalog Detail Screen (Exact Android showCatalogDetail — No Top Header)

struct CatalogDetailScreen: View {
    let item: MediaTitle
    @EnvironmentObject var library: LibraryStore
    @State private var intro: String = ""
    @State private var countries: String = ""
    @State private var actors: String = ""
    @State private var loadingMeta = false
    @State private var activePlayer: PlayerLaunch?
    @State private var fallbackAggregateQuery: String?
    @State private var deferredChangeSourceQuery: String?

    private var displayIntro: String { !intro.isEmpty ? intro : item.summary }
    private var displayCountries: String { !countries.isEmpty ? countries : item.countries }
    private var displayActors: String { !actors.isEmpty ? actors : item.actors }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                HStack(alignment: .top, spacing: 20) {
                    RemotePosterImage(urlString: item.cover, titleName: item.name)
                        .frame(width: 116, height: 168)
                        .clipShape(RoundedRectangle(cornerRadius: 12))

                    VStack(alignment: .leading, spacing: 0) {
                        Text(item.name)
                            .font(.system(size: 24, weight: .bold))
                            .foregroundStyle(inkColor)
                            .padding(.top, 4)

                        if !item.note.isEmpty {
                            Text(item.note)
                                .font(.system(size: 14))
                                .foregroundStyle(secondaryColor)
                                .padding(.top, 10)
                        }

                        if !displayCountries.isEmpty {
                            Text("制片国家/地区：\(displayCountries)")
                                .font(.system(size: 13))
                                .foregroundStyle(secondaryColor)
                                .padding(.top, 8)
                        }

                        if !displayActors.isEmpty {
                            Text("主演：\(displayActors)")
                                .font(.system(size: 13))
                                .foregroundStyle(secondaryColor)
                                .lineLimit(3)
                                .padding(.top, 4)
                        }
                    }
                    Spacer(minLength: 0)
                }

                // Primary blue capsule CTA: 开始播放 (resumes history directly if available, else opens source search)
                Button {
                    let wk = TextFormat.titleKey(item.name)
                    if let rec = library.history.first(where: { TextFormat.titleKey($0.title.name) == wk }),
                       let src = library.findSource(api: rec.title.sourceApi, name: rec.title.sourceName) {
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
                    } else {
                        fallbackAggregateQuery = item.name
                    }
                } label: {
                    Text("开始播放")
                        .font(.system(size: 14))
                        .foregroundStyle(.white)
                        .frame(maxWidth: .infinity)
                        .frame(height: 52)
                        .background(brandBlue)
                        .clipShape(RoundedRectangle(cornerRadius: 24))
                }
                .buttonStyle(.plain)
                .padding(.top, 16)

                // Clean text button: 加入收藏 / 取消收藏 (height 52, 14pt BLUE, centered like Android Button)
                Button {
                    library.toggleFavorite(item)
                } label: {
                    Text(library.isFavorite(item) ? "取消收藏" : "加入收藏")
                        .font(.system(size: 14))
                        .foregroundStyle(brandBlue)
                        .frame(maxWidth: .infinity)
                        .frame(height: 52)
                        .contentShape(Rectangle())
                }
                .buttonStyle(NeutralPressButtonStyle(cornerRadius: 8))

                Text("简介")
                    .font(.system(size: 18, weight: .bold))
                    .foregroundStyle(inkColor)
                    .padding(.top, 20)
                    .padding(.bottom, 8)

                Text(displayIntro.isEmpty ? (loadingMeta ? "正在读取简介…" : "暂无简介") : displayIntro)
                    .font(.system(size: 15))
                    .foregroundStyle(secondaryColor)
                    .lineSpacing(4)
            }
            .padding(.horizontal, 20)
            .padding(.top, 20)
            .padding(.bottom, 24)
        }
        .background(appBgColor)
        .navigationBarHidden(true)
        .fullScreenCover(item: $activePlayer, onDismiss: {
            if let q = deferredChangeSourceQuery, !q.isEmpty {
                deferredChangeSourceQuery = nil
                fallbackAggregateQuery = q
            }
        }) { launch in
            PlayerScreen(
                launch: launch,
                onClose: { activePlayer = nil },
                onChangeSource: { workName in
                    deferredChangeSourceQuery = workName
                    activePlayer = nil
                }
            )
        }
        .navigationDestination(isPresented: Binding(
            get: { fallbackAggregateQuery != nil },
            set: { if !$0 { fallbackAggregateQuery = nil } }
        )) {
            if let q = fallbackAggregateQuery {
                AggregateSearchScreen(initialQuery: q)
            }
        }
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
                if !meta.intro.isEmpty, library.isFavorite(item) {
                    // Keep saved favorite synopsis fresh
                }
            }
        }
    }
}

// MARK: - 3. Poster Search Screen (Exact Android renderPosters — No Top Header)

struct PosterSearchScreen: View {
    let initialQuery: String
    @EnvironmentObject var library: LibraryStore
    @EnvironmentObject var directPlay: DirectPlayCoordinator
    @State private var query = ""
    @State private var posters: [MediaTitle] = []
    @State private var pending = 0
    @State private var totalSources = 0
    @State private var searchTask: Task<Void, Never>?
    @State private var showEditAlert = false
    @State private var editDraft = ""

    var body: some View {
        GeometryReader { geo in
            let cols = androidPosterGridColumns(width: geo.size.width)

            VStack(alignment: .leading, spacing: 0) {
                HStack(alignment: .center) {
                    Text(query)
                        .font(.system(size: 21, weight: .bold))
                        .lineLimit(2)
                        .foregroundStyle(inkColor)
                    Spacer()
                    AndroidTextButton(title: "修改搜索词", height: 48) {
                        editDraft = query
                        showEditAlert = true
                    }
                }
                .padding(.leading, 16)
                .padding(.trailing, 8)

                Text(progressText)
                    .font(.system(size: 13))
                    .foregroundStyle(secondaryColor)
                    .padding(.horizontal, 16)
                    .padding(.bottom, 8)

                if posters.isEmpty && pending == 0 {
                    Button {
                        startPosterSearch(query)
                    } label: {
                        Text("重试")
                            .font(.system(size: 14))
                            .foregroundStyle(brandBlue)
                            .frame(maxWidth: .infinity)
                            .frame(height: 48)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(NeutralPressButtonStyle(cornerRadius: 8))
                    Spacer()
                } else {
                    ScrollView {
                        LazyVGrid(columns: cols, spacing: 12) {
                            ForEach(posters) { item in
                                PosterCardView(title: item)
                                    .contentShape(Rectangle())
                                    .onLongPressGesture(minimumDuration: 0.45, maximumDistance: 12) {
                                        directPlay.showPosterPreview(for: item, library: library)
                                    }
                                    .onTapGesture {
                                        directPlay.startDirectPlay(for: item, library: library)
                                    }
                            }
                        }
                        .padding(.horizontal, 16)
                        .padding(.top, 4)
                        .padding(.bottom, 20)
                    }
                }
            }
        }
        .background(appBgColor)
        .navigationBarHidden(true)
        .alert("修改搜索词", isPresented: $showEditAlert) {
            TextField("搜索片名", text: $editDraft)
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
                        guard !k.isEmpty, k.contains(matchKey) else { continue }
                        if var existing = byKey[k] {
                            if existing.cover.isEmpty && !item.cover.isEmpty { existing.cover = item.cover }
                            if existing.summary.isEmpty && !item.summary.isEmpty { existing.summary = item.summary }
                            if existing.countries.isEmpty && !item.countries.isEmpty { existing.countries = item.countries }
                            if existing.actors.isEmpty && !item.actors.isEmpty { existing.actors = item.actors }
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

// MARK: - 4. Aggregate Source Search Screen (Exact Android renderAggregate — No Top Header)

struct AggregateSearchScreen: View {
    let initialQuery: String
    @EnvironmentObject var library: LibraryStore
    @State private var query = ""
    @State private var buckets: [SourceSearchBucket] = []
    @State private var searching = false
    @State private var paused = false
    @State private var searchRunId = 0
    @State private var selectedSingleApi: String = "" // "" = all enabled sources
    @State private var searchTask: Task<Void, Never>?
    @State private var activePlayer: PlayerLaunch?
    @State private var deferredChangeSourceQuery: String?
    @State private var showEditAlert = false
    @State private var editDraft = ""
    @State private var errorAlertTitle = ""
    @State private var errorAlertMsg = ""
    @State private var showErrorAlert = false
    @State private var anchorFrames = AnchorFrameStore()
    @State private var activeDropdown: AnchorDropdownState?
    @State private var scrollTopTick = 0

    private var passedCount: Int { buckets.filter(\.verified).count }
    private var hasPending: Bool { buckets.contains { $0.status == "待继续" || $0.status == "等待中" } }
    private var doneCount: Int { buckets.filter { $0.status != "搜索中" && $0.status != "检测首集" && $0.status != "等待中" && $0.status != "待继续" }.count }

    private var scopeLabel: String {
        if !selectedSingleApi.isEmpty, let s = library.sources.first(where: { $0.api == selectedSingleApi }) {
            return s.name
        }
        return "已启用 \(library.sources.filter(\.enabled).count) 个片源"
    }

    var body: some View {
        GeometryReader { geo in
            ZStack(alignment: .topLeading) {
                VStack(alignment: .leading, spacing: 0) {
                    // 1:1 Android sourceBar (height 48, left 16, right 8)
                    HStack {
                        Text(scopeLabel)
                            .font(.system(size: 13))
                            .foregroundStyle(secondaryColor)
                            .lineLimit(1)
                        Spacer()
                        Button {
                            if activeDropdown != nil { activeDropdown = nil; return }
                            var opts = [AnchorDropdownItem(id: "", label: "全部已启用片源")]
                            opts.append(contentsOf: library.sources.map { AnchorDropdownItem(id: $0.api, label: $0.name) })
                            activeDropdown = AnchorDropdownState(
                                items: opts,
                                selectedId: selectedSingleApi,
                                anchorFrame: anchorFrames["scope-btn"],
                                minWidth: 184,
                                maxHeight: 344,
                                alignTrailing: true
                            ) { picked in
                                selectedSingleApi = picked
                                startSearch(query)
                            }
                        } label: {
                            Text("搜索范围")
                                .font(.system(size: 14))
                                .foregroundStyle(brandBlue)
                                .padding(.horizontal, 8)
                                .frame(height: 48)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(NeutralPressButtonStyle(cornerRadius: 8))
                        .trackDropdownAnchor("scope-btn", in: .named("agg-root"), store: anchorFrames)
                    }
                    .padding(.leading, 16)
                    .padding(.trailing, 8)

                    let canContinue = !searching && (paused || hasPending)
                    let stateStr = searching ? "检索中" : (canContinue ? "已暂停" : "检索完成")
                    Text("搜索进度 \(doneCount)/\(buckets.count) · \(stateStr)\n\(passedCount) 个来源首集通过")
                        .font(.system(size: 13))
                        .foregroundStyle(secondaryColor)
                        .padding(.horizontal, 20)
                        .padding(.vertical, 4)

                    Button {
                        if searching {
                            stopSearch()
                        } else if canContinue {
                            continueSearch()
                        } else {
                            editDraft = query
                            showEditAlert = true
                        }
                    } label: {
                        Text(searching ? "停止搜索" : (canContinue ? "继续搜索" : "修改搜索词"))
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundStyle(brandBlue)
                            .frame(maxWidth: .infinity)
                            .frame(height: 48)
                            .background(pillInactiveColor)
                            .clipShape(RoundedRectangle(cornerRadius: 10))
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(NeutralPressButtonStyle(cornerRadius: 10))
                    .padding(.horizontal, 16)
                    .padding(.top, 4)
                    .padding(.bottom, 6)

                    ScrollView {
                        VStack(alignment: .leading, spacing: 0) {
                            Text("播放来源")
                                .font(.system(size: 23, weight: .bold))
                                .foregroundStyle(inkColor)
                            Text(query)
                                .font(.system(size: 13))
                                .foregroundStyle(secondaryColor)
                                .lineLimit(2)
                                .padding(.top, 4)
                                .padding(.bottom, 8)

                            LazyVStack(spacing: 10) {
                                ForEach(buckets.indices, id: \.self) { idx in
                                    let b = buckets[idx]
                                    VStack(spacing: 0) {
                                        Button {
                                            withAnimation(.easeInOut(duration: 0.16)) {
                                                buckets[idx].expanded.toggle()
                                            }
                                        } label: {
                                            HStack(spacing: 10) {
                                                VStack(alignment: .leading, spacing: 3) {
                                                    Text(b.source.name)
                                                        .font(.system(size: 16, weight: .bold))
                                                        .foregroundStyle(inkColor)
                                                        .lineLimit(2)
                                                    Text(b.speedText.isEmpty ? b.status : "\(b.status) · \(b.speedText)")
                                                        .font(.system(size: 13))
                                                        .foregroundStyle(b.verified ? brandBlue : (b.status.contains("失败") ? errorRedColor : secondaryColor))
                                                        .lineLimit(1)
                                                }
                                                Spacer()
                                                AndroidIcons.expandChevron(isOpen: b.expanded)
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

                                        if b.expanded {
                                            if b.items.isEmpty {
                                                HStack {
                                                    Text("暂无结果")
                                                        .font(.system(size: 13))
                                                        .foregroundStyle(secondaryColor)
                                                    Spacer()
                                                }
                                                .padding(.horizontal, 14)
                                                .padding(.bottom, 12)
                                            } else {
                                                Rectangle()
                                                    .fill(borderStrokeColor)
                                                    .frame(height: 1)
                                                    .padding(.horizontal, 14)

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
                                                            HStack(spacing: 0) {
                                                                RemotePosterImage(urlString: item.cover, titleName: item.name)
                                                                    .frame(width: 46, height: 62)
                                                                    .clipShape(RoundedRectangle(cornerRadius: 7))

                                                                VStack(alignment: .leading, spacing: 4) {
                                                                    Text(item.name)
                                                                        .font(.system(size: 15, weight: .bold))
                                                                        .foregroundStyle(inkColor)
                                                                        .lineLimit(1)
                                                                    if !item.note.isEmpty {
                                                                        Text(item.note)
                                                                            .font(.system(size: 13))
                                                                            .foregroundStyle(secondaryColor)
                                                                            .lineLimit(1)
                                                                    }
                                                                }
                                                                .padding(.leading, 12)
                                                                .padding(.trailing, 10)

                                                                Spacer(minLength: 0)
                                                                AndroidIcons.playCircle(size: 28)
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
                                    }
                                    .background(cardSurfaceColor)
                                    .clipShape(RoundedRectangle(cornerRadius: 12))
                                }
                            }
                        }
                        .padding(.horizontal, 20)
                        .padding(.top, 8)
                        .padding(.bottom, 24)
                    }
                }

                if let dd = activeDropdown {
                    AnchorDropdownOverlay(state: dd, containerSize: geo.size) {
                        activeDropdown = nil
                    }
                }
            }
            .coordinateSpace(name: "agg-root")
        }
        .background(appBgColor)
        .navigationBarHidden(true)
        .fullScreenCover(item: $activePlayer, onDismiss: {
            if let q = deferredChangeSourceQuery, !q.isEmpty {
                deferredChangeSourceQuery = nil
                if q != query {
                    query = q
                    startSearch(q)
                }
            }
        }) { launch in
            PlayerScreen(
                launch: launch,
                onClose: { activePlayer = nil },
                onChangeSource: { workName in
                    deferredChangeSourceQuery = workName
                    activePlayer = nil
                }
            )
        }
        .alert("修改搜索词", isPresented: $showEditAlert) {
            TextField("搜索片名", text: $editDraft)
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
        let activeSources: [VideoSource]
        if !selectedSingleApi.isEmpty, let one = library.sources.first(where: { $0.api == selectedSingleApi }) {
            activeSources = [one]
        } else {
            let enabled = library.sources.filter(\.enabled)
            activeSources = enabled.filter(\.isPremium) + enabled.filter { !$0.isPremium }
        }
        buckets = activeSources.map { SourceSearchBucket(source: $0, status: "等待中") }
        paused = false
        runPendingBatch()
    }

    private func stopSearch() {
        searchRunId &+= 1
        searchTask?.cancel()
        searchTask = nil
        searching = false
        var anyLeft = false
        for i in buckets.indices {
            if buckets[i].status == "搜索中" || buckets[i].status == "检测首集" || buckets[i].status == "等待中" || buckets[i].status == "待继续" {
                buckets[i].status = buckets[i].verified ? "首集通过" : "待继续"
                if !buckets[i].verified { anyLeft = true }
            }
        }
        paused = anyLeft
        sortBuckets()
    }

    private func continueSearch() {
        paused = false
        runPendingBatch()
    }

    private func runPendingBatch() {
        searchRunId &+= 1
        let currentRunId = searchRunId
        let batchSize = library.searchStopCount
        let startPassed = passedCount
        let stopGoal = batchSize <= 0 ? 0 : (startPassed + batchSize)
        let pendingSources = buckets.filter { $0.status == "等待中" || $0.status == "待继续" }.map(\.source)
        guard !pendingSources.isEmpty else {
            searching = false
            paused = false
            return
        }
        searching = true
        let keyword = query
        searchTask = Task {
            let maxConcurrent = 4
            let premiumBatch = pendingSources.filter(\.isPremium)
            let normalBatch = pendingSources.filter { !$0.isPremium }
            let batches = [premiumBatch, normalBatch].filter { !$0.isEmpty }
            for batch in batches {
                if Task.isCancelled { break }
                let stillActiveBefore = await MainActor.run { searchRunId == currentRunId && searching }
                if !stillActiveBefore { break }
                var nextIdx = 0
                await withTaskGroup(of: Void.self) { group in
                    let initial = min(maxConcurrent, batch.count)
                    while nextIdx < initial {
                        let src = batch[nextIdx]
                        nextIdx += 1
                        group.addTask {
                            await runOneSource(src, keyword: keyword, stopGoal: stopGoal, runId: currentRunId)
                        }
                    }
                    while await group.next() != nil {
                        if Task.isCancelled { break }
                        let stillActive = await MainActor.run { searchRunId == currentRunId && searching }
                        if !stillActive { break }
                        if nextIdx < batch.count {
                            let src = batch[nextIdx]
                            nextIdx += 1
                            group.addTask {
                                await runOneSource(src, keyword: keyword, stopGoal: stopGoal, runId: currentRunId)
                            }
                        }
                    }
                }
            }
            await MainActor.run {
                guard searchRunId == currentRunId else { return }
                searching = false
                paused = hasPending
                sortBuckets()
            }
        }
    }

    private func sortBuckets() {
        buckets.sort { a, b in
            if a.verified != b.verified { return a.verified }
            if a.items.isEmpty != b.items.isEmpty { return !a.items.isEmpty }
            return false
        }
    }

    private func retrySingle(_ src: VideoSource) {
        let rid = searchRunId
        Task {
            await updateBucket(src.id, runId: rid) { b in b.status = "搜索中"; b.speedText = ""; b.error = ""; b.verified = false; b.items = [] }
            await runOneSource(src, keyword: query, stopGoal: 0, runId: rid)
        }
    }

    private func runOneSource(_ src: VideoSource, keyword: String, stopGoal: Int, runId: Int) async {
        if Task.isCancelled { return }
        await updateBucket(src.id, runId: runId) { $0.status = "搜索中" }
        do {
            let found = try await CatalogService.shared.search(source: src, keyword: keyword)
            if Task.isCancelled { return }
            if found.isEmpty {
                await updateBucket(src.id, runId: runId) { $0.status = "无结果" }
                return
            }
            await updateBucket(src.id, runId: runId) { b in b.items = found; b.status = "检测首集" }
            let rawLines = try await CatalogService.shared.fetchLines(source: src, item: found[0])
            if Task.isCancelled { return }
            let orderedLines = await MainActor.run {
                library.orderLinesWithPreferred(rawLines, sourceApi: src.api, titleName: found[0].name)
            }
            var passedBps: Double? = nil
            var passedLineName = ""
            var lastErr: Error? = nil
            for line in orderedLines.prefix(6) {
                if Task.isCancelled { return }
                guard let ep0 = line.episodes.first else { continue }
                do {
                    passedBps = try await CatalogService.shared.probeSpeed(mediaUrl: ep0.url)
                    passedLineName = line.name
                    break
                } catch {
                    lastErr = error
                }
            }
            guard let bps = passedBps else {
                if let err = lastErr { throw err }
                await updateBucket(src.id, runId: runId) { $0.status = "首集失败" }
                return
            }
            if !passedLineName.isEmpty {
                await MainActor.run {
                    library.rememberPreferredLine(sourceApi: src.api, titleName: found[0].name, lineName: passedLineName)
                }
            }
            if Task.isCancelled { return }
            await updateBucket(src.id, runId: runId) { b in
                b.verified = true
                b.status = "首集通过"
                b.speedText = TextFormat.speed(bps)
            }
            if stopGoal > 0 {
                let reached = await MainActor.run { searchRunId == runId && buckets.filter(\.verified).count >= stopGoal }
                if reached {
                    await MainActor.run { stopSearch() }
                }
            }
        } catch {
            if Task.isCancelled { return }
            await updateBucket(src.id, runId: runId) { b in
                b.error = error.localizedDescription
                b.status = "首集失败"
            }
        }
    }

    @MainActor
    private func updateBucket(_ id: String, runId: Int, mutate: (inout SourceSearchBucket) -> Void) {
        guard searchRunId == runId else { return }
        if let idx = buckets.firstIndex(where: { $0.id == id }) {
            mutate(&buckets[idx])
        }
    }
}

// MARK: - 5. Favorites Tab ("收藏" — Exact Android followCloudBar + 3/5-col Grid)

struct FavoritesTabView: View {
    let resetToken: UUID
    let isActiveTab: Bool
    @EnvironmentObject var library: LibraryStore
    @EnvironmentObject var directPlay: DirectPlayCoordinator
    @State private var path = NavigationPath()
    @State private var syncing = false
    @State private var activePlayer: PlayerLaunch?
    @State private var deferredChangeSourceQuery: String?
    @State private var showDavSheet = false

    private var visibleDavStatus: String {
        let s = library.davStatus.trimmingCharacters(in: .whitespacesAndNewlines)
        if s == "已开启" || s == "同步成功" { return "" }
        return s
    }

    var body: some View {
        NavigationStack(path: $path) {
            GeometryReader { geo in
                let cols = androidPosterGridColumns(width: geo.size.width)

                VStack(spacing: 0) {
                    // 1:1 Android followCloudBar (left 16, right 12, top 6, bottom 4, ic_sync 18dp + "同步" 14pt BLUE)
                    HStack(spacing: 0) {
                        Text(syncing ? "正在加载云端数据…" : visibleDavStatus)
                            .font(.system(size: 13))
                            .foregroundStyle(secondaryColor)
                            .lineLimit(1)
                            .padding(.trailing, 8)
                        Spacer(minLength: 0)
                        Button {
                            if library.davConfig.enabled && !library.davConfig.url.isEmpty {
                                Task { await syncNow() }
                            } else {
                                showDavSheet = true
                            }
                        } label: {
                            HStack(spacing: 6) {
                                AndroidIcons.syncArrows(size: 18, color: brandBlue)
                                Text("同步")
                                    .font(.system(size: 14))
                                    .foregroundStyle(brandBlue)
                            }
                            .padding(.horizontal, 8)
                            .frame(height: 46)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(NeutralPressButtonStyle(cornerRadius: 8))
                        .disabled(syncing)
                    }
                    .padding(.leading, 16)
                    .padding(.trailing, 12)
                    .padding(.top, 6)
                    .padding(.bottom, 4)

                    if library.favorites.isEmpty {
                        Spacer()
                        Text("暂无收藏")
                            .font(.system(size: 16))
                            .foregroundStyle(secondaryColor)
                        Spacer()
                    } else {
                        ScrollView {
                            LazyVGrid(columns: cols, spacing: 12) {
                                ForEach(library.favorites) { item in
                                    PosterCardView(
                                        title: item,
                                        subtitleOverride: watchSummary(for: item) ?? (item.note.isEmpty ? "点击播放" : item.note),
                                        marqueeSubtitle: true
                                    )
                                    .contentShape(Rectangle())
                                    .onLongPressGesture(minimumDuration: 0.45, maximumDistance: 12) {
                                        directPlay.showPosterPreview(for: item, library: library)
                                    }
                                    .onTapGesture {
                                        openFavorite(item)
                                    }
                                }
                            }
                            .padding(.horizontal, 16)
                            .padding(.top, 8)
                            .padding(.bottom, 24)
                        }
                    }
                }
            }
            .background(appBgColor)
            .navigationBarHidden(true)
            .floatingDialog(isPresented: $showDavSheet) {
                WebDavSettingsSheet { showDavSheet = false }
            }
            .fullScreenCover(item: $activePlayer, onDismiss: {
                if let q = deferredChangeSourceQuery, !q.isEmpty {
                    deferredChangeSourceQuery = nil
                    path.append(AppRoute.aggregateSearch(q))
                }
            }) { launch in
                PlayerScreen(launch: launch, onClose: { activePlayer = nil }) { workName in
                    deferredChangeSourceQuery = workName
                    activePlayer = nil
                }
            }
            .appDestinations()
        }
        .onChange(of: resetToken) { _ in
            if !path.isEmpty { path = NavigationPath() }
        }
        .onChange(of: directPlay.pendingChangeSourceQuery) { q in
            guard isActiveTab, let q, !q.isEmpty else { return }
            directPlay.pendingChangeSourceQuery = nil
            path.append(AppRoute.aggregateSearch(q))
        }
    }

    private func openFavorite(_ item: MediaTitle) {
        directPlay.startDirectPlay(for: item, library: library)
    }

    private func watchSummary(for item: MediaTitle) -> String? {
        let wk = TextFormat.titleKey(item.name)
        guard let rec = library.history.first(where: { TextFormat.titleKey($0.title.name) == wk }) else { return nil }
        return (rec.episodeName.isEmpty ? "" : "\(rec.episodeName) · ") + "看到 \(TextFormat.clock(rec.seconds))"
    }

    private func syncNow() async {
        syncing = true
        do {
            let res = try await CatalogService.shared.syncWebDav(
                config: library.davConfig,
                favorites: library.favorites,
                history: library.history,
                historyClearedAt: library.historyClearedAt,
                deletedFavorites: library.deletedFavorites
            )
            await MainActor.run {
                library.applySync(favorites: res.favorites, history: res.history)
                library.davStatus = ""
                syncing = false
            }
        } catch {
            await MainActor.run { library.davStatus = error.localizedDescription; syncing = false }
        }
    }
}

// MARK: - 6. Profile Tab ("我的" — Exact Android profile(): 16pt BLUE text + 1:1 Vector Icons)

struct ProfileTabView: View {
    let resetToken: UUID
    let isActiveTab: Bool
    @EnvironmentObject var library: LibraryStore
    @EnvironmentObject var directPlay: DirectPlayCoordinator
    @State private var path = NavigationPath()
    @State private var showDavSheet = false
    @State private var syncing = false

    private var visibleDavStatus: String {
        if syncing { return "正在加载云端数据…" }
        let s = library.davStatus.trimmingCharacters(in: .whitespacesAndNewlines)
        if s == "已开启" || s == "同步成功" { return "" }
        return s
    }

    var body: some View {
        NavigationStack(path: $path) {
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    Text("coachpotato")
                        .font(.system(size: 24, weight: .bold))
                        .foregroundStyle(inkColor)
                    Text(Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0.5.48")
                        .font(.system(size: 12))
                        .foregroundStyle(secondaryColor)
                        .padding(.top, 4)
                        .padding(.bottom, 24)

                    NavigationLink(value: AppRoute.history) {
                        profileRowLabel(title: "观看历史") {
                            AndroidIcons.history(size: 22, color: brandBlue)
                        }
                    }
                    .buttonStyle(NeutralPressButtonStyle(cornerRadius: 8))

                    NavigationLink(value: AppRoute.downloads) {
                        ProfileDownloadsRowLabel()
                    }
                    .buttonStyle(NeutralPressButtonStyle(cornerRadius: 8))

                    NavigationLink(value: AppRoute.sources) {
                        profileRowLabel(title: "片源管理") {
                            AndroidIcons.mediaSources(size: 22, color: brandBlue)
                        }
                    }
                    .buttonStyle(NeutralPressButtonStyle(cornerRadius: 8))

                    HStack(spacing: 4) {
                        Button {
                            showDavSheet = true
                        } label: {
                            HStack(spacing: 12) {
                                AndroidIcons.cloudSync(size: 22, color: brandBlue)
                                Text("WebDAV 同步")
                                    .font(.system(size: 16))
                                    .foregroundStyle(brandBlue)
                            }
                            .padding(.horizontal, 8)
                            .frame(height: 56)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(NeutralPressButtonStyle(cornerRadius: 8))

                        if library.davConfig.enabled && !library.davConfig.url.isEmpty {
                            HStack(spacing: 4) {
                                AndroidIcons.checkCircleSync(size: 15, color: brandBlue)
                                Text("已开启")
                                    .font(.system(size: 12))
                                    .foregroundStyle(brandBlue)
                            }
                            .padding(.horizontal, 8)
                            .padding(.vertical, 4)
                            .background(selectedBgColor)
                            .clipShape(Capsule())
                        }

                        Spacer()
                    }

                    if !visibleDavStatus.isEmpty {
                        Text(visibleDavStatus)
                            .font(.system(size: 13))
                            .foregroundStyle(secondaryColor)
                            .padding(.leading, 14)
                    }

                    Rectangle()
                        .fill(borderStrokeColor)
                        .frame(height: 1)
                        .padding(.vertical, 12)

                    Button {
                        library.toggleTheme()
                    } label: {
                        profileRowLabel(title: library.isDarkMode ? "浅色模式" : "深色模式") {
                            if library.isDarkMode {
                                AndroidIcons.sun(size: 22, color: brandBlue)
                            } else {
                                AndroidIcons.moon(size: 22, color: brandBlue)
                            }
                        }
                    }
                    .buttonStyle(NeutralPressButtonStyle(cornerRadius: 8))
                }
                .padding(.horizontal, 20)
                .padding(.top, 24)
                .padding(.bottom, 16)
            }
            .background(appBgColor)
            .navigationBarHidden(true)
            .floatingDialog(isPresented: $showDavSheet) {
                WebDavSettingsSheet { showDavSheet = false }
            }
            .appDestinations()
        }
        .onChange(of: resetToken) { _ in
            if !path.isEmpty { path = NavigationPath() }
        }
        .onChange(of: directPlay.pendingChangeSourceQuery) { q in
            guard isActiveTab, let q, !q.isEmpty else { return }
            directPlay.pendingChangeSourceQuery = nil
            path.append(AppRoute.aggregateSearch(q))
        }
    }

    private func profileRowLabel<Icon: View>(title: String, @ViewBuilder icon: () -> Icon) -> some View {
        HStack(spacing: 12) {
            icon()
            Text(title)
                .font(.system(size: 16))
                .foregroundStyle(brandBlue)
            Spacer()
        }
        .padding(.horizontal, 8)
        .frame(height: 56)
        .contentShape(Rectangle())
    }
}

private struct ProfileDownloadsRowLabel: View {
    @State private var count = DownloadEngine.shared.taskCount()

    var body: some View {
        HStack(spacing: 12) {
            AndroidIcons.download(size: 22, color: brandBlue)
            Text(count > 0 ? "离线下载 (\(count))" : "离线下载")
                .font(.system(size: 16))
                .foregroundStyle(brandBlue)
            Spacer()
        }
        .padding(.horizontal, 8)
        .frame(height: 56)
        .contentShape(Rectangle())
        .task {
            while !Task.isCancelled {
                let next = DownloadEngine.shared.taskCount()
                if next != count { count = next }
                try? await Task.sleep(nanoseconds: 800_000_000)
            }
        }
    }
}

// MARK: - 7. Downloads Manage View (Exact Android downloads() + refreshDownloads())

struct DownloadsManageView: View {
    var onClose: (() -> Void)? = nil
    @EnvironmentObject var directPlay: DirectPlayCoordinator
    @ObservedObject private var downloader = DownloadEngine.shared
    @State private var activePlayer: PlayerLaunch?
    @State private var deferredChangeSourceQuery: String?

    var body: some View {
        VStack(spacing: 0) {
            SubPageHeader("离线下载") {
                if let onClose {
                    AndroidTextButton(title: "关闭", height: 44) {
                        onClose()
                    }
                }
            }

            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    if downloader.tasks.isEmpty {
                        Text("暂无离线下载任务，可在播放页点击“下载”缓存单集或批量选集。")
                            .font(.system(size: 14))
                            .foregroundStyle(secondaryColor)
                            .padding(.vertical, 16)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    } else {
                        LazyVStack(spacing: 10) {
                            ForEach(downloader.tasks) { t in
                                VStack(alignment: .leading, spacing: 0) {
                                    Text("\(t.titleName) · \(t.episodeName)")
                                        .font(.system(size: 15, weight: .bold))
                                        .foregroundStyle(inkColor)

                                    Text(statusLine(t))
                                        .font(.system(size: 12))
                                        .foregroundStyle(t.status == "failed" ? errorRedColor : secondaryColor)
                                        .padding(.top, 4)
                                        .padding(.bottom, 6)

                                    if t.status == "downloading" || t.status == "queued" {
                                        ProgressView(value: min(100, max(0, t.progress)), total: 100)
                                            .tint(brandBlue)
                                            .padding(.bottom, 8)
                                    }

                                    // Exact Android button row (40pt height, 8pt radius, BLUE fill for primary, BLUE text for secondary)
                                    HStack(spacing: 8) {
                                        if t.status == "done" {
                                            Button {
                                                openTask(t, isLive: false)
                                            } label: {
                                                Text("离线播放")
                                                    .font(.system(size: 14))
                                                    .foregroundStyle(.white)
                                                    .frame(maxWidth: .infinity)
                                                    .frame(height: 40)
                                                    .background(brandBlue)
                                                    .clipShape(RoundedRectangle(cornerRadius: 8))
                                            }
                                            .buttonStyle(.plain)
                                        } else if t.status == "downloading" || t.status == "queued" {
                                            if t.status == "downloading" {
                                                Button {
                                                    openTask(t, isLive: true)
                                                } label: {
                                                    Text("边下边播")
                                                        .font(.system(size: 14))
                                                        .foregroundStyle(.white)
                                                        .frame(maxWidth: .infinity)
                                                        .frame(height: 40)
                                                        .background(brandBlue)
                                                        .clipShape(RoundedRectangle(cornerRadius: 8))
                                                }
                                                .buttonStyle(.plain)
                                            }
                                            Button {
                                                downloader.cancel(t.id)
                                            } label: {
                                                Text("取消")
                                                    .font(.system(size: 14))
                                                    .foregroundStyle(brandBlue)
                                                    .frame(width: t.status == "downloading" ? 72 : nil)
                                                    .frame(maxWidth: t.status == "downloading" ? nil : .infinity)
                                                    .frame(height: 40)
                                                    .contentShape(Rectangle())
                                            }
                                            .buttonStyle(NeutralPressButtonStyle(cornerRadius: 8))
                                        } else {
                                            Button {
                                                downloader.retry(t.id)
                                            } label: {
                                                Text("重试")
                                                    .font(.system(size: 14))
                                                    .foregroundStyle(brandBlue)
                                                    .frame(maxWidth: .infinity)
                                                    .frame(height: 40)
                                                    .contentShape(Rectangle())
                                            }
                                            .buttonStyle(NeutralPressButtonStyle(cornerRadius: 8))
                                        }

                                        Button {
                                            downloader.remove(t.id, deleteFile: true)
                                        } label: {
                                            Text("删除")
                                                .font(.system(size: 14))
                                                .foregroundStyle(brandBlue)
                                                .frame(width: 72, height: 40)
                                                .contentShape(Rectangle())
                                        }
                                        .buttonStyle(NeutralPressButtonStyle(cornerRadius: 8))
                                    }
                                }
                                .padding(.horizontal, 14)
                                .padding(.vertical, 12)
                                .background(cardSurfaceColor)
                                .clipShape(RoundedRectangle(cornerRadius: 12))
                            }
                        }
                    }
                }
                .padding(.horizontal, 16)
                .padding(.top, 8)
                .padding(.bottom, 24)
            }
        }
        .background(appBgColor)
        .navigationBarHidden(true)
        .fullScreenCover(item: $activePlayer, onDismiss: {
            if let q = deferredChangeSourceQuery, !q.isEmpty {
                deferredChangeSourceQuery = nil
                directPlay.pendingChangeSourceQuery = q
            }
        }) { launch in
            PlayerScreen(
                launch: launch,
                onClose: { activePlayer = nil },
                onChangeSource: { workName in
                    deferredChangeSourceQuery = workName
                    activePlayer = nil
                }
            )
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
        let line = MediaLine(name: isLive ? "本地缓存流" : "本地文件", episodes: [ep])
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

// MARK: - 8. History List View (Exact Android contextHeader + vertical 3-dots + 3/5-col Grid)

struct HistoryListView: View {
    @EnvironmentObject var library: LibraryStore
    @EnvironmentObject var directPlay: DirectPlayCoordinator
    @State private var activePlayer: PlayerLaunch?
    @State private var fallbackQuery: String?
    @State private var deferredChangeSourceQuery: String?
    @State private var anchorFrames = AnchorFrameStore()
    @State private var activeDropdown: AnchorDropdownState?
    @State private var scrollTopTick = 0
    @State private var showClearAlert = false

    var body: some View {
        GeometryReader { rootGeo in
            let cols = androidPosterGridColumns(width: rootGeo.size.width)

            ZStack(alignment: .topLeading) {
                VStack(spacing: 0) {
                    SubPageHeader("观看历史") {
                        Button {
                            if activeDropdown != nil { activeDropdown = nil; return }
                            activeDropdown = AnchorDropdownState(
                                items: [AnchorDropdownItem(id: "clear", label: "清空观看历史")],
                                selectedId: "",
                                anchorFrame: anchorFrames["history-more"],
                                minWidth: 144,
                                maxHeight: 160,
                                alignTrailing: true
                            ) { picked in
                                if picked == "clear" {
                                    showClearAlert = true
                                }
                            }
                        } label: {
                            AndroidIcons.verticalMore(color: inkColor)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(NeutralPressButtonStyle(cornerRadius: 8))
                        .trackDropdownAnchor("history-more", in: .named("history-root"), store: anchorFrames)
                    }

                    if library.history.isEmpty {
                        Spacer()
                        Text("暂无观看记录")
                            .font(.system(size: 16))
                            .foregroundStyle(secondaryColor)
                        Spacer()
                    } else {
                        ScrollView {
                            LazyVGrid(columns: cols, spacing: 12) {
                                ForEach(library.history) { rec in
                                    let sub = (rec.episodeName.isEmpty ? "" : "\(rec.episodeName) · ") + "看到 \(TextFormat.clock(rec.seconds))"
                                    PosterCardView(
                                        title: rec.title,
                                        subtitleOverride: sub,
                                        marqueeSubtitle: true
                                    )
                                    .contentShape(Rectangle())
                                    .onLongPressGesture(minimumDuration: 0.45, maximumDistance: 12) {
                                        directPlay.showPosterPreview(for: rec.title, historyRecord: rec, library: library)
                                    }
                                    .onTapGesture {
                                        openHistoryRecord(rec)
                                    }
                                }
                            }
                            .padding(.horizontal, 16)
                            .padding(.top, 8)
                            .padding(.bottom, 24)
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
        }
        .background(appBgColor)
        .navigationBarHidden(true)
        .fullScreenCover(item: $activePlayer, onDismiss: {
            if let q = deferredChangeSourceQuery, !q.isEmpty {
                deferredChangeSourceQuery = nil
                fallbackQuery = q
            }
        }) { launch in
            PlayerScreen(launch: launch, onClose: { activePlayer = nil }) { workName in
                deferredChangeSourceQuery = workName
                activePlayer = nil
            }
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
        directPlay.resumeHistoryRecord(rec, library: library)
    }
}

// MARK: - 9. Sources Manage View (Exact Android renderSources())

struct SourcesManageView: View {
    @EnvironmentObject var library: LibraryStore
    @State private var anchorFrames = AnchorFrameStore()
    @State private var activeDropdown: AnchorDropdownState?
    @State private var scrollTopTick = 0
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
            if a.isPremium != b.isPremium { return a.isPremium }
            if a.enabled != b.enabled { return a.enabled }
            return false
        }
    }

    var body: some View {
        GeometryReader { rootGeo in
            ZStack(alignment: .topLeading) {
                VStack(spacing: 0) {
                    SubPageHeader("片源管理")

                    ScrollView {
                        VStack(alignment: .leading, spacing: 0) {
                            // 1. 浏览规则库 · N 条 (height 52, 14pt BLUE)
                            NavigationLink(value: AppRoute.ruleRepository) {
                                Text("浏览规则库 · \(repoCount) 条")
                                    .font(.system(size: 14))
                                    .foregroundStyle(brandBlue)
                                    .frame(maxWidth: .infinity)
                                    .frame(height: 52)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(NeutralPressButtonStyle(cornerRadius: 8))

                            // 2. 可用源搜索停止个数
                            HStack {
                                Text("可用源搜索停止个数")
                                    .font(.system(size: 15))
                                    .foregroundStyle(inkColor)
                                Spacer()
                                Button {
                                    if activeDropdown != nil { activeDropdown = nil; return }
                                    activeDropdown = AnchorDropdownState(
                                        items: stopOptions.map { AnchorDropdownItem($0) },
                                        selectedId: stopLabel,
                                        anchorFrame: anchorFrames["stop-count"],
                                        minWidth: 96,
                                        maxHeight: 344,
                                        alignTrailing: true
                                    ) { picked in
                                        library.setSearchStopCount(picked == "不限" ? 0 : (Int(picked) ?? 5))
                                    }
                                } label: {
                                    HStack(spacing: 4) {
                                        Text(stopLabel)
                                            .font(.system(size: 15))
                                            .foregroundStyle(brandBlue)
                                        AndroidIcons.chevronDown(size: 16, color: brandBlue)
                                    }
                                    .padding(.leading, 10)
                                    .padding(.trailing, 8)
                                    .frame(height: 48)
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(NeutralPressButtonStyle(cornerRadius: 6))
                                .trackDropdownAnchor("stop-count", in: .named("sources-root"), store: anchorFrames)
                            }
                            .padding(.leading, 8)
                            .padding(.trailing, 4)
                            .padding(.vertical, 4)

                            // 3. 片源列表（按优质/普通分组）
                            LazyVStack(alignment: .leading, spacing: 0) {
                                ForEach([true, false], id: \.self) { isPrem in
                                    let group = orderedSources.filter { $0.isPremium == isPrem }
                                    if !group.isEmpty {
                                        Text("\(isPrem ? "优质片源（优先搜索）" : "普通片源（兜底搜索）") · \(group.count)")
                                            .font(.system(size: 13, weight: .semibold))
                                            .foregroundStyle(secondaryColor)
                                            .padding(.leading, 8)
                                            .padding(.top, isPrem ? 10 : 16)
                                            .padding(.bottom, 4)
                                        ForEach(group) { src in
                                            HStack(spacing: 6) {
                                                VStack(alignment: .leading, spacing: 2) {
                                                    Text(src.name)
                                                        .font(.system(size: 16))
                                                        .foregroundStyle(inkColor)
                                                        .lineLimit(1)
                                                    Text("\(src.isPremium ? "优质 · " : "普通 · ")\(URL(string: src.api)?.host ?? src.api)")
                                                        .font(.system(size: 12))
                                                        .foregroundStyle(src.isPremium ? brandBlue : secondaryColor)
                                                        .lineLimit(1)
                                                }
                                                .frame(maxWidth: .infinity, alignment: .leading)
                                                .padding(.vertical, 12)
                                                .padding(.leading, 8)

                                                Button {
                                                    library.toggleSourceTier(src)
                                                } label: {
                                                    Text(src.isPremium ? "优质" : "普通")
                                                        .font(.system(size: 12, weight: .medium))
                                                        .foregroundStyle(src.isPremium ? brandBlue : secondaryColor)
                                                        .frame(width: 44, height: 48)
                                                        .contentShape(Rectangle())
                                                }
                                                .buttonStyle(NeutralPressButtonStyle(cornerRadius: 8))

                                                AndroidMaterialSwitch(isOn: Binding(
                                                    get: { src.enabled },
                                                    set: { _ in library.toggleSource(src) }
                                                ))
                                                .frame(width: 52, height: 48)

                                                Button {
                                                    removeTarget = src
                                                } label: {
                                                    Text("移除")
                                                        .font(.system(size: 14))
                                                        .foregroundStyle(brandBlue)
                                                        .frame(width: 52, height: 48)
                                                        .contentShape(Rectangle())
                                                }
                                                .buttonStyle(NeutralPressButtonStyle(cornerRadius: 8))
                                            }
                                        }
                                    }
                                }
                            }

                            // 4. 导入按钮 (height 52, 14pt BLUE)
                            Button {
                                showFileImporter = true
                            } label: {
                                Text("从 JSON 文件导入")
                                    .font(.system(size: 14))
                                    .foregroundStyle(brandBlue)
                                    .frame(maxWidth: .infinity)
                                    .frame(height: 52)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(NeutralPressButtonStyle(cornerRadius: 8))

                            Button {
                                manualName = ""; manualInput = ""
                                showManualImport = true
                            } label: {
                                Text(importing ? "正在导入…" : "导入规则 / 采集接口")
                                    .font(.system(size: 14))
                                    .foregroundStyle(brandBlue)
                                    .frame(maxWidth: .infinity)
                                    .frame(height: 52)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(NeutralPressButtonStyle(cornerRadius: 8))
                            .disabled(importing)

                            if !importReport.isEmpty {
                                Text(importReport)
                                    .font(.system(size: 13))
                                    .foregroundStyle(secondaryColor)
                                    .padding(.horizontal, 8)
                                    .padding(.top, 16)
                                    .textSelection(.enabled)
                            }
                        }
                        .padding(.horizontal, 16)
                        .padding(.top, 16)
                        .padding(.bottom, 24)
                    }
                }

                if let dd = activeDropdown {
                    AnchorDropdownOverlay(state: dd, containerSize: rootGeo.size) {
                        activeDropdown = nil
                    }
                }
            }
            .coordinateSpace(name: "sources-root")
        }
        .background(appBgColor)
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
                    var lines = ["导入 \(added) 个影视规则；跳过 \(parsed.skipped.count) 个其他格式"]
                    lines.append(contentsOf: parsed.skipped.prefix(8))
                    importReport = lines.joined(separator: "\n")
                } else {
                    importReport = "无法读取所选文件内容"
                }
            }
        }
        .floatingDialog(isPresented: $showManualImport) {
            VStack(alignment: .leading, spacing: 12) {
                Text("导入影视源")
                    .font(.system(size: 20, weight: .bold))
                    .foregroundStyle(inkColor)
                    .padding(.bottom, 2)

                TextField("名称（直接填写采集接口时使用）", text: $manualName)
                    .font(.system(size: 15))
                    .foregroundStyle(inkColor)
                    .padding(12)
                    .background(pillInactiveColor)
                    .clipShape(RoundedRectangle(cornerRadius: 10))

                TextEditor(text: $manualInput)
                    .font(.system(size: 14))
                    .foregroundStyle(inkColor)
                    .frame(height: 116)
                    .padding(8)
                    .scrollContentBackground(.hidden)
                    .background(pillInactiveColor)
                    .clipShape(RoundedRectangle(cornerRadius: 10))
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .overlay(alignment: .topLeading) {
                        if manualInput.isEmpty {
                            Text("粘贴 HTTPS 配置地址、采集接口或 JSON")
                                .font(.system(size: 14))
                                .foregroundStyle(secondaryColor.opacity(0.75))
                                .padding(14)
                                .allowsHitTesting(false)
                        }
                    }

                HStack(spacing: 8) {
                    Spacer()

                    Button {
                        dismissKeyboard()
                        showManualImport = false
                    } label: {
                        Text("取消")
                            .font(.system(size: 14))
                            .foregroundStyle(brandBlue)
                            .padding(.horizontal, 12)
                            .frame(height: 42)
                    }
                    .buttonStyle(NeutralPressButtonStyle(cornerRadius: 8))

                    let trimmedInput = manualInput.trimmingCharacters(in: .whitespacesAndNewlines)
                    Button {
                        let name = manualName.trimmingCharacters(in: .whitespacesAndNewlines)
                        let input = trimmedInput
                        dismissKeyboard()
                        showManualImport = false
                        guard !input.isEmpty else { return }
                        importing = true
                        Task {
                            do {
                                let res = try await CatalogService.shared.importSources(rawInput: input, customName: name)
                                await MainActor.run {
                                    let added = library.installSources(res.sources)
                                    var lines = ["导入 \(added) 个影视规则；跳过 \(res.skipped.count) 个其他格式"]
                                    lines.append(contentsOf: res.skipped.prefix(8))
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
                    } label: {
                        Text("导入")
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 16)
                            .frame(height: 42)
                            .background(trimmedInput.isEmpty ? secondaryColor.opacity(0.45) : brandBlue)
                            .clipShape(RoundedRectangle(cornerRadius: 8))
                    }
                    .buttonStyle(.plain)
                    .disabled(trimmedInput.isEmpty)
                }
                .padding(.top, 4)
            }
        }
    }
}

// MARK: - 10. Rule Repository View (Exact Android showRuleRepository())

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
                            .font(.system(size: 14))
                            .foregroundStyle(.white)
                            .frame(maxWidth: .infinity)
                            .frame(height: 52)
                            .background(missingCount == 0 ? secondaryColor.opacity(0.45) : brandBlue)
                            .clipShape(RoundedRectangle(cornerRadius: 24))
                    }
                    .buttonStyle(.plain)
                    .disabled(missingCount == 0)

                    ForEach(catalog) { src in
                        let installed = installedApis.contains(src.api)
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(src.name)
                                    .font(.system(size: 16))
                                    .foregroundStyle(inkColor)
                                Text("\(URL(string: src.api)?.host ?? src.api)\nJSON API · 搜索与分集")
                                    .font(.system(size: 12))
                                    .foregroundStyle(secondaryColor)
                            }
                            .padding(.vertical, 12)
                            Spacer()
                            Button {
                                library.installSource(src)
                            } label: {
                                Text(installed ? "已安装" : "安装")
                                    .font(.system(size: 14))
                                    .foregroundStyle(installed ? secondaryColor : brandBlue)
                                    .frame(width: 80, height: 48)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(NeutralPressButtonStyle(cornerRadius: 8))
                            .disabled(installed)
                        }
                    }
                }
                .padding(.horizontal, 16)
                .padding(.top, 16)
                .padding(.bottom, 24)
            }
        }
        .background(appBgColor)
        .navigationBarHidden(true)
    }
}

// MARK: - 11. WebDAV Settings Dialog (Exact Android DavLibrary.dialog())

struct WebDavSettingsSheet: View {
    @EnvironmentObject var library: LibraryStore
    var onClose: () -> Void
    @State private var cfg = WebDavConfig()
    @State private var testing = false
    @State private var statusMessage = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("WebDAV 同步")
                .font(.system(size: 20, weight: .bold))
                .foregroundStyle(inkColor)
                .padding(.bottom, 2)

            TextField("https://服务器/目录/", text: $cfg.url)
                .font(.system(size: 15))
                .foregroundStyle(inkColor)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .keyboardType(.URL)
                .padding(12)
                .background(pillInactiveColor)
                .clipShape(RoundedRectangle(cornerRadius: 10))

            TextField("用户名", text: $cfg.username)
                .font(.system(size: 15))
                .foregroundStyle(inkColor)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .padding(12)
                .background(pillInactiveColor)
                .clipShape(RoundedRectangle(cornerRadius: 10))

            SecureField("密码 / 应用专用密码", text: $cfg.password)
                .font(.system(size: 15))
                .foregroundStyle(inkColor)
                .padding(12)
                .background(pillInactiveColor)
                .clipShape(RoundedRectangle(cornerRadius: 10))

            HStack {
                Text("在前台自动同步")
                    .font(.system(size: 15))
                    .foregroundStyle(inkColor)
                Spacer()
                AndroidMaterialSwitch(isOn: $cfg.enabled)
            }
            .padding(.vertical, 2)

            Text("多端填写同一目录；同步收藏和观看进度。" + (statusMessage.isEmpty ? "" : "\n\(statusMessage)"))
                .font(.system(size: 13))
                .foregroundStyle(statusMessage.contains("失败") || statusMessage.contains("错误") ? errorRedColor : secondaryColor)
                .padding(.top, 2)

            HStack(spacing: 12) {
                Button {
                    disconnectSync()
                } label: {
                    Text("断开同步")
                        .font(.system(size: 14))
                        .foregroundStyle(library.davConfig.url.isEmpty ? secondaryColor.opacity(0.5) : brandBlue)
                        .frame(height: 42)
                        .padding(.horizontal, 8)
                }
                .buttonStyle(NeutralPressButtonStyle(cornerRadius: 8))
                .disabled(testing || library.davConfig.url.isEmpty)

                Spacer()

                Button {
                    dismissKeyboard()
                    onClose()
                } label: {
                    Text("关闭")
                        .font(.system(size: 14))
                        .foregroundStyle(brandBlue)
                        .frame(height: 42)
                        .padding(.horizontal, 10)
                }
                .buttonStyle(NeutralPressButtonStyle(cornerRadius: 8))

                Button {
                    saveAndSync()
                } label: {
                    Text(testing ? "同步中…" : "保存并同步")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 16)
                        .frame(height: 42)
                        .background(brandBlue)
                        .clipShape(RoundedRectangle(cornerRadius: 8))
                }
                .buttonStyle(.plain)
                .disabled(testing)
            }
            .padding(.top, 6)
        }
        .onAppear {
            cfg = library.davConfig
            if cfg.url.isEmpty { cfg.enabled = true }
        }
    }

    private func saveAndSync() {
        var next = cfg
        next.url = next.url.trimmingCharacters(in: .whitespacesAndNewlines)
        next.username = next.username.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !next.url.isEmpty else {
            statusMessage = "请输入 HTTPS WebDAV 目录地址。"
            return
        }
        next.enabled = true
        dismissKeyboard()
        library.saveDavConfig(next)
        testing = true
        statusMessage = "正在加载云端数据…"
        Task {
            do {
                let res = try await CatalogService.shared.syncWebDav(
                    config: next,
                    favorites: library.favorites,
                    history: library.history,
                    historyClearedAt: library.historyClearedAt,
                    deletedFavorites: library.deletedFavorites
                )
                await MainActor.run {
                    library.applySync(favorites: res.favorites, history: res.history)
                    library.davStatus = ""
                    statusMessage = "同步完成（收藏 \(res.favorites.count) 条 · 历史 \(res.history.count) 条）"
                    testing = false
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
                        onClose()
                    }
                }
            } catch {
                await MainActor.run {
                    library.davStatus = error.localizedDescription
                    statusMessage = error.localizedDescription
                    testing = false
                }
            }
        }
    }

    private func disconnectSync() {
        let cleared = WebDavConfig(url: "", username: "", password: "", enabled: false)
        dismissKeyboard()
        library.saveDavConfig(cleared)
        cfg = cleared
        statusMessage = ""
        onClose()
    }
}

// MARK: - Long-Press Poster Preview Overlay (1:1 Android Dynamic-Island Spring Card, Zero Haptics)

struct PosterPreviewOverlayView: View {
    let item: MediaTitle
    @EnvironmentObject var library: LibraryStore
    @EnvironmentObject var directPlay: DirectPlayCoordinator

    @State private var backdropAlpha: Double = 0
    @State private var cardScale: CGFloat = 0.80
    @State private var cardAlpha: Double = 0
    @State private var isDismissing: Bool = false

    @State private var metaNote: String = ""
    @State private var metaCountries: String = ""
    @State private var metaActors: String = ""
    @State private var metaIntro: String = ""
    @State private var loadedDouban: Bool = false

    private var cleanTitle: String {
        (item.name.components(separatedBy: " · ").first ?? item.name)
            .replacingOccurrences(of: "\\s*第\\s*\\d+\\s*[集期话話].*$", with: "", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var doubanId: String {
        if item.key.hasPrefix("douban:") {
            let id = String(item.key.dropFirst("douban:".count))
            if id.allSatisfy(\.isNumber) { return id }
        }
        return ""
    }

    private var hasHistory: Bool {
        directPlay.previewHistoryRecord != nil
    }

    var body: some View {
        GeometryReader { geo in
            let cardWidth = min(380, geo.size.width * 0.88)
            ZStack {
                Color.black.opacity(0.50 * backdropAlpha)
                    .ignoresSafeArea()
                    .onTapGesture { dismissAnimated() }

                VStack(alignment: .leading, spacing: 0) {
                    // Header: left poster + right pure Douban metadata
                    HStack(alignment: .top, spacing: 14) {
                        RemotePosterImage(urlString: item.cover, titleName: cleanTitle, preferDouban: true)
                            .frame(width: 86, height: 120)
                            .clipShape(RoundedRectangle(cornerRadius: 10))

                        VStack(alignment: .leading, spacing: 0) {
                            Text(cleanTitle.isEmpty ? item.name : cleanTitle)
                                .font(.system(size: 18, weight: .bold))
                                .foregroundStyle(inkColor)
                                .lineLimit(2)
                                .multilineTextAlignment(.leading)

                            if !metaNote.isEmpty {
                                Text(metaNote)
                                    .font(.system(size: 13))
                                    .foregroundStyle(secondaryColor)
                                    .lineLimit(2)
                                    .padding(.top, 6)
                            }

                            if !metaCountries.isEmpty {
                                Text("地区：\(metaCountries)")
                                    .font(.system(size: 12))
                                    .foregroundStyle(secondaryColor)
                                    .lineLimit(1)
                                    .padding(.top, 6)
                            }

                            if !metaActors.isEmpty {
                                Text("主演：\(metaActors)")
                                    .font(.system(size: 12))
                                    .foregroundStyle(secondaryColor)
                                    .lineLimit(2)
                                    .padding(.top, 4)
                            }
                        }
                        .padding(.top, 2)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }

                    Rectangle()
                        .fill(borderStrokeColor)
                        .frame(height: 1)
                        .padding(.top, 14)
                        .padding(.bottom, 12)

                    // Compute exact text height synchronously at frame 0: pure Text when <= 168pt (zero blank space), ScrollView only when taller
                    let rawIntro = metaIntro.trimmingCharacters(in: .whitespacesAndNewlines)
                    let displayIntro = rawIntro.isEmpty ? (loadedDouban ? "暂无简介" : "正在读取简介…") : rawIntro
                    let exactIntroH = Self.measureIntroHeight(displayIntro, width: max(120, cardWidth - 36))
                    if exactIntroH > 168 {
                        ScrollView(.vertical, showsIndicators: false) {
                            Text(displayIntro)
                                .font(.system(size: 14))
                                .foregroundStyle(bodyTextColor)
                                .lineSpacing(4)
                                .fixedSize(horizontal: false, vertical: true)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .frame(height: 168)
                    } else {
                        Text(displayIntro)
                            .font(.system(size: 14))
                            .foregroundStyle(bodyTextColor)
                            .lineSpacing(4)
                            .fixedSize(horizontal: false, vertical: true)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }

                    // Bottom dual thumb buttons
                    HStack(spacing: 10) {
                        let isFav = library.isFavorite(item)
                        Button {
                            library.toggleFavorite(item)
                        } label: {
                            Text(isFav ? "已收藏" : "加入收藏")
                                .font(.system(size: 14, weight: .medium))
                                .foregroundStyle(isFav ? brandBlue : inkColor)
                                .frame(maxWidth: .infinity)
                                .frame(height: 44)
                                .background(
                                    isFav
                                        ? selectedBgColor
                                        : pillInactiveColor
                                )
                                .clipShape(Capsule())
                        }
                        .buttonStyle(.plain)

                        Button {
                            directPlay.playFromPreview(library: library)
                        } label: {
                            Text(hasHistory ? "继续播放" : "立即播放")
                                .font(.system(size: 14, weight: .semibold))
                                .foregroundStyle(.white)
                                .frame(maxWidth: .infinity)
                                .frame(height: 44)
                                .background(brandBlue)
                                .clipShape(Capsule())
                        }
                        .buttonStyle(.plain)
                    }
                    .padding(.top, 16)
                }
                .padding(.horizontal, 18)
                .padding(.top, 18)
                .padding(.bottom, 16)
                .frame(width: cardWidth)
                .background(surfaceBgColor)
                .clipShape(RoundedRectangle(cornerRadius: 22))
                .overlay(
                    RoundedRectangle(cornerRadius: 22)
                        .stroke(borderStrokeColor, lineWidth: 1)
                )
                .shadow(color: Color.black.opacity(0.18), radius: 22, y: 10)
                .scaleEffect(cardScale)
                .opacity(cardAlpha)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .onAppear {
            // Only seed note if this is a Douban catalog item; never leak source/line/history strings
            if !doubanId.isEmpty { metaNote = item.note }
            metaCountries = item.countries
            metaActors = item.actors
            metaIntro = item.summary

            // Dynamic-Island spring overshoot entrance
            withAnimation(.easeOut(duration: 0.19)) {
                backdropAlpha = 1
            }
            withAnimation(.spring(response: 0.30, dampingFraction: 0.68)) {
                cardScale = 1.0
                cardAlpha = 1.0
            }
        }
        .task(id: item.key) {
            let meta = await CatalogService.shared.fetchDoubanMetaByTitle(doubanId: doubanId, title: cleanTitle.isEmpty ? item.name : cleanTitle)
            if Task.isCancelled { return }
            await MainActor.run {
                if !meta.note.isEmpty { metaNote = meta.note }
                if !meta.countries.isEmpty { metaCountries = meta.countries }
                if !meta.actors.isEmpty { metaActors = meta.actors }
                if !meta.intro.isEmpty { metaIntro = meta.intro }
                loadedDouban = true
            }
        }
    }

    private static func measureIntroHeight(_ text: String, width: CGFloat) -> CGFloat {
        let style = NSMutableParagraphStyle()
        style.lineSpacing = 4
        let rect = (text as NSString).boundingRect(
            with: CGSize(width: width, height: .greatestFiniteMagnitude),
            options: [.usesLineFragmentOrigin, .usesFontLeading],
            attributes: [.font: UIFont.systemFont(ofSize: 14), .paragraphStyle: style],
            context: nil
        )
        return ceil(rect.height)
    }

    private func dismissAnimated() {
        guard !isDismissing else { return }
        isDismissing = true
        // Dynamic-Island slight puff-out before shrinking away
        withAnimation(.easeOut(duration: 0.06)) {
            cardScale = 1.035
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.055) {
            withAnimation(.easeIn(duration: 0.16)) {
                backdropAlpha = 0
                cardScale = 0.80
                cardAlpha = 0
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.17) {
                directPlay.dismissPosterPreview(cancelPrewarm: true)
            }
        }
    }
}
