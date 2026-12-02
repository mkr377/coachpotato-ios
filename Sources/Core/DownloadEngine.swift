import Foundation
import Network
import CommonCrypto

final class DownloadEngine: ObservableObject {
    static let shared = DownloadEngine()

    @Published private(set) var tasks: [DownloadTaskItem] = []

    private let maxConcurrentTasks = 2
    private let hlsTaskConcurrency = 4
    private let livePrefetchAhead = 12
    private let liveMaxCache = 24
    private let liveConcurrency = 4

    private let ua = "Coachpotato/0.5.6 (Android)"
    private let session: URLSession
    private let stateURL: URL
    let outputDir: URL

    private let lock = NSLock()
    private var activeJobs: [String: Task<Void, Never>] = [:]
    private var hlsSessions: [String: HlsDownloadSession] = [:]
    private var liveSessions: [String: LivePrefetchSession] = [:]
    private var directUrls: [String: URL] = [:]
    private var lastPublishTime: TimeInterval = 0

    // Local 127.0.0.1 HTTP Proxy
    private let proxyQueue = DispatchQueue(label: "coachpotato.proxy", attributes: .concurrent)
    private var listener: NWListener?
    private var proxyPort: UInt16 = 0

    private init() {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 10
        cfg.timeoutIntervalForResource = 25
        cfg.httpMaximumConnectionsPerHost = 12
        self.session = URLSession(configuration: cfg, delegate: PermissiveMediaTLSDelegate.shared, delegateQueue: nil)

        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first!
        self.outputDir = docs.appendingPathComponent("Downloads", isDirectory: true)
        self.stateURL = docs.appendingPathComponent("CoachpotatoData/downloads.json")
        try? FileManager.default.createDirectory(at: outputDir, withIntermediateDirectories: true)
        try? FileManager.default.createDirectory(at: stateURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        loadState()
    }

    // MARK: - Public Queue API

    func find(titleName: String, episodeName: String) -> DownloadTaskItem? {
        let key = taskKey(titleName, episodeName)
        lock.lock(); defer { lock.unlock() }
        return tasks.first { taskKey($0.titleName, $0.episodeName) == key }
    }

    func findById(_ id: String) -> DownloadTaskItem? {
        lock.lock(); defer { lock.unlock() }
        return tasks.first { $0.id == id }
    }

    @discardableResult
    func enqueue(titleName: String, episodeName: String, url: String, cover: String) -> DownloadTaskItem {
        let cleanTitle = TextFormat.plain(titleName)
        let cleanEp = TextFormat.plain(episodeName)
        let key = taskKey(cleanTitle, cleanEp)
        var result: DownloadTaskItem

        lock.lock()
        if let idx = tasks.firstIndex(where: { taskKey($0.titleName, $0.episodeName) == key }) {
            let ex = tasks[idx]
            if ex.status == "queued" || ex.status == "downloading" {
                lock.unlock(); return ex
            }
            if ex.status == "done" && FileManager.default.fileExists(atPath: ex.filePath) {
                lock.unlock(); return ex
            }
            let sameUrl = ex.url == url
            if !sameUrl { deletePartialFiles(for: ex.filePath) }
            var updated = ex
            updated.url = url
            if !cover.isEmpty { updated.cover = cover }
            updated.status = "queued"
            if !sameUrl { updated.progress = 0; updated.doneUnits = 0; updated.totalUnits = 0; updated.bytes = 0 }
            updated.bytesPerSecond = 0
            updated.error = ""
            updated.createdAt = Date()
            tasks[idx] = updated
            result = updated
        } else {
            let ext = isM3u8(url) ? ".ts" : pathExt(url)
            let fileURL = outputDir.appendingPathComponent(TextFormat.safeFileName("\(cleanTitle) - \(cleanEp)") + ext)
            result = DownloadTaskItem(
                id: String(UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(12)),
                titleName: cleanTitle,
                episodeName: cleanEp,
                url: url,
                cover: cover,
                filePath: fileURL.path,
                status: "queued",
                progress: 0,
                doneUnits: 0,
                totalUnits: 0,
                bytes: 0,
                bytesPerSecond: 0,
                error: "",
                createdAt: Date()
            )
            tasks.insert(result, at: 0)
        }
        saveStateLocked()
        lock.unlock()

        publish(force: true)
        scheduleWorkers()
        return result
    }

    func cancel(_ id: String) {
        lock.lock()
        if let idx = tasks.firstIndex(where: { $0.id == id }),
           tasks[idx].status == "queued" || tasks[idx].status == "downloading" {
            tasks[idx].status = "canceled"
            tasks[idx].bytesPerSecond = 0
            tasks[idx].error = "已取消"
            saveStateLocked()
        }
        let job = activeJobs.removeValue(forKey: id)
        lock.unlock()
        job?.cancel()
        publish(force: true)
    }

    func retry(_ id: String) {
        lock.lock()
        if let idx = tasks.firstIndex(where: { $0.id == id }),
           tasks[idx].status != "queued" && tasks[idx].status != "downloading" {
            let fp = tasks[idx].filePath
            let hasPartial = FileManager.default.fileExists(atPath: fp + ".part") ||
                FileManager.default.fileExists(atPath: fp + ".segs")
            tasks[idx].status = "queued"
            if !hasPartial { tasks[idx].progress = 0; tasks[idx].doneUnits = 0; tasks[idx].totalUnits = 0; tasks[idx].bytes = 0 }
            tasks[idx].bytesPerSecond = 0
            tasks[idx].error = ""
            saveStateLocked()
        }
        lock.unlock()
        publish(force: true)
        scheduleWorkers()
    }

    func remove(_ id: String, deleteFile: Bool = true) {
        lock.lock()
        var path = ""
        if let idx = tasks.firstIndex(where: { $0.id == id }) {
            path = tasks[idx].filePath
            tasks.remove(at: idx)
            saveStateLocked()
        }
        let job = activeJobs.removeValue(forKey: id)
        hlsSessions.removeValue(forKey: id)
        lock.unlock()
        job?.cancel()
        if deleteFile && !path.isEmpty {
            try? FileManager.default.removeItem(atPath: path)
            deletePartialFiles(for: path)
        }
        publish(force: true)
    }

    // MARK: - Live Stream URLs (Offline / Live Download / Online Multi-Thread Accelerator)

    func streamURL(for taskId: String) -> URL? {
        guard let t = findById(taskId) else { return nil }
        if t.status == "done" && FileManager.default.fileExists(atPath: t.filePath) {
            return URL(fileURLWithPath: t.filePath)
        }
        guard t.status == "downloading" || t.status == "queued" else { return nil }
        let port = ensureProxyStarted()
        guard port > 0 else { return nil }
        if isM3u8(t.url) {
            return URL(string: "http://127.0.0.1:\(port)/hls/\(t.id)/index.m3u8")
        }
        return URL(string: t.url)
    }

    struct LiveStreamHandle {
        let url: URL
        let close: () -> Void
    }

    func openLiveStream(mediaUrl: String) -> LiveStreamHandle? {
        guard let original = URL(string: mediaUrl) else { return nil }
        // Reuse completed or active download task if same URL
        lock.lock()
        let existing = tasks.first { $0.url == mediaUrl }
        lock.unlock()
        if let ex = existing {
            if ex.status == "done" && FileManager.default.fileExists(atPath: ex.filePath) {
                return LiveStreamHandle(url: URL(fileURLWithPath: ex.filePath), close: {})
            }
            if ex.status == "downloading", let live = streamURL(for: ex.id) {
                return LiveStreamHandle(url: live, close: {})
            }
        }
        guard original.host != "127.0.0.1", original.host != "localhost", !original.isFileURL else {
            return LiveStreamHandle(url: original, close: {})
        }
        let port = ensureProxyStarted()
        guard port > 0 else {
            return LiveStreamHandle(url: original, close: {})
        }
        let sid = String(UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(10))
        if !isM3u8(mediaUrl) {
            let ext = pathExt(mediaUrl)
            guard let localDirect = URL(string: "http://127.0.0.1:\(port)/direct/\(sid)/video\(ext)") else {
                return LiveStreamHandle(url: original, close: {})
            }
            lock.lock(); directUrls[sid] = original; lock.unlock()
            return LiveStreamHandle(url: localDirect, close: { [weak self] in
                self?.lock.lock()
                self?.directUrls.removeValue(forKey: sid)
                self?.lock.unlock()
            })
        }
        guard let localURL = URL(string: "http://127.0.0.1:\(port)/live/\(sid)/index.m3u8") else {
            return LiveStreamHandle(url: original, close: {})
        }
        let liveSession = LivePrefetchSession(engine: self, sid: sid, sourceURL: original)
        lock.lock(); liveSessions[sid] = liveSession; lock.unlock()
        liveSession.startResolve()
        return LiveStreamHandle(url: localURL, close: { [weak self] in
            liveSession.close()
            self?.lock.lock()
            self?.liveSessions.removeValue(forKey: sid)
            self?.lock.unlock()
        })
    }

    // MARK: - Workers

    private func scheduleWorkers() {
        lock.lock()
        while activeJobs.count < maxConcurrentTasks,
              let idx = tasks.lastIndex(where: { $0.status == "queued" }) {
            tasks[idx].status = "downloading"
            tasks[idx].error = ""
            let item = tasks[idx]
            saveStateLocked()
            let job = Task.detached(priority: .utility) { [weak self] in
                guard let self else { return }
                await self.runTask(item)
            }
            activeJobs[item.id] = job
        }
        lock.unlock()
        publish(force: true)
    }

    private func runTask(_ item: DownloadTaskItem) async {
        let partPath = item.filePath + ".part"
        do {
            if isM3u8(item.url) {
                try await downloadHls(item: item, partPath: partPath)
            } else {
                try await downloadDirect(item: item, partPath: partPath)
            }
            try Task.checkCancellation()
            let fm = FileManager.default
            if fm.fileExists(atPath: item.filePath) { try fm.removeItem(atPath: item.filePath) }
            try fm.moveItem(atPath: partPath, toPath: item.filePath)
            lock.lock(); let hs = hlsSessions[item.id]; lock.unlock()
            hs?.cleanupSegDir()
            let attrs = try? fm.attributesOfItem(atPath: item.filePath)
            let size = (attrs?[.size] as? NSNumber)?.int64Value ?? 0
            updateTask(item.id, save: true, force: true) { t in
                t.status = "done"; t.progress = 100; t.bytes = size; t.bytesPerSecond = 0; t.error = ""
            }
        } catch is CancellationError {
            updateTask(item.id, save: true, force: true) { t in
                if t.status == "downloading" { t.status = "canceled"; t.bytesPerSecond = 0; t.error = "已取消" }
            }
        } catch {
            updateTask(item.id, save: true, force: true) { t in
                if t.status == "downloading" { t.status = "failed"; t.bytesPerSecond = 0; t.error = error.localizedDescription }
            }
        }
        lock.lock()
        activeJobs.removeValue(forKey: item.id)
        lock.unlock()
        scheduleWorkers()
    }

    // MARK: - Direct Download (with Single-Stream Range Resume)

    private func downloadDirect(item: DownloadTaskItem, partPath: String) async throws {
        guard let url = URL(string: item.url) else { throw URLError(.badURL) }
        let fm = FileManager.default
        let existing: Int64 = fm.fileExists(atPath: partPath)
            ? ((try? fm.attributesOfItem(atPath: partPath)[.size] as? NSNumber)?.int64Value ?? 0) : 0
        var req = URLRequest(url: url)
        req.setValue(ua, forHTTPHeaderField: "User-Agent")
        if existing > 0 { req.setValue("bytes=\(existing)-", forHTTPHeaderField: "Range") }
        let (bytesStream, resp) = try await session.bytes(for: req)
        let http = resp as? HTTPURLResponse
        let code = http?.statusCode ?? 200
        guard (200...299).contains(code) else { throw URLError(.badServerResponse) }
        let append = existing > 0 && code == 206
        var total = resp.expectedContentLength
        if append && total > 0 { total += existing }
        if !append || !fm.fileExists(atPath: partPath) { fm.createFile(atPath: partPath, contents: nil) }
        let handle = try FileHandle(forWritingTo: URL(fileURLWithPath: partPath))
        defer { try? handle.close() }
        if append { try handle.seekToEnd() }
        var readTotal: Int64 = append ? existing : 0
        let meter = SpeedMeter()
        var buffer = Data()
        buffer.reserveCapacity(64 * 1024)

        for try await byte in bytesStream {
            try Task.checkCancellation()
            buffer.append(byte)
            if buffer.count >= 64 * 1024 {
                handle.write(buffer)
                let n = Int64(buffer.count)
                readTotal += n
                meter.add(n)
                buffer.removeAll(keepingCapacity: true)
                let pct = total > 0 ? min(99.9, Double(readTotal) * 100.0 / Double(total)) : 0
                updateTask(item.id, save: false, force: false) { t in
                    t.bytes = readTotal; t.progress = pct; t.bytesPerSecond = meter.rate()
                }
            }
        }
        if !buffer.isEmpty {
            handle.write(buffer)
            readTotal += Int64(buffer.count)
        }
        updateTask(item.id, save: true, force: false) { t in
            t.bytes = readTotal
            t.progress = total > 0 ? min(99.9, Double(readTotal) * 100.0 / Double(total)) : 99.9
            t.bytesPerSecond = 0
        }
    }

    // MARK: - HLS Models & Resolver

    struct HlsSegment {
        let url: URL
        let keyURL: URL?
        let iv: Data?
        let seq: Int64
        let duration: Double
    }

    struct HlsPlan {
        let initURL: URL?
        let segments: [HlsSegment]
    }

    func resolveHls(url: URL) async throws -> HlsPlan {
        var cur = url
        var seen = Set<String>()
        for _ in 0..<5 {
            guard seen.insert(cur.absoluteString).inserted else { break }
            let (text, finalURL) = try await fetchText(url: cur)
            cur = finalURL
            let clean = text.trimmingCharacters(in: CharacterSet(charactersIn: "\u{FEFF} \r\n\t"))
            guard clean.hasPrefix("#EXTM3U") else {
                throw NSError(domain: "Coachpotato", code: -20, userInfo: [NSLocalizedDescriptionKey: "无效 M3U8 清单"])
            }
            var variant: URL?
            var initURL: URL?
            var keyURL: URL?
            var iv: Data?
            var seq: Int64 = 0
            var dur: Double = 4.0
            var nextIsVariant = false
            var segments: [HlsSegment] = []

            for raw in clean.components(separatedBy: .newlines) {
                let line = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                if line.isEmpty { continue }
                if line.hasPrefix("#EXT-X-MEDIA-SEQUENCE:") {
                    seq = Int64(line.dropFirst("#EXT-X-MEDIA-SEQUENCE:".count).trimmingCharacters(in: .whitespaces)) ?? seq
                } else if line.hasPrefix("#EXTINF:") {
                    let dp = line.dropFirst("#EXTINF:".count).split(separator: ",").first ?? ""
                    if let d = Double(dp.trimmingCharacters(in: .whitespaces)), d > 0 { dur = d }
                } else if line.hasPrefix("#EXT-X-STREAM-INF:") {
                    nextIsVariant = true
                } else if line.hasPrefix("#EXT-X-MAP:") {
                    if let u = extractQuotedURI(line) { initURL = URL(string: u, relativeTo: cur)?.absoluteURL }
                } else if line.hasPrefix("#EXT-X-KEY:") {
                    if line.uppercased().contains("METHOD=NONE") { keyURL = nil; iv = nil }
                    else if line.uppercased().contains("METHOD=AES-128") {
                        if let u = extractQuotedURI(line) { keyURL = URL(string: u, relativeTo: cur)?.absoluteURL }
                        iv = extractHexIV(line)
                    }
                } else if !line.hasPrefix("#") {
                    guard let target = URL(string: line, relativeTo: cur)?.absoluteURL else { continue }
                    if nextIsVariant {
                        if variant == nil { variant = target }
                        nextIsVariant = false
                    } else {
                        segments.append(HlsSegment(url: target, keyURL: keyURL, iv: iv, seq: seq, duration: dur))
                        seq += 1
                        dur = 4.0
                    }
                }
            }
            if let v = variant, segments.isEmpty { cur = v; continue }
            return HlsPlan(initURL: initURL, segments: segments)
        }
        throw NSError(domain: "Coachpotato", code: -21, userInfo: [NSLocalizedDescriptionKey: "M3U8 嵌套过深"])
    }

    func fetchText(url: URL) async throws -> (String, URL) {
        var req = URLRequest(url: url)
        req.setValue(ua, forHTTPHeaderField: "User-Agent")
        let (data, resp) = try await session.data(for: req)
        if let http = resp as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
            throw NSError(domain: "HTTP", code: http.statusCode, userInfo: [NSLocalizedDescriptionKey: "HTTP \(http.statusCode)"])
        }
        return (String(data: data, encoding: .utf8) ?? "", resp.url ?? url)
    }

    func fetchBytes(url: URL) async throws -> Data {
        var req = URLRequest(url: url)
        req.setValue(ua, forHTTPHeaderField: "User-Agent")
        let (data, resp) = try await session.data(for: req)
        if let http = resp as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
            throw NSError(domain: "HTTP", code: http.statusCode, userInfo: [NSLocalizedDescriptionKey: "HTTP \(http.statusCode)"])
        }
        return data
    }

    func fetchSegmentData(_ seg: HlsSegment, keyCache: KeyCache) async throws -> Data {
        var lastErr: Error?
        for attempt in 0..<4 {
            try Task.checkCancellation()
            do {
                var data = try await fetchBytes(url: seg.url)
                if let kURL = seg.keyURL {
                    let keyData: Data
                    if let cached = keyCache.get(kURL.absoluteString) {
                        keyData = cached
                    } else {
                        keyData = try await fetchBytes(url: kURL)
                        keyCache.set(kURL.absoluteString, keyData)
                    }
                    if keyData.count == 16 {
                        let iv = seg.iv ?? sequenceIV(seg.seq)
                        data = try decryptAES128(cipher: data, key: keyData, iv: iv)
                    }
                }
                return data
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                lastErr = error
                if attempt < 3 {
                    let code = (error as NSError).code
                    let ms: UInt64 = (code == 429 || code == 503) ? (800 << attempt) : UInt64(300 * (attempt + 1))
                    try await Task.sleep(nanoseconds: ms * 1_000_000)
                }
            }
        }
        throw lastErr ?? URLError(.cannotLoadFromNetwork)
    }

    // MARK: - HLS Segment-Cached Download + Priority Queue

    final class KeyCache {
        private let l = NSLock()
        private var map: [String: Data] = [:]
        func get(_ k: String) -> Data? { l.lock(); defer { l.unlock() }; return map[k] }
        func set(_ k: String, _ v: Data) { l.lock(); map[k] = v; l.unlock() }
    }

    final class HlsDownloadSession {
        let taskId: String
        let segDir: URL
        let plan: HlsPlan
        let keyCache = KeyCache()
        let speed = SpeedMeter()
        private weak var engine: DownloadEngine?
        private let l = NSLock()
        private var doneFlags: [Bool]
        private var priorityQueue: [Int] = []
        private var inFlight: [Int: Task<Data, Error>] = [:]
        var doneCount = 0
        var totalBytes: Int64 = 0
        private var mergedPath: String?
        private var initLength: Int64 = 0
        private var segOffsets: [Int64] = []
        private var segLengths: [Int] = []

        init(engine: DownloadEngine, taskId: String, segDir: URL, plan: HlsPlan) {
            self.engine = engine
            self.taskId = taskId
            self.segDir = segDir
            self.plan = plan
            self.doneFlags = Array(repeating: false, count: plan.segments.count)
        }

        func segURL(_ idx: Int) -> URL { segDir.appendingPathComponent(String(format: "seg_%06d.ts", idx)) }
        func initURL() -> URL { segDir.appendingPathComponent("init.mp4") }

        func scanExisting() -> (Int, Int64) {
            let fm = FileManager.default
            var d = 0
            var b: Int64 = 0
            for i in 0..<plan.segments.count {
                let p = segURL(i).path
                if fm.fileExists(atPath: p),
                   let len = (try? fm.attributesOfItem(atPath: p)[.size] as? NSNumber)?.int64Value, len > 0 {
                    doneFlags[i] = true
                    d += 1
                    b += len
                }
            }
            doneCount = d
            totalBytes = b
            return (d, b)
        }

        func buildPlaylist() -> String {
            var maxDur = 4.0
            for s in plan.segments where s.duration > maxDur { maxDur = s.duration }
            var out = "#EXTM3U\n"
            out += plan.initURL != nil ? "#EXT-X-VERSION:7\n" : "#EXT-X-VERSION:3\n"
            out += "#EXT-X-TARGETDURATION:\(max(1, Int(ceil(maxDur))))\n"
            out += "#EXT-X-MEDIA-SEQUENCE:0\n#EXT-X-PLAYLIST-TYPE:VOD\n"
            if plan.initURL != nil { out += "#EXT-X-MAP:URI=\"/hls/\(taskId)/init.mp4\"\n" }
            for (i, s) in plan.segments.enumerated() {
                out += String(format: "#EXTINF:%.3f,\n/hls/%@/seg/%d.ts\n", s.duration > 0 ? s.duration : 4.0, taskId, i)
            }
            out += "#EXT-X-ENDLIST\n"
            return out
        }

        func nextBackgroundIndex(cursor: inout Int) -> Int? {
            l.lock(); defer { l.unlock() }
            while !priorityQueue.isEmpty {
                let p = priorityQueue.removeFirst()
                if p >= 0 && p < doneFlags.count && !doneFlags[p] && inFlight[p] == nil { return p }
            }
            while cursor < doneFlags.count {
                let c = cursor; cursor += 1
                if !doneFlags[c] && inFlight[c] == nil { return c }
            }
            return nil
        }

        func isDone(_ idx: Int) -> Bool { l.lock(); defer { l.unlock() }; return doneFlags[idx] }

        func getInit() async throws -> Data? {
            guard let u = plan.initURL, let eng = engine else { return nil }
            let local = initURL()
            if FileManager.default.fileExists(atPath: local.path) { return try Data(contentsOf: local) }
            if let mp = mergedPath, initLength > 0 { return try DownloadEngine.readSlice(path: mp, offset: 0, length: Int(initLength)) }
            let data = try await eng.fetchBytes(url: u)
            try? FileManager.default.createDirectory(at: segDir, withIntermediateDirectories: true)
            try data.write(to: local, options: .atomic)
            return data
        }

        func getOrFetch(_ idx: Int, prioritizeAhead: Bool) async throws -> Data {
            guard idx >= 0 && idx < plan.segments.count, let eng = engine else { throw URLError(.fileDoesNotExist) }
            l.lock()
            if prioritizeAhead {
                for ahead in 1...4 where idx + ahead < doneFlags.count && !doneFlags[idx + ahead] {
                    priorityQueue.append(idx + ahead)
                }
            }
            if let mp = mergedPath, idx < segOffsets.count, FileManager.default.fileExists(atPath: mp) {
                let off = segOffsets[idx]; let len = segLengths[idx]
                l.unlock()
                return try DownloadEngine.readSlice(path: mp, offset: off, length: len)
            }
            if doneFlags[idx], FileManager.default.fileExists(atPath: segURL(idx).path) {
                l.unlock()
                return try Data(contentsOf: segURL(idx))
            }
            if let existing = inFlight[idx] {
                l.unlock()
                return try await existing.value
            }
            let seg = plan.segments[idx]
            let task = Task.detached(priority: .utility) { [weak self] () throws -> Data in
                defer {
                    self?.l.lock()
                    self?.inFlight.removeValue(forKey: idx)
                    self?.l.unlock()
                }
                let data = try await eng.fetchSegmentData(seg, keyCache: self?.keyCache ?? KeyCache())
                if let self {
                    try? FileManager.default.createDirectory(at: self.segDir, withIntermediateDirectories: true)
                    try data.write(to: self.segURL(idx), options: .atomic)
                    self.l.lock()
                    if !self.doneFlags[idx] {
                        self.doneFlags[idx] = true
                        self.doneCount += 1
                        self.totalBytes += Int64(data.count)
                        self.speed.add(Int64(data.count))
                    }
                    self.l.unlock()
                }
                return data
            }
            inFlight[idx] = task
            l.unlock()
            return try await task.value
        }

        func markMerged(path: String, initLen: Int64, offsets: [Int64], lengths: [Int]) {
            l.lock()
            mergedPath = path; initLength = initLen; segOffsets = offsets; segLengths = lengths
            l.unlock()
        }

        func cleanupSegDir() { try? FileManager.default.removeItem(at: segDir) }
    }

    private func downloadHls(item: DownloadTaskItem, partPath: String) async throws {
        guard let url = URL(string: item.url) else { throw URLError(.badURL) }
        let plan = try await resolveHls(url: url)
        guard !plan.segments.isEmpty else {
            throw NSError(domain: "Coachpotato", code: -22, userInfo: [NSLocalizedDescriptionKey: "清单没有分片"])
        }
        let segDir = URL(fileURLWithPath: item.filePath + ".segs", isDirectory: true)
        try? FileManager.default.createDirectory(at: segDir, withIntermediateDirectories: true)
        let hs = HlsDownloadSession(engine: self, taskId: item.id, segDir: segDir, plan: plan)
        lock.lock()
        let matchingLive = liveSessions.values.first { $0.matchesURL(url) }
        lock.unlock()
        if let liveCached = matchingLive?.exportCachedSegments() {
            for (idx, segData) in liveCached where idx >= 0 && idx < plan.segments.count {
                let target = hs.segURL(idx)
                if !FileManager.default.fileExists(atPath: target.path) {
                    try? segData.write(to: target, options: .atomic)
                }
            }
        }
        let (exDone, exBytes) = hs.scanExisting()
        lock.lock(); hlsSessions[item.id] = hs; lock.unlock()

        let total = plan.segments.count
        updateTask(item.id, save: true, force: true) { t in
            t.doneUnits = exDone; t.totalUnits = total; t.bytes = exBytes
            t.progress = min(99.5, Double(exDone) * 100.0 / Double(total))
        }
        if plan.initURL != nil { _ = try await hs.getInit() }

        final class CursorBox: @unchecked Sendable {
            let l = NSLock()
            var bgCursor = 0
            var lastSaved: Int
            init(saved: Int) { self.lastSaved = saved }
            func next(hs: HlsDownloadSession) -> Int? {
                l.lock(); defer { l.unlock() }
                return hs.nextBackgroundIndex(cursor: &bgCursor)
            }
            func shouldSave(done: Int) -> Bool {
                l.lock(); defer { l.unlock() }
                if done - lastSaved >= 16 { lastSaved = done; return true }
                return false
            }
        }
        let cursorBox = CursorBox(saved: exDone)

        try await withThrowingTaskGroup(of: Void.self) { group in
            for _ in 0..<hlsTaskConcurrency {
                group.addTask { [weak self] in
                    while !Task.isCancelled {
                        guard let idx = cursorBox.next(hs: hs) else { break }
                        _ = try await hs.getOrFetch(idx, prioritizeAhead: false)
                        let d = hs.doneCount
                        let b = hs.totalBytes
                        let saveNow = cursorBox.shouldSave(done: d)
                        let forceUI = d <= 5 || d == total
                        self?.updateTask(item.id, save: saveNow, force: forceUI) { t in
                            t.doneUnits = d; t.totalUnits = total; t.bytes = b
                            t.progress = min(99.5, Double(d) * 100.0 / Double(total))
                            t.bytesPerSecond = hs.speed.rate()
                        }
                    }
                }
            }
            try await group.waitForAll()
        }

        for i in 0..<total where !hs.isDone(i) {
            _ = try await hs.getOrFetch(i, prioritizeAhead: false)
        }

        // Merge into partPath
        FileManager.default.createFile(atPath: partPath, contents: nil)
        let handle = try FileHandle(forWritingTo: URL(fileURLWithPath: partPath))
        defer { try? handle.close() }
        var offsets = Array(repeating: Int64(0), count: total)
        var lengths = Array(repeating: 0, count: total)
        var cursor: Int64 = 0
        var initLen: Int64 = 0
        if plan.initURL != nil, FileManager.default.fileExists(atPath: hs.initURL().path) {
            let initData = try Data(contentsOf: hs.initURL())
            handle.write(initData)
            initLen = Int64(initData.count)
            cursor += initLen
        }
        for i in 0..<total {
            let data = try Data(contentsOf: hs.segURL(i))
            offsets[i] = cursor
            lengths[i] = data.count
            handle.write(data)
            cursor += Int64(data.count)
        }
        hs.markMerged(path: item.filePath, initLen: initLen, offsets: offsets, lengths: lengths)
    }

    // MARK: - In-Memory Multi-Threaded Online Playback Prefetch Session

    final class LivePrefetchSession {
        let sid: String
        private weak var engine: DownloadEngine?
        private let sourceURL: URL
        private let keyCache = KeyCache()
        private let l = NSLock()
        private var cache: [Int: Data] = [:]
        private var inFlight: [Int: Task<Data, Error>] = [:]
        private var resolveTask: Task<HlsPlan, Error>?
        private var initData: Data?
        private var playCursor = 0
        private var closed = false

        init(engine: DownloadEngine, sid: String, sourceURL: URL) {
            self.engine = engine; self.sid = sid; self.sourceURL = sourceURL
        }

        func matchesURL(_ u: URL) -> Bool { sourceURL == u }

        func exportCachedSegments() -> [Int: Data] {
            l.lock(); defer { l.unlock() }
            return cache
        }

        func startResolve() {
            guard let eng = engine else { return }
            let src = sourceURL
            let task = Task.detached(priority: .utility) { [weak self] () throws -> HlsPlan in
                let plan = try await eng.resolveHls(url: src)
                self?.triggerPrefetch(from: 0, plan: plan)
                return plan
            }
            l.lock(); resolveTask = task; l.unlock()
        }

        func buildPlaylist() async throws -> String {
            let plan = try await awaitPlan()
            var maxDur = 4.0
            for s in plan.segments where s.duration > maxDur { maxDur = s.duration }
            var out = "#EXTM3U\n"
            out += plan.initURL != nil ? "#EXT-X-VERSION:7\n" : "#EXT-X-VERSION:3\n"
            out += "#EXT-X-TARGETDURATION:\(max(1, Int(ceil(maxDur))))\n"
            out += "#EXT-X-MEDIA-SEQUENCE:0\n#EXT-X-PLAYLIST-TYPE:VOD\n"
            if plan.initURL != nil { out += "#EXT-X-MAP:URI=\"/live/\(sid)/init.mp4\"\n" }
            for (i, s) in plan.segments.enumerated() {
                out += String(format: "#EXTINF:%.3f,\n/live/%@/seg/%d.ts\n", s.duration > 0 ? s.duration : 4.0, sid, i)
            }
            out += "#EXT-X-ENDLIST\n"
            return out
        }

        func getInit() async throws -> Data? {
            let plan = try await awaitPlan()
            guard let u = plan.initURL, let eng = engine else { return nil }
            l.lock(); let cached = initData; l.unlock()
            if let cached { return cached }
            let d = try await eng.fetchBytes(url: u)
            l.lock(); initData = d; l.unlock()
            return d
        }

        func getSegment(_ idx: Int) async throws -> Data {
            let plan = try await awaitPlan()
            guard idx >= 0 && idx < plan.segments.count else { throw URLError(.fileDoesNotExist) }
            l.lock()
            playCursor = idx
            if let hit = cache[idx] {
                l.unlock()
                triggerPrefetch(from: idx + 1, plan: plan)
                return hit
            }
            l.unlock()
            triggerPrefetch(from: idx + 1, plan: plan)
            return try await fetchOrJoin(idx: idx, seg: plan.segments[idx])
        }

        private func awaitPlan() async throws -> HlsPlan {
            l.lock(); let t = resolveTask; let isClosed = closed; l.unlock()
            if isClosed { throw CancellationError() }
            guard let t else { throw URLError(.cancelled) }
            return try await t.value
        }

        private func triggerPrefetch(from startIdx: Int, plan: HlsPlan) {
            guard let eng = engine else { return }
            let end = min(plan.segments.count, startIdx + eng.livePrefetchAhead)
            l.lock()
            guard !closed else { l.unlock(); return }
            let activeCount = inFlight.count
            var slots = max(0, eng.liveConcurrency - activeCount)
            var toStart: [(Int, HlsSegment)] = []
            for i in startIdx..<end where slots > 0 {
                if cache[i] == nil && inFlight[i] == nil {
                    toStart.append((i, plan.segments[i]))
                    slots -= 1
                }
            }
            l.unlock()
            for (idx, seg) in toStart {
                Task.detached(priority: .utility) { [weak self] in _ = try? await self?.fetchOrJoin(idx: idx, seg: seg) }
            }
        }

        private func fetchOrJoin(idx: Int, seg: HlsSegment) async throws -> Data {
            guard let eng = engine else { throw CancellationError() }
            l.lock()
            if closed { l.unlock(); throw CancellationError() }
            if let hit = cache[idx] { l.unlock(); return hit }
            if let existing = inFlight[idx] { l.unlock(); return try await existing.value }
            let task = Task.detached(priority: .utility) { [weak self] () throws -> Data in
                defer {
                    self?.l.lock()
                    self?.inFlight.removeValue(forKey: idx)
                    self?.l.unlock()
                }
                let data = try await eng.fetchSegmentData(seg, keyCache: self?.keyCache ?? KeyCache())
                if let self {
                    self.l.lock()
                    if !self.closed {
                        self.cache[idx] = data
                        self.evictLocked(maxKeep: eng.liveMaxCache, ahead: eng.livePrefetchAhead)
                    }
                    self.l.unlock()
                }
                return data
            }
            inFlight[idx] = task
            l.unlock()
            return try await task.value
        }

        private func evictLocked(maxKeep: Int, ahead: Int) {
            guard cache.count > maxKeep else { return }
            let cur = playCursor
            let sorted = cache.keys.sorted { a, b in
                score(a, cur: cur, ahead: ahead) > score(b, cur: cur, ahead: ahead)
            }
            for k in sorted.prefix(cache.count - maxKeep) { cache.removeValue(forKey: k) }
        }

        private func score(_ idx: Int, cur: Int, ahead: Int) -> Int {
            if idx < cur - 3 { return 10000 + (cur - idx) }
            if idx > cur + ahead { return 5000 + (idx - cur) }
            return abs(idx - cur)
        }

        func close() {
            l.lock()
            closed = true
            resolveTask?.cancel()
            for (_, t) in inFlight { t.cancel() }
            inFlight.removeAll()
            cache.removeAll()
            l.unlock()
        }
    }

    // MARK: - Local 127.0.0.1 HTTP Proxy (Network.framework)

    private func ensureProxyStarted() -> UInt16 {
        lock.lock()
        if proxyPort > 0 { let p = proxyPort; lock.unlock(); return p }
        lock.unlock()

        let params = NWParameters.tcp
        params.requiredLocalEndpoint = NWEndpoint.hostPort(host: .ipv4(.loopback), port: .any)
        guard let listener = try? NWListener(using: params) else { return 0 }
        let ready = DispatchSemaphore(value: 0)
        listener.stateUpdateHandler = { [weak self] state in
            if case .ready = state {
                if let port = listener.port?.rawValue {
                    self?.lock.lock(); self?.proxyPort = port; self?.lock.unlock()
                }
                ready.signal()
            } else if case .failed = state {
                ready.signal()
            }
        }
        listener.newConnectionHandler = { [weak self] conn in
            self?.handleProxyConnection(conn)
        }
        listener.start(queue: proxyQueue)
        _ = ready.wait(timeout: .now() + 2.0)
        lock.lock()
        self.listener = listener
        let p = self.proxyPort
        lock.unlock()
        return p
    }

    private func handleProxyConnection(_ conn: NWConnection) {
        conn.start(queue: proxyQueue)
        conn.receive(minimumIncompleteLength: 1, maximumLength: 8192) { [weak self] data, _, _, _ in
            guard let self, let data, let text = String(data: data, encoding: .utf8),
                  let firstLine = text.components(separatedBy: "\r\n").first else {
                conn.cancel(); return
            }
            let parts = firstLine.split(separator: " ")
            guard parts.count >= 2 else { conn.cancel(); return }
            let method = String(parts[0]).uppercased()
            let path = String(parts[1]).components(separatedBy: "?").first ?? ""

            var rangeHeader: String?
            for hdr in text.components(separatedBy: "\r\n").dropFirst() {
                if hdr.lowercased().hasPrefix("range:") {
                    rangeHeader = String(hdr.dropFirst(6)).trimmingCharacters(in: .whitespaces)
                    break
                }
            }

            Task {
                await self.routeProxyRequest(conn: conn, method: method, path: path, rangeHeader: rangeHeader)
            }
        }
    }

    private func routeProxyRequest(conn: NWConnection, method: String, path: String, rangeHeader: String? = nil) async {
        let segs = path.split(separator: "/").map(String.init)
        guard segs.count >= 3 else { sendHTTP(conn, code: 404, type: "text/plain", body: Data()); return }

        do {
            if segs[0] == "direct" {
                lock.lock(); let remote = directUrls[segs[1]]; lock.unlock()
                guard let remote else { sendHTTP(conn, code: 404, type: "text/plain", body: Data()); return }
                await streamDirectProxy(conn: conn, method: method, remote: remote, rangeHeader: rangeHeader)
                return
            }
            if segs[0] == "live" {
                lock.lock(); let ls = liveSessions[segs[1]]; lock.unlock()
                guard let ls else { sendHTTP(conn, code: 404, type: "text/plain", body: Data()); return }
                if segs[2] == "index.m3u8" {
                    let body = Data((try await ls.buildPlaylist()).utf8)
                    sendHTTP(conn, code: 200, type: "application/vnd.apple.mpegurl", body: method == "HEAD" ? Data() : body, lenOverride: body.count)
                } else if segs[2] == "init.mp4", let d = try await ls.getInit() {
                    sendHTTP(conn, code: 200, type: "video/mp4", body: method == "HEAD" ? Data() : d, lenOverride: d.count)
                } else if segs.count == 4, segs[2] == "seg", segs[3].hasSuffix(".ts"),
                          let idx = Int(segs[3].dropLast(3)) {
                    let d = try await ls.getSegment(idx)
                    sendHTTP(conn, code: 200, type: "video/mp2t", body: method == "HEAD" ? Data() : d, lenOverride: d.count)
                } else {
                    sendHTTP(conn, code: 404, type: "text/plain", body: Data())
                }
            } else if segs[0] == "hls" {
                let taskId = segs[1]
                var hs: HlsDownloadSession?
                for _ in 0..<120 {
                    lock.lock(); hs = hlsSessions[taskId]; lock.unlock()
                    if hs != nil { break }
                    try? await Task.sleep(nanoseconds: 50_000_000)
                }
                guard let hs else { sendHTTP(conn, code: 404, type: "text/plain", body: Data()); return }
                if segs[2] == "index.m3u8" {
                    let body = Data(hs.buildPlaylist().utf8)
                    sendHTTP(conn, code: 200, type: "application/vnd.apple.mpegurl", body: method == "HEAD" ? Data() : body, lenOverride: body.count)
                } else if segs[2] == "init.mp4", let d = try await hs.getInit() {
                    sendHTTP(conn, code: 200, type: "video/mp4", body: method == "HEAD" ? Data() : d, lenOverride: d.count)
                } else if segs.count == 4, segs[2] == "seg", segs[3].hasSuffix(".ts"),
                          let idx = Int(segs[3].dropLast(3)) {
                    let d = try await hs.getOrFetch(idx, prioritizeAhead: true)
                    sendHTTP(conn, code: 200, type: "video/mp2t", body: method == "HEAD" ? Data() : d, lenOverride: d.count)
                } else {
                    sendHTTP(conn, code: 404, type: "text/plain", body: Data())
                }
            } else {
                sendHTTP(conn, code: 404, type: "text/plain", body: Data())
            }
        } catch {
            sendHTTP(conn, code: 500, type: "text/plain", body: Data())
        }
    }

    private func streamDirectProxy(conn: NWConnection, method: String, remote: URL, rangeHeader: String?) async {
        var req = URLRequest(url: remote)
        req.httpMethod = method == "HEAD" ? "HEAD" : "GET"
        req.setValue(ua, forHTTPHeaderField: "User-Agent")
        if let r = rangeHeader, !r.isEmpty {
            req.setValue(r, forHTTPHeaderField: "Range")
        }
        do {
            let (bytes, resp) = try await session.bytes(for: req)
            let http = resp as? HTTPURLResponse
            let code = http?.statusCode ?? 200
            let reason = code == 206 ? "Partial Content" : (code == 200 ? "OK" : "Error")
            let ct = http?.value(forHTTPHeaderField: "Content-Type") ?? "video/mp4"
            var hdr = "HTTP/1.1 \(code) \(reason)\r\nContent-Type: \(ct)\r\nAccept-Ranges: bytes\r\nConnection: close\r\n"
            if let cl = http?.value(forHTTPHeaderField: "Content-Length") { hdr += "Content-Length: \(cl)\r\n" }
            if let cr = http?.value(forHTTPHeaderField: "Content-Range") { hdr += "Content-Range: \(cr)\r\n" }
            hdr += "\r\n"
            conn.send(content: Data(hdr.utf8), completion: .contentProcessed { _ in })
            if method == "HEAD" {
                conn.cancel()
                return
            }
            var chunk = Data()
            chunk.reserveCapacity(65536)
            for try await b in bytes {
                chunk.append(b)
                if chunk.count >= 65536 {
                    let out = chunk
                    chunk.removeAll(keepingCapacity: true)
                    let failed = await withCheckedContinuation { (cont: CheckedContinuation<Bool, Never>) in
                        conn.send(content: out, completion: .contentProcessed { err in
                            cont.resume(returning: err != nil)
                        })
                    }
                    if failed { break }
                }
            }
            if !chunk.isEmpty {
                conn.send(content: chunk, completion: .contentProcessed { _ in conn.cancel() })
            } else {
                conn.cancel()
            }
        } catch {
            sendHTTP(conn, code: 502, type: "text/plain", body: Data())
        }
    }

    private func sendHTTP(_ conn: NWConnection, code: Int, type: String, body: Data, lenOverride: Int? = nil) {
        let reason = code == 200 ? "OK" : (code == 404 ? "Not Found" : "Error")
        let len = lenOverride ?? body.count
        let header = "HTTP/1.1 \(code) \(reason)\r\nContent-Type: \(type)\r\nContent-Length: \(len)\r\nCache-Control: no-cache\r\nConnection: close\r\n\r\n"
        var payload = Data(header.utf8)
        payload.append(body)
        conn.send(content: payload, completion: .contentProcessed { _ in conn.cancel() })
    }

    // MARK: - Helpers (AES-128, SpeedMeter, State)

    final class SpeedMeter {
        private let l = NSLock()
        private var samples: [(TimeInterval, Int64)] = []
        private let start = Date().timeIntervalSinceReferenceDate
        private var windowBytes: Int64 = 0

        func add(_ n: Int64) {
            guard n > 0 else { return }
            let now = Date().timeIntervalSinceReferenceDate
            l.lock()
            samples.append((now, n))
            windowBytes += n
            pruneLocked(now)
            l.unlock()
        }

        func rate() -> Double {
            let now = Date().timeIntervalSinceReferenceDate
            l.lock()
            pruneLocked(now)
            let b = windowBytes
            l.unlock()
            guard b > 0 else { return 0 }
            let span = max(0.25, min(2.5, now - start))
            return Double(b) / span
        }

        private func pruneLocked(_ now: TimeInterval) {
            let cutoff = now - 2.5
            while let first = samples.first, first.0 < cutoff {
                windowBytes -= first.1
                samples.removeFirst()
            }
        }
    }

    private func decryptAES128(cipher: Data, key: Data, iv: Data) throws -> Data {
        var out = Data(count: cipher.count + kCCBlockSizeAES128)
        var outLen = 0
        let status = out.withUnsafeMutableBytes { outBuf in
            cipher.withUnsafeBytes { inBuf in
                key.withUnsafeBytes { keyBuf in
                    iv.withUnsafeBytes { ivBuf in
                        CCCrypt(
                            CCOperation(kCCDecrypt),
                            CCAlgorithm(kCCAlgorithmAES),
                            CCOptions(kCCOptionPKCS7Padding),
                            keyBuf.baseAddress, kCCKeySizeAES128,
                            ivBuf.baseAddress,
                            inBuf.baseAddress, cipher.count,
                            outBuf.baseAddress, outBuf.count,
                            &outLen
                        )
                    }
                }
            }
        }
        guard status == kCCSuccess else {
            throw NSError(domain: "AES", code: Int(status), userInfo: [NSLocalizedDescriptionKey: "AES 解密失败"])
        }
        out.count = outLen
        return out
    }

    private func sequenceIV(_ seq: Int64) -> Data {
        var bytes = [UInt8](repeating: 0, count: 16)
        for i in 0..<8 { bytes[15 - i] = UInt8((seq >> (i * 8)) & 0xff) }
        return Data(bytes)
    }

    private func extractQuotedURI(_ line: String) -> String? {
        guard let r = line.range(of: #"URI="([^"]+)""#, options: .regularExpression) else { return nil }
        return String(line[r]).replacingOccurrences(of: "URI=\"", with: "").replacingOccurrences(of: "\"", with: "")
    }

    private func extractHexIV(_ line: String) -> Data? {
        guard let r = line.range(of: #"IV=0[xX]([0-9a-fA-F]+)"#, options: .regularExpression) else { return nil }
        var hex = String(String(line[r]).dropFirst(5))
        if hex.count < 32 { hex = String(repeating: "0", count: 32 - hex.count) + hex }
        let s = String(hex.suffix(32))
        var out = Data(capacity: 16)
        var i = s.startIndex
        for _ in 0..<16 {
            let next = s.index(i, offsetBy: 2)
            out.append(UInt8(s[i..<next], radix: 16) ?? 0)
            i = next
        }
        return out
    }

    private static func readSlice(path: String, offset: Int64, length: Int) throws -> Data {
        let fh = try FileHandle(forReadingFrom: URL(fileURLWithPath: path))
        defer { try? fh.close() }
        try fh.seek(toOffset: UInt64(offset))
        return fh.readData(ofLength: length)
    }

    private func updateTask(_ id: String, save: Bool, force: Bool, mutate: (inout DownloadTaskItem) -> Void) {
        lock.lock()
        if let idx = tasks.firstIndex(where: { $0.id == id }) {
            mutate(&tasks[idx])
            if save { saveStateLocked() }
        }
        lock.unlock()
        publish(force: force)
    }

    private func publish(force: Bool) {
        let now = Date().timeIntervalSinceReferenceDate
        lock.lock()
        if !force && now - lastPublishTime < 0.25 { lock.unlock(); return }
        lastPublishTime = now
        let snap = tasks
        lock.unlock()
        DispatchQueue.main.async { self.tasks = snap }
    }

    private func loadState() {
        guard let data = try? Data(contentsOf: stateURL),
              let loaded = try? JSONDecoder().decode([DownloadTaskItem].self, from: data) else { return }
        tasks = loaded.map { t in
            var copy = t
            if copy.status == "downloading" || copy.status == "queued" {
                copy.status = "failed"; copy.bytesPerSecond = 0; copy.error = "上次未完成，点击重试可续传"
            } else if copy.status == "done" && !FileManager.default.fileExists(atPath: copy.filePath) {
                copy.status = "failed"; copy.error = "本地文件已不存在"
            }
            return copy
        }
    }

    private func saveStateLocked() {
        if let data = try? JSONEncoder().encode(tasks) {
            try? data.write(to: stateURL, options: .atomic)
        }
    }

    private func deletePartialFiles(for path: String) {
        try? FileManager.default.removeItem(atPath: path + ".part")
        try? FileManager.default.removeItem(atPath: path + ".segs")
    }

    private func taskKey(_ title: String, _ ep: String) -> String { "\(TextFormat.titleKey(title))|\(TextFormat.titleKey(ep))" }
    private func isM3u8(_ url: String) -> Bool { url.lowercased().contains(".m3u8") }
    private func pathExt(_ url: String) -> String {
        let low = url.lowercased()
        if low.contains(".mkv") { return ".mkv" }
        if low.contains(".webm") { return ".webm" }
        return ".mp4"
    }
}
