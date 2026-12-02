import SwiftUI
import AVFoundation
import MediaPlayer

struct PlayerLaunch: Identifiable, Hashable {
    let id = UUID()
    let title: MediaTitle
    let source: VideoSource?
    let initialLines: [MediaLine]
    let initialLineIndex: Int
    let initialEpisodeIndex: Int
    let startSeconds: Double
    let isOffline: Bool
    var resumeEpisodeName: String = ""
    var resumeLineName: String = ""
}

struct AVPlayerSurfaceView: UIViewRepresentable {
    let player: AVPlayer

    final class PlayerContainerView: UIView {
        override class var layerClass: AnyClass { AVPlayerLayer.self }
        var playerLayer: AVPlayerLayer { layer as! AVPlayerLayer }
    }

    func makeUIView(context: Context) -> PlayerContainerView {
        let v = PlayerContainerView()
        v.backgroundColor = .black
        v.playerLayer.videoGravity = .resizeAspect
        v.playerLayer.player = player
        return v
    }

    func updateUIView(_ uiView: PlayerContainerView, context: Context) {
        if uiView.playerLayer.player !== player {
            uiView.playerLayer.player = player
        }
    }
}

struct PlayerScreen: View {
    let launch: PlayerLaunch
    @EnvironmentObject var library: LibraryStore
    @EnvironmentObject var downloader: DownloadEngine
    @Environment(\.dismiss) private var dismiss

    @State private var player = AVPlayer()
    @State private var liveHandle: DownloadEngine.LiveStreamHandle?
    @State private var lines: [MediaLine] = []
    @State private var lineIndex = 0
    @State private var episodeIndex = 0
    @State private var loadingText = "正在加载线路…"
    @State private var errorText = ""

    @State private var isPlaying = false
    @State private var currentSeconds: Double = 0
    @State private var durationSeconds: Double = 0
    @State private var isScrubbing = false
    @State private var scrubSeconds: Double = 0
    @State private var playbackRate: Float = 1.0
    @State private var isFullscreen = false
    @State private var showControls = true
    @State private var showBatchSheet = false
    @State private var selectedBatch = Set<Int>()
    @State private var anchorFrames: [String: CGRect] = [:]
    @State private var activeDropdown: AnchorDropdownState?
    @State private var resolvedTitle: MediaTitle?

    // Gesture feedback
    @State private var gestureHint = ""
    @State private var dragMode = 0 // 0=none, 1=seek, 2=brightness, 3=volume
    @State private var dragStartSec: Double = 0
    @State private var dragStartBright: CGFloat = 0.5
    @State private var dragStartVol: Float = 0.5

    @State private var timeObserver: Any?

    private var currentLine: MediaLine? {
        guard lineIndex >= 0 && lineIndex < lines.count else { return nil }
        return lines[lineIndex]
    }

    private var currentEpisode: MediaEpisode? {
        guard let l = currentLine, episodeIndex >= 0 && episodeIndex < l.episodes.count else { return nil }
        return l.episodes[episodeIndex]
    }

    var body: some View {
        GeometryReader { geo in
            let wide = geo.size.width > geo.size.height
            ZStack(alignment: .topLeading) {
                VStack(spacing: 0) {
                    videoBox(width: geo.size.width, height: isFullscreen ? geo.size.height : (wide ? geo.size.height * 0.62 : geo.size.width * 9 / 16))

                    if !isFullscreen {
                        ScrollView {
                            VStack(alignment: .leading, spacing: 0) {
                                // Row 1: Title + Favorite bookmark (matches Android)
                                HStack(alignment: .center) {
                                    Text(launch.title.name + (currentEpisode.map { " · \($0.name)" } ?? ""))
                                        .font(.system(size: 20, weight: .bold))
                                        .lineLimit(2)
                                    Spacer()
                                    Button {
                                        library.toggleFavorite(launch.title)
                                    } label: {
                                        Image(systemName: library.isFavorite(launch.title) ? "bookmark.fill" : "bookmark")
                                            .font(.system(size: 20))
                                            .foregroundStyle(brandBlue)
                                            .frame(width: 44, height: 44)
                                    }
                                }
                                .padding(.top, 8)

                                // Row 2: Source/Line picker + 下载 + 换源 (matches Android)
                                HStack(spacing: 4) {
                                    if lines.count > 1 {
                                        Button {
                                            if activeDropdown != nil { activeDropdown = nil; return }
                                            activeDropdown = AnchorDropdownState(
                                                items: lines.enumerated().map { AnchorDropdownItem(id: "\($0.offset)", label: $0.element.name) },
                                                selectedId: "\(lineIndex)",
                                                anchorFrame: anchorFrames["player-line"] ?? .zero,
                                                minWidth: 160,
                                                maxHeight: 280,
                                                alignTrailing: false
                                            ) { picked in
                                                if let idx = Int(picked), idx < lines.count {
                                                    lineIndex = idx
                                                    episodeIndex = min(episodeIndex, max(0, lines[idx].episodes.count - 1))
                                                    playCurrent(seekTo: currentSeconds)
                                                }
                                            }
                                        } label: {
                                            HStack(spacing: 4) {
                                                Text("\(launch.title.sourceName.isEmpty ? "本地" : launch.title.sourceName) · \(currentLine?.name ?? "")")
                                                    .font(.system(size: 13))
                                                    .foregroundStyle(.secondary)
                                                    .lineLimit(1)
                                                Image(systemName: "chevron.down")
                                                    .font(.system(size: 10))
                                                    .foregroundStyle(.secondary)
                                            }
                                            .frame(maxWidth: .infinity, alignment: .leading)
                                            .frame(height: 44)
                                        }
                                        .buttonStyle(.plain)
                                        .trackDropdownAnchor("player-line", in: .named("player-root"))
                                    } else {
                                        Text(launch.title.sourceName.isEmpty ? "本地离线" : launch.title.sourceName)
                                            .font(.system(size: 13))
                                            .foregroundStyle(.secondary)
                                            .lineLimit(1)
                                            .frame(maxWidth: .infinity, alignment: .leading)
                                            .frame(height: 44)
                                    }

                                    if !launch.isOffline, let ep = currentEpisode {
                                        Button {
                                            if activeDropdown != nil { activeDropdown = nil; return }
                                            var opts: [AnchorDropdownItem] = [AnchorDropdownItem(id: "cur", label: "下载本集（\(ep.name)）")]
                                            if let l = currentLine, l.episodes.count > 1 {
                                                opts.append(AnchorDropdownItem(id: "batch", label: "批量下载多集（共 \(l.episodes.count) 集）"))
                                            }
                                            activeDropdown = AnchorDropdownState(
                                                items: opts,
                                                selectedId: "",
                                                anchorFrame: anchorFrames["player-dl"] ?? .zero,
                                                minWidth: 186,
                                                maxHeight: 200,
                                                alignTrailing: true
                                            ) { picked in
                                                if picked == "cur" {
                                                    downloader.enqueue(titleName: launch.title.name, episodeName: ep.name, url: ep.url, cover: launch.title.cover)
                                                } else if picked == "batch", let l = currentLine {
                                                    selectedBatch = Set(0..<min(5, l.episodes.count))
                                                    showBatchSheet = true
                                                }
                                            }
                                        } label: {
                                            Text(downloadButtonLabel(ep))
                                                .font(.system(size: 12))
                                                .foregroundStyle(.primary)
                                                .frame(width: 48, height: 44)
                                        }
                                        .buttonStyle(.plain)
                                        .trackDropdownAnchor("player-dl", in: .named("player-root"))
                                    }

                                    Button("换源") { dismiss() }
                                        .font(.system(size: 12))
                                        .foregroundStyle(.primary)
                                        .frame(width: 48, height: 44)
                                }

                                // Row 3: 选集 + Grid (matches Android)
                                if let l = currentLine, !l.episodes.isEmpty {
                                    Text("选集")
                                        .font(.system(size: 16, weight: .bold))
                                        .padding(.top, 8)
                                        .padding(.bottom, 10)
                                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 82), spacing: 8)], spacing: 8) {
                                        ForEach(Array(l.episodes.enumerated()), id: \.offset) { idx, ep in
                                            Button {
                                                episodeIndex = idx
                                                playCurrent(seekTo: 0)
                                            } label: {
                                                Text(ep.name)
                                                    .font(.system(size: 13))
                                                    .lineLimit(1)
                                                    .frame(maxWidth: .infinity)
                                                    .padding(.vertical, 10)
                                                    .padding(.horizontal, 6)
                                                    .background(idx == episodeIndex ? brandBlue : Color(red: 0.95, green: 0.96, blue: 0.97))
                                                    .foregroundStyle(idx == episodeIndex ? .white : .primary)
                                                    .clipShape(RoundedRectangle(cornerRadius: 8))
                                            }
                                        }
                                    }
                                }
                            }
                            .padding(.horizontal, 16)
                            .padding(.bottom, 20)
                        }
                    }
                }

                if let dd = activeDropdown {
                    AnchorDropdownOverlay(state: dd, containerSize: geo.size) {
                        activeDropdown = nil
                    }
                }
            }
            .coordinateSpace(name: "player-root")
            .onPreferenceChange(AnchorFramePreferenceKey.self) { anchorFrames = $0 }
            .background(isFullscreen ? Color.black : Color(.systemBackground))
            .ignoresSafeArea(edges: isFullscreen ? .all : [])
        }
        .navigationBarBackButtonHidden(true)
        .toolbar(.hidden, for: .navigationBar)
        .statusBarHidden(isFullscreen)
        .sheet(isPresented: $showBatchSheet) { batchDownloadSheet }
        .onAppear { setupAndStart() }
        .onDisappear { cleanup() }
    }

    @ViewBuilder
    private func videoBox(width: CGFloat, height: CGFloat) -> some View {
        ZStack {
            AVPlayerSurfaceView(player: player)
                .frame(width: width, height: height)

            // Gesture overlay (middle double-tap play/pause, horizontal seek, left brightness, right volume)
            Color.clear
                .contentShape(Rectangle())
                .onTapGesture(count: 2) {
                    togglePlay()
                    flashHint(isPlaying ? "继续播放" : "已暂停")
                }
                .onTapGesture(count: 1) {
                    withAnimation(.easeInOut(duration: 0.18)) { showControls.toggle() }
                }
                .gesture(
                    DragGesture(minimumDistance: 12)
                        .onChanged { val in
                            handleDragChanged(val, width: max(1, width), height: max(1, height))
                        }
                        .onEnded { val in
                            handleDragEnded(val)
                        }
                )

            if !gestureHint.isEmpty {
                Text(gestureHint)
                    .font(.subheadline.bold())
                    .foregroundStyle(.white)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 9)
                    .background(Color.black.opacity(0.75))
                    .clipShape(Capsule())
            } else if !errorText.isEmpty {
                VStack(spacing: 8) {
                    Text(errorText).font(.footnote).foregroundStyle(.white).multilineTextAlignment(.center)
                    Button("重试") { playCurrent(seekTo: currentSeconds) }
                        .buttonStyle(.borderedProminent)
                }
                .padding(14)
                .background(Color.black.opacity(0.75))
                .clipShape(RoundedRectangle(cornerRadius: 12))
                .padding(.horizontal, 24)
            } else if !loadingText.isEmpty {
                HStack(spacing: 8) {
                    ProgressView().tint(.white)
                    Text(loadingText).font(.footnote).foregroundStyle(.white)
                }
                .padding(.horizontal, 14).padding(.vertical, 9)
                .background(Color.black.opacity(0.7))
                .clipShape(Capsule())
            }

            if showControls {
                VStack {
                    HStack {
                        Button {
                            if isFullscreen { isFullscreen = false } else { dismiss() }
                        } label: {
                            Image(systemName: "xmark")
                                .font(.system(size: 14, weight: .bold))
                                .foregroundStyle(.white)
                                .frame(width: 34, height: 34)
                                .background(Color.black.opacity(0.55))
                                .clipShape(Circle())
                        }
                        .buttonStyle(.plain)
                        Text(launch.title.name + (currentEpisode.map { " · \($0.name)" } ?? ""))
                            .font(.subheadline.bold())
                            .foregroundStyle(.white)
                            .lineLimit(1)
                        Spacer()
                        Button {
                            if activeDropdown != nil { activeDropdown = nil; return }
                            let rates: [Float] = [0.75, 1.0, 1.25, 1.5, 2.0]
                            activeDropdown = AnchorDropdownState(
                                items: rates.map { AnchorDropdownItem(id: String(format: "%.3g", $0), label: String(format: "%.3gx", $0)) },
                                selectedId: String(format: "%.3g", playbackRate),
                                anchorFrame: anchorFrames["player-speed"] ?? .zero,
                                minWidth: 88,
                                maxHeight: 240,
                                alignTrailing: true
                            ) { picked in
                                if let r = Float(picked) {
                                    playbackRate = r
                                    if isPlaying { player.rate = r }
                                }
                            }
                        } label: {
                            Text(String(format: "%.3gx", playbackRate))
                                .font(.caption.bold())
                                .foregroundStyle(.white)
                                .padding(.horizontal, 10).padding(.vertical, 6)
                                .background(Color.black.opacity(0.45))
                                .clipShape(Capsule())
                        }
                        .buttonStyle(.plain)
                        .trackDropdownAnchor("player-speed", in: .named("player-root"))
                    }
                    .padding(.horizontal, 12)
                    .padding(.top, isFullscreen ? 24 : 8)

                    Spacer()

                    HStack(spacing: 10) {
                        Button { togglePlay() } label: {
                            Image(systemName: isPlaying ? "pause.fill" : "play.fill")
                                .foregroundStyle(.white)
                                .frame(width: 32, height: 32)
                        }
                        Text(TextFormat.clock(isScrubbing ? scrubSeconds : currentSeconds))
                            .font(.caption2.monospacedDigit()).foregroundStyle(.white)
                        Slider(
                            value: Binding(
                                get: { isScrubbing ? scrubSeconds : currentSeconds },
                                set: { val in
                                    isScrubbing = true
                                    scrubSeconds = val
                                }
                            ),
                            in: 0...max(1, durationSeconds),
                            onEditingChanged: { editing in
                                if !editing {
                                    seekTo(scrubSeconds)
                                    isScrubbing = false
                                }
                            }
                        )
                        .tint(.cyan)
                        Text(TextFormat.clock(durationSeconds))
                            .font(.caption2.monospacedDigit()).foregroundStyle(.white)
                        Button {
                            withAnimation(.easeInOut(duration: 0.15)) { isFullscreen.toggle() }
                        } label: {
                            Image(systemName: isFullscreen ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right")
                                .foregroundStyle(.white)
                                .frame(width: 32, height: 32)
                        }
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .background(LinearGradient(colors: [.clear, .black.opacity(0.7)], startPoint: .top, endPoint: .bottom))
                }
            }
        }
        .frame(width: width, height: height)
        .background(Color.black)
    }

    @ViewBuilder
    private var batchDownloadSheet: some View {
        NavigationStack {
            List {
                if let l = currentLine {
                    ForEach(Array(l.episodes.enumerated()), id: \.offset) { idx, ep in
                        Button {
                            if selectedBatch.contains(idx) { selectedBatch.remove(idx) }
                            else { selectedBatch.insert(idx) }
                        } label: {
                            HStack {
                                Image(systemName: selectedBatch.contains(idx) ? "checkmark.circle.fill" : "circle")
                                    .foregroundStyle(selectedBatch.contains(idx) ? Color.accentColor : .secondary)
                                Text(ep.name).foregroundStyle(.primary)
                                Spacer()
                            }
                        }
                    }
                }
            }
            .navigationTitle("批量下载多集")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("取消") { showBatchSheet = false } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("加入队列 (\(selectedBatch.count))") {
                        if let l = currentLine {
                            for idx in selectedBatch.sorted() where idx < l.episodes.count {
                                let ep = l.episodes[idx]
                                downloader.enqueue(titleName: launch.title.name, episodeName: ep.name, url: ep.url, cover: launch.title.cover)
                            }
                        }
                        showBatchSheet = false
                    }
                    .disabled(selectedBatch.isEmpty)
                }
            }
        }
    }

    // MARK: - Playback Lifecycle

    private func setupAndStart() {
        try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .moviePlayback)
        try? AVAudioSession.sharedInstance().setActive(true)

        let interval = CMTime(seconds: 0.5, preferredTimescale: 600)
        timeObserver = player.addPeriodicTimeObserver(forInterval: interval, queue: .main) { time in
            guard !isScrubbing else { return }
            let sec = time.seconds
            if sec.isFinite && sec >= 0 { currentSeconds = sec }
            if let dur = player.currentItem?.duration.seconds, dur.isFinite && dur > 0 {
                durationSeconds = dur
                if !loadingText.isEmpty { loadingText = "" }
            }
            isPlaying = player.timeControlStatus == .playing
        }

        if !launch.initialLines.isEmpty {
            lines = launch.initialLines
            lineIndex = min(launch.initialLineIndex, lines.count - 1)
            episodeIndex = min(launch.initialEpisodeIndex, max(0, lines[lineIndex].episodes.count - 1))
            playCurrent(seekTo: launch.startSeconds)
        } else if let src = launch.source {
            Task {
                do {
                    var targetItem = launch.title
                    if targetItem.remoteId.isEmpty {
                        let found = try await CatalogService.shared.search(source: src, keyword: launch.title.name)
                        let wk = TextFormat.titleKey(launch.title.name)
                        if let exact = found.first(where: { TextFormat.titleKey($0.name) == wk }) ?? found.first {
                            var merged = exact
                            if merged.cover.isEmpty { merged.cover = launch.title.cover }
                            targetItem = merged
                        }
                    }
                    let fetched = try await CatalogService.shared.fetchLines(source: src, item: targetItem)
                    await MainActor.run {
                        resolvedTitle = targetItem
                        if !targetItem.cover.isEmpty {
                            library.updateCover(forTitleName: targetItem.name, cover: targetItem.cover)
                        }
                        lines = fetched
                        var targetLine = 0
                        var targetEp = 0
                        var targetSec = launch.startSeconds
                        let wantLine = TextFormat.titleKey(launch.resumeLineName)
                        let wantEp = TextFormat.titleKey(launch.resumeEpisodeName)
                        if !wantEp.isEmpty {
                            var matched = false
                            if !wantLine.isEmpty {
                                for (li, l) in fetched.enumerated() where TextFormat.titleKey(l.name) == wantLine {
                                    if let ei = l.episodes.firstIndex(where: { TextFormat.titleKey($0.name) == wantEp }) {
                                        targetLine = li; targetEp = ei; matched = true
                                        break
                                    }
                                }
                            }
                            if !matched {
                                outer: for (li, l) in fetched.enumerated() {
                                    for (ei, ep) in l.episodes.enumerated() {
                                        if TextFormat.titleKey(ep.name) == wantEp {
                                            targetLine = li; targetEp = ei
                                            break outer
                                        }
                                    }
                                }
                            }
                        } else {
                            targetSec = 0
                        }
                        lineIndex = targetLine; episodeIndex = targetEp
                        playCurrent(seekTo: targetSec)
                    }
                } catch {
                    await MainActor.run {
                        loadingText = ""
                        errorText = error.localizedDescription
                    }
                }
            }
        }
    }

    private func playCurrent(seekTo startSec: Double) {
        guard let ep = currentEpisode else { return }
        liveHandle?.close()
        liveHandle = nil
        errorText = ""
        loadingText = "正在缓冲…"
        durationSeconds = 0
        currentSeconds = startSec

        let playURL: URL
        if ep.url.hasPrefix("/") {
            playURL = URL(fileURLWithPath: ep.url)
        } else if let handle = downloader.openLiveStream(mediaUrl: ep.url) {
            liveHandle = handle
            playURL = handle.url
        } else if let u = URL(string: ep.url) {
            playURL = u
        } else {
            errorText = "播放地址无效"
            loadingText = ""
            return
        }

        let item = AVPlayerItem(url: playURL)
        player.replaceCurrentItem(with: item)
        if startSec > 1 {
            player.seek(to: CMTime(seconds: startSec, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
        }
        player.play()
        player.rate = playbackRate
        isPlaying = true
        saveWatch()
    }

    private func togglePlay() {
        if player.timeControlStatus == .playing {
            player.pause()
            isPlaying = false
            saveWatch()
        } else {
            player.play()
            player.rate = playbackRate
            isPlaying = true
        }
    }

    private func seekTo(_ sec: Double) {
        let clamped = max(0, min(durationSeconds, sec))
        currentSeconds = clamped
        player.seek(to: CMTime(seconds: clamped, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
    }

    private func saveWatch() {
        guard let ep = currentEpisode, !launch.isOffline else { return }
        var itemToSave = resolvedTitle ?? launch.title
        if itemToSave.sourceApi.isEmpty, let src = launch.source {
            itemToSave.sourceApi = src.api
            if itemToSave.sourceName.isEmpty { itemToSave.sourceName = src.name }
        }
        library.rememberWatch(
            title: itemToSave,
            episodeName: ep.name,
            lineName: currentLine?.name ?? "",
            seconds: currentSeconds,
            duration: durationSeconds
        )
    }

    private func cleanup() {
        saveWatch()
        if let obs = timeObserver {
            player.removeTimeObserver(obs)
            timeObserver = nil
        }
        player.pause()
        player.replaceCurrentItem(with: nil)
        liveHandle?.close()
        liveHandle = nil
    }

    // MARK: - Gestures

    private func handleDragChanged(_ val: DragGesture.Value, width: CGFloat, height: CGFloat) {
        let dx = val.translation.width
        let dy = val.translation.height
        if dragMode == 0 {
            if abs(dx) > abs(dy) * 1.15 {
                guard durationSeconds > 0 else { return }
                dragMode = 1
                isScrubbing = true
                dragStartSec = currentSeconds
                scrubSeconds = currentSeconds
            } else if val.startLocation.x < width * 0.35 {
                dragMode = 2
                dragStartBright = UIScreen.main.brightness
            } else if val.startLocation.x > width * 0.65 {
                dragMode = 3
                dragStartVol = AVAudioSession.sharedInstance().outputVolume
            } else {
                return
            }
        }
        if dragMode == 1 {
            let span = min(durationSeconds, 180.0)
            let next = max(0, min(durationSeconds, dragStartSec + Double(dx / width) * span))
            scrubSeconds = next
            let delta = Int((next - dragStartSec).rounded())
            gestureHint = "\(TextFormat.clock(next)) / \(TextFormat.clock(durationSeconds)) (\(delta >= 0 ? "+\(delta)s" : "\(delta)s"))"
        } else if dragMode == 2 {
            let next = max(0.02, min(1.0, dragStartBright - dy / (height * 0.75)))
            UIScreen.main.brightness = next
            gestureHint = "亮度 \(Int((next * 100).rounded()))%"
        } else if dragMode == 3 {
            let next = max(0, min(1, dragStartVol - Float(dy / (height * 0.75))))
            setSystemVolume(next)
            gestureHint = "音量 \(Int((next * 100).rounded()))%"
        }
    }

    private func handleDragEnded(_ val: DragGesture.Value) {
        if dragMode == 1 {
            seekTo(scrubSeconds)
            isScrubbing = false
        }
        dragMode = 0
        if !gestureHint.isEmpty {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                if dragMode == 0 { gestureHint = "" }
            }
        }
    }

    private func flashHint(_ text: String) {
        gestureHint = text
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.7) {
            if gestureHint == text { gestureHint = "" }
        }
    }

    private func setSystemVolume(_ value: Float) {
        let volumeView = MPVolumeView()
        if let slider = volumeView.subviews.first(where: { $0 is UISlider }) as? UISlider {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.01) { slider.value = value }
        }
    }

    private func downloadButtonLabel(_ ep: MediaEpisode) -> String {
        if let t = downloader.find(titleName: launch.title.name, episodeName: ep.name) {
            switch t.status {
            case "done": return "已下载"
            case "downloading": return "\(Int(t.progress.rounded()))%"
            case "queued": return "排队中"
            default: break
            }
        }
        return "下载"
    }
}
