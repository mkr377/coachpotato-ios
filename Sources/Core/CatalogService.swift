import Foundation

final class CatalogService {
    static let shared = CatalogService()

    private let session: URLSession
    private let posterCache = NSCache<NSString, NSString>()
    private let ua = "Mozilla/5.0 (iPhone; CPU iPhone OS 17_5 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.5 Mobile/15E148 Safari/604.1"

    private init() {
        let cfg = URLSessionConfiguration.default
        cfg.timeoutIntervalForRequest = 12
        cfg.timeoutIntervalForResource = 25
        cfg.httpMaximumConnectionsPerHost = 12
        self.session = URLSession(configuration: cfg)
    }

    // MARK: - Douban Hot Feed & Poster Fallback

    enum HotChannel: String, CaseIterable, Identifiable {
        case movie = "电影"
        case tv = "剧集"
        case show = "综艺"
        case anime = "动漫"
        var id: String { rawValue }
    }

    func fetchDoubanHot(channel: HotChannel, start: Int = 0) async throws -> [MediaTitle] {
        let endpoint = channel == .movie ? "movie" : "tv"
        let cats: String
        let tags: String
        switch channel {
        case .movie: cats = "{}"; tags = ""
        case .tv: cats = "{\"类型\":\"电视剧\"}"; tags = "电视剧"
        case .show: cats = "{\"类型\":\"综艺\"}"; tags = "综艺"
        case .anime: cats = "{\"类型\":\"动画\"}"; tags = "动画"
        }
        var comp = URLComponents(string: "https://m.douban.com/rexxar/api/v2/\(endpoint)/recommend")!
        comp.queryItems = [
            URLQueryItem(name: "refresh", value: "0"),
            URLQueryItem(name: "start", value: "\(start)"),
            URLQueryItem(name: "count", value: "24"),
            URLQueryItem(name: "selected_categories", value: cats),
            URLQueryItem(name: "uncollect", value: "false"),
            URLQueryItem(name: "tags", value: tags)
        ]
        var req = URLRequest(url: comp.url!)
        req.setValue(ua, forHTTPHeaderField: "User-Agent")
        req.setValue("https://m.douban.com/", forHTTPHeaderField: "Referer")
        let (data, _) = try await session.data(for: req)
        guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let items = root["items"] as? [[String: Any]] else { return [] }
        var out: [MediaTitle] = []
        for o in items {
            let name = TextFormat.plain(o["title"] as? String)
            guard !name.isEmpty else { continue }
            let id = "\(o["id"] ?? name)"
            var cover = ""
            if let pic = o["pic"] as? [String: Any] {
                cover = (pic["normal"] as? String) ?? (pic["large"] as? String) ?? ""
            }
            let rating = (o["rating"] as? [String: Any])?["value"] as? Double ?? 0
            let subtitle = TextFormat.plain(o["card_subtitle"] as? String)
            let note = rating > 0 ? String(format: "豆瓣 %.1f", rating) : subtitle
            out.append(MediaTitle(key: "douban:\(id)", name: name, cover: cover, note: note, summary: subtitle))
        }
        return out
    }

    func fetchDoubanPoster(title: String) async -> String? {
        let key = TextFormat.titleKey(title)
        guard !key.isEmpty else { return nil }
        if let cached = posterCache.object(forKey: key as NSString) {
            let s = cached as String
            return s.isEmpty ? nil : s
        }
        let encoded = title.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? title
        guard let url = URL(string: "https://movie.douban.com/j/subject_suggest?q=\(encoded)") else { return nil }
        var req = URLRequest(url: url)
        req.setValue(ua, forHTTPHeaderField: "User-Agent")
        req.setValue("https://movie.douban.com/", forHTTPHeaderField: "Referer")
        do {
            let (data, _) = try await session.data(for: req)
            if let arr = try JSONSerialization.jsonObject(with: data) as? [[String: Any]] {
                var fallback = ""
                for row in arr {
                    let type = (row["type"] as? String) ?? ""
                    if type == "celebrity" { continue }
                    let img = (row["img"] as? String) ?? ""
                    guard !img.isEmpty else { continue }
                    let rt = TextFormat.titleKey(row["title"] as? String)
                    if rt == key {
                        posterCache.setObject(img as NSString, forKey: key as NSString)
                        return img
                    }
                    if fallback.isEmpty && (rt.contains(key) || key.contains(rt)) { fallback = img }
                }
                posterCache.setObject(fallback as NSString, forKey: key as NSString)
                return fallback.isEmpty ? nil : fallback
            }
        } catch {}
        return nil
    }

    // MARK: - Source Search (MacCMS + Ikanbot)

    func search(source: VideoSource, keyword: String) async throws -> [MediaTitle] {
        let variants = TextFormat.searchVariants(keyword)
        guard !variants.isEmpty else { return [] }
        let matchKey = TextFormat.titleKey(keyword)
        var merged: [MediaTitle] = []
        var seen = Set<String>()
        var lastError: Error?
        var anyOk = false

        for q in variants {
            do {
                let batch = source.isIkanbot
                    ? try await searchIkanbot(keyword: q)
                    : try await searchMacCms(source: source, keyword: q)
                anyOk = true
                for item in batch {
                    let k = TextFormat.titleKey(item.name)
                    guard !matchKey.isEmpty && k.contains(matchKey) else { continue }
                    let dedup = "\(item.sourceApi)|\(item.remoteId)"
                    if seen.insert(dedup).inserted { merged.append(item) }
                }
            } catch {
                lastError = error
            }
        }
        if !anyOk, let err = lastError { throw err }
        return merged.sorted {
            let aExact = TextFormat.titleKey($0.name) == matchKey
            let bExact = TextFormat.titleKey($1.name) == matchKey
            if aExact != bExact { return aExact }
            return $0.name.count < $1.name.count
        }
    }

    func fetchLines(source: VideoSource, item: MediaTitle) async throws -> [MediaLine] {
        if source.isIkanbot {
            return try await resolveIkanbotLines(remoteId: item.remoteId)
        }
        return try await fetchMacCmsLines(source: source, remoteId: item.remoteId)
    }

    // MARK: - MacCMS HTTP JSON

    private func buildMacCmsURL(api: String, key: String, value: String) throws -> URL {
        guard var comp = URLComponents(string: api) else { throw URLError(.badURL) }
        var kept = (comp.queryItems ?? []).filter { !["ac", "wd", "ids", "pg"].contains($0.name.lowercased()) }
        kept.append(URLQueryItem(name: "ac", value: "detail"))
        kept.append(URLQueryItem(name: key, value: value))
        comp.queryItems = kept
        guard let url = comp.url else { throw URLError(.badURL) }
        return url
    }

    private func searchMacCms(source: VideoSource, keyword: String) async throws -> [MediaTitle] {
        let url = try buildMacCmsURL(api: source.api, key: "wd", value: keyword)
        var req = URLRequest(url: url)
        req.setValue(ua, forHTTPHeaderField: "User-Agent")
        let (data, _) = try await session.data(for: req)
        guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let list = root["list"] as? [[String: Any]] else { return [] }
        var out: [MediaTitle] = []
        for o in list.prefix(60) {
            let id = "\(o["vod_id"] ?? "")"
            let name = TextFormat.plain(o["vod_name"] as? String)
            guard !id.isEmpty, !name.isEmpty else { continue }
            var cover = (o["vod_pic"] as? String) ?? ""
            if cover.hasPrefix("//") { cover = "https:\(cover)" }
            let remarks = TextFormat.plain(o["vod_remarks"] as? String)
            let desc = TextFormat.plain((o["vod_blurb"] as? String) ?? (o["vod_content"] as? String))
            out.append(MediaTitle(
                key: "\(source.api):\(id)",
                name: name,
                cover: cover,
                note: remarks.isEmpty ? source.name : "\(source.name) · \(remarks)",
                summary: desc,
                sourceApi: source.api,
                sourceName: source.name,
                remoteId: id
            ))
        }
        return out
    }

    private func fetchMacCmsLines(source: VideoSource, remoteId: String) async throws -> [MediaLine] {
        let url = try buildMacCmsURL(api: source.api, key: "ids", value: remoteId)
        var req = URLRequest(url: url)
        req.setValue(ua, forHTTPHeaderField: "User-Agent")
        let (data, _) = try await session.data(for: req)
        guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let list = root["list"] as? [[String: Any]],
              let row = list.first(where: { "\($0["vod_id"] ?? "")" == remoteId }) ?? list.first else {
            throw NSError(domain: "Coachpotato", code: -1, userInfo: [NSLocalizedDescriptionKey: "详情未返回影片数据"])
        }
        let fromStr = (row["vod_play_from"] as? String) ?? ""
        let urlStr = (row["vod_play_url"] as? String) ?? ""
        let names = fromStr.components(separatedBy: "$$$")
        let groups = urlStr.components(separatedBy: "$$$")
        var lines: [MediaLine] = []
        for (idx, group) in groups.prefix(20).enumerated() {
            let lineName = idx < names.count && !names[idx].isEmpty ? names[idx] : "线路 \(idx + 1)"
            var eps: [MediaEpisode] = []
            for entry in group.components(separatedBy: "#") {
                let parts = entry.split(separator: "$", maxSplits: 1)
                guard parts.count == 2 else { continue }
                let label = TextFormat.plain(String(parts[0]))
                let epUrl = String(parts[1]).trimmingCharacters(in: .whitespacesAndNewlines)
                guard isDirectVideoURL(epUrl) else { continue }
                eps.append(MediaEpisode(name: label.isEmpty ? "正片" : label, url: epUrl))
            }
            if !eps.isEmpty { lines.append(MediaLine(name: lineName, episodes: eps)) }
        }
        if lines.isEmpty {
            throw NSError(domain: "Coachpotato", code: -2, userInfo: [NSLocalizedDescriptionKey: "该源未返回可播放视频直链"])
        }
        return lines
    }

    // MARK: - Ikanbot (爱看·采集)

    private func searchIkanbot(keyword: String) async throws -> [MediaTitle] {
        let encoded = keyword.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? keyword
        guard let url = URL(string: "\(VideoSource.ikanbotApi)/search?q=\(encoded)") else { return [] }
        var req = URLRequest(url: url)
        req.setValue(ua, forHTTPHeaderField: "User-Agent")
        req.setValue("text/html,application/xhtml+xml,*/*;q=0.8", forHTTPHeaderField: "Accept")
        let (data, _) = try await session.data(for: req)
        let html = String(data: data, encoding: .utf8) ?? ""
        let linkRegex = try NSRegularExpression(pattern: #"<a[^>]*href="/play/(\d+)"[^>]*class="title-text"[^>]*>(.*?)</a>|<a[^>]*class="title-text"[^>]*href="/play/(\d+)"[^>]*>(.*?)</a>"#, options: [.dotMatchesLineSeparators])
        let ns = html as NSString
        let matches = linkRegex.matches(in: html, range: NSRange(location: 0, length: ns.length))
        var out: [MediaTitle] = []
        var seen = Set<String>()
        for m in matches.prefix(60) {
            let id = m.range(at: 1).location != NSNotFound ? ns.substring(with: m.range(at: 1)) : ns.substring(with: m.range(at: 3))
            let rawName = m.range(at: 2).location != NSNotFound ? ns.substring(with: m.range(at: 2)) : ns.substring(with: m.range(at: 4))
            guard !id.isEmpty, seen.insert(id).inserted else { continue }
            let clean = TextFormat.plain(rawName).replacingOccurrences(of: #"\s+(19|20)\d{2}$"#, with: "", options: .regularExpression)
            out.append(MediaTitle(
                key: "\(VideoSource.ikanbotApi):\(id)",
                name: clean.isEmpty ? TextFormat.plain(rawName) : clean,
                cover: "",
                note: "爱看·采集",
                summary: "",
                sourceApi: VideoSource.ikanbotApi,
                sourceName: "爱看·采集",
                remoteId: id
            ))
        }
        return out
    }

    private func resolveIkanbotLines(remoteId: String) async throws -> [MediaLine] {
        guard let playURL = URL(string: "\(VideoSource.ikanbotApi)/play/\(remoteId)") else { throw URLError(.badURL) }
        var req = URLRequest(url: playURL)
        req.setValue(ua, forHTTPHeaderField: "User-Agent")
        let (htmlData, resp) = try await session.data(for: req)
        let finalPlay = resp.url ?? playURL
        let html = String(data: htmlData, encoding: .utf8) ?? ""

        let cid = extractHiddenInput(html, id: "current_id").isEmpty ? remoteId : extractHiddenInput(html, id: "current_id")
        let eToken = extractHiddenInput(html, id: "e_token")
        let mType = extractHiddenInput(html, id: "mtype").isEmpty ? "1" : extractHiddenInput(html, id: "mtype")
        let signed = signIkanbotToken(currentId: cid, eToken: eToken)
        guard !signed.isEmpty else {
            throw NSError(domain: "Coachpotato", code: -3, userInfo: [NSLocalizedDescriptionKey: "爱看播放令牌无效"])
        }

        let origin = "\(finalPlay.scheme ?? "https")://\(finalPlay.host ?? "www.ikanbot.com")"
        var comp = URLComponents(string: "\(origin)/api/getResN")!
        comp.queryItems = [
            URLQueryItem(name: "videoId", value: cid),
            URLQueryItem(name: "mtype", value: mType),
            URLQueryItem(name: "token", value: signed)
        ]
        var apiReq = URLRequest(url: comp.url!)
        apiReq.setValue(ua, forHTTPHeaderField: "User-Agent")
        apiReq.setValue(finalPlay.absoluteString, forHTTPHeaderField: "Referer")
        let (apiData, _) = try await session.data(for: apiReq)
        guard let root = try JSONSerialization.jsonObject(with: apiData) as? [String: Any],
              let dataObj = root["data"] as? [String: Any],
              let list = dataObj["list"] as? [[String: Any]] else {
            throw NSError(domain: "Coachpotato", code: -4, userInfo: [NSLocalizedDescriptionKey: "爱看线路列表为空"])
        }
        var byFlag: [String: [MediaEpisode]] = [:]
        var flagOrder: [String] = []
        for entry in list.prefix(40) {
            guard let resStr = entry["resData"] as? String,
                  let resData = resStr.data(using: .utf8),
                  let arr = try? JSONSerialization.jsonObject(with: resData) as? [[String: Any]] else { continue }
            for row in arr {
                let flag = (row["flag"] as? String) ?? "线路"
                let urlStr = (row["url"] as? String) ?? ""
                var eps: [MediaEpisode] = []
                for part in urlStr.components(separatedBy: "#") {
                    let segs = part.components(separatedBy: "$")
                    guard segs.count >= 2 else { continue }
                    let label = TextFormat.plain(segs[0])
                    let epUrl = segs[1].trimmingCharacters(in: .whitespacesAndNewlines)
                    guard isDirectVideoURL(epUrl) else { continue }
                    eps.append(MediaEpisode(name: label.isEmpty ? "正片" : label, url: epUrl))
                }
                if !eps.isEmpty {
                    if byFlag[flag] == nil { flagOrder.append(flag); byFlag[flag] = eps }
                    else if eps.count > (byFlag[flag]?.count ?? 0) { byFlag[flag] = eps }
                }
            }
        }
        let lines = flagOrder.compactMap { flag -> MediaLine? in
            guard let eps = byFlag[flag], !eps.isEmpty else { return nil }
            return MediaLine(name: flag, episodes: eps)
        }
        if lines.isEmpty {
            throw NSError(domain: "Coachpotato", code: -5, userInfo: [NSLocalizedDescriptionKey: "爱看未返回可播放线路"])
        }
        return lines
    }

    private func extractHiddenInput(_ html: String, id: String) -> String {
        let pattern = #"id=""# + NSRegularExpression.escapedPattern(for: id) + #""[^>]*value="([^"]*)"|value="([^"]*)"[^>]*id=""# + NSRegularExpression.escapedPattern(for: id) + #"""#
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return "" }
        let ns = html as NSString
        guard let m = regex.firstMatch(in: html, range: NSRange(location: 0, length: ns.length)) else { return "" }
        if m.range(at: 1).location != NSNotFound { return ns.substring(with: m.range(at: 1)) }
        if m.range(at: 2).location != NSNotFound { return ns.substring(with: m.range(at: 2)) }
        return ""
    }

    private func signIkanbotToken(currentId: String, eToken: String) -> String {
        guard currentId.count >= 4, eToken.count >= 16 else { return "" }
        let tail = Array(currentId.suffix(4))
        var rest = Array(eToken)
        var out = ""
        for ch in tail {
            guard let d = ch.wholeNumberValue else { return "" }
            let start = (d % 3) + 1
            guard start + 8 <= rest.count else { return "" }
            out.append(contentsOf: rest[start..<(start + 8)])
            rest = Array(rest[(start + 8)...])
        }
        return out
    }

    // MARK: - Preflight & Speed Probe (512 KB / 1.2s)

    func probeSpeed(mediaUrl: String) async throws -> Double {
        guard let url = URL(string: mediaUrl) else { throw URLError(.badURL) }
        var target = url
        if mediaUrl.lowercased().contains(".m3u8") {
            let (text, finalURL) = try await fetchText(url: url)
            guard text.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("#EXTM3U") else {
                throw NSError(domain: "Coachpotato", code: -6, userInfo: [NSLocalizedDescriptionKey: "无效 M3U8"])
            }
            if let seg = firstMediaLine(text: text, base: finalURL) {
                if seg.absoluteString.lowercased().contains(".m3u8") {
                    let (subText, subFinal) = try await fetchText(url: seg)
                    if let ts = firstMediaLine(text: subText, base: subFinal) { target = ts }
                } else {
                    target = seg
                }
            }
        }
        var req = URLRequest(url: target)
        req.setValue(ua, forHTTPHeaderField: "User-Agent")
        req.setValue("bytes=0-524287", forHTTPHeaderField: "Range")
        let start = Date()
        let (data, resp) = try await session.data(for: req)
        if let http = resp as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
            throw NSError(domain: "Coachpotato", code: http.statusCode, userInfo: [NSLocalizedDescriptionKey: "HTTP \(http.statusCode)"])
        }
        guard !data.isEmpty else {
            throw NSError(domain: "Coachpotato", code: -7, userInfo: [NSLocalizedDescriptionKey: "首段为空"])
        }
        let elapsed = max(0.05, Date().timeIntervalSince(start))
        return Double(data.count) / elapsed
    }

    private func fetchText(url: URL) async throws -> (String, URL) {
        var req = URLRequest(url: url)
        req.setValue(ua, forHTTPHeaderField: "User-Agent")
        let (data, resp) = try await session.data(for: req)
        return (String(data: data, encoding: .utf8) ?? "", resp.url ?? url)
    }

    private func firstMediaLine(text: String, base: URL) -> URL? {
        for raw in text.components(separatedBy: .newlines) {
            let line = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if line.isEmpty || line.hasPrefix("#") { continue }
            return URL(string: line, relativeTo: base)?.absoluteURL
        }
        return nil
    }

    private func isDirectVideoURL(_ s: String) -> Bool {
        let low = s.lowercased()
        guard low.hasPrefix("http://") || low.hasPrefix("https://") else { return false }
        return low.contains(".m3u8") || low.contains(".mp4") || low.contains(".mkv") || low.contains(".webm") || low.contains(".flv")
    }

    // MARK: - WebDAV Sync

    func syncWebDav(config: WebDavConfig, favorites: [MediaTitle], history: [WatchRecord]) async throws -> (favorites: [MediaTitle], history: [WatchRecord]) {
        guard config.enabled, let base = URL(string: config.url.trimmingCharacters(in: .whitespacesAndNewlines)) else {
            throw NSError(domain: "Coachpotato", code: -10, userInfo: [NSLocalizedDescriptionKey: "WebDAV 地址无效"])
        }
        let remoteFile = base.appendingPathComponent("coachpotato-ios-sync.json")
        let cred = "\(config.username):\(config.password)"
        let auth = "Basic " + Data(cred.utf8).base64EncodedString()

        struct Payload: Codable { let favorites: [MediaTitle]; let history: [WatchRecord] }
        var mergedFav = favorites
        var mergedHist = history

        var getReq = URLRequest(url: remoteFile)
        getReq.httpMethod = "GET"
        getReq.setValue(auth, forHTTPHeaderField: "Authorization")
        if let (data, resp) = try? await session.data(for: getReq),
           let http = resp as? HTTPURLResponse, (200...299).contains(http.statusCode),
           let remote = try? JSONDecoder().decode(Payload.self, from: data) {
            var seenFav = Set(mergedFav.map { TextFormat.titleKey($0.name) })
            for f in remote.favorites where seenFav.insert(TextFormat.titleKey(f.name)).inserted {
                mergedFav.append(f)
            }
            var byHist: [String: WatchRecord] = [:]
            for h in mergedHist { byHist[TextFormat.titleKey(h.title.name)] = h }
            for h in remote.history {
                let k = TextFormat.titleKey(h.title.name)
                if let ex = byHist[k], ex.updatedAt >= h.updatedAt { continue }
                byHist[k] = h
            }
            mergedHist = byHist.values.sorted { $0.updatedAt > $1.updatedAt }
        }

        let encoded = try JSONEncoder().encode(Payload(favorites: mergedFav, history: mergedHist))
        var putReq = URLRequest(url: remoteFile)
        putReq.httpMethod = "PUT"
        putReq.setValue(auth, forHTTPHeaderField: "Authorization")
        putReq.setValue("application/json", forHTTPHeaderField: "Content-Type")
        putReq.httpBody = encoded
        let (_, putResp) = try await session.data(for: putReq)
        if let http = putResp as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
            throw NSError(domain: "Coachpotato", code: http.statusCode, userInfo: [NSLocalizedDescriptionKey: "WebDAV 写入失败 (HTTP \(http.statusCode))"])
        }
        return (mergedFav, mergedHist)
    }
}
