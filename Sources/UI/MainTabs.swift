import SwiftUI

// MARK: - Poster Card

struct PosterCardView: View {
    let title: MediaTitle
    @State private var fallbackCover: String = ""

    private var displayCover: String {
        !fallbackCover.isEmpty ? fallbackCover : title.cover
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            ZStack {
                Color(.secondarySystemBackground)
                if let url = URL(string: displayCover), !displayCover.isEmpty {
                    AsyncImage(url: url) { phase in
                        switch phase {
                        case .success(let img):
                            img.resizable().scaledToFill()
                        default:
                            Image(systemName: "film").foregroundStyle(.tertiary)
                        }
                    }
                } else {
                    Image(systemName: "film").foregroundStyle(.tertiary)
                }
            }
            .aspectRatio(0.72, contentMode: .fit)
            .clipShape(RoundedRectangle(cornerRadius: 10))

            Text(title.name)
                .font(.subheadline.weight(.medium))
                .lineLimit(1)
                .foregroundStyle(.primary)
            Text(title.note.isEmpty ? "点击搜索片源" : title.note)
                .font(.caption)
                .lineLimit(1)
                .foregroundStyle(.secondary)
        }
        .task(id: title.name) {
            if title.cover.isEmpty {
                if let found = await CatalogService.shared.fetchDoubanPoster(title: title.name) {
                    fallbackCover = found
                }
            }
        }
    }
}

// MARK: - Home (Douban Hot)

struct HomeTabView: View {
    let onSelectSearch: (String) -> Void
    @State private var channel: CatalogService.HotChannel = .tv
    @State private var items: [MediaTitle] = []
    @State private var loading = false
    @State private var errorMsg = ""
    @State private var quickQuery = ""

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                HStack(spacing: 8) {
                    HStack {
                        Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                        TextField("搜索电影、剧集、动漫…", text: $quickQuery)
                            .submitLabel(.search)
                            .onSubmit {
                                let q = quickQuery.trimmingCharacters(in: .whitespacesAndNewlines)
                                if !q.isEmpty { onSelectSearch(q) }
                            }
                        if !quickQuery.isEmpty {
                            Button { quickQuery = "" } label: {
                                Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
                            }
                        }
                    }
                    .padding(.horizontal, 12).padding(.vertical, 8)
                    .background(Color(.secondarySystemBackground))
                    .clipShape(Capsule())
                }
                .padding(.horizontal, 16).padding(.vertical, 8)

                Picker("频道", selection: $channel) {
                    ForEach(CatalogService.HotChannel.allCases) { c in
                        Text(c.rawValue).tag(c)
                    }
                }
                .pickerStyle(.segmented)
                .padding(.horizontal, 16).padding(.bottom, 8)

                if loading && items.isEmpty {
                    Spacer()
                    ProgressView("正在加载热门片单…")
                    Spacer()
                } else if !errorMsg.isEmpty && items.isEmpty {
                    Spacer()
                    VStack(spacing: 10) {
                        Text(errorMsg).font(.footnote).foregroundStyle(.secondary)
                        Button("重试") { Task { await loadFeed() } }.buttonStyle(.borderedProminent)
                    }
                    Spacer()
                } else {
                    ScrollView {
                        LazyVGrid(columns: [GridItem(.adaptive(minimum: 112), spacing: 12)], spacing: 14) {
                            ForEach(items) { item in
                                Button {
                                    onSelectSearch(item.name)
                                } label: {
                                    PosterCardView(title: item)
                                }
                                .buttonStyle(.plain)
                            }
                        }
                        .padding(16)
                    }
                    .refreshable { await loadFeed() }
                }
            }
            .navigationTitle("推荐")
            .navigationBarTitleDisplayMode(.inline)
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

// MARK: - Search & Multi-Source Speed Probe

struct SearchTabView: View {
    @Binding var externalQuery: String
    @EnvironmentObject var library: LibraryStore
    @State private var query = ""
    @State private var buckets: [SourceSearchBucket] = []
    @State private var searching = false
    @State private var searchTask: Task<Void, Never>?
    @State private var activePlayer: PlayerLaunch?

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                HStack(spacing: 8) {
                    HStack {
                        Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                        TextField("输入片名（有无空格自动兼容）", text: $query)
                            .submitLabel(.search)
                            .onSubmit { startSearch(query) }
                        if !query.isEmpty {
                            Button { query = "" } label: {
                                Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
                            }
                        }
                    }
                    .padding(.horizontal, 12).padding(.vertical, 8)
                    .background(Color(.secondarySystemBackground))
                    .clipShape(Capsule())

                    Button(searching ? "停止" : "搜索") {
                        if searching {
                            searchTask?.cancel(); searching = false
                        } else {
                            startSearch(query)
                        }
                    }
                    .buttonStyle(.borderedProminent)
                }
                .padding(.horizontal, 16).padding(.vertical, 10)

                if buckets.isEmpty {
                    List {
                        if !library.searchHistory.isEmpty {
                            Section {
                                ForEach(library.searchHistory, id: \.self) { word in
                                    Button {
                                        query = word
                                        startSearch(word)
                                    } label: {
                                        Label(word, systemImage: "clock")
                                    }
                                }
                            } header: {
                                HStack {
                                    Text("搜索历史")
                                    Spacer()
                                    Button("清空") { library.clearSearchHistory() }.font(.caption)
                                }
                            }
                        } else {
                            Text("输入片名并发检索 \(library.sources.filter(\.enabled).count) 个片源，并自动对首集测速。")
                                .font(.footnote).foregroundStyle(.secondary)
                        }
                    }
                } else {
                    List {
                        ForEach(buckets.indices, id: \.self) { idx in
                            let b = buckets[idx]
                            Section {
                                Button {
                                    if !b.items.isEmpty { buckets[idx].expanded.toggle() }
                                } label: {
                                    HStack {
                                        VStack(alignment: .leading, spacing: 3) {
                                            Text(b.source.name).font(.headline).foregroundStyle(.primary)
                                            Text(b.speedText.isEmpty ? b.status : "\(b.status) · \(b.speedText)")
                                                .font(.caption)
                                                .foregroundStyle(b.verified ? .green : (b.error.isEmpty ? .secondary : .red))
                                        }
                                        Spacer()
                                        if !b.items.isEmpty {
                                            Image(systemName: b.expanded ? "chevron.up" : "chevron.down")
                                                .foregroundStyle(.secondary)
                                        }
                                    }
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)

                                if b.expanded {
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
                                            HStack {
                                                VStack(alignment: .leading, spacing: 2) {
                                                    Text(item.name).font(.subheadline.weight(.medium)).foregroundStyle(.primary)
                                                    if !item.note.isEmpty {
                                                        Text(item.note).font(.caption).foregroundStyle(.secondary)
                                                    }
                                                }
                                                Spacer()
                                                Image(systemName: "play.circle.fill").font(.title3).foregroundStyle(Color.accentColor)
                                            }
                                        }
                                    }
                                }
                            }
                        }
                    }
                    .listStyle(.insetGrouped)
                }
            }
            .navigationTitle("聚合搜索")
            .navigationBarTitleDisplayMode(.inline)
            .fullScreenCover(item: $activePlayer) { launch in
                PlayerScreen(launch: launch)
            }
        }
        .onChange(of: externalQuery) { newVal in
            let q = newVal.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !q.isEmpty else { return }
            query = q
            externalQuery = ""
            startSearch(q)
        }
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
                                b.expanded = true
                            }
                        } catch {
                            if Task.isCancelled { return }
                            await updateBucket(src.id) { b in
                                b.error = error.localizedDescription
                                b.status = "失败"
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

// MARK: - Offline Downloads & Live Playback

struct DownloadsTabView: View {
    @EnvironmentObject var downloader: DownloadEngine
    @State private var activePlayer: PlayerLaunch?

    var body: some View {
        NavigationStack {
            Group {
                if downloader.tasks.isEmpty {
                    VStack(spacing: 12) {
                        Image(systemName: "arrow.down.circle").font(.system(size: 44)).foregroundStyle(.secondary)
                        Text("暂无离线下载任务").font(.headline)
                        Text("在播放页点击「下载」可缓存单集或批量选集，下载中即可「边下边播」。")
                            .font(.footnote).foregroundStyle(.secondary).multilineTextAlignment(.center)
                            .padding(.horizontal, 32)
                    }
                } else {
                    List {
                        ForEach(downloader.tasks) { t in
                            VStack(alignment: .leading, spacing: 8) {
                                Text("\(t.titleName) · \(t.episodeName)").font(.headline)
                                Text(statusLine(t))
                                    .font(.caption)
                                    .foregroundStyle(t.status == "failed" ? .red : .secondary)

                                if t.status == "downloading" || t.status == "queued" {
                                    ProgressView(value: min(100, max(0, t.progress)), total: 100)
                                        .tint(.accentColor)
                                }

                                HStack(spacing: 10) {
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
                                .font(.caption)
                            }
                            .padding(.vertical, 4)
                        }
                    }
                }
            }
            .navigationTitle("离线下载")
            .fullScreenCover(item: $activePlayer) { launch in
                PlayerScreen(launch: launch)
            }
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

// MARK: - Profile, Library, Sources & WebDAV

struct ProfileTabView: View {
    let onSelectSearch: (String) -> Void
    @EnvironmentObject var library: LibraryStore
    @State private var showDavSheet = false
    @State private var syncing = false

    var body: some View {
        NavigationStack {
            List {
                Section("片库") {
                    NavigationLink {
                        FavoritesListView(onSelectSearch: onSelectSearch)
                    } label: {
                        Label("我的收藏 (\(library.favorites.count))", systemImage: "bookmark")
                    }
                    NavigationLink {
                        HistoryListView(onSelectSearch: onSelectSearch)
                    } label: {
                        Label("观看历史 (\(library.history.count))", systemImage: "clock.arrow.circlepath")
                    }
                }

                Section("设置与同步") {
                    NavigationLink {
                        SourcesManageView()
                    } label: {
                        Label("片源管理 (\(library.sources.filter(\.enabled).count)/\(library.sources.count))", systemImage: "server.rack")
                    }
                    Button {
                        showDavSheet = true
                    } label: {
                        HStack {
                            Label("WebDAV 同步", systemImage: "icloud")
                            Spacer()
                            Text(library.davStatus).font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    if library.davConfig.enabled {
                        Button {
                            Task { await runSync() }
                        } label: {
                            HStack {
                                Label("立即同步", systemImage: "arrow.triangle.2.circlepath")
                                if syncing { Spacer(); ProgressView() }
                            }
                        }
                        .disabled(syncing)
                    }
                }

                Section("关于") {
                    HStack {
                        Text("Coachpotato iOS")
                        Spacer()
                        Text("1.0 (Universal)").foregroundStyle(.secondary)
                    }
                }
            }
            .navigationTitle("我的")
            .sheet(isPresented: $showDavSheet) { WebDavSettingsSheet() }
        }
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

struct FavoritesListView: View {
    let onSelectSearch: (String) -> Void
    @EnvironmentObject var library: LibraryStore
    var body: some View {
        List(library.favorites) { item in
            Button { onSelectSearch(item.name) } label: {
                VStack(alignment: .leading) {
                    Text(item.name).foregroundStyle(.primary)
                    if !item.note.isEmpty { Text(item.note).font(.caption).foregroundStyle(.secondary) }
                }
            }
        }
        .navigationTitle("我的收藏")
    }
}

struct HistoryListView: View {
    let onSelectSearch: (String) -> Void
    @EnvironmentObject var library: LibraryStore
    var body: some View {
        List(library.history) { rec in
            Button { onSelectSearch(rec.title.name) } label: {
                VStack(alignment: .leading, spacing: 3) {
                    Text(rec.title.name).foregroundStyle(.primary)
                    Text("\(rec.episodeName) · 已看 \(TextFormat.clock(rec.seconds))")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
        }
        .navigationTitle("观看历史")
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
