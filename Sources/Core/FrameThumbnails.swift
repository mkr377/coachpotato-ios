import Foundation
import UIKit
import AVFoundation
import CommonCrypto

/// 1:1 iOS counterpart to Android `FrameThumbnails.java`:
/// - 2-second bucketed LRU cache (36 frames)
/// - Preloads HLS segment timeline (with AES-128 key/IV support)
/// - Binary-searches target segment, fetches first 320 KB (decrypting if needed), writes temp `.ts`, and grabs keyframe via `AVAssetImageGenerator`
/// - Falls back to `AVAssetImageGenerator` for direct/local MP4 streams
final class FrameThumbnailGrabber {
    private struct Segment {
        let start: Double
        let url: URL
        let sequence: Int64
        let keyURL: URL?
        let explicitIV: Data?
    }

    private let mediaURL: String
    private let session: URLSession
    private let ua = "Coachpotato/0.5.6 (Android)"
    private let lock = NSLock()
    private var cache: [Int: UIImage] = [:]
    private var cacheOrder: [Int] = []
    private var keyCache: [String: Data] = [:]
    private var segments: [Segment] = []
    private var indexDone = false
    private var released = false
    private var latestSec: Double?
    private var latestCallback: ((UIImage) -> Void)?
    private var workerRunning = false
    private let tempDir: URL
    private lazy var fallbackGenerator: AVAssetImageGenerator? = {
        let assetURL: URL? = mediaURL.hasPrefix("/") ? URL(fileURLWithPath: mediaURL) : URL(string: mediaURL)
        guard let u = assetURL else { return nil }
        let asset = AVURLAsset(url: u)
        let gen = AVAssetImageGenerator(asset: asset)
        gen.appliesPreferredTrackTransform = true
        gen.maximumSize = CGSize(width: 320, height: 180)
        gen.requestedTimeToleranceBefore = CMTime(seconds: 3, preferredTimescale: 600)
        gen.requestedTimeToleranceAfter = CMTime(seconds: 3, preferredTimescale: 600)
        return gen
    }()

    init(mediaURL: String) {
        self.mediaURL = mediaURL
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 6
        cfg.timeoutIntervalForResource = 9
        self.session = URLSession(configuration: cfg, delegate: PermissiveMediaTLSDelegate.shared, delegateQueue: nil)
        self.tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("cp_thumbs", isDirectory: true)
        try? FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)

        Task.detached { [weak self] in
            await self?.preloadHlsIndex()
        }
    }

    static func bucket(_ seconds: Double) -> Int {
        max(0, Int((seconds / 2.0).rounded()) * 2)
    }

    func getCached(_ seconds: Double) -> UIImage? {
        let k = Self.bucket(seconds)
        lock.lock(); defer { lock.unlock() }
        return cache[k]
    }

    func request(_ seconds: Double, onFrame: @escaping (UIImage) -> Void) {
        let k = Self.bucket(seconds)
        lock.lock()
        if released { lock.unlock(); return }
        if let hit = cache[k] {
            lock.unlock()
            onFrame(hit)
            return
        }
        latestSec = seconds
        latestCallback = onFrame
        let shouldStart = !workerRunning
        if shouldStart { workerRunning = true }
        lock.unlock()

        if shouldStart {
            Task.detached { [weak self] in
                await self?.processLoop()
            }
        }
    }

    func cancelPending() {
        lock.lock()
        latestSec = nil
        latestCallback = nil
        lock.unlock()
    }

    func release() {
        lock.lock()
        released = true
        latestSec = nil
        latestCallback = nil
        cache.removeAll()
        cacheOrder.removeAll()
        lock.unlock()
        session.invalidateAndCancel()
    }

    private func putCache(_ key: Int, _ img: UIImage) {
        lock.lock()
        if cache[key] == nil {
            cacheOrder.append(key)
            if cacheOrder.count > 36, let oldest = cacheOrder.first {
                cacheOrder.removeFirst()
                cache.removeValue(forKey: oldest)
            }
        }
        cache[key] = img
        lock.unlock()
    }

    private func processLoop() async {
        try? await Task.sleep(nanoseconds: 50_000_000)
        while true {
            lock.lock()
            if released || latestSec == nil || latestCallback == nil {
                workerRunning = false
                lock.unlock()
                return
            }
            let target = latestSec!
            let cb = latestCallback!
            latestSec = nil
            let isDone = indexDone
            let cached = cache[Self.bucket(target)]
            lock.unlock()

            if let cached {
                await MainActor.run { cb(cached) }
                continue
            }

            if !isDone {
                let deadline = Date().addingTimeInterval(1.8)
                while Date() < deadline {
                    lock.lock(); let d = indexDone || released; lock.unlock()
                    if d { break }
                    try? await Task.sleep(nanoseconds: 50_000_000)
                }
            }

            lock.lock(); let stop = released; lock.unlock()
            if stop {
                lock.lock(); workerRunning = false; lock.unlock()
                return
            }

            if let img = await grabFrame(seconds: target) {
                let k = Self.bucket(target)
                putCache(k, img)
                lock.lock(); let stillAlive = !released; lock.unlock()
                if stillAlive {
                    await MainActor.run { cb(img) }
                }
            }
        }
    }

    private func preloadHlsIndex() async {
        defer {
            lock.lock(); indexDone = true; lock.unlock()
        }
        guard mediaURL.lowercased().contains(".m3u8"),
              var cur = URL(string: mediaURL) else { return }

        for _ in 0..<4 {
            lock.lock(); let stop = released; lock.unlock()
            if stop { return }
            guard let (data, finalURL) = await httpGet(url: cur, maxBytes: -1),
                  let text = String(data: data, encoding: .utf8) else { return }
            cur = finalURL
            let trimmed = text.trimmingCharacters(in: CharacterSet(charactersIn: "\u{FEFF} \r\n\t"))
            guard trimmed.hasPrefix("#EXTM3U") else { return }

            var isMaster = false
            var variant: URL?
            var mediaSeq: Int64 = 0
            var elapsed: Double = 0
            var nextDur: Double = 0
            var keyURL: URL?
            var explicitIV: Data?
            var unsupportedEnc = false
            var list: [Segment] = []

            for raw in trimmed.components(separatedBy: .newlines) {
                let line = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                if line.isEmpty { continue }
                if line.hasPrefix("#EXT-X-STREAM-INF:") { isMaster = true; continue }
                if line.hasPrefix("#EXT-X-MEDIA-SEQUENCE:") {
                    mediaSeq = Int64(line.dropFirst("#EXT-X-MEDIA-SEQUENCE:".count).trimmingCharacters(in: .whitespaces)) ?? mediaSeq
                    continue
                }
                if line.hasPrefix("#EXT-X-KEY:") {
                    if line.uppercased().contains("METHOD=NONE") {
                        keyURL = nil; explicitIV = nil
                    } else if line.uppercased().contains("METHOD=AES-128") {
                        if let u = Self.extractQuotedURI(line) {
                            keyURL = URL(string: u, relativeTo: cur)?.absoluteURL
                        }
                        explicitIV = Self.parseHexIV(line)
                    } else {
                        unsupportedEnc = true
                    }
                    continue
                }
                if line.hasPrefix("#EXTINF:") {
                    let dp = line.dropFirst("#EXTINF:".count).split(separator: ",").first ?? ""
                    nextDur = Double(dp.trimmingCharacters(in: .whitespaces)) ?? 0
                    continue
                }
                if line.hasPrefix("#") { continue }
                guard let resolved = URL(string: line, relativeTo: cur)?.absoluteURL else { continue }
                if isMaster { variant = resolved; break }
                list.append(Segment(start: elapsed, url: resolved, sequence: mediaSeq + Int64(list.count), keyURL: keyURL, explicitIV: explicitIV))
                elapsed += max(0.1, nextDur)
                nextDur = 0
            }

            if isMaster, let v = variant { cur = v; continue }
            if !unsupportedEnc && !list.isEmpty {
                lock.lock(); segments = list; lock.unlock()
            }
            return
        }
    }

    private func findSegment(_ seconds: Double) -> Segment? {
        lock.lock(); let list = segments; lock.unlock()
        guard !list.isEmpty else { return nil }
        var lo = 0, hi = list.count - 1, best = 0
        while lo <= hi {
            let mid = (lo + hi) / 2
            if list[mid].start <= seconds { best = mid; lo = mid + 1 }
            else { hi = mid - 1 }
        }
        return list[best]
    }

    private func grabFrame(seconds: Double) async -> UIImage? {
        if let seg = findSegment(seconds), let img = await grabViaSegment(seg) {
            return img
        }
        guard let gen = fallbackGenerator else { return nil }
        let time = CMTime(seconds: max(0, seconds), preferredTimescale: 600)
        if let cg = try? gen.copyCGImage(at: time, actualTime: nil) {
            return UIImage(cgImage: cg)
        }
        return nil
    }

    private func grabViaSegment(_ seg: Segment) async -> UIImage? {
        guard let (fetched, _) = await httpGet(url: seg.url, maxBytes: 393216),
              fetched.count >= 1024 else { return nil }
        var raw = fetched
        if let kURL = seg.keyURL {
            guard let key = await getKey(kURL), key.count == 16 else { return nil }
            let aligned = raw.count & ~15
            guard aligned >= 1024 else { return nil }
            let iv = seg.explicitIV ?? Self.seqIV(seg.sequence)
            guard let decrypted = Self.decryptCBCNoPadding(data: raw.prefix(aligned), key: key, iv: iv) else { return nil }
            raw = decrypted
        }
        // AVURLAsset on iOS requires an .m3u8 wrapper to decode a local MPEG-TS (.ts) segment
        let boxDir = tempDir.appendingPathComponent("box-\(UUID().uuidString.prefix(8))", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: boxDir) }
        do {
            try FileManager.default.createDirectory(at: boxDir, withIntermediateDirectories: true)
            let tsFile = boxDir.appendingPathComponent("seg.ts")
            let m3u8File = boxDir.appendingPathComponent("index.m3u8")
            try raw.write(to: tsFile, options: .atomic)
            let playlist = "#EXTM3U\n#EXT-X-VERSION:3\n#EXT-X-TARGETDURATION:10\n#EXT-X-MEDIA-SEQUENCE:0\n#EXTINF:4.0,\nseg.ts\n#EXT-X-ENDLIST\n"
            try Data(playlist.utf8).write(to: m3u8File, options: .atomic)

            let asset = AVURLAsset(url: m3u8File)
            let gen = AVAssetImageGenerator(asset: asset)
            gen.appliesPreferredTrackTransform = true
            gen.maximumSize = CGSize(width: 320, height: 180)
            gen.requestedTimeToleranceBefore = .positiveInfinity
            gen.requestedTimeToleranceAfter = .positiveInfinity
            if let cg = try? gen.copyCGImage(at: .zero, actualTime: nil) {
                return UIImage(cgImage: cg)
            }
        } catch {}
        return nil
    }

    private func getKey(_ url: URL) async -> Data? {
        let k = url.absoluteString
        lock.lock(); let hit = keyCache[k]; lock.unlock()
        if let hit { return hit }
        guard let (d, _) = await httpGet(url: url, maxBytes: 64), d.count == 16 else { return nil }
        lock.lock(); keyCache[k] = d; lock.unlock()
        return d
    }

    private func httpGet(url: URL, maxBytes: Int) async -> (Data, URL)? {
        var req = URLRequest(url: url)
        req.setValue(ua, forHTTPHeaderField: "User-Agent")
        req.setValue("*/*", forHTTPHeaderField: "Accept")
        if maxBytes > 0 {
            req.setValue("bytes=0-\(maxBytes - 1)", forHTTPHeaderField: "Range")
        }
        do {
            if maxBytes > 0 {
                let (bytes, resp) = try await session.bytes(for: req)
                if let http = resp as? HTTPURLResponse, !(200...299).contains(http.statusCode) { return nil }
                var out = Data()
                out.reserveCapacity(min(maxBytes, 327680))
                for try await b in bytes {
                    out.append(b)
                    if out.count >= maxBytes { break }
                }
                return (out, resp.url ?? url)
            } else {
                let (data, resp) = try await session.data(for: req)
                if let http = resp as? HTTPURLResponse, !(200...299).contains(http.statusCode) { return nil }
                return (data, resp.url ?? url)
            }
        } catch {
            return nil
        }
    }

    private static func decryptCBCNoPadding(data: Data, key: Data, iv: Data) -> Data? {
        var out = Data(count: data.count)
        var outLen = 0
        let status = out.withUnsafeMutableBytes { outBuf in
            data.withUnsafeBytes { inBuf in
                key.withUnsafeBytes { keyBuf in
                    iv.withUnsafeBytes { ivBuf in
                        CCCrypt(
                            CCOperation(kCCDecrypt),
                            CCAlgorithm(kCCAlgorithmAES),
                            CCOptions(0), // NoPadding (aligned 16-byte prefix)
                            keyBuf.baseAddress, kCCKeySizeAES128,
                            ivBuf.baseAddress,
                            inBuf.baseAddress, data.count,
                            outBuf.baseAddress, outBuf.count,
                            &outLen
                        )
                    }
                }
            }
        }
        guard status == kCCSuccess else { return nil }
        out.count = outLen
        return out
    }

    private static func extractQuotedURI(_ line: String) -> String? {
        guard let r = line.range(of: #"URI="([^"]+)""#, options: .regularExpression) else { return nil }
        return String(line[r]).replacingOccurrences(of: "URI=\"", with: "").replacingOccurrences(of: "\"", with: "")
    }

    private static func parseHexIV(_ line: String) -> Data? {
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

    private static func seqIV(_ seq: Int64) -> Data {
        var bytes = [UInt8](repeating: 0, count: 16)
        for i in 0..<8 { bytes[15 - i] = UInt8((seq >> (i * 8)) & 0xff) }
        return Data(bytes)
    }
}
