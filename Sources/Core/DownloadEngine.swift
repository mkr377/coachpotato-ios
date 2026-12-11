import Foundation
import Network
import CommonCrypto

final class DownloadEngine: ObservableObject {
    static let shared = DownloadEngine()

    @Published private(set) var tasks: [DownloadTaskItem] = []

    private let maxConcurrentTasks = 2
    private let hlsTaskConcurrency = 4
    private let livePrefetchAhead = 6
    private let liveMaxCache = 18
    private let liveConcurrency = 3

    private let ua = "Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Mobile/15E148 Safari/604.1"
    private let session: URLSession
    private let stateURL: URL
    let outputDir: URL

    // Fast in-memory lock ONLY (never perform disk I/O or semaphore waits inside `lock`)
    private let lock = NSLock()
    private var backingTasks: [DownloadTaskItem] = []
    private var canceledIds: Set<String> = []
    private var activeJobs: [String: Task<Void, Never>] = [:]
    private var hlsSessions: [String: HlsDownloadSession] = [:]
    private var offlineIndices: [String: OfflineHlsIndex] = [:]
    private var liveSessions: [String: LivePrefetchSession] = [:]
    private var directUrls: [String: URL] = [:]
    private var lastPublishTime: TimeInterval = 0
    private var publishScheduled = false

    // Serial background queue for JSON persistence & file deletions (never blocks main thread or `lock`)
    private let ioQueue = DispatchQueue(label: "coachpotato.dl.io", qos: .utility)
    private var savePending = false

    // Local 127.0.0.1 HTTP Proxy
    private let proxyQueue = DispatchQueue(label: "coachpotato.proxy", qos: .userInitiated, attributes: .concurrent)
    private var listener: NWListener?
    private var proxyPort: UInt16 = 0

    private init() {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 15
        cfg.timeoutIntervalForResource = 3600
        cfg.httpMaximumConnectionsPerHost = 10
        let delegateQueue = OperationQueue()
        delegateQueue.name = "coachpotato.dl.urlsession"
        delegateQueue.maxConcurrentOperationCount = 8
        delegateQueue.qualityOfService = .utility
        self.session = URLSession(configuration: cfg, delegate: PermissiveMediaTLSDelegate.shared, delegateQueue: delegateQueue)

        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first!
        self.outputDir = docs.appendingPathComponent("Downloads", isDirectory: true)
        self.stateURL = docs.appendingPathComponent("CoachpotatoData/downloads.json")
        try? FileManager.default.createDirectory(at: outputDir, withIntermediateDirectories: true)
        try? FileManager.default.createDirectory(at: stateURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        loadStateInitial()
        startProxyAsync()
    }

    // MARK: - Fast Lock-Light Query API

    func taskCount() -> Int {
        lock.lock(); defer { lock.unlock() }
        return backingTasks.count
    }

    func find(titleName: String, episodeName: String) -> DownloadTaskItem? {
        let key = taskKey(titleName, episodeName)
        lock.lock(); defer { lock.unlock() }
        return backingTasks.first { taskKey($0.titleName, $0.episodeName) == key }
    }

    func findById(_ id: String) -> DownloadTaskItem? {
        lock.lock(); defer { lock.unlock() }
        return backingTasks.first { $0.id == id }
    }

    private func isTaskCanceled(_ id: String) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return canceledIds.contains(id)
    }

    // MARK: - Public Queue API

    @discardableResult
    func enqueue(titleName: String, episodeName: String, url: String, cover: String) -> DownloadTaskItem {
        let cleanTitle = TextFormat.plain(titleName)
        let cleanEp = TextFormat.plain(episodeName)
        let key = taskKey(cleanTitle, cleanEp)
        var result: DownloadTaskItem
        var stalePathToClean: String?

        lock.lock()
        if let idx = backingTasks.firstIndex(where: { taskKey($0.titleName, $0.episodeName) == key }) {
            let ex = backingTasks[idx]
            if ex.status == "queued" || ex.status == "downloading" {
                lock.unlock()
                return ex
            }
            if ex.status == "done" {
                lock.unlock()
                return ex
            }
            let sameUrl = ex.url == url
            if !sameUrl { stalePathToClean = ex.filePath }
            var updated = ex
            updated.url = url
            if !cover.isEmpty { updated.cover = cover }
            updated.status = "queued"
            if !sameUrl { updated.progress = 0; updated.doneUnits = 0; updated.totalUnits = 0; updated.bytes = 0 }
            updated.bytesPerSecond = 0
            updated.error = ""
            updated.createdAt = Date()
            canceledIds.remove(updated.id)
            backingTasks[idx] = updated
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
            backingTasks.insert(result, at: 0)
        }
        lock.unlock()

        if let stale = stalePathToClean {
            ioQueue.async { self.deletePartialFiles(for: stale) }
        }
        scheduleStateSave()
        publish(force: true)
        scheduleWorkers()
        return result
    }

    func cancel(_ id: String) {
        lock.lock()
        canceledIds.insert(id)
        if let idx = backingTasks.firstIndex(where: { $0.id == id }),
           backingTasks[idx].status == "queued" || backingTasks[idx].status == "downloading" {
            backingTasks[idx].status = "canceled"
            backingTasks[idx].bytesPerSecond = 0
            backingTasks[idx].error = "已取消"
        }
        let job = activeJobs.removeValue(forKey: id)
        let hs = hlsSessions[id]
        lock.unlock()

        hs?.cancelAllWaiters()
        job?.cancel()
        scheduleStateSave()
        publish(force: true)
        scheduleWorkers()
    }

    func retry(_ id: String) {
        lock.lock()
        canceledIds.remove(id)
        if let idx = backingTasks.firstIndex(where: { $0.id == id }),
           backingTasks[idx].status != "queued" && backingTasks[idx].status != "downloading" {
            backingTasks[idx].status = "queued"
            backingTasks[idx].bytesPerSecond = 0
            backingTasks[idx].error = ""
        }
        lock.unlock()

        scheduleStateSave()
        publish(force: true)
        scheduleWorkers()
    }

    func remove(_ id: String, deleteFile: Bool = true) {
        lock.lock()
        canceledIds.insert(id)
        var path = ""
        if let idx = backingTasks.firstIndex(where: { $0.id == id }) {
            path = backingTasks[idx].filePath
            backingTasks.remove(at: idx)
        }
        let job = activeJobs.removeValue(forKey: id)
        let hs = hlsSessions.removeValue(forKey: id)
        offlineIndices.removeValue(forKey: id)
        lock.unlock()

        hs?.cancelAllWaiters()
        job?.cancel()
        if deleteFile && !path.isEmpty {
            ioQueue.async {
                try? FileManager.default.removeItem(atPath: path)
                self.deletePartialFiles(for: path)
            }
        }
        scheduleStateSave()
        publish(force: true)
        scheduleWorkers()
    }

    // MARK: - Live Stream URLs

    func streamURL(for taskId: String) -> URL? {
        guard let t = findById(taskId) else { return nil }
        if t.status == "done" && FileManager.default.fileExists(atPath: t.filePath) {
            // iOS AVPlayer cannot open local file:// .ts directly; wrap via local 127.0.0.1 HLS VOD proxy
            if t.filePath.lowercased().hasSuffix(".ts") {
                let port = waitForProxyPortBriefly()
                if port > 0 {
                    return URL(string: "http://127.0.0.1:\(port)/offline/\(t.id)/index.m3u8")
                }
            }
            return URL(fileURLWithPath: t.filePath)
        }
        guard t.status == "downloading" || t.status == "queued" else { return nil }
        let port = waitForProxyPortBriefly()
        guard port > 0 else { return URL(string: t.url) }
        if isM3u8(t.url) {
            return URL(string: "http://127.0.0.1:\(port)/hls/\(t.id)/index.m3u8")
        }
        return URL(string: t.url)
    }

    struct LiveStreamHandle {
        let url: URL
        let close: () -> Void
    }

    func openLiveStream(mediaUrl: String, startSeconds: Double = 0) -> LiveStreamHandle? {
        guard let original = URL(string: mediaUrl) else { return nil }
        lock.lock()
        let existing = backingTasks.first { $0.url == mediaUrl }
        lock.unlock()
        if let ex = existing {
            if ex.status == "done" && FileManager.default.fileExists(atPath: ex.filePath),
               let u = streamURL(for: ex.id) {
                return LiveStreamHandle(url: u, close: {})
            }
            if ex.status == "downloading", let live = streamURL(for: ex.id) {
                return LiveStreamHandle(url: live, close: {})
            }
        }
        guard original.host != "127.0.0.1", original.host != "localhost", !original.isFileURL else {
            return LiveStreamHandle(url: original, close: {})
        }
        let port = waitForProxyPortBriefly()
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
        let liveSession = LivePrefetchSession(engine: self, sid: sid, sourceURL: original, startSeconds: startSeconds)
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
        var started = false
        lock.lock()
        while activeJobs.count < maxConcurrentTasks,
              let idx = backingTasks.lastIndex(where: { $0.status == "queued" }) {
            backingTasks[idx].status = "downloading"
            backingTasks[idx].error = ""
            let item = backingTasks[idx]
            canceledIds.remove(item.id)
            started = true
            let job = Task.detached(priority: .utility) { [weak self] in
                guard let self else { return }
                await self.runTask(item)
            }
            activeJobs[item.id] = job
        }
        lock.unlock()
        if started {
            scheduleStateSave()
            publish(force: true)
        }
    }

    private func runTask(_ item: DownloadTaskItem) async {
        let partPath = item.filePath + ".part"
        do {
            if isM3u8(item.url) {
                try await downloadHls(item: item, partPath: partPath)
            } else {
                try await downloadDirect(item: item, partPath: partPath)
            }
            if Task.isCancelled || isTaskCanceled(item.id) { throw CancellationError() }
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
            let isCanceledNow = isTaskCanceled(item.id)
            updateTask(item.id, save: true, force: true) { t in
                if t.status == "downloading" {
                    t.status = isCanceledNow ? "canceled" : "failed"
                    t.bytesPerSecond = 0
                    t.error = isCanceledNow ? "已取消" : error.localizedDescription
                }
            }
        }
        lock.lock()
        activeJobs.removeValue(forKey: item.id)
        lock.unlock()
        scheduleWorkers()
    }

    // MARK: - Direct Download (Chunked Range / DataDelegate — Zero AsyncBytes Byte-Loop)

    private func downloadDirect(item: DownloadTaskItem, partPath: String) async throws {
        guard let url = URL(string: item.url) else { throw URLError(.badURL) }
        let fm = FileManager.default
        let probe = await probeDirectRange(url: url)

        if probe.supportsRange && probe.totalBytes > 0 {
            let total = probe.totalBytes
            var offset: Int64 = fm.fileExists(atPath: partPath)
                ? ((try? fm.attributesOfItem(atPath: partPath)[.size] as? NSNumber)?.int64Value ?? 0) : 0
            if offset > total { offset = 0 }
            if offset == 0 || !fm.fileExists(atPath: partPath) {
                fm.createFile(atPath: partPath, contents: nil)
            }
            let handle = try FileHandle(forWritingTo: URL(fileURLWithPath: partPath))
            defer { try? handle.close() }
            if offset > 0 { try handle.seekToEnd() }

            let chunkSize: Int64 = 1024 * 1024 // 1 MB per HTTP Range chunk
            let meter = SpeedMeter()
            var lastSavedBytes = offset

            while offset < total {
                if Task.isCancelled || isTaskCanceled(item.id) { throw CancellationError() }
                let end = min(total - 1, offset + chunkSize - 1)
                let expected = Int(end - offset + 1)
                let chunk = try await fetchRangeChunk(url: url, from: offset, to: end, taskId: item.id)
                guard !chunk.isEmpty else { throw URLError(.cannotLoadFromNetwork) }
                let slice = chunk.count > expected ? Data(chunk.prefix(expected)) : chunk
                try handle.write(contentsOf: slice)
                let n = Int64(slice.count)
                offset += n
                meter.add(n)
                let pct = min(99.9, Double(offset) * 100.0 / Double(total))
                let shouldSave = (offset - lastSavedBytes) >= 8 * 1024 * 1024
                if shouldSave { lastSavedBytes = offset }
                updateTask(item.id, save: shouldSave, force: false) { t in
                    t.bytes = offset; t.progress = pct; t.bytesPerSecond = meter.rate()
                }
            }
            updateTask(item.id, save: true, force: false) { t in
                t.bytes = offset; t.progress = 99.9; t.bytesPerSecond = 0
            }
            return
        }

        // Fallback single-stream via URLSessionDataDelegate (receives 32-64KB Data chunks in C, zero byte loop)
        fm.createFile(atPath: partPath, contents: nil)
        let handle = try FileHandle(forWritingTo: URL(fileURLWithPath: partPath))
        defer { try? handle.close() }
        let meter = SpeedMeter()
        try await streamToHandleViaDelegate(url: url, taskId: item.id, handle: handle) { [weak self] written, expectedTotal in
            meter.add(written.delta)
            let pct = expectedTotal > 0 ? min(99.9, Double(written.total) * 100.0 / Double(expectedTotal)) : 0
            self?.updateTask(item.id, save: false, force: false) { t in
                t.bytes = written.total; t.progress = pct; t.bytesPerSecond = meter.rate()
            }
        }
    }

    private func probeDirectRange(url: URL) async -> (supportsRange: Bool, totalBytes: Int64) {
        var req = URLRequest(url: url)
        req.setValue(ua, forHTTPHeaderField: "User-Agent")
        req.setValue("bytes=0-0", forHTTPHeaderField: "Range")
        req.timeoutInterval = 10
        do {
            let (_, resp) = try await session.data(for: req)
            guard let http = resp as? HTTPURLResponse else { return (false, -1) }
            if http.statusCode == 206,
               let cr = http.value(forHTTPHeaderField: "Content-Range"),
               let slash = cr.lastIndex(of: "/"),
               let total = Int64(cr[cr.index(after: slash)...].trimmingCharacters(in: .whitespaces)),
               total > 0 {
                return (true, total)
            }
        } catch {}
        return (false, -1)
    }

    private func fetchRangeChunk(url: URL, from: Int64, to: Int64, taskId: String) async throws -> Data {
        var lastErr: Error?
        for attempt in 0..<4 {
            if Task.isCancelled || isTaskCanceled(taskId) { throw CancellationError() }
            do {
                var req = URLRequest(url: url)
                req.setValue(ua, forHTTPHeaderField: "User-Agent")
                req.setValue("bytes=\(from)-\(to)", forHTTPHeaderField: "Range")
                let (data, resp) = try await session.data(for: req)
                if let http = resp as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
                    throw NSError(domain: "HTTP", code: http.statusCode, userInfo: [NSLocalizedDescriptionKey: "HTTP \(http.statusCode)"])
                }
                return data
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                lastErr = error
                if attempt < 3 {
                    try await Task.sleep(nanoseconds: UInt64(350 * (attempt + 1)) * 1_000_000)
                }
            }
        }
        throw lastErr ?? URLError(.cannotLoadFromNetwork)
    }

    private func streamToHandleViaDelegate(
        url: URL,
        taskId: String,
        handle: FileHandle,
        onChunk: @escaping ((delta: Int64, total: Int64), Int64) -> Void
    ) async throws {
        final class StreamDelegate: NSObject, URLSessionDataDelegate {
            let handle: FileHandle
            let onChunk: ((delta: Int64, total: Int64), Int64) -> Void
            let isCanceled: () -> Bool
            var cont: CheckedContinuation<Void, Error>?
            var totalWritten: Int64 = 0
            var expectedTotal: Int64 = -1
            var writeError: Error?

            init(handle: FileHandle, isCanceled: @escaping () -> Bool, onChunk: @escaping ((delta: Int64, total: Int64), Int64) -> Void) {
                self.handle = handle
                self.isCanceled = isCanceled
                self.onChunk = onChunk
            }

            func urlSession(_ session: URLSession, didReceive challenge: URLAuthenticationChallenge, completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
                PermissiveMediaTLSDelegate.shared.urlSession(session, didReceive: challenge, completionHandler: completionHandler)
            }

            func urlSession(_ session: URLSession, task: URLSessionTask, didReceive challenge: URLAuthenticationChallenge, completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
                PermissiveMediaTLSDelegate.shared.urlSession(session, task: task, didReceive: challenge, completionHandler: completionHandler)
            }

            func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse, completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
                if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
                    writeError = NSError(domain: "HTTP", code: http.statusCode, userInfo: [NSLocalizedDescriptionKey: "HTTP \(http.statusCode)"])
                    completionHandler(.cancel)
                    return
                }
                expectedTotal = response.expectedContentLength
                completionHandler(.allow)
            }

            func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
                if isCanceled() {
                    writeError = CancellationError()
                    dataTask.cancel()
                    return
                }
                do {
                    try handle.write(contentsOf: data)
                    let n = Int64(data.count)
                    totalWritten += n
                    onChunk((n, totalWritten), expectedTotal)
                } catch {
                    writeError = error
                    dataTask.cancel()
                }
            }

            func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
                let c = cont
                cont = nil
                if let we = writeError {
                    c?.resume(throwing: we)
                } else if let error {
                    if (error as NSError).code == NSURLErrorCancelled && isCanceled() {
                        c?.resume(throwing: CancellationError())
                    } else {
                        c?.resume(throwing: error)
                    }
                } else {
                    c?.resume(returning: ())
                }
                session.finishTasksAndInvalidate()
            }
        }

        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 20
        cfg.timeoutIntervalForResource = 3600
        let delegate = StreamDelegate(handle: handle, isCanceled: { [weak self] in
            self?.isTaskCanceled(taskId) ?? true
        }, onChunk: onChunk)
        let streamSession = URLSession(configuration: cfg, delegate: delegate, delegateQueue: nil)
        var req = URLRequest(url: url)
        req.setValue(ua, forHTTPHeaderField: "User-Agent")
        let dataTask = streamSession.dataTask(with: req)

        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
                delegate.cont = c
                dataTask.resume()
            }
        } onCancel: {
            dataTask.cancel()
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
            var blocks: [[HlsSegment]] = []
            var currentBlock: [HlsSegment] = []
            var discontinuityCount = 0

            for raw in clean.components(separatedBy: .newlines) {
                let line = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                if line.isEmpty { continue }
                if line == "#EXT-X-DISCONTINUITY" {
                    discontinuityCount += 1
                    if !currentBlock.isEmpty {
                        blocks.append(currentBlock)
                        currentBlock = []
                    }
                } else if line.hasPrefix("#EXT-X-MEDIA-SEQUENCE:") {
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
                        currentBlock.append(HlsSegment(url: target, keyURL: keyURL, iv: iv, seq: seq, duration: dur))
                        seq += 1
                        dur = 4.0
                    }
                }
            }
            if !currentBlock.isEmpty { blocks.append(currentBlock) }
            let segments = Self.filterHlsAdBlocks(blocks: blocks, discontinuityCount: discontinuityCount)
            if let v = variant, segments.isEmpty { cur = v; continue }
            return HlsPlan(initURL: initURL, segments: segments)
        }
        throw NSError(domain: "Coachpotato", code: -21, userInfo: [NSLocalizedDescriptionKey: "M3U8 嵌套过深"])
    }

    private static func parentDir(of url: URL) -> String {
        let dir = url.deletingLastPathComponent().absoluteString.lowercased()
        return dir
    }

    private static func isExactIntSec(_ d: Double) -> Bool {
        d >= 2.0 && abs(d - d.rounded()) < 1e-3
    }

    private static func hasAdPathHint(_ url: URL) -> Bool {
        let p = url.path.lowercased()
        return p.contains("/ad/") || p.contains("/ads/") || p.contains("adjump") || p.contains("guanggao")
    }

    private static func filterHlsAdBlocks(blocks: [[HlsSegment]], discontinuityCount: Int) -> [HlsSegment] {
        let all = blocks.flatMap { $0 }
        guard discontinuityCount > 0, blocks.count >= 2, all.count >= 20 else { return all }
        let totalDur = all.reduce(0.0) { $0 + $1.duration }
        guard totalDur >= 180 else { return all }

        var dirCounts: [String: Int] = [:]
        var exactIntCount = 0
        for seg in all {
            let dir = parentDir(of: seg.url)
            dirCounts[dir, default: 0] += 1
            if isExactIntSec(seg.duration) { exactIntCount += 1 }
        }
        guard let dominant = dirCounts.max(by: { $0.value < $1.value }) else { return all }
        let domRatio = Double(dominant.value) / Double(all.count)
        let intRatio = Double(exactIntCount) / Double(all.count)

        let blockDurs = blocks.map { $0.reduce(0.0) { $0 + $1.duration } }
        var kept: [HlsSegment] = []
        kept.reserveCapacity(all.count)
        var removedDur = 0.0
        for (i, block) in blocks.enumerated() {
            let bDur = blockDurs[i]
            let isMiddle = i > 0 && i < blocks.count - 1
            var isAd = false
            if bDur >= 3.0 && bDur <= 45.0 && block.count >= 1 && block.count <= 12 {
                if block.allSatisfy({ hasAdPathHint($0.url) }) {
                    isAd = true
                } else if domRatio >= 0.75 && block.allSatisfy({ parentDir(of: $0.url) != dominant.key }) {
                    isAd = true
                } else if isMiddle && bDur >= 4.0 && blockDurs[i - 1] >= 60.0 && blockDurs[i + 1] >= 60.0 {
                    // Same-directory mid-roll ad sandwiched between long main-feature blocks (e.g. ffzy 17-20s inserts).
                    isAd = true
                } else if i == 0 && blocks.count >= 2 && bDur <= 30.0 && block.count <= 8 && blockDurs[1] >= 300.0 {
                    // Short pre-roll bumper before a long main-feature block.
                    isAd = true
                } else if isMiddle && bDur >= 4.0 && intRatio < 0.20 && block.count >= 4 {
                    let head = block.dropLast()
                    if let first = head.first, isExactIntSec(first.duration) {
                        let target = first.duration.rounded()
                        if head.allSatisfy({ isExactIntSec($0.duration) && abs($0.duration.rounded() - target) < 1e-3 }) {
                            isAd = true
                        }
                    }
                }
            }
            if isAd { removedDur += bDur }
            else { kept.append(contentsOf: block) }
        }
        guard removedDur > 0, removedDur <= totalDur * 0.15, kept.count >= 10 else { return all }
        return kept
    }

    func fetchText(url: URL) async throws -> (String, URL) {
        var req = URLRequest(url: url)
        req.setValue(ua, forHTTPHeaderField: "User-Agent")
        req.setValue("*/*", forHTTPHeaderField: "Accept")
        let (data, resp) = try await session.data(for: req)
        if let http = resp as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
            throw NSError(domain: "HTTP", code: http.statusCode, userInfo: [NSLocalizedDescriptionKey: "HTTP \(http.statusCode)"])
        }
        return (String(data: data, encoding: .utf8) ?? "", resp.url ?? url)
    }

    func fetchBytes(url: URL) async throws -> Data {
        var req = URLRequest(url: url)
        req.setValue(ua, forHTTPHeaderField: "User-Agent")
        req.setValue("*/*", forHTTPHeaderField: "Accept")
        let (data, resp) = try await session.data(for: req)
        if let http = resp as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
            throw NSError(domain: "HTTP", code: http.statusCode, userInfo: [NSLocalizedDescriptionKey: "HTTP \(http.statusCode)"])
        }
        return data
    }

    func fetchSegmentData(_ seg: HlsSegment, keyCache: KeyCache, taskId: String? = nil) async throws -> Data {
        var lastErr: Error?
        for attempt in 0..<4 {
            if Task.isCancelled { throw CancellationError() }
            if let tid = taskId, isTaskCanceled(tid) { throw CancellationError() }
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
                return Self.stripDisguisedTsHeader(data)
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

    // MARK: - HLS Segment-Cached Download + Structured Cancellation-Safe Coalescing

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
        private var waiters: [Int: [CheckedContinuation<Result<Data, Error>, Never>]] = [:]
        private var canceled = false
        private var _doneCount = 0
        private var _totalBytes: Int64 = 0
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

        func stats() -> (done: Int, bytes: Int64) {
            l.lock(); defer { l.unlock() }
            return (_doneCount, _totalBytes)
        }

        func cancelAllWaiters() {
            l.lock()
            canceled = true
            let all = waiters
            waiters.removeAll()
            l.unlock()
            for (_, list) in all {
                for c in list { c.resume(returning: .failure(CancellationError())) }
            }
        }

        func scanExisting() -> (Int, Int64) {
            let fm = FileManager.default
            let entries = (try? fm.contentsOfDirectory(at: segDir, includingPropertiesForKeys: [.fileSizeKey], options: [.skipsHiddenFiles])) ?? []
            var d = 0
            var b: Int64 = 0
            var foundFlags = Array(repeating: false, count: plan.segments.count)
            for file in entries {
                let name = file.lastPathComponent
                guard name.hasPrefix("seg_"), name.hasSuffix(".ts"),
                      let idx = Int(name.dropFirst(4).dropLast(3)),
                      idx >= 0 && idx < plan.segments.count,
                      let vals = try? file.resourceValues(forKeys: [.fileSizeKey]),
                      let sz = vals.fileSize, sz > 0 else { continue }
                foundFlags[idx] = true
                d += 1
                b += Int64(sz)
            }
            l.lock()
            doneFlags = foundFlags
            _doneCount = d
            _totalBytes = b
            l.unlock()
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
            if canceled { return nil }
            while !priorityQueue.isEmpty {
                let p = priorityQueue.removeFirst()
                if p >= 0 && p < doneFlags.count && !doneFlags[p] && waiters[p] == nil { return p }
            }
            while cursor < doneFlags.count {
                let c = cursor; cursor += 1
                if !doneFlags[c] && waiters[c] == nil { return c }
            }
            return nil
        }

        func isDone(_ idx: Int) -> Bool { l.lock(); defer { l.unlock() }; return doneFlags[idx] }

        func getInit() async throws -> Data? {
            guard let u = plan.initURL, let eng = engine else { return nil }
            let local = initURL()
            if FileManager.default.fileExists(atPath: local.path) { return try Data(contentsOf: local) }
            l.lock(); let mp = mergedPath; let il = initLength; l.unlock()
            if let mp, il > 0, FileManager.default.fileExists(atPath: mp) {
                return try DownloadEngine.readSlice(path: mp, offset: 0, length: Int(il))
            }
            let data = try await eng.fetchBytes(url: u)
            try DownloadEngine.writeFast(data, to: local)
            return data
        }

        func getOrFetch(_ idx: Int, prioritizeAhead: Bool) async throws -> Data {
            guard idx >= 0 && idx < plan.segments.count, let eng = engine else { throw URLError(.fileDoesNotExist) }

            enum Action {
                case readMerged(String, Int64, Int)
                case readSegFile(URL)
                case waitExisting
                case fetchNow(HlsSegment)
            }

            l.lock()
            if canceled { l.unlock(); throw CancellationError() }
            if prioritizeAhead {
                for ahead in 1...4 where idx + ahead < doneFlags.count && !doneFlags[idx + ahead] {
                    priorityQueue.append(idx + ahead)
                }
            }
            let action: Action
            if let mp = mergedPath, idx < segOffsets.count {
                action = .readMerged(mp, segOffsets[idx], segLengths[idx])
            } else if doneFlags[idx] {
                action = .readSegFile(segURL(idx))
            } else if waiters[idx] != nil {
                action = .waitExisting
            } else {
                waiters[idx] = []
                action = .fetchNow(plan.segments[idx])
            }
            l.unlock()

            switch action {
            case .readMerged(let mp, let off, let len):
                if FileManager.default.fileExists(atPath: mp) {
                    return try DownloadEngine.readSlice(path: mp, offset: off, length: len)
                }
                throw URLError(.fileDoesNotExist)

            case .readSegFile(let fileURL):
                if let existingData = try? Data(contentsOf: fileURL), !existingData.isEmpty {
                    return existingData
                }
                // File missing on disk despite flag: reset and re-fetch
                l.lock(); doneFlags[idx] = false; l.unlock()
                return try await getOrFetch(idx, prioritizeAhead: prioritizeAhead)

            case .waitExisting:
                let res = await withCheckedContinuation { (cont: CheckedContinuation<Result<Data, Error>, Never>) in
                    l.lock()
                    if canceled {
                        l.unlock()
                        cont.resume(returning: .failure(CancellationError()))
                    } else if var list = waiters[idx] {
                        list.append(cont)
                        waiters[idx] = list
                        l.unlock()
                    } else if doneFlags[idx] {
                        l.unlock()
                        if let d = try? Data(contentsOf: segURL(idx)) {
                            cont.resume(returning: .success(d))
                        } else {
                            cont.resume(returning: .failure(URLError(.cannotLoadFromNetwork)))
                        }
                    } else {
                        l.unlock()
                        cont.resume(returning: .failure(URLError(.unknown)))
                    }
                }
                return try res.get()

            case .fetchNow(let seg):
                do {
                    let data = try await eng.fetchSegmentData(seg, keyCache: keyCache, taskId: taskId)
                    try DownloadEngine.writeFast(data, to: segURL(idx))
                    l.lock()
                    if !doneFlags[idx] {
                        doneFlags[idx] = true
                        _doneCount += 1
                        _totalBytes += Int64(data.count)
                        speed.add(Int64(data.count))
                    }
                    let pending = waiters.removeValue(forKey: idx) ?? []
                    l.unlock()
                    for c in pending { c.resume(returning: .success(data)) }
                    return data
                } catch {
                    l.lock()
                    let pending = waiters.removeValue(forKey: idx) ?? []
                    l.unlock()
                    for c in pending { c.resume(returning: .failure(error)) }
                    throw error
                }
            }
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
        try FileManager.default.createDirectory(at: segDir, withIntermediateDirectories: true)
        let hs = HlsDownloadSession(engine: self, taskId: item.id, segDir: segDir, plan: plan)

        // Reuse segments already prefetched in memory by active player session AND hand off future player requests to `hs`
        lock.lock()
        let matchingLive = liveSessions.values.first { $0.matchesURL(url) }
        hlsSessions[item.id] = hs
        lock.unlock()

        if let live = matchingLive {
            let liveCached = live.handOffToDownload(hs)
            for (idx, segData) in liveCached where idx >= 0 && idx < plan.segments.count {
                let target = hs.segURL(idx)
                if !FileManager.default.fileExists(atPath: target.path) {
                    try? DownloadEngine.writeFast(segData, to: target)
                }
            }
        }

        let (exDone, exBytes) = hs.scanExisting()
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
                if done - lastSaved >= 24 { lastSaved = done; return true }
                return false
            }
        }
        let cursorBox = CursorBox(saved: exDone)

        try await withThrowingTaskGroup(of: Void.self) { group in
            for _ in 0..<hlsTaskConcurrency {
                group.addTask { [weak self] in
                    guard let self else { return }
                    while !Task.isCancelled && !self.isTaskCanceled(item.id) {
                        guard let idx = cursorBox.next(hs: hs) else { break }
                        _ = try await hs.getOrFetch(idx, prioritizeAhead: false)
                        let st = hs.stats()
                        let saveNow = cursorBox.shouldSave(done: st.done)
                        let forceUI = st.done <= 3 || st.done == total
                        self.updateTask(item.id, save: saveNow, force: forceUI) { t in
                            t.doneUnits = st.done; t.totalUnits = total; t.bytes = st.bytes
                            t.progress = min(99.5, Double(st.done) * 100.0 / Double(total))
                            t.bytesPerSecond = hs.speed.rate()
                        }
                    }
                }
            }
            try await group.waitForAll()
        }

        for i in 0..<total where !hs.isDone(i) {
            if Task.isCancelled || isTaskCanceled(item.id) { throw CancellationError() }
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
            try handle.write(contentsOf: initData)
            initLen = Int64(initData.count)
            cursor += initLen
        }
        for i in 0..<total {
            if Task.isCancelled || isTaskCanceled(item.id) { throw CancellationError() }
            let data = try Data(contentsOf: hs.segURL(i))
            offsets[i] = cursor
            lengths[i] = data.count
            try handle.write(contentsOf: data)
            cursor += Int64(data.count)
        }
        hs.markMerged(path: item.filePath, initLen: initLen, offsets: offsets, lengths: lengths)
        let durations = plan.segments.map { $0.duration > 0 ? $0.duration : 4.0 }
        let offlineIdx = OfflineHlsIndex(version: 2, initLength: initLen, offsets: offsets, lengths: lengths, durations: durations)
        lock.lock(); offlineIndices[item.id] = offlineIdx; lock.unlock()
        if let idxData = try? JSONEncoder().encode(offlineIdx) {
            try? Self.writeFast(idxData, to: URL(fileURLWithPath: item.filePath + ".idx"))
        }
    }

    struct OfflineHlsIndex: Codable {
        let version: Int?
        let initLength: Int64
        let offsets: [Int64]
        let lengths: [Int]
        let durations: [Double]

        func buildPlaylist(taskId: String) -> String {
            var maxDur = 4.0
            for d in durations where d > maxDur { maxDur = d }
            var out = "#EXTM3U\n"
            out += initLength > 0 ? "#EXT-X-VERSION:7\n" : "#EXT-X-VERSION:3\n"
            out += "#EXT-X-TARGETDURATION:\(max(1, Int(ceil(maxDur))))\n"
            out += "#EXT-X-MEDIA-SEQUENCE:0\n#EXT-X-PLAYLIST-TYPE:VOD\n"
            if initLength > 0 { out += "#EXT-X-MAP:URI=\"/offline/\(taskId)/init.mp4\"\n" }
            for i in 0..<offsets.count {
                let d = i < durations.count && durations[i] > 0 ? durations[i] : 4.0
                out += String(format: "#EXTINF:%.3f,\n/offline/%@/seg/%d.ts\n", d, taskId, i)
            }
            out += "#EXT-X-ENDLIST\n"
            return out
        }
    }

    /// Returns cached segment bytes if currently in memory (live playback) or already on disk (download/offline).
    func cachedSegmentData(forMediaURL mediaURL: String, segmentIndex idx: Int) -> Data? {
        guard idx >= 0 else { return nil }
        if let u = URL(string: mediaURL) {
            lock.lock()
            let live = liveSessions.values.first { $0.matchesURL(u) }
            let task = backingTasks.first { $0.url == mediaURL }
            let hs = task.flatMap { hlsSessions[$0.id] }
            lock.unlock()
            if let hit = live?.cachedSegment(idx) { return hit }
            if let hs, hs.isDone(idx), let d = try? Data(contentsOf: hs.segURL(idx)), !d.isEmpty { return d }
            if let task, task.status == "done", task.filePath.lowercased().hasSuffix(".ts"),
               let offIdx = loadOrBuildOfflineIndex(for: task),
               idx < offIdx.offsets.count {
                return try? Self.readSlice(path: task.filePath, offset: offIdx.offsets[idx], length: offIdx.lengths[idx])
            }
        }
        return nil
    }

    private func loadOrBuildOfflineIndex(for task: DownloadTaskItem) -> OfflineHlsIndex? {
        lock.lock()
        if let cached = offlineIndices[task.id] {
            lock.unlock()
            return cached
        }
        lock.unlock()

        let idxPath = task.filePath + ".idx"
        if let data = try? Data(contentsOf: URL(fileURLWithPath: idxPath)),
           let decoded = try? JSONDecoder().decode(OfflineHlsIndex.self, from: data),
           (decoded.version ?? 0) >= 2,
           !decoded.offsets.isEmpty {
            lock.lock(); offlineIndices[task.id] = decoded; lock.unlock()
            return decoded
        }

        // Fallback for previously downloaded .ts files without v2 .idx:
        // slice into ~384 KB PAT-aligned MPEG-TS chunks with real PTS-measured durations.
        guard let built = Self.buildLegacyTsIndex(filePath: task.filePath) else { return nil }
        lock.lock(); offlineIndices[task.id] = built; lock.unlock()
        if let encoded = try? JSONEncoder().encode(built) {
            try? Self.writeFast(encoded, to: URL(fileURLWithPath: idxPath))
        }
        return built
    }

    private static func buildLegacyTsIndex(filePath: String) -> OfflineHlsIndex? {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: filePath),
              let fileSize = (attrs[.size] as? NSNumber)?.int64Value,
              fileSize >= 188,
              let fh = try? FileHandle(forReadingFrom: URL(fileURLWithPath: filePath)) else { return nil }
        defer { try? fh.close() }

        let probe = fh.readData(ofLength: min(Int(fileSize), 16384))
        var syncOff: Int64 = 0
        for i in 0..<max(1, probe.count - 376) {
            if probe[i] == 0x47 && probe[i + 188] == 0x47 && probe[i + 376] == 0x47 {
                syncOff = Int64(i)
                break
            }
        }

        let targetChunk: Int64 = 385_024 // ~384 KB (2048 * 188 bytes)
        var offsets: [Int64] = []
        var lengths: [Int] = []
        var durations: [Double] = []

        var cur = syncOff
        while cur < fileSize {
            var next = min(fileSize, cur + targetChunk)
            if next < fileSize {
                let scanStart = next
                let scanLen = Int(min(131_072, fileSize - scanStart))
                if scanLen >= 188 * 3 {
                    try? fh.seek(toOffset: UInt64(scanStart))
                    let buf = fh.readData(ofLength: scanLen)
                    var pos = 0
                    var foundPat = false
                    while pos + 376 < buf.count {
                        if buf[pos] == 0x47 && buf[pos + 188] == 0x47 && buf[pos + 376] == 0x47 {
                            let pid = ((Int(buf[pos + 1]) & 0x1F) << 8) | Int(buf[pos + 2])
                            if pid == 0 {
                                next = scanStart + Int64(pos)
                                foundPat = true
                                break
                            }
                            pos += 188
                        } else {
                            pos += 1
                        }
                    }
                    if !foundPat {
                        let aligned = syncOff + ((next - syncOff) / 188) * 188
                        next = max(cur + 188, aligned)
                    }
                }
            }
            let len = Int(next - cur)
            if len <= 0 { break }
            offsets.append(cur)
            lengths.append(len)
            durations.append(4.0)
            cur = next
        }
        guard !offsets.isEmpty else { return nil }

        // Estimate accurate segment durations from first/last PTS in each chunk (90 kHz clock)
        var firstPtsList: [Double?] = Array(repeating: nil, count: offsets.count)
        for i in 0..<offsets.count {
            let headLen = min(lengths[i], 32_768)
            try? fh.seek(toOffset: UInt64(offsets[i]))
            let head = fh.readData(ofLength: headLen)
            firstPtsList[i] = extractFirstPTS(from: head)
        }
        for i in 0..<offsets.count {
            if let p1 = firstPtsList[i], i + 1 < offsets.count, let p2 = firstPtsList[i + 1] {
                let diff = p2 - p1
                if diff >= 0.5 && diff <= 30.0 {
                    durations[i] = diff
                }
            } else if i == offsets.count - 1 && i > 0 {
                durations[i] = durations[i - 1]
            }
        }

        return OfflineHlsIndex(version: 2, initLength: 0, offsets: offsets, lengths: lengths, durations: durations)
    }

    private static func extractFirstPTS(from data: Data) -> Double? {
        let bytes = [UInt8](data)
        let n = bytes.count
        var pos = 0
        while pos + 188 <= n {
            if bytes[pos] != 0x47 { pos += 1; continue }
            let pusi = (bytes[pos + 1] & 0x40) != 0
            let afc = (bytes[pos + 3] >> 4) & 0x03
            if pusi && (afc == 1 || afc == 3) {
                var off = pos + 4
                if afc == 3 && off < pos + 188 { off += 1 + Int(bytes[off]) }
                if off + 14 <= pos + 188 &&
                   bytes[off] == 0x00 && bytes[off + 1] == 0x00 && bytes[off + 2] == 0x01 &&
                   (bytes[off + 3] & 0xF0) == 0xE0 {
                    let ptsDtsFlags = (bytes[off + 7] >> 6) & 0x03
                    if ptsDtsFlags == 2 || ptsDtsFlags == 3 {
                        let b0 = Int64((bytes[off + 9] >> 1) & 0x07)
                        let b1 = Int64(bytes[off + 10])
                        let b2 = Int64((bytes[off + 11] >> 1) & 0x7F)
                        let b3 = Int64(bytes[off + 12])
                        let b4 = Int64((bytes[off + 13] >> 1) & 0x7F)
                        let pts = (b0 << 30) | (b1 << 22) | (b2 << 15) | (b3 << 7) | b4
                        return Double(pts) / 90000.0
                    }
                }
            }
            pos += 188
        }
        return nil
    }

    // MARK: - In-Memory Multi-Threaded Online Playback Prefetch Session

    final class LivePrefetchSession {
        let sid: String
        private weak var engine: DownloadEngine?
        private let sourceURL: URL
        private let startSeconds: Double
        private let keyCache = KeyCache()
        private let l = NSLock()
        private var cache: [Int: Data] = [:]
        private var inFlight: [Int: Task<Data, Error>] = [:]
        private var resolveTask: Task<HlsPlan, Error>?
        private weak var attachedDownload: HlsDownloadSession?
        private var initData: Data?
        private var playCursor = 0
        private var closed = false

        init(engine: DownloadEngine, sid: String, sourceURL: URL, startSeconds: Double = 0) {
            self.engine = engine; self.sid = sid; self.sourceURL = sourceURL; self.startSeconds = max(0, startSeconds)
        }

        func matchesURL(_ u: URL) -> Bool { sourceURL == u }

        func cachedSegment(_ idx: Int) -> Data? {
            l.lock(); defer { l.unlock() }
            return cache[idx]
        }

        /// Stops duplicate live prefetch workers and delegates future playback segment reads directly to `hs`.
        func handOffToDownload(_ hs: HlsDownloadSession) -> [Int: Data] {
            l.lock()
            attachedDownload = hs
            let exported = cache
            cache.removeAll()
            let tasks = inFlight
            inFlight.removeAll()
            l.unlock()
            for (_, t) in tasks { t.cancel() }
            return exported
        }

        func startResolve() {
            guard let eng = engine else { return }
            let src = sourceURL
            let targetSec = startSeconds
            let task = Task.detached(priority: .userInitiated) { [weak self] () throws -> HlsPlan in
                let plan = try await eng.resolveHls(url: src)
                var firstIdx = 0
                if targetSec > 1 {
                    var acc = 0.0
                    for (i, s) in plan.segments.enumerated() {
                        let d = s.duration > 0 ? s.duration : 4.0
                        if acc + d >= targetSec { firstIdx = i; break }
                        acc += d
                    }
                }
                if firstIdx < plan.segments.count {
                    self?.triggerPrefetch(from: firstIdx, plan: plan, maxCount: 1)
                }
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
            let segExt = plan.initURL != nil ? "m4s" : "ts"
            for (i, s) in plan.segments.enumerated() {
                out += String(format: "#EXTINF:%.3f,\n/live/%@/seg/%d.%@\n", s.duration > 0 ? s.duration : 4.0, sid, i, segExt)
            }
            out += "#EXT-X-ENDLIST\n"
            return out
        }

        func getInit() async throws -> Data? {
            l.lock(); let dl = attachedDownload; l.unlock()
            if let dl { return try await dl.getInit() }
            let plan = try await awaitPlan()
            guard let u = plan.initURL, let eng = engine else { return nil }
            l.lock(); let cached = initData; l.unlock()
            if let cached { return cached }
            let d = try await eng.fetchBytes(url: u)
            l.lock(); initData = d; l.unlock()
            return d
        }

        func getSegment(_ idx: Int) async throws -> Data {
            l.lock(); let dl = attachedDownload; l.unlock()
            if let dl {
                return try await dl.getOrFetch(idx, prioritizeAhead: true)
            }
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
            let data = try await fetchOrJoin(idx: idx, seg: plan.segments[idx])
            triggerPrefetch(from: idx + 1, plan: plan)
            return data
        }

        private func awaitPlan() async throws -> HlsPlan {
            l.lock(); let t = resolveTask; let isClosed = closed; l.unlock()
            if isClosed { throw CancellationError() }
            guard let t else { throw URLError(.cancelled) }
            return try await t.value
        }

        private func triggerPrefetch(from startIdx: Int, plan: HlsPlan, maxCount: Int? = nil) {
            guard let eng = engine else { return }
            let limit = maxCount ?? eng.livePrefetchAhead
            let end = min(plan.segments.count, startIdx + limit)
            l.lock()
            guard !closed, attachedDownload == nil else { l.unlock(); return }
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
            if let dl = attachedDownload {
                l.unlock()
                return try await dl.getOrFetch(idx, prioritizeAhead: true)
            }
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
                    if !self.closed && self.attachedDownload == nil {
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
            let tasks = inFlight
            inFlight.removeAll()
            cache.removeAll()
            l.unlock()
            for (_, t) in tasks { t.cancel() }
        }
    }

    // MARK: - Local 127.0.0.1 HTTP Proxy (Non-blocking startup & chunked direct proxy)

    private func currentProxyPort() -> UInt16 {
        lock.lock(); let p = proxyPort; lock.unlock()
        return p
    }

    private func waitForProxyPortBriefly() -> UInt16 {
        let p = currentProxyPort()
        if p > 0 { return p }
        for _ in 0..<25 {
            Thread.sleep(forTimeInterval: 0.01)
            let now = currentProxyPort()
            if now > 0 { return now }
        }
        return currentProxyPort()
    }

    private func startProxyAsync() {
        proxyQueue.async { [weak self] in
            guard let self else { return }
            let params = NWParameters.tcp
            params.requiredLocalEndpoint = NWEndpoint.hostPort(host: .ipv4(.loopback), port: .any)
            guard let nw = try? NWListener(using: params) else { return }
            nw.stateUpdateHandler = { [weak self] state in
                if case .ready = state, let port = nw.port?.rawValue {
                    self?.lock.lock()
                    self?.proxyPort = port
                    self?.lock.unlock()
                }
            }
            nw.newConnectionHandler = { [weak self] conn in
                self?.handleProxyConnection(conn)
            }
            self.lock.lock()
            self.listener = nw
            self.lock.unlock()
            nw.start(queue: self.proxyQueue)
        }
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

            Task.detached(priority: .userInitiated) {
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
                } else if segs.count == 4, segs[2] == "seg", (segs[3].hasSuffix(".ts") || segs[3].hasSuffix(".m4s")) {
                    let isM4s = segs[3].hasSuffix(".m4s")
                    let rawIdx = String(segs[3].dropLast(isM4s ? 4 : 3))
                    if let idx = Int(rawIdx) {
                        let d = try await ls.getSegment(idx)
                        sendHTTP(conn, code: 200, type: isM4s ? "video/iso.segment" : "video/mp2t", body: method == "HEAD" ? Data() : d, lenOverride: d.count)
                    } else {
                        sendHTTP(conn, code: 404, type: "text/plain", body: Data())
                    }
                } else {
                    sendHTTP(conn, code: 404, type: "text/plain", body: Data())
                }
            } else if segs[0] == "hls" {
                let taskId = segs[1]
                var hs: HlsDownloadSession?
                for _ in 0..<120 {
                    lock.lock(); hs = hlsSessions[taskId]; lock.unlock()
                    if hs != nil || isTaskCanceled(taskId) { break }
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
            } else if segs[0] == "offline" {
                let taskId = segs[1]
                guard let task = findById(taskId),
                      FileManager.default.fileExists(atPath: task.filePath),
                      let offIdx = loadOrBuildOfflineIndex(for: task) else {
                    sendHTTP(conn, code: 404, type: "text/plain", body: Data())
                    return
                }
                if segs[2] == "index.m3u8" {
                    let body = Data(offIdx.buildPlaylist(taskId: taskId).utf8)
                    sendHTTP(conn, code: 200, type: "application/vnd.apple.mpegurl", body: method == "HEAD" ? Data() : body, lenOverride: body.count)
                } else if segs[2] == "init.mp4", offIdx.initLength > 0 {
                    let d = try Self.readSlice(path: task.filePath, offset: 0, length: Int(offIdx.initLength))
                    sendHTTP(conn, code: 200, type: "video/mp4", body: method == "HEAD" ? Data() : d, lenOverride: d.count)
                } else if segs.count == 4, segs[2] == "seg", segs[3].hasSuffix(".ts"),
                          let idx = Int(segs[3].dropLast(3)),
                          idx >= 0 && idx < offIdx.offsets.count {
                    let d = try Self.readSlice(path: task.filePath, offset: offIdx.offsets[idx], length: offIdx.lengths[idx])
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

    /// Serves direct MP4/MKV streams in capped 2 MB Range slices using `session.data(for:)` (like Android `serveDirectProxy`)
    /// so AVPlayer gets fast partial responses without holding an infinite byte-by-byte stream on the cooperative pool.
    private func streamDirectProxy(conn: NWConnection, method: String, remote: URL, rangeHeader: String?) async {
        var req = URLRequest(url: remote)
        req.httpMethod = method == "HEAD" ? "HEAD" : "GET"
        req.setValue(ua, forHTTPHeaderField: "User-Agent")
        if let r = rangeHeader, !r.isEmpty {
            req.setValue(capRangeHeader(r, maxWindow: 2 * 1024 * 1024), forHTTPHeaderField: "Range")
        } else if method != "HEAD" {
            req.setValue("bytes=0-\(2 * 1024 * 1024 - 1)", forHTTPHeaderField: "Range")
        }
        do {
            let (data, resp) = try await session.data(for: req)
            let http = resp as? HTTPURLResponse
            let code = http?.statusCode ?? 200
            let reason = code == 206 ? "Partial Content" : (code == 200 ? "OK" : "Error")
            let ct = http?.value(forHTTPHeaderField: "Content-Type") ?? "video/mp4"
            var hdr = "HTTP/1.1 \(code) \(reason)\r\nContent-Type: \(ct)\r\nAccept-Ranges: bytes\r\nConnection: close\r\n"
            let cl = http?.value(forHTTPHeaderField: "Content-Length") ?? "\(data.count)"
            hdr += "Content-Length: \(cl)\r\n"
            if let cr = http?.value(forHTTPHeaderField: "Content-Range") { hdr += "Content-Range: \(cr)\r\n" }
            hdr += "\r\n"
            var payload = Data(hdr.utf8)
            if method != "HEAD" { payload.append(data) }
            sendFinalPayload(conn, payload: payload)
        } catch {
            sendHTTP(conn, code: 502, type: "text/plain", body: Data())
        }
    }

    private func capRangeHeader(_ raw: String, maxWindow: Int64) -> String {
        guard raw.lowercased().hasPrefix("bytes=") else { return raw }
        let spec = String(raw.dropFirst(6)).split(separator: ",").first.map(String.init) ?? ""
        let parts = spec.split(separator: "-", omittingEmptySubsequences: false).map { $0.trimmingCharacters(in: .whitespaces) }
        guard parts.count == 2, let start = Int64(parts[0]), start >= 0 else { return raw }
        if let end = Int64(parts[1]), end >= start {
            let cappedEnd = min(end, start + maxWindow - 1)
            return "bytes=\(start)-\(cappedEnd)"
        }
        return "bytes=\(start)-\(start + maxWindow - 1)"
    }

    private func sendHTTP(_ conn: NWConnection, code: Int, type: String, body: Data, lenOverride: Int? = nil) {
        let reason = code == 200 ? "OK" : (code == 404 ? "Not Found" : "Error")
        let len = lenOverride ?? body.count
        let header = "HTTP/1.1 \(code) \(reason)\r\nContent-Type: \(type)\r\nContent-Length: \(len)\r\nCache-Control: no-cache\r\nConnection: close\r\n\r\n"
        var payload = Data(header.utf8)
        payload.append(body)
        sendFinalPayload(conn, payload: payload)
    }

    /// Sends HTTP response followed by graceful TCP FIN (`.finalMessage` + `isComplete: true`) instead of immediate `conn.cancel()` TCP RST,
    /// preventing large offline/live segments (>512 KB) from being truncated in loopback kernel buffers.
    private func sendFinalPayload(_ conn: NWConnection, payload: Data) {
        conn.send(content: payload, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { [weak self] _ in
            self?.proxyQueue.asyncAfter(deadline: .now() + 2.0) {
                conn.cancel()
            }
        })
    }

    // MARK: - Helpers (AES-128, SpeedMeter, Coalesced Async State)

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

    private static func writeFast(_ data: Data, to target: URL) throws {
        let fm = FileManager.default
        let dir = target.deletingLastPathComponent()
        if !fm.fileExists(atPath: dir.path) {
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        let tmp = dir.appendingPathComponent(target.lastPathComponent + ".tmp")
        try data.write(to: tmp)
        if fm.fileExists(atPath: target.path) {
            try? fm.removeItem(at: target)
        }
        do {
            try fm.moveItem(at: tmp, to: target)
        } catch {
            try data.write(to: target)
            try? fm.removeItem(at: tmp)
        }
    }

    private static func stripDisguisedTsHeader(_ data: Data) -> Data {
        guard data.count >= 377 else { return data }
        let b0 = data[data.startIndex]
        if b0 == 0x47 { return data }
        let b1 = data[data.startIndex + 1]
        let b2 = data[data.startIndex + 2]
        let b3 = data[data.startIndex + 3]
        let imageHeader = (b0 == 0x89 && b1 == 0x50 && b2 == 0x4E && b3 == 0x47)
            || (b0 == 0xFF && b1 == 0xD8 && b2 == 0xFF)
            || (b0 == 0x47 && b1 == 0x49 && b2 == 0x46 && b3 == 0x38)
            || (b0 == 0x42 && b1 == 0x4D)
        guard imageHeader else { return data }
        let off = CatalogService.findTsSyncOffset(data)
        return off > 0 ? data.subdata(in: (data.startIndex + off)..<data.endIndex) : data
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
        if let idx = backingTasks.firstIndex(where: { $0.id == id }) {
            mutate(&backingTasks[idx])
        }
        lock.unlock()
        if save { scheduleStateSave() }
        publish(force: force)
    }

    private func publish(force: Bool) {
        let now = Date().timeIntervalSinceReferenceDate
        lock.lock()
        if !force {
            if publishScheduled || (now - lastPublishTime < 0.45) {
                lock.unlock()
                return
            }
        }
        publishScheduled = true
        lastPublishTime = now
        let snap = backingTasks
        lock.unlock()

        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.lock.lock()
            self.publishScheduled = false
            self.lock.unlock()
            self.tasks = snap
        }
    }

    private func scheduleStateSave() {
        lock.lock()
        if savePending { lock.unlock(); return }
        savePending = true
        lock.unlock()

        ioQueue.asyncAfter(deadline: .now() + 0.3) { [weak self] in
            guard let self else { return }
            self.lock.lock()
            self.savePending = false
            let snapshot = self.backingTasks
            self.lock.unlock()

            if let data = try? JSONEncoder().encode(snapshot) {
                try? Self.writeFast(data, to: self.stateURL)
            }
        }
    }

    private func loadStateInitial() {
        guard let data = try? Data(contentsOf: stateURL),
              let loaded = try? JSONDecoder().decode([DownloadTaskItem].self, from: data) else { return }
        let normalized = loaded.map { t in
            var copy = t
            if copy.status == "downloading" || copy.status == "queued" {
                copy.status = "failed"; copy.bytesPerSecond = 0; copy.error = "上次未完成，点击重试可续传"
            } else if copy.status == "done" && !FileManager.default.fileExists(atPath: copy.filePath) {
                copy.status = "failed"; copy.error = "本地文件已不存在"
            }
            return copy
        }
        backingTasks = normalized
        tasks = normalized
    }

    private func deletePartialFiles(for path: String) {
        try? FileManager.default.removeItem(atPath: path + ".part")
        try? FileManager.default.removeItem(atPath: path + ".segs")
        try? FileManager.default.removeItem(atPath: path + ".idx")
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
