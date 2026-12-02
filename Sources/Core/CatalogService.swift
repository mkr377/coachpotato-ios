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

    // MARK: - Douban Hot Feed (Channel + Area + Year + Pagination + Meta)

    enum HotChannel: String, CaseIterable, Identifiable {
        case tv = "热门剧集"
        case movie = "热门电影"
        case show = "热门综艺"
        case documentary = "热门纪录片"
        var id: String { rawValue }

        var kind: String {
            switch self {
            case .tv: return "tv_hot"
            case .movie: return "movie_hot_gaia"
            case .show: return "show_hot"
            case .documentary: return "tv_documentary"
            }
        }
    }

    static let hotAreas = ["全部地区", "华语", "欧美", "日本", "韩国", "中国大陆", "中国香港", "中国台湾", "美国", "英国", "泰国"]
    static let hotYears = ["全部年份", "2026", "2025", "2024", "2023", "2022", "2021", "2020", "2020年代", "2010年代", "2000年代", "更早"]

    struct HotPageResult {
        let items: [MediaTitle]
        let nextStart: Int
        let hasMore: Bool
    }

    struct DoubanMeta {
        let intro: String
        let countries: String
        let actors: String
    }

    func fetchDoubanHot(channel: HotChannel, area: String = "全部地区", year: String = "全部年份", start: Int = 0) async throws -> HotPageResult {
        let a = (area.isEmpty || area == "全部地区") ? "" : area
        let y = (year.isEmpty || year == "全部年份") ? "" : year
        let filtered = !a.isEmpty || !y.isEmpty

        let url: URL
        if !filtered {
            url = URL(string: "https://m.douban.com/rexxar/api/v2/subject_collection/\(channel.kind)/items?start=\(start)&count=30")!
        } else {
            let endpoint = channel == .movie ? "movie" : "tv"
            var catPairs: [String] = []
            var tagList: [String] = []
            if channel == .show { catPairs.append("\"形式\":\"综艺\""); tagList.append("综艺") }
            else if channel == .documentary { catPairs.append("\"形式\":\"纪录片\""); tagList.append("纪录片") }
            if !a.isEmpty { catPairs.append("\"地区\":\"\(a)\""); tagList.append(a) }
            if !y.isEmpty { tagList.append(y) }
            let cats = "{\(catPairs.joined(separator: ","))}"
            let tags = tagList.joined(separator: ",")
            var comp = URLComponents(string: "https://m.douban.com/rexxar/api/v2/\(endpoint)/recommend")!
            comp.queryItems = [
                URLQueryItem(name: "refresh", value: "0"),
                URLQueryItem(name: "start", value: "\(start)"),
                URLQueryItem(name: "count", value: "30"),
                URLQueryItem(name: "selected_categories", value: cats),
                URLQueryItem(name: "uncollect", value: "false"),
                URLQueryItem(name: "tags", value: tags)
            ]
            url = comp.url!
        }

        var req = URLRequest(url: url)
        req.setValue(ua, forHTTPHeaderField: "User-Agent")
        req.setValue("https://m.douban.com/", forHTTPHeaderField: "Referer")
        let (data, _) = try await session.data(for: req)
        guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return HotPageResult(items: [], nextStart: start, hasMore: false)
        }
        let rows = (filtered ? root["items"] : root["subject_collection_items"]) as? [[String: Any]] ?? []
        var out: [MediaTitle] = []
        var seen = Set<String>()
        for o in rows.prefix(60) {
            let id = "\(o["id"] ?? "")"
            let name = TextFormat.plain(o["title"] as? String)
            guard !id.isEmpty, !name.isEmpty, seen.insert(id).inserted else { continue }
            var cover = ""
            if let pic = o["pic"] as? [String: Any] {
                cover = (pic["large"] as? String) ?? (pic["normal"] as? String) ?? ""
            } else if let cov = o["cover"] as? [String: Any] {
                cover = (cov["url"] as? String) ?? ""
            }
            let rating = (o["rating"] as? [String: Any])?["value"] as? Double ?? 0
            let yearStr = "\(o["year"] ?? "")"
            let score = rating > 0 ? String(format: "豆瓣 %.1f", rating) : "暂无评分"
            let note = yearStr.isEmpty ? score : "\(yearStr) · \(score)"
            let subtitle = TextFormat.plain(o["card_subtitle"] as? String)
            let subMeta = parseDoubanSubtitle(subtitle)
            let comment = TextFormat.plain(o["comment"] as? String)
            out.append(MediaTitle(
                key: "douban:\(id)",
                name: name,
                cover: cover,
                note: note,
                summary: comment,
                countries: subMeta.countries,
                actors: subMeta.actors,
                sourceName: "豆瓣",
                remoteId: id
            ))
        }
        let total = root["total"] as? Int ?? -1
        let nextStart = start + rows.count
        let hasMore = !rows.isEmpty && (total >= 0 ? nextStart < total : rows.count >= 30)
        return HotPageResult(items: out, nextStart: nextStart, hasMore: hasMore)
    }

    func fetchDoubanMeta(doubanId: String) async -> DoubanMeta {
        guard !doubanId.isEmpty, doubanId.allSatisfy(\.isNumber) else {
            return DoubanMeta(intro: "", countries: "", actors: "")
        }
        for ep in ["tv", "movie"] {
            guard let url = URL(string: "https://m.douban.com/rexxar/api/v2/\(ep)/\(doubanId)") else { continue }
            var req = URLRequest(url: url)
            req.setValue(ua, forHTTPHeaderField: "User-Agent")
            req.setValue("https://m.douban.com/", forHTTPHeaderField: "Referer")
            if let (data, _) = try? await session.data(for: req),
               let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                let intro = TextFormat.plain(obj["intro"] as? String)
                let subtitle = TextFormat.plain(obj["card_subtitle"] as? String)
                let subMeta = parseDoubanSubtitle(subtitle)
                let countriesArr = (obj["countries"] as? [String])?.map { TextFormat.plain($0) }.filter { !$0.isEmpty } ?? []
                let countries = countriesArr.isEmpty ? subMeta.countries : countriesArr.joined(separator: " / ")
                var actorNames: [String] = []
                if let arr = obj["actors"] as? [Any] {
                    for el in arr.prefix(8) {
                        if let dict = el as? [String: Any], let n = dict["name"] as? String, !n.isEmpty {
                            actorNames.append(TextFormat.plain(n))
                        } else if let s = el as? String, !s.isEmpty {
                            actorNames.append(TextFormat.plain(s))
                        }
                    }
                }
                let actors = actorNames.isEmpty ? subMeta.actors : actorNames.joined(separator: " / ")
                if !intro.isEmpty || !countries.isEmpty || !actors.isEmpty {
                    return DoubanMeta(intro: intro.isEmpty ? subtitle : intro, countries: countries, actors: actors)
                }
            }
        }
        return DoubanMeta(intro: "", countries: "", actors: "")
    }

    private func parseDoubanSubtitle(_ subtitle: String) -> (countries: String, actors: String) {
        guard !subtitle.isEmpty else { return ("", "") }
        let parts = subtitle.components(separatedBy: "/")
        let countries = parts.count >= 2
            ? parts[1].split(whereSeparator: \.isWhitespace).prefix(6).map(String.init).joined(separator: " / ")
            : ""
        let actors = parts.count >= 5
            ? parts[4].split(whereSeparator: \.isWhitespace).prefix(8).map(String.init).joined(separator: " / ")
            : ""
        return (countries, actors)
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
        let esc = NSRegularExpression.escapedPattern(for: id)
        let pattern = "id=\"" + esc + "\"[^>]*value=\"([^\"]*)\"|value=\"([^\"]*)\"[^>]*id=\"" + esc + "\""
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
