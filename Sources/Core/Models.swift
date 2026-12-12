import Foundation

struct VideoSource: Identifiable, Codable, Hashable {
    var id: String { api }
    var name: String
    var api: String
    var enabled: Bool
    var tier: String = "normal"
    var isIkanbot: Bool { api == VideoSource.ikanbotApi }
    var isPremium: Bool { tier == "premium" || isIkanbot }

    static let ikanbotApi = "https://www.ikanbot.com"
    static let ikanbotPreset = VideoSource(name: "爱看·采集", api: ikanbotApi, enabled: true, tier: "premium")

    enum CodingKeys: String, CodingKey { case name, api, enabled, tier }
    init(name: String, api: String, enabled: Bool, tier: String = "normal") {
        self.name = name; self.api = api; self.enabled = enabled; self.tier = tier
    }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        name = try c.decode(String.self, forKey: .name)
        api = try c.decode(String.self, forKey: .api)
        enabled = try c.decode(Bool.self, forKey: .enabled)
        tier = (try? c.decode(String.self, forKey: .tier)) ?? (api == VideoSource.ikanbotApi ? "premium" : "normal")
    }
}

struct MediaEpisode: Identifiable, Codable, Hashable {
    var id: String { "\(name)|\(url)" }
    var name: String
    var url: String
}

struct MediaLine: Identifiable, Codable, Hashable {
    var id: String { name }
    var name: String
    var episodes: [MediaEpisode]
}

struct MediaTitle: Identifiable, Codable, Hashable {
    var id: String { key }
    var key: String
    var name: String
    var cover: String
    var note: String
    var summary: String
    var countries: String = ""
    var actors: String = ""
    var sourceApi: String = ""
    var sourceName: String = ""
    var remoteId: String = ""
}

struct SourceSearchBucket: Identifiable {
    var id: String { source.id }
    let source: VideoSource
    var status: String = "等待中"
    var speedText: String = ""
    var error: String = ""
    var items: [MediaTitle] = []
    var verified: Bool = false
    var expanded: Bool = false
}

struct WatchRecord: Identifiable, Codable, Hashable {
    var id: String { "\(title.key)|\(episodeName)" }
    var title: MediaTitle
    var episodeName: String
    var lineName: String
    var seconds: Double
    var duration: Double
    var updatedAt: Date
}

struct DownloadTaskItem: Identifiable, Codable, Hashable {
    var id: String
    var titleName: String
    var episodeName: String
    var url: String
    var cover: String
    var filePath: String
    var status: String // queued, downloading, done, canceled, failed
    var progress: Double
    var doneUnits: Int
    var totalUnits: Int
    var bytes: Int64
    var bytesPerSecond: Double
    var error: String
    var createdAt: Date
}

struct WebDavConfig: Codable, Equatable {
    var url: String = ""
    var username: String = ""
    var password: String = ""
    var enabled: Bool = false
}

struct DeletedFavTombstone: Codable, Hashable {
    var key: String
    var title: String
    var time: Int64
}

enum TextFormat {
    static func plain(_ raw: String?) -> String {
        guard let raw, !raw.isEmpty else { return "" }
        var s = raw
            .replacingOccurrences(of: "<[^>]+>", with: " ", options: .regularExpression)
            .replacingOccurrences(of: "&nbsp;", with: " ")
            .replacingOccurrences(of: "&amp;", with: "&")
            .replacingOccurrences(of: "&quot;", with: "\"")
            .replacingOccurrences(of: "&#39;", with: "'")
            .replacingOccurrences(of: "&lt;", with: "<")
            .replacingOccurrences(of: "&gt;", with: ">")
        if s.contains("b'") || s.contains("b\"") {
            s = decodePythonByteLiterals(s)
        }
        s = s.replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
        return s.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Fixes Douban API backend bug where UTF-8 bytes appear literally like `第b'\xe4\xb8\x89'季` -> `第三季`.
    private static func decodePythonByteLiterals(_ input: String) -> String {
        guard let regex = try? NSRegularExpression(pattern: #"b(['"])((?:\\x[0-9a-fA-F]{2}|[^'\\])+)\1"#) else {
            return input
        }
        let ns = input as NSString
        let matches = regex.matches(in: input, range: NSRange(location: 0, length: ns.length))
        guard !matches.isEmpty else { return input }
        var out = input
        for m in matches.reversed() {
            let body = ns.substring(with: m.range(at: 2))
            guard body.contains("\\x") else { continue }
            var bytes = Data()
            var idx = body.startIndex
            while idx < body.endIndex {
                if body[idx] == "\\",
                   body.index(after: idx) < body.endIndex,
                   body[body.index(after: idx)] == "x",
                   let end = body.index(idx, offsetBy: 4, limitedBy: body.endIndex) {
                    let hexStart = body.index(idx, offsetBy: 2)
                    if let b = UInt8(body[hexStart..<end], radix: 16) {
                        bytes.append(b)
                        idx = end
                        continue
                    }
                }
                bytes.append(contentsOf: String(body[idx]).utf8)
                idx = body.index(after: idx)
            }
            if let decoded = String(data: bytes, encoding: .utf8),
               let swiftRange = Range(m.range, in: out) {
                out.replaceSubrange(swiftRange, with: decoded)
            }
        }
        return out
    }

    static func titleKey(_ raw: String?) -> String {
        let s = plain(raw).precomposedStringWithCompatibilityMapping.lowercased()
        let allowed = CharacterSet.alphanumerics
        return String(s.unicodeScalars.filter { allowed.contains($0) })
    }

    static func clock(_ seconds: Double) -> String {
        guard seconds.isFinite && seconds > 0 else { return "0:00" }
        let total = Int(seconds.rounded(.down))
        let h = total / 3600
        let m = (total % 3600) / 60
        let s = total % 60
        if h > 0 { return String(format: "%d:%02d:%02d", h, m, s) }
        return String(format: "%d:%02d", m, s)
    }

    static func speed(_ bps: Double) -> String {
        guard bps.isFinite && bps >= 1 else { return "" }
        if bps < 1024 { return "\(Int(bps)) B/s" }
        if bps < 1024 * 1024 { return String(format: "%.0f KB/s", bps / 1024.0) }
        return String(format: "%.1f MB/s", bps / (1024.0 * 1024.0))
    }

    static func bytes(_ count: Int64) -> String {
        if count < 1024 { return "\(count) B" }
        if count < 1024 * 1024 { return String(format: "%.1f KB", Double(count) / 1024.0) }
        if count < 1024 * 1024 * 1024 { return String(format: "%.1f MB", Double(count) / (1024.0 * 1024.0)) }
        return String(format: "%.2f GB", Double(count) / (1024.0 * 1024.0 * 1024.0))
    }

    static func safeFileName(_ raw: String) -> String {
        let bad = CharacterSet(charactersIn: "\\/:*?\"<>|")
        let parts = raw.components(separatedBy: bad).joined(separator: "_").trimmingCharacters(in: .whitespacesAndNewlines)
        let clipped = String(parts.prefix(96)).trimmingCharacters(in: .whitespacesAndNewlines)
        return clipped.isEmpty ? "video" : clipped
    }

    static func searchVariants(_ raw: String) -> [String] {
        let normalized = raw.replacingOccurrences(of: "\u{3000}", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
        guard !normalized.isEmpty else { return [] }
        let compact = normalized.replacingOccurrences(of: " ", with: "")
        var result: [String] = []
        if compact != normalized {
            result.append(compact)
            result.append(normalized)
        } else {
            result.append(normalized)
            var spaced = normalized.replacingOccurrences(
                of: "([\\u4e00-\\u9fff])([0-9]+)$",
                with: "$1 $2",
                options: .regularExpression
            )
            spaced = spaced.replacingOccurrences(
                of: "([\\u4e00-\\u9fff])(第[一二三四五六七八九十百0-9]+[季部辑])$",
                with: "$1 $2",
                options: .regularExpression
            )
            if spaced != normalized { result.append(spaced) }
        }
        return result
    }
}

@MainActor
final class LibraryStore: ObservableObject {
    @Published var sources: [VideoSource] = []
    @Published var favorites: [MediaTitle] = []
    @Published var history: [WatchRecord] = []
    @Published var searchHistory: [String] = []
    @Published var davConfig: WebDavConfig = WebDavConfig()
    @Published var davStatus: String = "未配置 WebDAV"
    @Published var searchStopCount: Int = 5
    @Published var isDarkMode: Bool = false
    var historyClearedAt: Int64 = 0
    var deletedFavorites: [DeletedFavTombstone] = []

    private let dir: URL
    private let diskQueue = DispatchQueue(label: "coachpotato.library.io", qos: .utility)

    init() {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first!
        self.dir = docs.appendingPathComponent("CoachpotatoData", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        load()
    }

    private func file(_ name: String) -> URL { dir.appendingPathComponent(name) }

    func load() {
        if let loaded: [VideoSource] = read("sources.json"), !loaded.isEmpty {
            sources = loaded
            if !UserDefaults.standard.bool(forKey: "tier_upgrade_20261208") {
                let bundled = Self.bundledSources()
                let presetTierByApi = Dictionary(uniqueKeysWithValues: bundled.map { ($0.api.trimmingCharacters(in: CharacterSet(charactersIn: "/")), $0.tier) })
                var existing = Set(sources.map { $0.api.trimmingCharacters(in: CharacterSet(charactersIn: "/")) })
                var insertIdx = sources.firstIndex(where: { !$0.isIkanbot }) ?? sources.count
                for b in bundled where b.isPremium && b.enabled && !b.isIkanbot {
                    let k = b.api.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
                    if existing.insert(k).inserted {
                        sources.insert(b, at: insertIdx)
                        insertIdx += 1
                    }
                }
                for i in sources.indices {
                    let k = sources[i].api.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
                    sources[i].tier = sources[i].isIkanbot ? "premium" : (presetTierByApi[k] ?? "normal")
                }
                saveSources()
                UserDefaults.standard.set(true, forKey: "tier_upgrade_20261208")
            }
        } else {
            sources = Self.bundledSources()
            saveSources()
            UserDefaults.standard.set(true, forKey: "tier_upgrade_20261208")
        }
        favorites = read("favorites.json") ?? []
        history = read("history.json") ?? []
        searchHistory = read("search_history.json") ?? []
        davConfig = read("webdav.json") ?? WebDavConfig()
        davStatus = (davConfig.enabled && !davConfig.url.isEmpty) ? "" : "未配置 WebDAV"
        if UserDefaults.standard.object(forKey: "search_stop_count") != nil {
            searchStopCount = UserDefaults.standard.integer(forKey: "search_stop_count")
        }
        isDarkMode = UserDefaults.standard.string(forKey: "theme_mode")?.lowercased() == "dark"
        historyClearedAt = Int64(UserDefaults.standard.double(forKey: "history_cleared_at"))
        deletedFavorites = read("deleted_favorites.json") ?? []
    }

    func toggleTheme() {
        isDarkMode.toggle()
        UserDefaults.standard.set(isDarkMode ? "dark" : "light", forKey: "theme_mode")
    }

    func setSearchStopCount(_ count: Int) {
        searchStopCount = count
        UserDefaults.standard.set(count, forKey: "search_stop_count")
    }

    static func bundledSources() -> [VideoSource] {
        var list: [VideoSource] = [VideoSource.ikanbotPreset]
        struct RawSource: Decodable { let name: String; let api: String; let tier: String?; let preinstall: Bool? }
        if let url = Bundle.main.url(forResource: "sources", withExtension: "json"),
           let data = try? Data(contentsOf: url),
           let raw = try? JSONDecoder().decode([RawSource].self, from: data) {
            var seen = Set<String>([VideoSource.ikanbotApi])
            for r in raw where !r.api.isEmpty && seen.insert(r.api).inserted {
                let t = (r.tier == "premium") ? "premium" : "normal"
                list.append(VideoSource(name: r.name, api: r.api, enabled: true, tier: t))
            }
        }
        return list
    }

    func toggleSourceTier(_ source: VideoSource) {
        if let idx = sources.firstIndex(where: { $0.api == source.api }) {
            sources[idx].tier = sources[idx].isPremium ? "normal" : "premium"
            saveSources()
        }
    }

    func toggleSource(_ source: VideoSource) {
        if let idx = sources.firstIndex(where: { $0.api == source.api }) {
            sources[idx].enabled.toggle()
            saveSources()
        }
    }

    func removeSource(_ source: VideoSource) {
        sources.removeAll { $0.api == source.api }
        saveSources()
    }

    func installSource(_ source: VideoSource) {
        guard !sources.contains(where: { $0.api == source.api }) else { return }
        sources.append(source)
        saveSources()
    }

    func installSources(_ list: [VideoSource]) -> Int {
        var existing = Set(sources.map(\.api))
        var added = 0
        for s in list where !s.api.isEmpty && existing.insert(s.api).inserted {
            sources.append(s)
            added += 1
        }
        if added > 0 { saveSources() }
        return added
    }

    func preferredLine(sourceApi: String, titleName: String) -> String {
        let wk = TextFormat.titleKey(titleName.components(separatedBy: " · ").first ?? titleName)
        guard !sourceApi.isEmpty, !wk.isEmpty else { return "" }
        let dict = UserDefaults.standard.dictionary(forKey: "preferred_lines_v1") as? [String: String] ?? [:]
        return dict["\(sourceApi)|\(wk)"] ?? ""
    }

    func rememberPreferredLine(sourceApi: String, titleName: String, lineName: String) {
        let cleanLine = lineName.trimmingCharacters(in: .whitespacesAndNewlines)
        let wk = TextFormat.titleKey(titleName.components(separatedBy: " · ").first ?? titleName)
        guard !sourceApi.isEmpty, !wk.isEmpty, !cleanLine.isEmpty else { return }
        var dict = UserDefaults.standard.dictionary(forKey: "preferred_lines_v1") as? [String: String] ?? [:]
        dict["\(sourceApi)|\(wk)"] = cleanLine
        UserDefaults.standard.set(dict, forKey: "preferred_lines_v1")
    }

    func orderLinesWithPreferred(_ lines: [MediaLine], sourceApi: String, titleName: String) -> [MediaLine] {
        let pref = preferredLine(sourceApi: sourceApi, titleName: titleName)
        guard !pref.isEmpty else { return lines }
        var out: [MediaLine] = []
        for l in lines where l.name == pref { out.append(l) }
        for l in lines where l.name != pref { out.append(l) }
        return out
    }

    func isFavorite(_ title: MediaTitle) -> Bool {
        let wk = TextFormat.titleKey(title.name)
        return favorites.contains { TextFormat.titleKey($0.name) == wk }
    }

    func toggleFavorite(_ title: MediaTitle) {
        let wk = TextFormat.titleKey(title.name)
        let nowMs = Int64(Date().timeIntervalSince1970 * 1000)
        if let idx = favorites.firstIndex(where: { TextFormat.titleKey($0.name) == wk }) {
            let removed = favorites.remove(at: idx)
            if !wk.isEmpty {
                deletedFavorites.removeAll { $0.key == wk }
                deletedFavorites.append(DeletedFavTombstone(key: wk, title: removed.name, time: nowMs))
                if deletedFavorites.count > 200 { deletedFavorites = Array(deletedFavorites.suffix(200)) }
                write(deletedFavorites, to: "deleted_favorites.json")
            }
        } else {
            deletedFavorites.removeAll { $0.key == wk }
            write(deletedFavorites, to: "deleted_favorites.json")
            favorites.insert(title, at: 0)
        }
        write(favorites, to: "favorites.json")
        triggerAutoSyncIfEnabled()
    }

    func rememberWatch(title: MediaTitle, episodeName: String, lineName: String, seconds: Double, duration: Double) {
        let wk = TextFormat.titleKey(title.name)
        var updated = history.filter { TextFormat.titleKey($0.title.name) != wk }
        updated.insert(WatchRecord(title: title, episodeName: episodeName, lineName: lineName, seconds: seconds, duration: duration, updatedAt: Date()), at: 0)
        if updated.count > 100 { updated = Array(updated.prefix(100)) }
        history = updated
        write(updated, to: "history.json")
    }

    func clearHistory() {
        history.removeAll()
        write(history, to: "history.json")
        historyClearedAt = Int64(Date().timeIntervalSince1970 * 1000)
        UserDefaults.standard.set(Double(historyClearedAt), forKey: "history_cleared_at")
        triggerAutoSyncIfEnabled()
    }

    static var isDavBackedOff: Bool {
        Date().timeIntervalSince1970 < UserDefaults.standard.double(forKey: "coachpotato_dav_backoff_until")
    }

    private var autoSyncTask: Task<Void, Never>?

    func triggerAutoSyncIfEnabled() {
        guard davConfig.enabled, !davConfig.url.isEmpty, !Self.isDavBackedOff else { return }
        autoSyncTask?.cancel()
        autoSyncTask = Task {
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            if Task.isCancelled || Self.isDavBackedOff { return }
            let (cfg, favs, hist, clearedAt, delFavs) = await MainActor.run {
                (self.davConfig, self.favorites, self.history, self.historyClearedAt, self.deletedFavorites)
            }
            guard cfg.enabled, !cfg.url.isEmpty else { return }
            if let res = try? await CatalogService.shared.syncWebDav(
                config: cfg,
                favorites: favs,
                history: hist,
                historyClearedAt: clearedAt,
                deletedFavorites: delFavs
            ) {
                await MainActor.run {
                    self.applySync(favorites: res.favorites, history: res.history)
                    self.davStatus = ""
                }
            }
        }
    }

    func addSearchHistory(_ keyword: String) {
        let clean = keyword.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { return }
        searchHistory.removeAll { $0 == clean }
        searchHistory.insert(clean, at: 0)
        if searchHistory.count > 20 { searchHistory = Array(searchHistory.prefix(20)) }
        write(searchHistory, to: "search_history.json")
    }

    func removeSearchHistory(_ keyword: String) {
        let clean = keyword.trimmingCharacters(in: .whitespacesAndNewlines)
        searchHistory.removeAll { $0.caseInsensitiveCompare(clean) == .orderedSame }
        write(searchHistory, to: "search_history.json")
    }

    func clearSearchHistory() {
        searchHistory.removeAll()
        write(searchHistory, to: "search_history.json")
    }

    func saveDavConfig(_ config: WebDavConfig) {
        davConfig = config
        davStatus = (config.enabled && !config.url.isEmpty) ? "" : "未配置 WebDAV"
        write(config, to: "webdav.json")
    }

    func updateCover(forTitleName titleName: String, cover: String) {
        let clean = cover.trimmingCharacters(in: .whitespacesAndNewlines)
        let wk = TextFormat.titleKey(titleName)
        guard !clean.isEmpty, !wk.isEmpty else { return }
        var favChanged = false
        for i in favorites.indices {
            if TextFormat.titleKey(favorites[i].name) == wk && favorites[i].cover != clean {
                favorites[i].cover = clean
                favChanged = true
            }
        }
        var histChanged = false
        for i in history.indices {
            if TextFormat.titleKey(history[i].title.name) == wk && history[i].title.cover != clean {
                history[i].title.cover = clean
                histChanged = true
            }
        }
        if favChanged { write(favorites, to: "favorites.json") }
        if histChanged { write(history, to: "history.json") }
    }

    func findSource(api: String, name: String) -> VideoSource? {
        if !api.isEmpty, let hit = sources.first(where: { $0.api == api }) { return hit }
        let want = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !want.isEmpty else { return nil }
        if let exact = sources.first(where: { $0.name == want }) { return exact }
        let wk = TextFormat.titleKey(want)
        if !wk.isEmpty, let fuzzy = sources.first(where: { TextFormat.titleKey($0.name) == wk }) { return fuzzy }
        return nil
    }

    func cachedCover(forTitleName titleName: String) -> String {
        let wk = TextFormat.titleKey(titleName)
        guard !wk.isEmpty else { return "" }
        if let f = favorites.first(where: { TextFormat.titleKey($0.name) == wk && !$0.cover.isEmpty }) { return f.cover }
        if let h = history.first(where: { TextFormat.titleKey($0.title.name) == wk && !$0.title.cover.isEmpty }) { return h.title.cover }
        return ""
    }

    func applySync(favorites newFavs: [MediaTitle], history newHist: [WatchRecord]) {
        favorites = newFavs
        history = newHist
        write(favorites, to: "favorites.json")
        write(history, to: "history.json")
    }

    private func saveSources() { write(sources, to: "sources.json") }

    private func read<T: Decodable>(_ name: String) -> T? {
        guard let data = try? Data(contentsOf: file(name)) else { return nil }
        return try? JSONDecoder().decode(T.self, from: data)
    }

    private func write<T: Encodable>(_ value: T, to name: String) {
        guard let data = try? JSONEncoder().encode(value) else { return }
        let target = file(name)
        diskQueue.async {
            let tmp = target.deletingLastPathComponent().appendingPathComponent(name + ".tmp")
            if (try? data.write(to: tmp)) != nil {
                try? FileManager.default.removeItem(at: target)
                if (try? FileManager.default.moveItem(at: tmp, to: target)) == nil {
                    try? data.write(to: target)
                    try? FileManager.default.removeItem(at: tmp)
                }
            } else {
                try? data.write(to: target)
            }
        }
    }
}
