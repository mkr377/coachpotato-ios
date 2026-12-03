import Foundation
import UIKit
import AVFoundation
import VideoToolbox
import CoreMedia
import CoreImage
import CoreVideo
import CommonCrypto

/// Fast native iOS seek-thumbnail grabber:
/// - 2-second bucketed LRU cache (36 frames)
/// - Preloads HLS segment timeline (with AES-128 key/IV support)
/// - Reuses in-memory / on-disk cached segments from DownloadEngine when available, else fetches first 512 KB via Range
/// - Demuxes MPEG-TS (skipping fake PNG/GIF headers if present) and hardware-decodes the first H.264/HEVC IDR keyframe via VideoToolbox (< 30ms)
/// - Uses AVAssetImageGenerator only for direct MP4/MOV streams (where iOS supports it natively)
final class FrameThumbnailGrabber {
    private struct Segment {
        let index: Int
        let start: Double
        let url: URL
        let sequence: Int64
        let keyURL: URL?
        let explicitIV: Data?
    }

    private let mediaURL: String
    private let isHlsSource: Bool
    private let session: URLSession
    private let ua = "Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Mobile/15E148 Safari/604.1"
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

    private lazy var mp4Generator: AVAssetImageGenerator? = {
        guard !isHlsSource else { return nil }
        let assetURL: URL? = mediaURL.hasPrefix("/") ? URL(fileURLWithPath: mediaURL) : URL(string: mediaURL)
        guard let u = assetURL, !u.pathExtension.lowercased().elementsEqual("ts") else { return nil }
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
        self.isHlsSource = mediaURL.lowercased().contains(".m3u8")
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 6
        cfg.timeoutIntervalForResource = 10
        let dq = OperationQueue()
        dq.maxConcurrentOperationCount = 4
        dq.qualityOfService = .userInitiated
        self.session = URLSession(configuration: cfg, delegate: PermissiveMediaTLSDelegate.shared, delegateQueue: dq)

        if isHlsSource {
            Task.detached(priority: .userInitiated) { [weak self] in
                await self?.preloadHlsIndex()
            }
        } else {
            indexDone = true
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
            Task.detached(priority: .userInitiated) { [weak self] in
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
        try? await Task.sleep(nanoseconds: 40_000_000)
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
                let deadline = Date().addingTimeInterval(2.5)
                while Date() < deadline {
                    lock.lock(); let d = indexDone || released; lock.unlock()
                    if d { break }
                    try? await Task.sleep(nanoseconds: 40_000_000)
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
        guard isHlsSource, var cur = URL(string: mediaURL) else { return }

        for _ in 0..<5 {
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
                list.append(Segment(
                    index: list.count,
                    start: elapsed,
                    url: resolved,
                    sequence: mediaSeq + Int64(list.count),
                    keyURL: keyURL,
                    explicitIV: explicitIV
                ))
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
        if isHlsSource {
            guard let seg = findSegment(seconds) else { return nil }
            return await grabViaSegment(seg)
        }
        guard let gen = mp4Generator else { return nil }
        let time = CMTime(seconds: max(0, seconds), preferredTimescale: 600)
        if let cg = try? gen.copyCGImage(at: time, actualTime: nil) {
            return UIImage(cgImage: cg)
        }
        return nil
    }

    private func grabViaSegment(_ seg: Segment) async -> UIImage? {
        // 1. Instant hit if DownloadEngine already has this decrypted segment in memory or on disk
        if let cached = DownloadEngine.shared.cachedSegmentData(forMediaURL: mediaURL, segmentIndex: seg.index),
           let img = TSKeyframeDecoder.decodeFirstKeyframe(from: cached) {
            return img
        }

        // 2. Fetch first 512 KB via Range (enough for PAT + PMT + SPS/PPS + first IDR keyframe)
        let prefixSize = 524_288
        guard let (fetched, _) = await httpGet(url: seg.url, maxBytes: prefixSize),
              fetched.count >= 1024 else { return nil }
        if let decrypted = await decryptIfNeeded(fetched, seg: seg),
           let img = TSKeyframeDecoder.decodeFirstKeyframe(from: decrypted) {
            return img
        }

        // 3. If a high-bitrate keyframe exceeded 512 KB, retry with the full segment once
        if fetched.count >= prefixSize - 1024,
           let (full, _) = await httpGet(url: seg.url, maxBytes: -1),
           full.count > fetched.count,
           let decrypted = await decryptIfNeeded(full, seg: seg) {
            return TSKeyframeDecoder.decodeFirstKeyframe(from: decrypted)
        }
        return nil
    }

    private func decryptIfNeeded(_ raw: Data, seg: Segment) async -> Data? {
        guard let kURL = seg.keyURL else { return raw }
        guard let key = await getKey(kURL), key.count == 16 else { return nil }
        let aligned = raw.count & ~15
        guard aligned >= 1024 else { return nil }
        let iv = seg.explicitIV ?? Self.seqIV(seg.sequence)
        return Self.decryptCBCNoPadding(data: raw.prefix(aligned), key: key, iv: iv)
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
            let (data, resp) = try await session.data(for: req)
            if let http = resp as? HTTPURLResponse, !(200...299).contains(http.statusCode) { return nil }
            let clipped = (maxBytes > 0 && data.count > maxBytes) ? Data(data.prefix(maxBytes)) : data
            return (clipped, resp.url ?? url)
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
                            CCOptions(0),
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

// MARK: - Native MPEG-TS Demuxer + VideoToolbox Hardware Keyframe Decoder (H.264 & HEVC)

private enum TSKeyframeDecoder {
    private static let ciContext = CIContext(options: [.useSoftwareRenderer: false])

    enum Codec { case h264, hevc }

    static func decodeFirstKeyframe(from tsData: Data) -> UIImage? {
        guard let (es, codec) = extractVideoElementaryStream(from: tsData), !es.isEmpty else {
            return nil
        }
        let nalus = splitAnnexBNALUs(es)
        guard !nalus.isEmpty else { return nil }

        switch codec {
        case .h264:
            return decodeH264(nalus: nalus)
        case .hevc:
            return decodeHEVC(nalus: nalus)
        }
    }

    // 1. Demux MPEG-TS packets (auto-skipping any disguised PNG/GIF header before first 0x47 sync byte)
    private static func extractVideoElementaryStream(from data: Data) -> (Data, Codec)? {
        let n = data.count
        guard n >= 188 * 3 else { return nil }
        let bytes = [UInt8](data)

        // Locate 188-byte TS sync start (up to first 16 KB for disguised image headers)
        var start = -1
        let maxProbe = min(16384, n - 376)
        if maxProbe > 0 {
            for i in 0..<maxProbe {
                if bytes[i] == 0x47 && bytes[i + 188] == 0x47 && bytes[i + 376] == 0x47 {
                    start = i
                    break
                }
            }
        }
        guard start >= 0 else { return nil }

        var pmtPid: Int = -1
        var videoPid: Int = -1
        var codec: Codec = .h264

        // Pass 1: discover PMT PID and video PID + codec from PAT/PMT
        var pos = start
        while pos + 188 <= n && videoPid < 0 {
            if bytes[pos] != 0x47 { pos += 1; continue }
            let pusi = (bytes[pos + 1] & 0x40) != 0
            let pid = ((Int(bytes[pos + 1]) & 0x1F) << 8) | Int(bytes[pos + 2])
            let afc = (bytes[pos + 3] >> 4) & 0x03
            var off = pos + 4
            if afc == 2 || afc == 0 { pos += 188; continue }
            if afc == 3 {
                if off >= pos + 188 { pos += 188; continue }
                let afLen = Int(bytes[off])
                off += 1 + afLen
            }
            if off >= pos + 188 { pos += 188; continue }

            if pid == 0 && pusi {
                let ptr = Int(bytes[off])
                let sec = off + 1 + ptr
                if sec + 12 <= pos + 188 && bytes[sec] == 0x00 {
                    let secLen = ((Int(bytes[sec + 1]) & 0x0F) << 8) | Int(bytes[sec + 2])
                    let secEnd = min(pos + 188, sec + 3 + secLen - 4)
                    var p = sec + 8
                    while p + 4 <= secEnd {
                        let progNum = (Int(bytes[p]) << 8) | Int(bytes[p + 1])
                        let mapPid = ((Int(bytes[p + 2]) & 0x1F) << 8) | Int(bytes[p + 3])
                        if progNum != 0 { pmtPid = mapPid; break }
                        p += 4
                    }
                }
            } else if pid == pmtPid && pmtPid > 0 && pusi {
                let ptr = Int(bytes[off])
                let sec = off + 1 + ptr
                if sec + 12 <= pos + 188 && bytes[sec] == 0x02 {
                    let secLen = ((Int(bytes[sec + 1]) & 0x0F) << 8) | Int(bytes[sec + 2])
                    let secEnd = min(pos + 188, sec + 3 + secLen - 4)
                    let progInfoLen = ((Int(bytes[sec + 10]) & 0x0F) << 8) | Int(bytes[sec + 11])
                    var p = sec + 12 + progInfoLen
                    while p + 5 <= secEnd {
                        let streamType = bytes[p]
                        let elemPid = ((Int(bytes[p + 1]) & 0x1F) << 8) | Int(bytes[p + 2])
                        let esInfoLen = ((Int(bytes[p + 3]) & 0x0F) << 8) | Int(bytes[p + 4])
                        if streamType == 0x1B {
                            videoPid = elemPid; codec = .h264; break
                        } else if streamType == 0x24 {
                            videoPid = elemPid; codec = .hevc; break
                        }
                        p += 5 + esInfoLen
                    }
                }
            }
            pos += 188
        }

        // Fallback if PAT/PMT missing: locate first PES video stream (stream_id 0xE0..0xEF)
        if videoPid < 0 {
            pos = start
            while pos + 188 <= n {
                if bytes[pos] != 0x47 { pos += 1; continue }
                let pusi = (bytes[pos + 1] & 0x40) != 0
                let pid = ((Int(bytes[pos + 1]) & 0x1F) << 8) | Int(bytes[pos + 2])
                let afc = (bytes[pos + 3] >> 4) & 0x03
                if pusi && (afc == 1 || afc == 3) {
                    var off = pos + 4
                    if afc == 3 { off += 1 + Int(bytes[off]) }
                    if off + 4 <= pos + 188 &&
                       bytes[off] == 0x00 && bytes[off + 1] == 0x00 && bytes[off + 2] == 0x01 &&
                       (bytes[off + 3] & 0xF0) == 0xE0 {
                        videoPid = pid
                        break
                    }
                }
                pos += 188
            }
        }
        guard videoPid >= 0 else { return nil }

        // Pass 2: collect video elementary stream payload
        var es = Data()
        es.reserveCapacity(min(n, 393_216))
        pos = start
        var startedVideo = false
        while pos + 188 <= n {
            if bytes[pos] != 0x47 { pos += 1; continue }
            let pid = ((Int(bytes[pos + 1]) & 0x1F) << 8) | Int(bytes[pos + 2])
            if pid == videoPid {
                let pusi = (bytes[pos + 1] & 0x40) != 0
                let afc = (bytes[pos + 3] >> 4) & 0x03
                var off = pos + 4
                if afc == 3 && off < pos + 188 {
                    off += 1 + Int(bytes[off])
                }
                if (afc == 1 || afc == 3) && off < pos + 188 {
                    if pusi {
                        if off + 9 <= pos + 188 &&
                           bytes[off] == 0x00 && bytes[off + 1] == 0x00 && bytes[off + 2] == 0x01 {
                            let pesHdrLen = Int(bytes[off + 8])
                            off += 9 + pesHdrLen
                            startedVideo = true
                        }
                    }
                    if startedVideo && off < pos + 188 {
                        es.append(contentsOf: bytes[off..<(pos + 188)])
                    }
                }
            }
            pos += 188
        }
        return es.isEmpty ? nil : (es, codec)
    }

    // 2. Split Annex-B byte stream into NALU payloads (without start codes)
    private static func splitAnnexBNALUs(_ es: Data) -> [Data] {
        let bytes = [UInt8](es)
        let n = bytes.count
        var nalus: [Data] = []
        var i = 0
        var naluStart = -1

        while i + 2 < n {
            let is3 = bytes[i] == 0x00 && bytes[i + 1] == 0x00 && bytes[i + 2] == 0x01
            let is4 = i + 3 < n && bytes[i] == 0x00 && bytes[i + 1] == 0x00 && bytes[i + 2] == 0x00 && bytes[i + 3] == 0x01
            if is3 || is4 {
                if naluStart >= 0 && i > naluStart {
                    nalus.append(Data(bytes[naluStart..<i]))
                }
                i += is4 ? 4 : 3
                naluStart = i
            } else {
                i += 1
            }
        }
        if naluStart >= 0 && naluStart < n {
            nalus.append(Data(bytes[naluStart..<n]))
        }
        return nalus
    }

    // 3. H.264 SPS + PPS + first IDR frame -> VideoToolbox
    private static func decodeH264(nalus: [Data]) -> UIImage? {
        var sps: Data?
        var pps: Data?
        var idrSlices: [Data] = []

        for nalu in nalus where !nalu.isEmpty {
            let t = nalu[0] & 0x1F
            if t == 7 {
                if !idrSlices.isEmpty { break }
                if sps == nil { sps = nalu }
            } else if t == 8 {
                if !idrSlices.isEmpty { break }
                if pps == nil { pps = nalu }
            } else if t == 5 {
                idrSlices.append(nalu)
            } else if !idrSlices.isEmpty && (t == 1 || t == 9) {
                break
            }
        }
        guard let spsData = sps, let ppsData = pps, !idrSlices.isEmpty else { return nil }

        var formatDesc: CMVideoFormatDescription?
        let status: OSStatus = spsData.withUnsafeBytes { spsRaw in
            ppsData.withUnsafeBytes { ppsRaw in
                guard let spsPtr = spsRaw.bindMemory(to: UInt8.self).baseAddress,
                      let ppsPtr = ppsRaw.bindMemory(to: UInt8.self).baseAddress else { return -1 }
                let pointers: [UnsafePointer<UInt8>] = [spsPtr, ppsPtr]
                let sizes: [Int] = [spsData.count, ppsData.count]
                return CMVideoFormatDescriptionCreateFromH264ParameterSets(
                    allocator: kCFAllocatorDefault,
                    parameterSetCount: 2,
                    parameterSetPointers: pointers,
                    parameterSetSizes: sizes,
                    nalUnitHeaderLength: 4,
                    formatDescriptionOut: &formatDesc
                )
            }
        }
        guard status == noErr, let desc = formatDesc else { return nil }
        return decodeAccessUnit(slices: idrSlices, formatDesc: desc)
    }

    // 4. HEVC VPS + SPS + PPS + first IDR/CRA frame -> VideoToolbox
    private static func decodeHEVC(nalus: [Data]) -> UIImage? {
        var vps: Data?
        var sps: Data?
        var pps: Data?
        var idrSlices: [Data] = []

        for nalu in nalus where nalu.count >= 2 {
            let t = (nalu[0] >> 1) & 0x3F
            if t == 32 {
                if !idrSlices.isEmpty { break }
                if vps == nil { vps = nalu }
            } else if t == 33 {
                if !idrSlices.isEmpty { break }
                if sps == nil { sps = nalu }
            } else if t == 34 {
                if !idrSlices.isEmpty { break }
                if pps == nil { pps = nalu }
            } else if t == 19 || t == 20 || t == 21 {
                idrSlices.append(nalu)
            } else if !idrSlices.isEmpty && (t == 0 || t == 1 || t == 35) {
                break
            }
        }
        guard let vpsData = vps, let spsData = sps, let ppsData = pps, !idrSlices.isEmpty else { return nil }

        var formatDesc: CMVideoFormatDescription?
        let status: OSStatus = vpsData.withUnsafeBytes { vpsRaw in
            spsData.withUnsafeBytes { spsRaw in
                ppsData.withUnsafeBytes { ppsRaw in
                    guard let vpsPtr = vpsRaw.bindMemory(to: UInt8.self).baseAddress,
                          let spsPtr = spsRaw.bindMemory(to: UInt8.self).baseAddress,
                          let ppsPtr = ppsRaw.bindMemory(to: UInt8.self).baseAddress else { return -1 }
                    let pointers: [UnsafePointer<UInt8>] = [vpsPtr, spsPtr, ppsPtr]
                    let sizes: [Int] = [vpsData.count, spsData.count, ppsData.count]
                    return CMVideoFormatDescriptionCreateFromHEVCParameterSets(
                        allocator: kCFAllocatorDefault,
                        parameterSetCount: 3,
                        parameterSetPointers: pointers,
                        parameterSetSizes: sizes,
                        nalUnitHeaderLength: 4,
                        extensions: nil,
                        formatDescriptionOut: &formatDesc
                    )
                }
            }
        }
        guard status == noErr, let desc = formatDesc else { return nil }
        return decodeAccessUnit(slices: idrSlices, formatDesc: desc)
    }

    // 5. Length-prefixed AVCC/HVCC sample -> VTDecompressionSession -> scaled UIImage
    private static func decodeAccessUnit(slices: [Data], formatDesc: CMVideoFormatDescription) -> UIImage? {
        var avcc = Data()
        for s in slices {
            var lenBE = UInt32(s.count).bigEndian
            withUnsafeBytes(of: &lenBE) { avcc.append(contentsOf: $0) }
            avcc.append(s)
        }
        guard !avcc.isEmpty else { return nil }

        var blockBuffer: CMBlockBuffer?
        let totalLen = avcc.count
        let bbStatus = CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault,
            memoryBlock: nil,
            blockLength: totalLen,
            blockAllocator: kCFAllocatorDefault,
            customBlockSource: nil,
            offsetToData: 0,
            dataLength: totalLen,
            flags: 0,
            blockBufferOut: &blockBuffer
        )
        guard bbStatus == kCMBlockBufferNoErr, let bb = blockBuffer else { return nil }
        let replaceStatus = avcc.withUnsafeBytes { raw -> OSStatus in
            guard let ptr = raw.baseAddress else { return -1 }
            return CMBlockBufferReplaceDataBytes(with: ptr, blockBuffer: bb, offsetIntoDestination: 0, dataLength: totalLen)
        }
        guard replaceStatus == kCMBlockBufferNoErr else { return nil }

        var sampleBuffer: CMSampleBuffer?
        var sampleSize = totalLen
        let sbStatus = CMSampleBufferCreateReady(
            allocator: kCFAllocatorDefault,
            dataBuffer: bb,
            formatDescription: formatDesc,
            sampleCount: 1,
            sampleTimingEntryCount: 0,
            sampleTimingArray: nil,
            sampleSizeEntryCount: 1,
            sampleSizeArray: &sampleSize,
            sampleBufferOut: &sampleBuffer
        )
        guard sbStatus == noErr, let sb = sampleBuffer else { return nil }

        final class OutputBox {
            var image: UIImage?
        }
        let box = OutputBox()

        let callback: VTDecompressionOutputCallback = { refCon, _, status, _, imageBuffer, _, _ in
            guard status == noErr, let refCon, let pixelBuffer = imageBuffer else { return }
            let outBox = Unmanaged<OutputBox>.fromOpaque(refCon).takeUnretainedValue()
            let ci = CIImage(cvPixelBuffer: pixelBuffer)
            let w = ci.extent.width
            let h = ci.extent.height
            guard w > 0, h > 0 else { return }
            let scale = min(320.0 / w, 180.0 / h, 1.0)
            let scaled = scale < 1.0 ? ci.transformed(by: CGAffineTransform(scaleX: scale, y: scale)) : ci
            if let cg = TSKeyframeDecoder.ciContext.createCGImage(scaled, from: scaled.extent) {
                outBox.image = UIImage(cgImage: cg)
            }
        }

        var record = VTDecompressionOutputCallbackRecord(
            decompressionOutputCallback: callback,
            decompressionOutputRefCon: Unmanaged.passUnretained(box).toOpaque()
        )
        let attrs: [CFString: Any] = [
            kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_32BGRA
        ]

        var session: VTDecompressionSession?
        let createStatus = VTDecompressionSessionCreate(
            allocator: kCFAllocatorDefault,
            formatDescription: formatDesc,
            decoderSpecification: nil,
            imageBufferAttributes: attrs as CFDictionary,
            outputCallback: &record,
            decompressionSessionOut: &session
        )
        guard createStatus == noErr, let vt = session else { return nil }
        defer { VTDecompressionSessionInvalidate(vt) }

        var infoFlags = VTDecodeInfoFlags()
        let decodeStatus = VTDecompressionSessionDecodeFrame(
            vt,
            sampleBuffer: sb,
            flags: [],
            frameRefcon: nil,
            infoFlagsOut: &infoFlags
        )
        guard decodeStatus == noErr else { return nil }
        VTDecompressionSessionWaitForAsynchronousFrames(vt)
        return box.image
    }
}
