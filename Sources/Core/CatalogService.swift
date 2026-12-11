import Foundation

final class PermissiveMediaTLSDelegate: NSObject, URLSessionDelegate, URLSessionTaskDelegate {
    static let shared = PermissiveMediaTLSDelegate()

    func urlSession(_ session: URLSession, didReceive challenge: URLAuthenticationChallenge, completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        if challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust,
           let trust = challenge.protectionSpace.serverTrust {
            completionHandler(.useCredential, URLCredential(trust: trust))
            return
        }
        completionHandler(.performDefaultHandling, nil)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didReceive challenge: URLAuthenticationChallenge, completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        if challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust,
           let trust = challenge.protectionSpace.serverTrust {
            completionHandler(.useCredential, URLCredential(trust: trust))
            return
        }
        completionHandler(.performDefaultHandling, nil)
    }
}

final class CatalogService {
    static let shared = CatalogService()

    private let session: URLSession
    private final class DoubanMetaBox: NSObject {
        let meta: DoubanMeta
        init(_ meta: DoubanMeta) { self.meta = meta }
    }
    private let posterCache = NSCache<NSString, NSString>()
    private let doubanMetaCache = NSCache<NSString, DoubanMetaBox>()
    private let ua = "Coachpotato/0.5.6"
    private let doubanApiUA = "Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Mobile/15E148 Safari/604.1"
    private let doubanApiReferer = "https://m.douban.com/tv/"

    private init() {
        let cfg = URLSessionConfiguration.default
        cfg.timeoutIntervalForRequest = 12
        cfg.timeoutIntervalForResource = 25
        cfg.httpMaximumConnectionsPerHost = 12
        self.session = URLSession(configuration: cfg, delegate: PermissiveMediaTLSDelegate.shared, delegateQueue: nil)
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
        var note: String = ""
        var cover: String = ""
    }

    func fetchDoubanHot(channel: HotChannel, area: String = "全部地区", year: String = "全部年份", start: Int = 0) async throws -> HotPageResult {
        let a = (area.isEmpty || area == "全部地区") ? "" : area
        let y = (year.isEmpty || year == "全部年份") ? "" : year
        let filtered = !a.isEmpty || !y.isEmpty

        if !filtered {
            let collectionURL = URL(string: "https://m.douban.com/rexxar/api/v2/subject_collection/\(channel.kind)/items?start=\(start)&count=30")!
            let page = try await fetchDoubanHotURL(collectionURL, arrayKey: "subject_collection_items", start: start)
            if !page.items.isEmpty {
                return page
            }
        }

        let endpoint = channel == .movie ? "movie" : "tv"
        var catPairs: [String] = []
        var tagList: [String] = []
        if channel == .show { catPairs.append("\"形式\":\"综艺\""); tagList.append("综艺") }
        else if channel == .documentary { catPairs.append("\"形式\":\"纪录片\""); tagList.append("纪录片") }
        else if channel == .tv { catPairs.append("\"形式\":\"电视剧\""); tagList.append("电视剧") }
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
        return try await fetchDoubanHotURL(comp.url!, arrayKey: "items", start: start)
    }

    private func fetchDoubanHotURL(_ url: URL, arrayKey: String, start: Int) async throws -> HotPageResult {
        var req = URLRequest(url: url)
        req.setValue("application/json,text/plain,*/*", forHTTPHeaderField: "Accept")
        req.setValue(doubanApiUA, forHTTPHeaderField: "User-Agent")
        req.setValue(doubanApiReferer, forHTTPHeaderField: "Referer")
        let (data, _) = try await session.data(for: req)
        guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return HotPageResult(items: [], nextStart: start, hasMore: false)
        }
        let rows = (root[arrayKey] as? [[String: Any]])
            ?? (root["items"] as? [[String: Any]])
            ?? (root["subject_collection_items"] as? [[String: Any]])
            ?? []
        var out: [MediaTitle] = []
        var seen = Set<String>()
        for o in rows.prefix(60) {
            if let rowType = o["type"] as? String, !rowType.isEmpty, rowType != "tv", rowType != "movie" { continue }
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
            req.setValue("application/json,text/plain,*/*", forHTTPHeaderField: "Accept")
            req.setValue(doubanApiUA, forHTTPHeaderField: "User-Agent")
            req.setValue(doubanApiReferer, forHTTPHeaderField: "Referer")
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
                let rating = (obj["rating"] as? [String: Any])?["value"] as? Double ?? 0
                let yearRaw = "\(obj["year"] ?? "")".trimmingCharacters(in: .whitespacesAndNewlines)
                let yearStr = (yearRaw == "<null>" || yearRaw == "nil") ? "" : yearRaw
                let score = rating > 0 ? String(format: "豆瓣 %.1f", rating) : ""
                let note: String = {
                    if !yearStr.isEmpty && !score.isEmpty { return "\(yearStr) · \(score)" }
                    if !score.isEmpty { return score }
                    return yearStr
                }()
                var cover = ""
                if let pic = obj["pic"] as? [String: Any] {
                    cover = (pic["large"] as? String) ?? (pic["normal"] as? String) ?? ""
                } else if let cov = obj["cover"] as? [String: Any] {
                    cover = (cov["url"] as? String) ?? ""
                }
                cover = Self.normalizeDoubanPosterUrl(cover)
                if !intro.isEmpty || !countries.isEmpty || !actors.isEmpty || !note.isEmpty {
                    return DoubanMeta(intro: intro.isEmpty ? subtitle : intro, countries: countries, actors: actors, note: note, cover: cover)
                }
            }
        }
        return DoubanMeta(intro: "", countries: "", actors: "")
    }

    func fetchDoubanMetaByTitle(doubanId: String, title: String) async -> DoubanMeta {
        let cleanTitle = (title.components(separatedBy: " · ").first ?? title)
            .replacingOccurrences(of: "\\s*第\\s*\\d+\\s*[集期话話].*$", with: "", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let cacheKey = (!doubanId.isEmpty && doubanId.allSatisfy(\.isNumber))
            ? "id:\(doubanId)"
            : "t:\(TextFormat.titleKey(cleanTitle))"
        if let hit = doubanMetaCache.object(forKey: cacheKey as NSString) {
            return hit.meta
        }
        var result = DoubanMeta(intro: "", countries: "", actors: "")
        if !doubanId.isEmpty && doubanId.allSatisfy(\.isNumber) {
            result = await fetchDoubanMeta(doubanId: doubanId)
        }
        if result.intro.isEmpty && result.countries.isEmpty && result.actors.isEmpty && !cleanTitle.isEmpty {
            if let foundId = await searchDoubanId(title: cleanTitle) {
                result = await fetchDoubanMeta(doubanId: foundId)
            }
        }
        if !result.intro.isEmpty || !result.countries.isEmpty || !result.actors.isEmpty || !result.note.isEmpty {
            doubanMetaCache.setObject(DoubanMetaBox(result), forKey: cacheKey as NSString)
        }
        return result
    }

    private static func stripEditionSuffix(_ title: String) -> String {
        let base = title.components(separatedBy: " · ").first ?? title
        return base
            .replacingOccurrences(of: "\\s*第\\s*\\d+\\s*[集期话話].*$", with: "", options: .regularExpression)
            .replacingOccurrences(of: "\\s*[（(\\[【][^）)\\]】]*(?:版|季|集|全|4K|HD|BD|中字|国语|粤语|双语)[^）)\\]】]*[）)\\]】]\\s*$", with: "", options: .regularExpression)
            .replacingOccurrences(of: "\\s*(?:精选版|特别版|未删减版|导演剪辑版|剪辑版|加长版|完整版|典藏版|重制版|修复版|剧场版|国语版|粤语版|双语版|中字版|高清版|蓝光版|精编版|纯享版|4K|HD|BD)\\s*$", with: "", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    func searchDoubanId(title: String) async -> String? {
        let primary = (title.components(separatedBy: " · ").first ?? title)
            .replacingOccurrences(of: "\\s*第\\s*\\d+\\s*[集期话話].*$", with: "", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let stripped = Self.stripEditionSuffix(title)
        var queries: [String] = []
        if !primary.isEmpty { queries.append(primary) }
        if !stripped.isEmpty && stripped != primary { queries.append(stripped) }
        for q in queries {
            if let hit = await searchDoubanIdOnce(query: q) { return hit }
        }
        return nil
    }

    private func parseWwwSuggest(data: Data, query: String) -> (id: String?, poster: String?) {
        let key = TextFormat.titleKey(query)
        guard !key.isEmpty,
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let cards = root["cards"] as? [[String: Any]] else { return (nil, nil) }
        var fbId: String?
        var fbPoster: String?
        for card in cards.prefix(15) {
            let type = ((card["type"] as? String) ?? "").lowercased()
            let url = (card["url"] as? String) ?? ""
            guard type == "movie" || type == "tv" || url.contains("/subject/") else { continue }
            var id: String?
            if let r = url.range(of: "/subject/[0-9]+", options: .regularExpression) {
                id = String(url[r]).replacingOccurrences(of: "/subject/", with: "")
            }
            let rawCov = ((card["cover_url"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let poster = Self.normalizeDoubanPosterUrl(rawCov)
            let pOpt = poster.isEmpty ? nil : poster
            let rt = TextFormat.titleKey(TextFormat.plain(card["title"] as? String))
            if rt == key { return (id, pOpt) }
            if fbId == nil && fbPoster == nil && !rt.isEmpty && (rt.hasPrefix(key) || key.hasPrefix(rt)) {
                fbId = id
                fbPoster = pOpt
            }
        }
        return (fbId, fbPoster)
    }

    private func searchDoubanIdOnce(query: String) async -> String? {
        let key = TextFormat.titleKey(query)
        guard !key.isEmpty else { return nil }
        let encoded = query.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? query

        if let url = URL(string: "https://www.douban.com/j/search_suggest?q=\(encoded)") {
            var req = URLRequest(url: url)
            req.setValue(doubanApiUA, forHTTPHeaderField: "User-Agent")
            req.setValue("https://www.douban.com/", forHTTPHeaderField: "Referer")
            if let (data, _) = try? await session.data(for: req),
               let id = parseWwwSuggest(data: data, query: query).id, !id.isEmpty {
                return id
            }
        }

        if let url = URL(string: "https://m.douban.com/rexxar/api/v2/search/movie?q=\(encoded)&start=0&count=10") {
            var req = URLRequest(url: url)
            req.setValue("application/json,text/plain,*/*", forHTTPHeaderField: "Accept")
            req.setValue(doubanApiUA, forHTTPHeaderField: "User-Agent")
            req.setValue(doubanApiReferer, forHTTPHeaderField: "Referer")
            if let (data, _) = try? await session.data(for: req),
               let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let items = root["items"] as? [[String: Any]] {
                var fallbackId = ""
                for row in items {
                    let tt = ((row["target_type"] as? String) ?? "").lowercased()
                    guard tt == "tv" || tt == "movie" else { continue }
                    guard let target = row["target"] as? [String: Any] else { continue }
                    let rawId = "\(row["target_id"] ?? target["id"] ?? "")".trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !rawId.isEmpty, rawId.allSatisfy(\.isNumber) else { continue }
                    let rt = TextFormat.titleKey(TextFormat.plain(target["title"] as? String))
                    if rt == key { return rawId }
                    if fallbackId.isEmpty && !rt.isEmpty && (rt.hasPrefix(key) || key.hasPrefix(rt)) {
                        fallbackId = rawId
                    }
                }
                if !fallbackId.isEmpty { return fallbackId }
            }
        }

        if let url = URL(string: "https://movie.douban.com/j/subject_suggest?q=\(encoded)") {
            var req = URLRequest(url: url)
            req.setValue(doubanApiUA, forHTTPHeaderField: "User-Agent")
            req.setValue("https://movie.douban.com/", forHTTPHeaderField: "Referer")
            if let (data, _) = try? await session.data(for: req),
               let arr = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] {
                var fallbackId = ""
                for row in arr {
                    let rawId = "\(row["id"] ?? "")".trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !rawId.isEmpty, rawId.allSatisfy(\.isNumber) else { continue }
                    let rt = TextFormat.titleKey(TextFormat.plain(row["title"] as? String))
                    let st = TextFormat.titleKey(TextFormat.plain(row["sub_title"] as? String))
                    if rt == key || st == key { return rawId }
                    if fallbackId.isEmpty && !rt.isEmpty && (rt.hasPrefix(key) || key.hasPrefix(rt)) {
                        fallbackId = rawId
                    }
                }
                if !fallbackId.isEmpty { return fallbackId }
            }
        }
        return nil
    }

    func fetchDoubanMeta(doubanId: String?, title: String) async -> DoubanMeta {
        if let id = doubanId, !id.isEmpty, id.allSatisfy(\.isNumber) {
            let meta = await fetchDoubanMeta(doubanId: id)
            if !meta.intro.isEmpty || !meta.countries.isEmpty || !meta.actors.isEmpty || !meta.note.isEmpty {
                return meta
            }
        }
        if let foundId = await searchDoubanId(title: title) {
            return await fetchDoubanMeta(doubanId: foundId)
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
        let primary = (title.components(separatedBy: " · ").first ?? title)
            .replacingOccurrences(of: "\\s*第\\s*\\d+\\s*[集期话話].*$", with: "", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let stripped = Self.stripEditionSuffix(title)
        let cacheKey = TextFormat.titleKey(primary.isEmpty ? stripped : primary)
        guard !cacheKey.isEmpty else { return nil }
        if let cached = posterCache.object(forKey: cacheKey as NSString) {
            let s = cached as String
            if !s.isEmpty { return s }
        }
        var queries: [String] = []
        if !primary.isEmpty { queries.append(primary) }
        if !stripped.isEmpty && stripped != primary { queries.append(stripped) }
        for query in queries {
            let key = TextFormat.titleKey(query)
            guard !key.isEmpty else { continue }
            let encoded = query.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? query
            if let url = URL(string: "https://www.douban.com/j/search_suggest?q=\(encoded)") {
                var req = URLRequest(url: url)
                req.setValue(doubanApiUA, forHTTPHeaderField: "User-Agent")
                req.setValue("https://www.douban.com/", forHTTPHeaderField: "Referer")
                if let (data, _) = try? await session.data(for: req),
                   let poster = parseWwwSuggest(data: data, query: query).poster, !poster.isEmpty {
                    posterCache.setObject(poster as NSString, forKey: cacheKey as NSString)
                    return poster
                }
            }
            if let url = URL(string: "https://m.douban.com/rexxar/api/v2/search/movie?q=\(encoded)&start=0&count=10") {
                var req = URLRequest(url: url)
                req.setValue("application/json,text/plain,*/*", forHTTPHeaderField: "Accept")
                req.setValue(doubanApiUA, forHTTPHeaderField: "User-Agent")
                req.setValue(doubanApiReferer, forHTTPHeaderField: "Referer")
                if let (data, _) = try? await session.data(for: req),
                   let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                   let items = root["items"] as? [[String: Any]] {
                    var fallback = ""
                    for row in items {
                        let tt = ((row["target_type"] as? String) ?? "").lowercased()
                        guard tt == "tv" || tt == "movie" else { continue }
                        guard let target = row["target"] as? [String: Any] else { continue }
                        let rawCover = ((target["cover_url"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                        let img = Self.normalizeDoubanPosterUrl(rawCover)
                        guard !img.isEmpty else { continue }
                        let rt = TextFormat.titleKey(TextFormat.plain(target["title"] as? String))
                        if rt == key {
                            posterCache.setObject(img as NSString, forKey: cacheKey as NSString)
                            return img
                        }
                        if fallback.isEmpty && !rt.isEmpty && (rt.hasPrefix(key) || key.hasPrefix(rt)) {
                            fallback = img
                        }
                    }
                    if !fallback.isEmpty {
                        posterCache.setObject(fallback as NSString, forKey: cacheKey as NSString)
                        return fallback
                    }
                }
            }
            if let url = URL(string: "https://movie.douban.com/j/subject_suggest?q=\(encoded)") {
                var req = URLRequest(url: url)
                req.setValue(doubanApiUA, forHTTPHeaderField: "User-Agent")
                req.setValue("https://movie.douban.com/", forHTTPHeaderField: "Referer")
                if let (data, _) = try? await session.data(for: req),
                   let arr = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] {
                    var fallback = ""
                    for row in arr {
                        let rawImg = ((row["img"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                        let img = Self.normalizeDoubanPosterUrl(rawImg)
                        guard !img.isEmpty else { continue }
                        let rt = TextFormat.titleKey(TextFormat.plain(row["title"] as? String))
                        let st = TextFormat.titleKey(TextFormat.plain(row["sub_title"] as? String))
                        if rt == key || st == key {
                            posterCache.setObject(img as NSString, forKey: cacheKey as NSString)
                            return img
                        }
                        if fallback.isEmpty && !rt.isEmpty && (rt.hasPrefix(key) || key.hasPrefix(rt)) {
                            fallback = img
                        }
                    }
                    if !fallback.isEmpty {
                        posterCache.setObject(fallback as NSString, forKey: cacheKey as NSString)
                        return fallback
                    }
                }
            }
        }
        return nil
    }

    private static func normalizeDoubanPosterUrl(_ raw: String) -> String {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if s.hasPrefix("http://") { s = "https://" + s.dropFirst(7) }
        guard s.hasPrefix("https://") else { return "" }
        if let range = s.range(of: "p[0-9]+\\.(jpg|jpeg|png|webp)", options: .regularExpression) {
            let pid = String(s[range])
            return "https://img2.doubanio.com/view/photo/m_ratio_poster/public/\(pid)"
        }
        return s
    }

    func repairPoster(title: String, sources: [VideoSource]) async -> String? {
        if let douban = await fetchDoubanPoster(title: title), !douban.isEmpty {
            return douban
        }
        let baseTitle = title.components(separatedBy: " · ").first?
            .replacingOccurrences(of: "\\s*第\\s*\\d+\\s*[集期话話].*$", with: "", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? title
        let query = baseTitle.isEmpty ? title : baseTitle
        let key = TextFormat.titleKey(query)
        guard !key.isEmpty else { return nil }
        let candidates = sources.filter(\.enabled).prefix(6)
        var fallback = ""
        for src in candidates {
            if Task.isCancelled { return nil }
            guard let found = try? await search(source: src, keyword: query) else { continue }
            for item in found {
                let cov = item.cover.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !cov.isEmpty else { continue }
                let ik = TextFormat.titleKey(item.name)
                if ik == key {
                    posterCache.setObject(cov as NSString, forKey: key as NSString)
                    return cov
                }
                if fallback.isEmpty && (ik.contains(key) || key.contains(ik)) {
                    fallback = cov
                }
            }
        }
        if !fallback.isEmpty {
            posterCache.setObject(fallback as NSString, forKey: key as NSString)
            return fallback
        }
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

    private static func extractSeasonNumber(_ raw: String) -> Int {
        let base = raw.components(separatedBy: " · ").first ?? raw
        let map: [String: Int] = ["一": 1, "二": 2, "三": 3, "四": 4, "五": 5, "六": 6, "七": 7, "八": 8, "九": 9, "十": 10]
        func parseNum(_ tok: String) -> Int {
            if let v = Int(tok) { return v }
            return map[tok] ?? 0
        }
        if let rx = try? NSRegularExpression(pattern: "第\\s*([0-9一二三四五六七八九十]+)\\s*[季部]"),
           let m = rx.firstMatch(in: base, range: NSRange(base.startIndex..., in: base)),
           let r = Range(m.range(at: 1), in: base) {
            return parseNum(String(base[r]))
        }
        if let rx = try? NSRegularExpression(pattern: "(?i)(?:season\\s*|\\bs)([0-9]{1,2})\\b"),
           let m = rx.firstMatch(in: base, range: NSRange(base.startIndex..., in: base)),
           let r = Range(m.range(at: 1), in: base) {
            return parseNum(String(base[r]))
        }
        if let rx = try? NSRegularExpression(pattern: "([2-9])\\s*$"),
           let m = rx.firstMatch(in: base.trimmingCharacters(in: .whitespaces), range: NSRange(base.trimmingCharacters(in: .whitespaces).startIndex..., in: base.trimmingCharacters(in: .whitespaces))),
           let r = Range(m.range(at: 1), in: base.trimmingCharacters(in: .whitespaces)) {
            return parseNum(String(base.trimmingCharacters(in: .whitespaces)[r]))
        }
        return 0
    }

    private static func normSeasonTitleKey(_ raw: String) -> String {
        var k = TextFormat.titleKey(raw)
        let pairs = [("第一季", "第1季"), ("第二季", "第2季"), ("第三季", "第3季"),
                     ("第四季", "第4季"), ("第五季", "第5季"), ("第六季", "第6季"),
                     ("第七季", "第7季"), ("第八季", "第8季"), ("第九季", "第9季")]
        for (cn, num) in pairs { k = k.replacingOccurrences(of: cn, with: num) }
        return k
    }

    private static func pickStrictTitleMatch(_ found: [MediaTitle], workTitle: String, wkBase: String) -> MediaTitle? {
        guard !found.isEmpty else { return nil }
        let wantSeason = extractSeasonNumber(workTitle)
        let normWant = normSeasonTitleKey(workTitle)
        guard !normWant.isEmpty else { return nil }
        if let exact = found.first(where: { normSeasonTitleKey($0.name) == normWant }) {
            return exact
        }
        for cand in found {
            let candSeason = extractSeasonNumber(cand.name)
            if wantSeason > 0 && candSeason != wantSeason { continue }
            if wantSeason == 0 && candSeason > 1 { continue }
            let ck = normSeasonTitleKey(cand.name)
            if ck.isEmpty { continue }
            if ck.contains(normWant) { return cand }
            if wantSeason > 0 && !wkBase.isEmpty && ck.contains(wkBase) && candSeason == wantSeason { return cand }
            if wantSeason == 0 && !wkBase.isEmpty && (ck == wkBase || (wkBase.count >= 3 && (ck.contains(wkBase) || wkBase.contains(ck)))) { return cand }
        }
        return nil
    }

    /// Seamless fallback when a saved history source host is reset/down: concurrently find the first working source with matching title & playable stream.
    func findWorkingFallback(titleName: String, excludeApi: String, sources: [VideoSource]) async -> (source: VideoSource, title: MediaTitle, lines: [MediaLine])? {
        let workTitle = titleName.components(separatedBy: " · ").first?.trimmingCharacters(in: .whitespacesAndNewlines) ?? titleName
        let compactTitle = workTitle.replacingOccurrences(of: "\\s+", with: "", options: .regularExpression)
        let strippedYear = workTitle.replacingOccurrences(of: "\\s*(?:19|20)\\d{2}\\s*$", with: "", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let strippedBase = Self.stripEditionSuffix(workTitle).replacingOccurrences(of: "\\s+", with: "", options: .regularExpression)
        let wk = TextFormat.titleKey(workTitle)
        let wkBase = TextFormat.titleKey(strippedBase.isEmpty ? strippedYear : strippedBase)
        let pool = sources.filter { $0.enabled && $0.api != excludeApi }
        guard !pool.isEmpty, !wk.isEmpty else { return nil }

        var queries: [String] = []
        for q in [compactTitle, workTitle, strippedYear, strippedBase] where !q.isEmpty && !queries.contains(q) {
            queries.append(q)
        }

        return await withTaskGroup(of: (VideoSource, MediaTitle, [MediaLine])?.self) { group in
            for src in pool {
                group.addTask {
                    var picked: MediaTitle? = nil
                    for q in queries {
                        let found = (try? await self.search(source: src, keyword: q)) ?? []
                        if let hit = Self.pickStrictTitleMatch(found, workTitle: workTitle, wkBase: wkBase) {
                            picked = hit
                            break
                        }
                    }
                    guard let picked,
                          let lines = try? await self.fetchLines(source: src, item: picked),
                          !lines.isEmpty else {
                        return nil
                    }
                    var orderedLines = lines
                    var workedIdx: Int? = nil
                    for (idx, line) in lines.prefix(6).enumerated() {
                        guard let ep0 = line.episodes.first else { continue }
                        if (try? await self.probeSpeed(mediaUrl: ep0.url)) != nil {
                            workedIdx = idx
                            break
                        }
                    }
                    guard let wi = workedIdx else { return nil }
                    if wi > 0 {
                        let good = orderedLines.remove(at: wi)
                        orderedLines.insert(good, at: 0)
                    }
                    return (src, picked, orderedLines)
                }
            }
            for await res in group {
                if let hit = res {
                    group.cancelAll()
                    return hit
                }
            }
            return nil
        }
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

    private static func mirrorApis(for api: String) -> [String] {
        let low = api.lowercased()
        if low.contains("ffzy5.tv") || low.contains("ffzy.tv") {
            let isM3u8Only = low.contains("ffm3u8")
            let fallback = isM3u8Only
                ? "https://api.ffzyapi.com/api.php/provide/vod/from/ffm3u8/at/json/"
                : "https://api.ffzyapi.com/api.php/provide/vod/"
            return [api, fallback]
        }
        return [api]
    }

    private func fetchMacCmsJSON(api: String, key: String, value: String) async throws -> [String: Any] {
        var lastError: Error?
        for candidateApi in Self.mirrorApis(for: api) {
            do {
                let url = try buildMacCmsURL(api: candidateApi, key: key, value: value)
                var req = URLRequest(url: url)
                req.setValue(ua, forHTTPHeaderField: "User-Agent")
                req.setValue("application/json,text/plain,*/*", forHTTPHeaderField: "Accept")
                let (data, resp) = try await session.data(for: req)
                if let http = resp as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
                    throw NSError(domain: "HTTP", code: http.statusCode, userInfo: [NSLocalizedDescriptionKey: "片源 HTTP \(http.statusCode)"])
                }
                if let root = try JSONSerialization.jsonObject(with: data) as? [String: Any] {
                    return root
                }
            } catch {
                lastError = error
            }
        }
        throw lastError ?? URLError(.cannotConnectToHost)
    }

    private func searchMacCms(source: VideoSource, keyword: String) async throws -> [MediaTitle] {
        let root = try await fetchMacCmsJSON(api: source.api, key: "wd", value: keyword)
        guard let list = root["list"] as? [[String: Any]] else { return [] }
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
        let root = try await fetchMacCmsJSON(api: source.api, key: "ids", value: remoteId)
        guard let list = root["list"] as? [[String: Any]],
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

    static func findTsSyncOffset(_ data: Data) -> Int {
        guard data.count >= 377 else { return -1 }
        let limit = min(data.count - 377, 8192)
        return data.withUnsafeBytes { raw -> Int in
            guard let ptr = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return -1 }
            for i in 0...limit {
                if ptr[i] == 0x47 && ptr[i + 188] == 0x47 && ptr[i + 376] == 0x47 {
                    return i
                }
            }
            return -1
        }
    }

    // MARK: - Preflight & Speed Probe (512 KB / 1.2s)

    func probeSpeed(mediaUrl: String) async throws -> Double {
        guard let initialURL = URL(string: mediaUrl) else { throw URLError(.badURL) }
        var currentURL = initialURL
        var target = initialURL
        var isEncrypted = false

        if mediaUrl.lowercased().contains(".m3u8") {
            var resolved = false
            for _ in 0..<4 {
                let (text, finalURL) = try await fetchText(url: currentURL)
                let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                guard trimmed.hasPrefix("#EXTM3U") else {
                    throw NSError(domain: "Coachpotato", code: -6, userInfo: [NSLocalizedDescriptionKey: "无效 M3U8"])
                }
                var isVariant = false
                var keyURL: URL? = nil
                var segments: [URL] = []
                for raw in trimmed.components(separatedBy: .newlines) {
                    let line = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                    if line.hasPrefix("#EXT-X-STREAM-INF:") {
                        isVariant = true
                    } else if line.hasPrefix("#EXT-X-KEY:"), keyURL == nil,
                              !line.uppercased().contains("METHOD=NONE"),
                              let r1 = line.range(of: "URI=\""),
                              let r2 = line.range(of: "\"", range: r1.upperBound..<line.endIndex) {
                        let uriStr = String(line[r1.upperBound..<r2.lowerBound])
                        keyURL = URL(string: uriStr, relativeTo: finalURL)?.absoluteURL
                    } else if !line.isEmpty && !line.hasPrefix("#"),
                              let u = URL(string: line, relativeTo: finalURL)?.absoluteURL {
                        segments.append(u)
                        if isVariant || segments.count >= 4 { break }
                    }
                }
                guard !segments.isEmpty else {
                    throw NSError(domain: "Coachpotato", code: -6, userInfo: [NSLocalizedDescriptionKey: "清单无媒体分段"])
                }
                if isVariant || segments[0].absoluteString.lowercased().contains(".m3u8") {
                    currentURL = segments[0]
                    continue
                }
                if let kURL = keyURL {
                    isEncrypted = true
                    var kReq = URLRequest(url: kURL)
                    kReq.timeoutInterval = 6
                    kReq.setValue(ua, forHTTPHeaderField: "User-Agent")
                    let (kData, kResp) = try await session.data(for: kReq)
                    if let http = kResp as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
                        throw NSError(domain: "Coachpotato", code: http.statusCode, userInfo: [NSLocalizedDescriptionKey: "密钥 HTTP \(http.statusCode)"])
                    }
                    guard kData.count >= 16 else {
                        throw NSError(domain: "Coachpotato", code: -8, userInfo: [NSLocalizedDescriptionKey: "解密密钥无效"])
                    }
                }
                target = segments.count >= 3 ? segments[2] : (segments.count == 2 ? segments[1] : segments[0])
                resolved = true
                break
            }
            if !resolved {
                throw NSError(domain: "Coachpotato", code: -6, userInfo: [NSLocalizedDescriptionKey: "清单嵌套过深"])
            }
        }

        var req = URLRequest(url: target)
        req.timeoutInterval = 8
        req.setValue(ua, forHTTPHeaderField: "User-Agent")
        req.setValue("bytes=0-524287", forHTTPHeaderField: "Range")
        let start = Date()
        let (byteStream, resp) = try await session.bytes(for: req)
        if let http = resp as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
            throw NSError(domain: "Coachpotato", code: http.statusCode, userInfo: [NSLocalizedDescriptionKey: "HTTP \(http.statusCode)"])
        }
        var prefix = Data()
        prefix.reserveCapacity(8192)
        var totalBytes = 0
        let maxBytes = 524_288
        for try await byte in byteStream {
            if prefix.count < 8192 { prefix.append(byte) }
            totalBytes += 1
            if totalBytes >= maxBytes { break }
            if totalBytes >= 8192 && (totalBytes & 4095) == 0 && Date().timeIntervalSince(start) >= 1.2 {
                break
            }
        }
        guard totalBytes >= 8 else {
            throw NSError(domain: "Coachpotato", code: -7, userInfo: [NSLocalizedDescriptionKey: "分段为空"])
        }
        if let textPrefix = String(data: prefix.prefix(256), encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
           textPrefix.hasPrefix("<!doctype") || textPrefix.hasPrefix("<html") || textPrefix.hasPrefix("{") || textPrefix.hasPrefix("[") {
            throw NSError(domain: "Coachpotato", code: -7, userInfo: [NSLocalizedDescriptionKey: "返回非视频数据"])
        }
        if !isEncrypted && prefix.count >= 4 {
            let b0 = prefix[0], b1 = prefix[1], b2 = prefix[2], b3 = prefix[3]
            let disguisedImage = (b0 == 0x89 && b1 == 0x50 && b2 == 0x4E && b3 == 0x47)
                || (b0 == 0xFF && b1 == 0xD8 && b2 == 0xFF)
                || (b0 == 0x47 && b1 == 0x49 && b2 == 0x46 && b3 == 0x38)
                || (b0 == 0x42 && b1 == 0x4D)
            if disguisedImage && Self.findTsSyncOffset(prefix) <= 0 {
                throw NSError(domain: "Coachpotato", code: -9, userInfo: [NSLocalizedDescriptionKey: "图片伪装分片不兼容"])
            }
        }
        let elapsed = max(0.05, Date().timeIntervalSince(start))
        let weight = totalBytes < 65536 ? Double(totalBytes) / 65536.0 : 1.0
        return (Double(totalBytes) / elapsed) * weight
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

    // MARK: - WebDAV Sync (Compatible with Desktop & Android coachpotato-sync-v1/)

    private final class DavSessionDelegate: NSObject, URLSessionTaskDelegate {
        let user: String
        let pass: String
        init(user: String, pass: String) { self.user = user; self.pass = pass }

        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
            completionHandler(nil)
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, didReceive challenge: URLAuthenticationChallenge, completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
            if challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodHTTPBasic && challenge.previousFailureCount == 0 {
                completionHandler(.useCredential, URLCredential(user: user, password: pass, persistence: .none))
            } else {
                completionHandler(.performDefaultHandling, nil)
            }
        }
    }

    private struct DavRow: Codable, Equatable {
        let kind: String // "f" | "h" | "c"
        let key: String
        let title: String
        let episode: String
        let seconds: Int
        let time: Int64
        let writer: String
        let deleted: Bool?
        let source: String?
        let line: String?
    }

    private struct DavDocument: Codable {
        let version: Int
        let rows: [DavRow]
        let device: String?
        let published: Int64?
    }

    private static func davPriorURL(root: String, user: String) -> URL? {
        guard let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?
            .appendingPathComponent("Coachpotato", isDirectory: true) else { return nil }
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let raw = Data("\(root)\n\(user)".utf8).base64EncodedString()
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "=", with: "")
        return dir.appendingPathComponent("dav_prior_\(raw.prefix(48)).json")
    }

    private static func davDeviceId() -> String {
        let k = "coachpotato_dav_device_id"
        if let saved = UserDefaults.standard.string(forKey: k), saved.count == 32 { return saved }
        let id = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
        UserDefaults.standard.set(id, forKey: k)
        return id
    }

    func syncWebDav(
        config: WebDavConfig,
        favorites: [MediaTitle],
        history: [WatchRecord],
        historyClearedAt: Int64 = 0,
        deletedFavorites: [DeletedFavTombstone] = []
    ) async throws -> (favorites: [MediaTitle], history: [WatchRecord]) {
        let rawUrl = config.url.trimmingCharacters(in: .whitespacesAndNewlines)
        guard config.enabled, !rawUrl.isEmpty else {
            throw NSError(domain: "Coachpotato", code: -10, userInfo: [NSLocalizedDescriptionKey: "请先开启并填写 WebDAV 目录地址"])
        }
        let normalizedBase = rawUrl.hasSuffix("/") ? rawUrl : (rawUrl + "/")
        guard let rootURL = URL(string: normalizedBase + "coachpotato-sync-v1/") else {
            throw NSError(domain: "Coachpotato", code: -10, userInfo: [NSLocalizedDescriptionKey: "WebDAV 地址格式无效"])
        }

        let user = config.username.trimmingCharacters(in: .whitespacesAndNewlines)
        let pass = config.password.trimmingCharacters(in: .whitespacesAndNewlines)
        let auth = "Basic " + Data("\(user):\(pass)".utf8).base64EncodedString()
        let davSession = URLSession(configuration: .ephemeral, delegate: DavSessionDelegate(user: user, pass: pass), delegateQueue: nil)
        defer { davSession.finishTasksAndInvalidate() }

        func send(_ method: String, _ url: URL, body: Data? = nil, contentType: String? = nil, extra: [String: String] = [:]) async throws -> (Int, Data) {
            var currentURL = url
            for _ in 0..<4 {
                var req = URLRequest(url: currentURL)
                req.httpMethod = method
                req.timeoutInterval = 15
                req.setValue(auth, forHTTPHeaderField: "Authorization")
                req.setValue(ua, forHTTPHeaderField: "User-Agent")
                if let ct = contentType { req.setValue(ct, forHTTPHeaderField: "Content-Type") }
                for (k, v) in extra { req.setValue(v, forHTTPHeaderField: k) }
                req.httpBody = body
                let (data, resp) = try await davSession.data(for: req)
                guard let http = resp as? HTTPURLResponse else { return (0, data) }
                let code = http.statusCode
                if [301, 302, 307, 308].contains(code),
                   let loc = http.value(forHTTPHeaderField: "Location"),
                   let nextURL = URL(string: loc, relativeTo: currentURL)?.absoluteURL,
                   nextURL.host == currentURL.host {
                    currentURL = nextURL
                    continue
                }
                return (code, data)
            }
            return (310, Data())
        }

        func fail(_ stage: String, _ code: Int) -> NSError {
            let msg: String
            if code == 429 || code == 503 {
                UserDefaults.standard.set(Date().timeIntervalSince1970 + 600, forKey: "coachpotato_dav_backoff_until")
                msg = "WebDAV 服务临时限流(HTTP 503)，已暂停自动重试，请稍候约10分钟恢复"
            } else if code == 401 || code == 403 {
                msg = "WebDAV \(stage)鉴权失败(HTTP \(code))，请检查用户名和应用专用密码"
            } else if code == 409 {
                msg = "WebDAV \(stage)目录不存在(HTTP 409)，请检查上级目录"
            } else if (300...399).contains(code) {
                msg = "WebDAV \(stage)重定向(HTTP \(code))，请填写完整 HTTPS 目录地址"
            } else {
                msg = "WebDAV \(stage)失败(HTTP \(code))"
            }
            return NSError(domain: "Coachpotato", code: code, userInfo: [NSLocalizedDescriptionKey: msg])
        }

        let propBody = Data("<?xml version=\"1.0\" encoding=\"utf-8\"?><d:propfind xmlns:d=\"DAV:\"><d:prop><d:resourcetype/></d:prop></d:propfind>".utf8)
        var (listCode, listData) = try await send("PROPFIND", rootURL, body: propBody, contentType: "application/xml; charset=utf-8", extra: ["Depth": "1"])
        if listCode == 404 || listCode == 409 {
            var (mkCode, _) = try await send("MKCOL", rootURL)
            if mkCode == 409, let baseDirURL = URL(string: normalizedBase) {
                _ = try? await send("MKCOL", baseDirURL)
                (mkCode, _) = try await send("MKCOL", rootURL)
            }
            if ![200, 201, 204, 405].contains(mkCode) { throw fail("创建同步目录", mkCode) }
            (listCode, listData) = try await send("PROPFIND", rootURL, body: propBody, contentType: "application/xml; charset=utf-8", extra: ["Depth": "1"])
        }
        guard listCode == 207 || listCode == 200 else { throw fail("读取同步目录", listCode) }

        // Extract 32-hex .json filenames from PROPFIND XML
        let xml = String(data: listData, encoding: .utf8) ?? ""
        let fileRegex = try NSRegularExpression(pattern: #"([a-f0-9]{32}\.json)"#)
        let nsXml = xml as NSString
        var fileNames = Set<String>()
        for m in fileRegex.matches(in: xml, range: NSRange(location: 0, length: nsXml.length)) {
            fileNames.insert(nsXml.substring(with: m.range(at: 1)))
        }

        let deviceId = Self.davDeviceId()
        let ownName = "\(deviceId).json"
        let ownPrefix = String(deviceId.prefix(16))
        let priorFile = Self.davPriorURL(root: rootURL.absoluteString, user: user)
        let priorRows: [DavRow]? = {
            guard let pf = priorFile,
                  let data = try? Data(contentsOf: pf),
                  let doc = try? JSONDecoder().decode(DavDocument.self, from: data) else { return nil }
            return doc.rows.sorted { "\($0.kind):\($0.key)" < "\($1.kind):\($1.key)" }
        }()
        let staleRevisions = fileNames.filter { $0 != ownName && $0.hasPrefix(ownPrefix) }.sorted()

        var mergedRows: [String: DavRow] = [:]
        func absorb(_ row: DavRow) {
            let id = "\(row.kind):\(row.key)"
            if let old = mergedRows[id] {
                if old.time >= row.time { return }
                if row.kind == "h", old.episode == row.episode, old.seconds == row.seconds, abs(old.time - row.time) <= 1 { return }
            }
            mergedRows[id] = row
        }

        if let prior = priorRows {
            for r in prior { absorb(r) }
        }

        for name in fileNames.sorted().prefix(64) {
            if priorRows != nil && (name == ownName || name.hasPrefix(ownPrefix)) { continue }
            guard let fileURL = URL(string: name, relativeTo: rootURL)?.absoluteURL else { continue }
            let (gc, gd) = try await send("GET", fileURL)
            if gc == 429 || gc == 503 { throw fail("读取设备文件", gc) }
            if gc == 200, let doc = try? JSONDecoder().decode(DavDocument.self, from: gd) {
                for r in doc.rows { absorb(r) }
            }
        }

        let nowMs = Int64(Date().timeIntervalSince1970 * 1000)

        for fav in favorites {
            let k = TextFormat.titleKey(fav.name)
            guard !k.isEmpty else { continue }
            let id = "f:\(k)"
            if mergedRows[id] == nil {
                absorb(DavRow(kind: "f", key: k, title: fav.name, episode: "", seconds: 0, time: nowMs, writer: deviceId, deleted: false, source: fav.sourceName, line: ""))
            }
        }
        for del in deletedFavorites where !del.key.isEmpty && !del.title.isEmpty {
            absorb(DavRow(kind: "f", key: del.key, title: del.title, episode: "", seconds: 0, time: del.time, writer: deviceId, deleted: true, source: "", line: ""))
        }
        for rec in history {
            let k = TextFormat.titleKey(rec.title.name)
            guard !k.isEmpty else { continue }
            let ts = Int64(rec.updatedAt.timeIntervalSince1970 * 1000)
            absorb(DavRow(kind: "h", key: k, title: rec.title.name, episode: rec.episodeName, seconds: Int(rec.seconds), time: ts, writer: deviceId, deleted: false, source: rec.title.sourceName, line: rec.lineName))
        }
        if historyClearedAt > 0 {
            absorb(DavRow(kind: "c", key: "history", title: "", episode: "", seconds: 0, time: historyClearedAt, writer: deviceId, deleted: false, source: "", line: ""))
        }

        let allRows = mergedRows.values.sorted { "\($0.kind):\($0.key)" < "\($1.kind):\($1.key)" }
        let outDoc = DavDocument(version: 1, rows: allRows, device: deviceId, published: nowMs)
        let encoded = try JSONEncoder().encode(outDoc)

        let unchanged = (priorRows != nil && staleRevisions.isEmpty && allRows == priorRows && fileNames.contains(ownName))
        if !unchanged {
            let ownURL = URL(string: ownName, relativeTo: rootURL)!.absoluteURL
            var (putCode, _) = try await send("PUT", ownURL, body: encoded, contentType: "application/json")
            if putCode == 409 || putCode == 412 {
                _ = try? await send("DELETE", ownURL)
                (putCode, _) = try await send("PUT", ownURL, body: encoded, contentType: "application/json")
            }
            guard [200, 201, 204].contains(putCode) else { throw fail("写入", putCode) }
            for stale in staleRevisions.prefix(4) {
                if let staleURL = URL(string: stale, relativeTo: rootURL)?.absoluteURL {
                    _ = try? await send("DELETE", staleURL)
                }
            }
        }
        if let pf = priorFile {
            try? encoded.write(to: pf, options: .atomic)
        }
        UserDefaults.standard.removeObject(forKey: "coachpotato_dav_backoff_until")

        // Rebuild visible favorites & history from merged rows (compatible with Desktop & Android)
        let clearTime = allRows.filter { $0.kind == "c" }.map(\.time).max() ?? -1
        let existingFavMap = Dictionary(uniqueKeysWithValues: favorites.map { (TextFormat.titleKey($0.name), $0) })
        let existingHistMap = Dictionary(uniqueKeysWithValues: history.map { (TextFormat.titleKey($0.title.name), $0) })

        let outFavs: [MediaTitle] = allRows
            .filter { $0.kind == "f" && ($0.deleted != true) && !$0.title.isEmpty }
            .sorted { $0.time > $1.time }
            .map { r in
                if let ex = existingFavMap[r.key] { return ex }
                return MediaTitle(key: "sync:\(r.key)", name: r.title, cover: "", note: r.source ?? "", summary: "", sourceName: r.source ?? "")
            }

        let outHist: [WatchRecord] = allRows
            .filter { $0.kind == "h" && ($0.deleted != true) && $0.time > clearTime && !$0.title.isEmpty }
            .sorted { $0.time > $1.time }
            .prefix(100)
            .map { r in
                var baseTitle = existingHistMap[r.key]?.title ?? existingFavMap[r.key] ?? MediaTitle(key: "sync:\(r.key)", name: r.title, cover: "", note: r.source ?? "", summary: "", sourceName: r.source ?? "")
                if let src = r.source, !src.isEmpty {
                    if !baseTitle.sourceName.isEmpty && baseTitle.sourceName != src {
                        baseTitle.sourceApi = ""
                        baseTitle.remoteId = ""
                    }
                    baseTitle.sourceName = src
                }
                if baseTitle.cover.isEmpty, let fc = existingFavMap[r.key]?.cover, !fc.isEmpty {
                    baseTitle.cover = fc
                }
                return WatchRecord(title: baseTitle, episodeName: r.episode, lineName: r.line ?? "", seconds: Double(r.seconds), duration: existingHistMap[r.key]?.duration ?? 0, updatedAt: Date(timeIntervalSince1970: Double(r.time) / 1000.0))
            }

        return (outFavs, outHist)
    }

    // MARK: - Source Rule Import (URL / JSON / Single CMS Endpoint)

    func importSources(rawInput: String, customName: String = "") async throws -> (sources: [VideoSource], skipped: [String]) {
        let trimmed = rawInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw NSError(domain: "Coachpotato", code: -30, userInfo: [NSLocalizedDescriptionKey: "输入为空"])
        }
        if !customName.isEmpty && (trimmed.hasPrefix("https://") || trimmed.hasPrefix("http://")) {
            return ([VideoSource(name: customName, api: trimmed, enabled: true)], [])
        }
        let text: String
        if trimmed.hasPrefix("https://") || trimmed.hasPrefix("http://") {
            guard let url = URL(string: trimmed) else { throw URLError(.badURL) }
            let (fetched, _) = try await fetchText(url: url)
            if fetched.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("{") || fetched.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("[") {
                if let obj = try? JSONSerialization.jsonObject(with: Data(fetched.utf8)) as? [String: Any],
                   obj["list"] != nil && obj["sites"] == nil {
                    // Direct MacCMS API endpoint
                    let name = customName.isEmpty ? (url.host ?? "自定义片源") : customName
                    return ([VideoSource(name: name, api: trimmed, enabled: true)], [])
                }
                text = fetched
            } else {
                let name = customName.isEmpty ? (url.host ?? "自定义片源") : customName
                return ([VideoSource(name: name, api: trimmed, enabled: true)], [])
            }
        } else {
            text = trimmed
        }
        return parseSourcesJSON(text)
    }

    func parseSourcesJSON(_ raw: String) -> (sources: [VideoSource], skipped: [String]) {
        guard let data = raw.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: data) else {
            return ([], ["不是有效的 JSON 配置"])
        }
        var items: [[String: Any]] = []
        if let arr = json as? [[String: Any]] {
            items = arr
        } else if let obj = json as? [String: Any] {
            if let sites = obj["sites"] as? [[String: Any]] { items = sites }
            else if obj["api"] != nil { items = [obj] }
        }
        var out: [VideoSource] = []
        var skipped: [String] = []
        var seen = Set<String>()
        for o in items {
            let name = TextFormat.plain((o["name"] as? String) ?? (o["key"] as? String))
            let api = ((o["api"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let typeVal = (o["type"] as? Int) ?? 1
            if typeVal != 1 && api != VideoSource.ikanbotApi {
                if !name.isEmpty { skipped.append("\(name)：需要其他规则引擎 (type=\(typeVal))") }
                continue
            }
            guard api.hasPrefix("https://") || api.hasPrefix("http://") else {
                if !name.isEmpty { skipped.append("\(name)：接口地址无效") }
                continue
            }
            if seen.insert(api).inserted {
                out.append(VideoSource(name: name.isEmpty ? (URL(string: api)?.host ?? "未命名") : name, api: api, enabled: true))
            }
        }
        return (out, skipped)
    }
}
