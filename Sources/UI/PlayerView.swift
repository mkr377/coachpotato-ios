import SwiftUI
import AVFoundation
import AVKit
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
    var catalogItem: MediaTitle? = nil
}

/// Manages native iOS Picture-in-Picture (PiP) without causing SwiftUI view tree invalidations.
final class PlayerPiPController: NSObject, AVPictureInPictureControllerDelegate {
    private weak var attachedLayer: AVPlayerLayer?
    private var pip: AVPictureInPictureController?

    func attach(to layer: AVPlayerLayer) {
        guard AVPictureInPictureController.isPictureInPictureSupported() else { return }
        if attachedLayer === layer, pip != nil { return }
        attachedLayer = layer
        guard let ctrl = AVPictureInPictureController(playerLayer: layer) else { return }
        ctrl.delegate = self
        ctrl.canStartPictureInPictureAutomaticallyFromInline = true
        self.pip = ctrl
    }

    func toggle() {
        guard let pip else { return }
        if pip.isPictureInPictureActive {
            pip.stopPictureInPicture()
        } else if pip.isPictureInPicturePossible {
            pip.startPictureInPicture()
        }
    }

    func stopIfActive() {
        if let pip, pip.isPictureInPictureActive {
            pip.stopPictureInPicture()
        }
    }

    func release() {
        stopIfActive()
        pip?.delegate = nil
        pip = nil
        attachedLayer = nil
    }

    func pictureInPictureController(_ pictureInPictureController: AVPictureInPictureController, restoreUserInterfaceForPictureInPictureStopWithCompletionHandler completionHandler: @escaping (Bool) -> Void) {
        completionHandler(true)
    }
}

struct AVPlayerSurfaceView: UIViewRepresentable {
    let player: AVPlayer
    let pipController: PlayerPiPController

    final class PlayerContainerView: UIView {
        override class var layerClass: AnyClass { AVPlayerLayer.self }
        var playerLayer: AVPlayerLayer { layer as! AVPlayerLayer }
    }

    func makeUIView(context: Context) -> PlayerContainerView {
        let v = PlayerContainerView()
        v.backgroundColor = .black
        v.playerLayer.videoGravity = .resizeAspect
        v.playerLayer.player = player
        pipController.attach(to: v.playerLayer)
        return v
    }

    func updateUIView(_ uiView: PlayerContainerView, context: Context) {
        if uiView.playerLayer.player !== player {
            uiView.playerLayer.player = player
        }
        pipController.attach(to: uiView.playerLayer)
    }
}

struct PlayerScreen: View {
    let launch: PlayerLaunch
    var onClose: (() -> Void)? = nil
    var onChangeSource: ((String) -> Void)? = nil

    @EnvironmentObject var library: LibraryStore
    @Environment(\.dismiss) private var dismiss
    private let downloader = DownloadEngine.shared

    @State private var player = AVPlayer()
    @State private var pipController = PlayerPiPController()
    @State private var liveHandle: DownloadEngine.LiveStreamHandle?
    @State private var lines: [MediaLine] = []
    @State private var lineIndex = 0
    @State private var episodeIndex = 0
    @State private var loadingText = "正在加载…"
    @State private var errorText = ""

    @State private var isPlaying = false
    @State private var currentSeconds: Double = 0
    @State private var durationSeconds: Double = 0
    @State private var pendingResumeSeconds: Double = 0
    @State private var isScrubbing = false
    @State private var scrubSeconds: Double = 0
    @State private var isSeeking = false
    @State private var seekToken = 0
    @State private var usedProxyFallback = false
    @State private var usedDirectFallback = false
    @State private var usedSourceFallback = false
    @State private var statusObservation: NSKeyValueObservation?
    @State private var playWatchdogToken = 0
    @State private var playbackRate: Float = 1.0
    @State private var isFullscreen = false
    @State private var showControls = true
    @State private var showBatchSheet = false
    @State private var showDownloadsSheet = false
    @State private var showLandscapeEpisodesSheet = false
    @State private var showIntroSheet = false
    @State private var introText = ""
    @State private var introCountries = ""
    @State private var introActors = ""
    @State private var introNote = ""
    @State private var introCover = ""
    @State private var introLoading = false
    @State private var introFetchedKey = ""
    @State private var selectedBatch = Set<Int>()
    @State private var anchorFrames = AnchorFrameStore()
    @State private var activeDropdown: AnchorDropdownState?
    @State private var resolvedTitle: MediaTitle?

    // Seek thumbnail preview (1:1 Android FrameThumbnails + seekPreviewCard)
    @State private var frameGrabber: FrameThumbnailGrabber?
    @State private var previewImage: UIImage?
    @State private var previewFromSlider = false

    // Gesture feedback
    @State private var gestureHint = ""
    @State private var isHolding2x = false
    @State private var preHoldRate: Float = 1.0
    @State private var savedPreferredLineKey = ""
    @State private var dragMode = 0 // 0=none, 1=seek, 2=brightness, 3=volume
    @State private var dragStartSec: Double = 0
    @State private var dragStartBright: CGFloat = 0.5
    @State private var dragStartVol: Float = 0.5
    @State private var doubleTapAt: TimeInterval = 0
    @State private var doubleTapDelta: Int = 0
    @State private var doubleTapTarget: Double = 0
    @State private var doubleTapHideTask: Task<Void, Never>?

    @State private var timeObserver: Any?
    @State private var endObserver: NSObjectProtocol?
    @State private var isClosed = false
    @State private var isClosing = false
    @State private var lastSavedBucket: Int = -1

    private var currentLine: MediaLine? {
        guard lineIndex >= 0 && lineIndex < lines.count else { return nil }
        return lines[lineIndex]
    }

    private var currentEpisode: MediaEpisode? {
        guard let l = currentLine, episodeIndex >= 0 && episodeIndex < l.episodes.count else { return nil }
        return l.episodes[episodeIndex]
    }

    private var effectiveTitle: MediaTitle { resolvedTitle ?? launch.title }

    private var cleanSourceLabel: String {
        let base = effectiveTitle.sourceName.isEmpty
            ? (launch.isOffline ? "本地离线" : "在线片源")
            : effectiveTitle.sourceName.replacingOccurrences(of: "（GitHub）", with: "")
        if let l = currentLine, !l.name.isEmpty {
            return "\(base) · \(l.name)"
        }
        return base
    }

    var body: some View {
        GeometryReader { geo in
            let wide = geo.size.width > geo.size.height
            let videoH = isFullscreen ? geo.size.height : (wide ? geo.size.height * 0.62 : round(geo.size.width * 9.0 / 16.0))

            ZStack(alignment: .topLeading) {
                VStack(spacing: 0) {
                    // Black player area (fullscreen overlays bottom controls so tapping video hides all controls cleanly)
                    if isFullscreen {
                        ZStack(alignment: .bottom) {
                            videoBox(width: geo.size.width, height: geo.size.height, wide: wide, safeInsets: geo.safeAreaInsets)
                            if showControls {
                                controlsBar(wide: wide, safeInsets: geo.safeAreaInsets)
                                    .transition(.opacity)
                            }
                        }
                        .frame(width: geo.size.width, height: geo.size.height)
                        .background(Color.black)
                    } else {
                        VStack(spacing: 0) {
                            videoBox(width: geo.size.width, height: videoH, wide: wide, safeInsets: geo.safeAreaInsets)
                            controlsBar(wide: wide, safeInsets: geo.safeAreaInsets)
                        }
                        .background(Color.black)
                    }

                    if !isFullscreen {
                        ZStack(alignment: .bottom) {
                            VStack(alignment: .leading, spacing: 0) {
                                // Row 1: Title (20pt Bold INK, no episode suffix) + 简介> + Bookmark (48x48 BLUE)
                                HStack(alignment: .center, spacing: 6) {
                                    Text(effectiveTitle.name)
                                        .font(.system(size: 20, weight: .bold))
                                        .foregroundStyle(inkColor)
                                        .lineLimit(1)

                                    Button {
                                        withAnimation(.easeOut(duration: 0.24)) {
                                            showIntroSheet = true
                                        }
                                        loadIntroMetaIfNeeded()
                                    } label: {
                                        Text("简介>")
                                            .font(.system(size: 13, weight: .medium))
                                            .foregroundStyle(secondaryColor)
                                            .padding(.horizontal, 6)
                                            .padding(.vertical, 6)
                                            .contentShape(Rectangle())
                                    }
                                    .buttonStyle(NeutralPressButtonStyle(cornerRadius: 8))

                                    Spacer(minLength: 4)
                                    Button {
                                        library.toggleFavorite(effectiveTitle)
                                    } label: {
                                        AndroidIcons.playerGlyph(.bookmark(filled: library.isFavorite(effectiveTitle)), color: brandBlue)
                                    }
                                    .buttonStyle(NeutralPressButtonStyle(cornerRadius: 12))
                                }
                                .padding(.leading, 16)
                                .padding(.trailing, 8)
                                .padding(.top, 8)

                            // Row 2: Source·Line button (13pt BLUE) + 下载 (12pt BLUE) + 换源 (12pt BLUE)
                            HStack(spacing: 0) {
                                Button {
                                    guard lines.count > 1 else { return }
                                    if activeDropdown != nil { activeDropdown = nil; return }
                                    activeDropdown = AnchorDropdownState(
                                        items: lines.enumerated().map { AnchorDropdownItem(id: "\($0.offset)", label: "\($0.element.name) · \($0.element.episodes.count) 集") },
                                        selectedId: "\(lineIndex)",
                                        anchorFrame: anchorFrames["player-line"],
                                        minWidth: 176,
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
                                        Text(cleanSourceLabel)
                                            .font(.system(size: 13))
                                            .foregroundStyle(brandBlue)
                                            .lineLimit(1)
                                        if lines.count > 1 {
                                            AndroidIcons.chevronDown(size: 14, color: brandBlue)
                                        }
                                    }
                                    .padding(.horizontal, 8)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .frame(height: 48)
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(NeutralPressButtonStyle(cornerRadius: 10))
                                .trackDropdownAnchor("player-line", in: .named("player-root"), store: anchorFrames)

                                Button {
                                    if activeDropdown != nil { activeDropdown = nil; return }
                                    var opts: [AnchorDropdownItem] = []
                                    if !launch.isOffline, let ep = currentEpisode {
                                        if let ex = downloader.find(titleName: effectiveTitle.name, episodeName: ep.name),
                                           ex.status == "downloading" || ex.status == "queued" {
                                            opts.append(AnchorDropdownItem(id: "cancel", label: "取消下载本集"))
                                        } else if let ex = downloader.find(titleName: effectiveTitle.name, episodeName: ep.name),
                                                  ex.status == "done" {
                                            opts.append(AnchorDropdownItem(id: "done", label: "本集已下载"))
                                        } else {
                                            opts.append(AnchorDropdownItem(id: "cur", label: "下载本集"))
                                        }
                                        if let l = currentLine, l.episodes.count > 1 {
                                            opts.append(AnchorDropdownItem(id: "batch", label: "批量下载多集（共 \(l.episodes.count) 集）"))
                                        }
                                    }
                                    opts.append(AnchorDropdownItem(id: "manage", label: "离线下载管理"))
                                    activeDropdown = AnchorDropdownState(
                                        items: opts,
                                        selectedId: "",
                                        anchorFrame: anchorFrames["player-dl"],
                                        minWidth: 196,
                                        maxHeight: 240,
                                        alignTrailing: true
                                    ) { picked in
                                        if picked == "cur", let ep = currentEpisode {
                                            downloader.enqueue(titleName: effectiveTitle.name, episodeName: ep.name, url: ep.url, cover: effectiveTitle.cover)
                                        } else if picked == "cancel", let ep = currentEpisode,
                                                  let ex = downloader.find(titleName: effectiveTitle.name, episodeName: ep.name) {
                                            downloader.cancel(ex.id)
                                        } else if picked == "batch", let l = currentLine {
                                            selectedBatch = Set(0..<min(5, l.episodes.count))
                                            showBatchSheet = true
                                        } else if picked == "manage" {
                                            if isFullscreen { toggleFullscreen(false) }
                                            showDownloadsSheet = true
                                        }
                                    }
                                } label: {
                                    if !launch.isOffline, let ep = currentEpisode {
                                        PlayerDownloadLabelView(titleName: effectiveTitle.name, episodeName: ep.name)
                                    } else {
                                        Text("下载")
                                            .font(.system(size: 12))
                                            .foregroundStyle(brandBlue)
                                            .frame(width: 48, height: 48)
                                            .contentShape(Rectangle())
                                    }
                                }
                                .buttonStyle(NeutralPressButtonStyle(cornerRadius: 10))
                                .trackDropdownAnchor("player-dl", in: .named("player-root"), store: anchorFrames)

                                Button {
                                    let workName = effectiveTitle.name.components(separatedBy: " · ").first ?? effectiveTitle.name
                                    closePlayer()
                                    onChangeSource?(workName)
                                } label: {
                                    Text("换源")
                                        .font(.system(size: 12))
                                        .foregroundStyle(brandBlue)
                                        .frame(width: 48, height: 48)
                                        .contentShape(Rectangle())
                                }
                                .buttonStyle(NeutralPressButtonStyle(cornerRadius: 10))
                            }
                            .padding(.horizontal, 8)

                            // Row 3: 选集 · N 集 (16pt Bold INK)
                            let epCount = currentLine?.episodes.count ?? 0
                            Text(epCount == 0 ? "暂无可选分集" : "选集 · \(epCount) 集")
                                .font(.system(size: 16, weight: .bold))
                                .foregroundStyle(inkColor)
                                .padding(.horizontal, 16)
                                .padding(.top, 12)
                                .padding(.bottom, 8)

                            // Row 4: Inline 4-col / 6-col Episode Grid (#E0F4FB active, #F3F5F6 inactive, 12pt BLUE text, 52pt height, 10pt radius)
                            if let l = currentLine, !l.episodes.isEmpty {
                                ScrollView {
                                    LazyVGrid(columns: androidEpisodeGridColumns(width: geo.size.width), spacing: 4) {
                                        ForEach(Array(l.episodes.enumerated()), id: \.offset) { idx, ep in
                                            let selected = idx == episodeIndex
                                            Button {
                                                episodeIndex = idx
                                                playCurrent(seekTo: 0)
                                            } label: {
                                                Text(ep.name)
                                                    .font(.system(size: 12, weight: selected ? .bold : .regular))
                                                    .foregroundStyle(selected ? episodeActiveTextColor : episodeInactiveTextColor)
                                                    .lineLimit(2)
                                                    .multilineTextAlignment(.center)
                                                    .padding(.horizontal, 2)
                                                    .frame(maxWidth: .infinity)
                                                    .frame(height: 52)
                                                    .background(selected ? episodeActiveBgColor : pillInactiveColor)
                                                    .clipShape(RoundedRectangle(cornerRadius: 10))
                                                    .overlay(
                                                        RoundedRectangle(cornerRadius: 10)
                                                            .stroke(selected ? episodeActiveBorderColor : .clear, lineWidth: 1.5)
                                                    )
                                            }
                                            .buttonStyle(.plain)
                                        }
                                    }
                                    .padding(.horizontal, 16)
                                    .padding(.top, 4)
                                    .padding(.bottom, 16)
                                }
                            } else {
                                Spacer()
                            }
                            }
                            .background(appBgColor)

                            if showIntroSheet {
                                playerIntroSheet
                                    .transition(.move(edge: .bottom))
                                    .zIndex(20)
                            }
                        }
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .clipped()
                    }
                }

                if let dd = activeDropdown {
                    AnchorDropdownOverlay(state: dd, containerSize: geo.size) {
                        activeDropdown = nil
                    }
                }

                if showLandscapeEpisodesSheet {
                    Color.black.opacity(0.35)
                        .ignoresSafeArea()
                        .onTapGesture {
                            withAnimation(.easeIn(duration: 0.20)) {
                                showLandscapeEpisodesSheet = false
                            }
                        }
                        .transition(.opacity)
                        .zIndex(119)
                }

                VStack(spacing: 0) {
                    Spacer(minLength: 0)
                    if showLandscapeEpisodesSheet {
                        landscapeEpisodesPanel(size: geo.size, safeInsets: geo.safeAreaInsets)
                            .transition(
                                .asymmetric(
                                    insertion: .move(edge: .bottom)
                                        .combined(with: .scale(scale: 0.96, anchor: .bottom))
                                        .combined(with: .opacity),
                                    removal: .move(edge: .bottom)
                                        .combined(with: .opacity)
                                )
                            )
                    }
                }
                .frame(width: geo.size.width, height: geo.size.height)
                .allowsHitTesting(showLandscapeEpisodesSheet)
                .zIndex(120)
            }
            .coordinateSpace(name: "player-root")
            .background(isFullscreen ? Color.black : appBgColor)
        }
        .ignoresSafeArea(edges: isFullscreen ? .all : [])
        .navigationBarBackButtonHidden(true)
        .toolbar(.hidden, for: .navigationBar)
        .statusBarHidden(isFullscreen)
        .persistentSystemOverlays(isFullscreen ? .hidden : .automatic)
        .sheet(isPresented: $showBatchSheet) {
            batchDownloadSheet
                .preferredColorScheme(library.isDarkMode ? .dark : .light)
        }
        .sheet(isPresented: $showDownloadsSheet) {
            DownloadsManageView(onClose: { showDownloadsSheet = false })
                .preferredColorScheme(library.isDarkMode ? .dark : .light)
        }
        .onAppear { setupAndStart() }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.willResignActiveNotification)) { _ in
            saveWatch()
        }
        .onDisappear { cleanup() }
    }

    @ViewBuilder
    private func videoBox(width: CGFloat, height: CGFloat, wide: Bool, safeInsets: EdgeInsets) -> some View {
        ZStack(alignment: .topLeading) {
            AVPlayerSurfaceView(player: player, pipController: pipController)
                .frame(width: width, height: height)

            // Gesture overlay (edge double-tap -5s/+5s, center double-tap play/pause, single-tap fullscreen controls toggle, drag seek/brightness/volume)
            Color.clear
                .contentShape(Rectangle())
                .onTapGesture(count: 2) { location in
                    handleDoubleTap(at: location, width: max(1, width))
                }
                .onTapGesture(count: 1) {
                    if activeDropdown != nil {
                        activeDropdown = nil
                    } else if isFullscreen {
                        withAnimation(.easeInOut(duration: 0.18)) {
                            showControls.toggle()
                        }
                    }
                }
                .gesture(
                    DragGesture(minimumDistance: 12)
                        .onChanged { val in
                            if isHolding2x { return }
                            handleDragChanged(val, width: max(1, width), height: max(1, height))
                        }
                        .onEnded { val in
                            if isHolding2x { return }
                            handleDragEnded(val)
                        }
                )
                .simultaneousGesture(
                    LongPressGesture(minimumDuration: 0.38)
                        .sequenced(before: DragGesture(minimumDistance: 0))
                        .onChanged { value in
                            if case .second(true, _) = value, !isHolding2x, isPlaying {
                                isHolding2x = true
                                preHoldRate = playbackRate
                                let fast = max(2.0, playbackRate)
                                player.rate = fast
                                gestureHint = String(format: "%.3gx 快进中", fast)
                            }
                        }
                        .onEnded { _ in
                            if isHolding2x {
                                isHolding2x = false
                                if isPlaying { player.rate = preHoldRate }
                                gestureHint = ""
                            }
                        }
                )

            // Center status / gesture feedback box (exact Android videoStatus / gestureHint)
            VStack {
                Spacer()
                HStack {
                    Spacer()
                    if !gestureHint.isEmpty {
                        Text(gestureHint)
                            .font(.system(size: 14, weight: .bold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 16)
                            .padding(.vertical, 9)
                            .background(Color.black.opacity(0.80))
                            .clipShape(RoundedRectangle(cornerRadius: 18))
                            .allowsHitTesting(false)
                    } else if !errorText.isEmpty {
                        VStack(spacing: 8) {
                            Text(errorText)
                                .font(.system(size: 13))
                                .foregroundStyle(.white)
                                .multilineTextAlignment(.center)
                                .lineLimit(3)
                            Button("重试") { playCurrent(seekTo: currentSeconds) }
                                .font(.system(size: 13, weight: .semibold))
                                .foregroundStyle(.white)
                                .padding(.horizontal, 14)
                                .padding(.vertical, 6)
                                .background(brandBlue)
                                .clipShape(RoundedRectangle(cornerRadius: 8))
                        }
                        .padding(.horizontal, 16)
                        .padding(.vertical, 12)
                        .background(Color.black.opacity(0.73))
                        .clipShape(RoundedRectangle(cornerRadius: 12))
                        .padding(.horizontal, 24)
                    } else if !loadingText.isEmpty {
                        Text(loadingText)
                            .font(.system(size: 13))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 16)
                            .padding(.vertical, 12)
                            .background(Color.black.opacity(0.73))
                            .clipShape(RoundedRectangle(cornerRadius: 12))
                            .allowsHitTesting(false)
                    }
                    Spacer()
                }
                Spacer()
            }

            // Top-left Close X & Top-right Speed Pill placed ABOVE overlays so X is always clickable
            if !isFullscreen || showControls {
                HStack(alignment: .center) {
                    Button {
                        closePlayer()
                    } label: {
                        ZStack {
                            RoundedRectangle(cornerRadius: 18)
                                .fill(Color.black.opacity(0.60))
                                .frame(width: 34, height: 34)
                            AndroidIcons.playerGlyph(.close, color: .white, scale: 0.8)
                                .allowsHitTesting(false)
                        }
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)

                    Spacer()

                    Button {
                        if activeDropdown != nil { activeDropdown = nil; return }
                        let rates: [Float] = [0.75, 1.0, 1.25, 1.5, 2.0]
                        activeDropdown = AnchorDropdownState(
                            items: rates.map { AnchorDropdownItem(id: String(format: "%.3g", $0), label: String(format: "%.3gx", $0)) },
                            selectedId: String(format: "%.3g", playbackRate),
                            anchorFrame: anchorFrames["player-speed"],
                            minWidth: 88,
                            maxHeight: 260,
                            alignTrailing: true
                        ) { picked in
                            if let r = Float(picked) {
                                playbackRate = r
                                if isPlaying { player.rate = r }
                            }
                        }
                    } label: {
                        Text(String(format: "%.3gx", playbackRate))
                            .font(.system(size: 12, weight: .bold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 11)
                            .padding(.vertical, 6)
                            .background(Color.black.opacity(0.55))
                            .clipShape(RoundedRectangle(cornerRadius: 14))
                    }
                    .buttonStyle(.plain)
                    .trackDropdownAnchor("player-speed", in: .named("player-root"), store: anchorFrames)
                }
                .padding(.top, isFullscreen ? max(12, safeInsets.top) : 4)
                .padding(.leading, isFullscreen ? max(16, safeInsets.leading) : 4)
                .padding(.trailing, isFullscreen ? max(16, safeInsets.trailing) : 12)
                .zIndex(100)
                .transition(.opacity)
            }

            // 1:1 Android seekPreviewCard (156x88 frame + time, bottom-aligned, follows slider or centers on gesture)
            if isScrubbing && durationSeconds > 0 {
                let cardW: CGFloat = 164
                let ratio = CGFloat(min(1, max(0, scrubSeconds / max(1, durationSeconds))))
                let timeW: CGFloat = durationSeconds >= 3600 ? 86 : 66
                let sliderStartX: CGFloat = 4 + 48 + timeW + 7
                let rightButtonsW: CGFloat = (wide || isFullscreen) ? (48 + 48 + 11) : (48 + 11)
                let trackW = max(1, width - sliderStartX - rightButtonsW)
                let desiredCenter = previewFromSlider ? (sliderStartX + ratio * trackW) : (width / 2.0)
                let leftX = max(8, min(max(8, width - cardW - 8), desiredCenter - cardW / 2.0))

                VStack {
                    Spacer()
                    VStack(spacing: 3) {
                        ZStack {
                            RoundedRectangle(cornerRadius: 5)
                                .fill(Color(red: 12.0 / 255.0, green: 18.0 / 255.0, blue: 24.0 / 255.0))
                            if let previewImage {
                                Image(uiImage: previewImage)
                                    .resizable()
                                    .scaledToFill()
                                    .frame(width: 156, height: 88)
                                    .clipped()
                            } else {
                                Text("正在预览…")
                                    .font(.system(size: 11))
                                    .foregroundStyle(Color(red: 184.0 / 255.0, green: 204.0 / 255.0, blue: 216.0 / 255.0))
                            }
                        }
                        .frame(width: 156, height: 88)
                        .clipShape(RoundedRectangle(cornerRadius: 5))

                        Text(TextFormat.clock(scrubSeconds))
                            .font(.system(size: 11, weight: .bold))
                            .foregroundStyle(.white)
                    }
                    .padding(.horizontal, 4)
                    .padding(.top, 4)
                    .padding(.bottom, 3)
                    .background(
                        RoundedRectangle(cornerRadius: 8)
                            .fill(Color(red: 20.0 / 255.0, green: 30.0 / 255.0, blue: 40.0 / 255.0).opacity(0.93))
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 8)
                            .stroke(Color.white.opacity(0.25), lineWidth: 1)
                    )
                    .offset(x: leftX)
                    .padding(.bottom, 10)
                }
                .allowsHitTesting(false)
            }
        }
        .frame(width: width, height: height)
        .background(Color.black)
    }

    @ViewBuilder
    private func controlsBar(wide: Bool, safeInsets: EdgeInsets) -> some View {
        HStack(spacing: 0) {
            Button {
                togglePlay()
            } label: {
                AndroidIcons.playerGlyph(isPlaying ? .pause : .play, color: .white, scale: 0.8)
            }
            .buttonStyle(.plain)

            let maxTimeTemplate = (durationSeconds >= 3600 ? "0:00:00 / " : "00:00 / ") + TextFormat.clock(durationSeconds)
            ZStack(alignment: .leading) {
                Text(maxTimeTemplate)
                    .font(.system(size: 11).monospacedDigit())
                    .lineLimit(1)
                    .hidden()
                Text("\(TextFormat.clock(isScrubbing ? scrubSeconds : currentSeconds)) / \(TextFormat.clock(durationSeconds))")
                    .font(.system(size: 11).monospacedDigit())
                    .foregroundStyle(.white)
                    .lineLimit(1)
            }
            .fixedSize(horizontal: true, vertical: false)
            .padding(.trailing, 2)

            AndroidSeekBar(
                current: isScrubbing ? scrubSeconds : (durationSeconds > 0 ? currentSeconds : 0),
                total: durationSeconds,
                enabled: durationSeconds > 0,
                onScrubChanged: { val in
                    isScrubbing = true
                    previewFromSlider = true
                    scrubSeconds = val
                    requestPreviewFrame(at: val)
                },
                onScrubEnded: { val in
                    frameGrabber?.cancelPending()
                    scrubSeconds = val
                    seekTo(val)
                    isScrubbing = false
                    previewImage = nil
                }
            )

            if wide || isFullscreen {
                Button {
                    if let l = currentLine, !l.episodes.isEmpty {
                        withAnimation(.easeOut(duration: 0.24)) {
                            showLandscapeEpisodesSheet = true
                        }
                    }
                } label: {
                    AndroidIcons.playerGlyph(.episodes, color: (currentLine?.episodes.isEmpty == false) ? .white : .gray, scale: 0.8)
                }
                .buttonStyle(.plain)
                .disabled(currentLine?.episodes.isEmpty != false)
            }

            Button {
                toggleFullscreen(!isFullscreen)
            } label: {
                AndroidIcons.playerGlyph(.fullscreen(exit: isFullscreen), color: .white, scale: 0.8)
            }
            .buttonStyle(.plain)
        }
        .padding(.leading, isFullscreen ? max(12, safeInsets.leading) : 4)
        .padding(.trailing, isFullscreen ? max(12, safeInsets.trailing) : 4)
        .padding(.bottom, isFullscreen ? max(8, safeInsets.bottom) : 0)
        .frame(height: isFullscreen ? (48 + max(8, safeInsets.bottom)) : 48)
        .background(isFullscreen ? Color.black.opacity(0.65) : Color.black)
    }

    private func closePlayer() {
        guard !isClosing else { return }
        isClosing = true
        activeDropdown = nil
        showLandscapeEpisodesSheet = false
        showIntroSheet = false
        showControls = false

        let scene = UIApplication.shared.connectedScenes.first as? UIWindowScene
        let isLandscapeNow = (scene?.interfaceOrientation.isLandscape == true) && UIDevice.current.userInterfaceIdiom == .phone

        if isFullscreen || isLandscapeNow {
            if let scene, isLandscapeNow {
                // Keep the paused video frame covering the presenting screen while rotating back to portrait
                cleanup(restoreOrientation: false, clearItem: false)
                scene.requestGeometryUpdate(.iOS(interfaceOrientations: .portrait)) { _ in }
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.36) {
                    player.replaceCurrentItem(with: nil)
                    finishDismiss()
                }
                return
            }
            cleanup(restoreOrientation: false, clearItem: true)
            isFullscreen = false
        } else {
            cleanup(restoreOrientation: false, clearItem: true)
        }
        finishDismiss()
    }

    private func finishDismiss() {
        if let onClose {
            onClose()
        } else {
            dismiss()
        }
    }

    private func toggleFullscreen(_ enter: Bool) {
        activeDropdown = nil
        showLandscapeEpisodesSheet = false
        if enter { showIntroSheet = false }
        showControls = true
        isFullscreen = enter
        if let scene = UIApplication.shared.connectedScenes.first as? UIWindowScene {
            let mask: UIInterfaceOrientationMask = enter ? .landscape : .allButUpsideDown
            scene.requestGeometryUpdate(.iOS(interfaceOrientations: mask)) { _ in }
        }
    }

    private var playerIntroSheet: some View {
        let base = launch.catalogItem ?? effectiveTitle
        let cover = !introCover.isEmpty ? introCover : (!base.cover.isEmpty ? base.cover : effectiveTitle.cover)
        let note = !introNote.isEmpty ? introNote : (!base.note.isEmpty ? base.note : effectiveTitle.note)
        let displayCountries = !introCountries.isEmpty ? introCountries : (!base.countries.isEmpty ? base.countries : effectiveTitle.countries)
        let displayActors = !introActors.isEmpty ? introActors : (!base.actors.isEmpty ? base.actors : effectiveTitle.actors)
        let displayIntro = !introText.isEmpty ? introText : (!base.summary.isEmpty ? base.summary : effectiveTitle.summary)

        return ZStack(alignment: .topTrailing) {
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    HStack(alignment: .top, spacing: 16) {
                        RemotePosterImage(urlString: cover, titleName: effectiveTitle.name, preferDouban: true)
                            .frame(width: 108, height: 156)
                            .clipShape(RoundedRectangle(cornerRadius: 12))

                        VStack(alignment: .leading, spacing: 0) {
                            Text(effectiveTitle.name)
                                .font(.system(size: 20, weight: .bold))
                                .foregroundStyle(inkColor)
                                .padding(.top, 2)
                                .padding(.trailing, 32)

                            if !note.isEmpty {
                                Text(note)
                                    .font(.system(size: 13))
                                    .foregroundStyle(secondaryColor)
                                    .padding(.top, 8)
                            }

                            if !displayCountries.isEmpty {
                                Text("制片国家/地区：\(displayCountries)")
                                    .font(.system(size: 13))
                                    .foregroundStyle(secondaryColor)
                                    .padding(.top, 8)
                            }

                            if !displayActors.isEmpty {
                                Text("主演：\(displayActors)")
                                    .font(.system(size: 13))
                                    .foregroundStyle(secondaryColor)
                                    .lineLimit(3)
                                    .padding(.top, 4)
                            }
                        }
                        Spacer(minLength: 0)
                    }

                    Text("简介")
                        .font(.system(size: 17, weight: .bold))
                        .foregroundStyle(inkColor)
                        .padding(.top, 18)
                        .padding(.bottom, 8)

                    Text(displayIntro.isEmpty ? (introLoading ? "正在读取简介…" : "暂无简介") : displayIntro)
                        .font(.system(size: 15))
                        .foregroundStyle(secondaryColor)
                        .lineSpacing(4)
                }
                .padding(.horizontal, 20)
                .padding(.top, 16)
                .padding(.bottom, 28)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(appBgColor)

            Button {
                withAnimation(.easeIn(duration: 0.20)) {
                    showIntroSheet = false
                }
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(secondaryColor)
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(NeutralPressButtonStyle(cornerRadius: 12))
            .padding(.top, 6)
            .padding(.trailing, 8)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(appBgColor)
    }

    private func loadIntroMetaIfNeeded() {
        let base = launch.catalogItem ?? effectiveTitle
        let workName = effectiveTitle.name.components(separatedBy: " · ").first ?? effectiveTitle.name
        let doubanId = base.key.hasPrefix("douban:") ? String(base.key.dropFirst(7)) : (base.remoteId.allSatisfy(\.isNumber) ? base.remoteId : "")
        let fetchKey = !doubanId.isEmpty ? "id:\(doubanId)" : "title:\(TextFormat.titleKey(workName))"
        guard !fetchKey.isEmpty, introFetchedKey != fetchKey else { return }
        introFetchedKey = fetchKey
        introLoading = true
        Task {
            let meta = await CatalogService.shared.fetchDoubanMeta(doubanId: doubanId.isEmpty ? nil : doubanId, title: workName)
            await MainActor.run {
                if !meta.intro.isEmpty { introText = meta.intro }
                if !meta.countries.isEmpty { introCountries = meta.countries }
                if !meta.actors.isEmpty { introActors = meta.actors }
                if !meta.note.isEmpty { introNote = meta.note }
                if !meta.cover.isEmpty { introCover = meta.cover }
                introLoading = false
            }
        }
    }

    @ViewBuilder
    private func landscapeEpisodesPanel(size: CGSize, safeInsets: EdgeInsets) -> some View {
        let panelHeight: CGFloat = max(160, floor(size.height * 0.5))
        let sidePad: CGFloat = max(8, max(safeInsets.leading, safeInsets.trailing))
        let bottomPad: CGFloat = safeInsets.bottom > 0 ? 6 : 4
        let innerPanelWidth: CGFloat = max(200, size.width - sidePad * 2)

        VStack(spacing: 0) {
            HStack(spacing: 0) {
                Text("选集 · \(currentLine?.name ?? "")")
                    .font(.system(size: 16, weight: .bold))
                    .foregroundStyle(inkColor)
                    .lineLimit(1)
                Spacer(minLength: 8)
                Button {
                    withAnimation(.easeIn(duration: 0.20)) {
                        showLandscapeEpisodesSheet = false
                    }
                } label: {
                    AndroidIcons.playerGlyph(.close, color: inkColor, scale: 0.72)
                }
                .buttonStyle(NeutralPressButtonStyle(cornerRadius: 12))
            }
            .padding(.leading, 16)
            .padding(.trailing, 4)
            .frame(height: 48)

            ScrollView {
                if let l = currentLine {
                    LazyVGrid(columns: androidEpisodeGridColumns(width: innerPanelWidth), spacing: 4) {
                        ForEach(Array(l.episodes.enumerated()), id: \.offset) { idx, ep in
                            let selected = idx == episodeIndex
                            Button {
                                episodeIndex = idx
                                withAnimation(.easeIn(duration: 0.20)) {
                                    showLandscapeEpisodesSheet = false
                                }
                                playCurrent(seekTo: 0)
                            } label: {
                                Text(ep.name)
                                    .font(.system(size: 12, weight: selected ? .bold : .regular))
                                    .foregroundStyle(selected ? episodeActiveTextColor : episodeInactiveTextColor)
                                    .lineLimit(2)
                                    .multilineTextAlignment(.center)
                                    .padding(.horizontal, 2)
                                    .frame(maxWidth: .infinity)
                                    .frame(height: 48)
                                    .background(selected ? episodeActiveBgColor : pillInactiveColor)
                                    .clipShape(RoundedRectangle(cornerRadius: 10))
                                    .overlay(
                                        RoundedRectangle(cornerRadius: 10)
                                            .stroke(selected ? episodeActiveBorderColor : .clear, lineWidth: 1.5)
                                    )
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.horizontal, 12)
                    .padding(.bottom, 10)
                }
            }
        }
        .frame(maxWidth: .infinity)
        .frame(height: panelHeight)
        .background(surfaceBgColor)
        .clipShape(RoundedRectangle(cornerRadius: 14))
        .overlay(
            RoundedRectangle(cornerRadius: 14)
                .stroke(borderStrokeColor, lineWidth: 1)
        )
        .shadow(color: .black.opacity(0.28), radius: 14, y: 4)
        .padding(.horizontal, sidePad)
        .padding(.bottom, bottomPad)
    }

    private var batchDownloadSheet: some View {
        NavigationStack {
            VStack(spacing: 0) {
                if let l = currentLine {
                    HStack {
                        AndroidTextButton(title: "全选", height: 40) {
                            selectedBatch = Set(0..<l.episodes.count)
                        }
                        AndroidTextButton(title: "清空", height: 40) {
                            selectedBatch.removeAll()
                        }
                        Spacer()
                        Text("已选 \(selectedBatch.count) 集")
                            .font(.system(size: 13))
                            .foregroundStyle(secondaryColor)
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 6)

                    ScrollView {
                        LazyVGrid(columns: [GridItem(.adaptive(minimum: 84), spacing: 8)], spacing: 8) {
                            ForEach(Array(l.episodes.enumerated()), id: \.offset) { idx, ep in
                                let picked = selectedBatch.contains(idx)
                                Button {
                                    if picked { selectedBatch.remove(idx) } else { selectedBatch.insert(idx) }
                                } label: {
                                    Text(ep.name)
                                        .font(.system(size: 12, weight: picked ? .bold : .regular))
                                        .foregroundStyle(picked ? episodeActiveTextColor : episodeInactiveTextColor)
                                        .lineLimit(2)
                                        .frame(maxWidth: .infinity)
                                        .frame(height: 48)
                                        .background(picked ? episodeActiveBgColor : pillInactiveColor)
                                        .clipShape(RoundedRectangle(cornerRadius: 10))
                                        .overlay(
                                            RoundedRectangle(cornerRadius: 10)
                                                .stroke(picked ? episodeActiveBorderColor : .clear, lineWidth: 1.5)
                                        )
                                }
                                .buttonStyle(.plain)
                            }
                        }
                        .padding(16)
                    }
                }
            }
            .background(appBgColor)
            .navigationTitle("批量下载选集")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { showBatchSheet = false }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("开始下载") {
                        if let l = currentLine {
                            for idx in selectedBatch.sorted() where idx < l.episodes.count {
                                let ep = l.episodes[idx]
                                downloader.enqueue(titleName: effectiveTitle.name, episodeName: ep.name, url: ep.url, cover: effectiveTitle.cover)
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

        timeObserver = player.addPeriodicTimeObserver(forInterval: CMTime(seconds: 0.5, preferredTimescale: 600), queue: .main) { time in
            if let item = player.currentItem {
                let dur = item.duration.seconds
                if dur.isFinite && dur > 0 {
                    durationSeconds = dur
                    if item.status == .readyToPlay && pendingResumeSeconds > 1 {
                        let target = min(pendingResumeSeconds, max(0, dur - 1))
                        pendingResumeSeconds = 0
                        currentSeconds = target
                        player.seek(to: CMTime(seconds: target, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
                    }
                }
                if item.status == .readyToPlay && player.timeControlStatus == .playing {
                    loadingText = ""
                    if let lineName = currentLine?.name, !lineName.isEmpty {
                        let titleObj = resolvedTitle ?? launch.title
                        let srcApi = launch.source?.api ?? titleObj.sourceApi
                        let pKey = "\(srcApi)|\(titleObj.name)|\(lineName)"
                        if savedPreferredLineKey != pKey {
                            savedPreferredLineKey = pKey
                            library.rememberPreferredLine(sourceApi: srcApi, titleName: titleObj.name, lineName: lineName)
                        }
                    }
                } else if player.timeControlStatus == .waitingToPlayAtSpecifiedRate {
                    loadingText = "正在缓冲视频…"
                } else if item.status == .failed {
                    handlePlaybackFailure(item: item, reasonPrefix: "原片源视频流异常")
                }
            }
            let sec = time.seconds
            if sec.isFinite && !isScrubbing && !isSeeking && durationSeconds > 0 && pendingResumeSeconds <= 0 {
                currentSeconds = max(0, sec)
            }
            isPlaying = player.timeControlStatus != .paused
            let curInt = Int(currentSeconds)
            if durationSeconds > 0 && curInt >= 5 && curInt % 15 == 0 && curInt != lastSavedBucket && isPlaying {
                lastSavedBucket = curInt
                saveWatch()
            }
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
                    let savedPrefLine = await MainActor.run {
                        library.preferredLine(sourceApi: src.api, titleName: targetItem.name)
                    }
                    let wantLineRaw = launch.resumeLineName.isEmpty ? savedPrefLine : launch.resumeLineName
                    let wantEpRaw = launch.resumeEpisodeName
                    var autoLineIdx = 0
                    if wantEpRaw.isEmpty && fetched.count > 1 {
                        let prefIdx = !wantLineRaw.isEmpty ? fetched.firstIndex(where: { TextFormat.titleKey($0.name) == TextFormat.titleKey(wantLineRaw) }) : nil
                        var checkOrder: [Int] = []
                        if let pi = prefIdx { checkOrder.append(pi) }
                        for idx in fetched.indices where idx != prefIdx { checkOrder.append(idx) }
                        for idx in checkOrder.prefix(6) {
                            if let ep0 = fetched[idx].episodes.first,
                               (try? await CatalogService.shared.probeSpeed(mediaUrl: ep0.url)) != nil {
                                autoLineIdx = idx
                                break
                            }
                        }
                    } else if !wantLineRaw.isEmpty,
                              let pi = fetched.firstIndex(where: { TextFormat.titleKey($0.name) == TextFormat.titleKey(wantLineRaw) }) {
                        autoLineIdx = pi
                    }
                    let chosenAutoLine = autoLineIdx
                    await MainActor.run {
                        resolvedTitle = targetItem
                        if !targetItem.cover.isEmpty {
                            library.updateCover(forTitleName: targetItem.name, cover: targetItem.cover)
                        }
                        lines = fetched
                        var targetLine = chosenAutoLine
                        var targetEp = 0
                        var targetSec = launch.startSeconds
                        let wantLine = TextFormat.titleKey(wantLineRaw)
                        let wantEp = TextFormat.titleKey(wantEpRaw)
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
                    // Seamless cross-source fallback if saved source host was reset/unavailable
                    await MainActor.run { loadingText = "原片源连接异常，正在自动切换可用片源…" }
                    if let fallback = await CatalogService.shared.findWorkingFallback(
                        titleName: launch.title.name,
                        excludeApi: src.api,
                        sources: library.sources
                    ) {
                        await MainActor.run {
                            var merged = fallback.title
                            if merged.cover.isEmpty { merged.cover = launch.title.cover }
                            resolvedTitle = merged
                            lines = fallback.lines
                            var targetLine = 0
                            var targetEp = 0
                            var targetSec = launch.startSeconds
                            let wantEp = TextFormat.titleKey(launch.resumeEpisodeName)
                            if !wantEp.isEmpty {
                                outer: for (li, l) in fallback.lines.enumerated() {
                                    for (ei, ep) in l.episodes.enumerated() {
                                        if TextFormat.titleKey(ep.name) == wantEp {
                                            targetLine = li; targetEp = ei
                                            break outer
                                        }
                                    }
                                }
                            } else {
                                targetSec = 0
                            }
                            lineIndex = targetLine; episodeIndex = targetEp
                            usedSourceFallback = true
                            playCurrent(seekTo: targetSec)
                        }
                    } else {
                        await MainActor.run {
                            loadingText = ""
                            errorText = error.localizedDescription
                        }
                    }
                }
            }
        } else if !launch.isOffline {
            Task {
                await MainActor.run { loadingText = "原片源未启用，正在自动切换可用片源…" }
                if let fallback = await CatalogService.shared.findWorkingFallback(
                    titleName: launch.title.name,
                    excludeApi: "",
                    sources: library.sources
                ) {
                    await MainActor.run {
                        guard !isClosed else { return }
                        var merged = fallback.title
                        if merged.cover.isEmpty { merged.cover = launch.title.cover }
                        resolvedTitle = merged
                        lines = fallback.lines
                        var targetLine = 0
                        var targetEp = 0
                        var targetSec = launch.startSeconds
                        let wantEp = TextFormat.titleKey(launch.resumeEpisodeName)
                        if !wantEp.isEmpty {
                            outer: for (li, l) in fallback.lines.enumerated() {
                                for (ei, ep) in l.episodes.enumerated() {
                                    if TextFormat.titleKey(ep.name) == wantEp {
                                        targetLine = li; targetEp = ei
                                        break outer
                                    }
                                }
                            }
                        } else {
                            targetSec = 0
                        }
                        lineIndex = targetLine; episodeIndex = targetEp
                        usedSourceFallback = true
                        playCurrent(seekTo: targetSec)
                    }
                } else {
                    await MainActor.run {
                        guard !isClosed else { return }
                        loadingText = ""
                        errorText = "暂未找到可用片源，请点击换源手动选择"
                    }
                }
            }
        }
    }

    private func handlePlaybackFailure(item: AVPlayerItem?, reasonPrefix: String) {
        guard !isClosed else { return }
        if let ep = currentEpisode, !ep.url.hasPrefix("/"), !ep.url.contains("127.0.0.1") {
            if liveHandle != nil, !usedDirectFallback {
                // Local HLS proxy failed (e.g. special manifest/discontinuity/fMP4): retry direct native AVPlayer before abandoning this fast source
                usedDirectFallback = true
                playCurrent(seekTo: max(currentSeconds, pendingResumeSeconds), forceProxy: false, bypassProxy: true)
                return
            }
            if liveHandle == nil, !usedProxyFallback {
                // Direct native AVPlayer failed (e.g. self-signed TLS cert): retry via permissive local proxy
                usedProxyFallback = true
                playCurrent(seekTo: max(currentSeconds, pendingResumeSeconds), forceProxy: true, bypassProxy: false)
                return
            }
        }
        let errMsg = item?.error?.localizedDescription ?? "视频加载失败，请切换线路或片源"
        guard !usedSourceFallback && !launch.isOffline else {
            loadingText = ""
            errorText = errMsg
            return
        }
        usedSourceFallback = true
        playWatchdogToken += 1
        statusObservation?.invalidate()
        statusObservation = nil
        player.pause()
        liveHandle?.close()
        liveHandle = nil
        let resumeSec = max(currentSeconds, pendingResumeSeconds)
        let wantEpName = currentEpisode?.name ?? launch.resumeEpisodeName
        let exclude = effectiveTitle.sourceApi.isEmpty ? (launch.source?.api ?? "") : effectiveTitle.sourceApi
        loadingText = "\(reasonPrefix)，正在自动切换可用片源…"
        errorText = ""
        Task {
            if let fallback = await CatalogService.shared.findWorkingFallback(
                titleName: effectiveTitle.name,
                excludeApi: exclude,
                sources: library.sources
            ) {
                await MainActor.run {
                    guard !isClosed else { return }
                    var merged = fallback.title
                    if merged.cover.isEmpty { merged.cover = effectiveTitle.cover }
                    resolvedTitle = merged
                    lines = fallback.lines
                    var targetLine = 0
                    var targetEp = 0
                    let wantEp = TextFormat.titleKey(wantEpName)
                    if !wantEp.isEmpty {
                        outer: for (li, l) in fallback.lines.enumerated() {
                            for (ei, ep) in l.episodes.enumerated() {
                                if TextFormat.titleKey(ep.name) == wantEp {
                                    targetLine = li; targetEp = ei
                                    break outer
                                }
                            }
                        }
                    }
                    lineIndex = targetLine; episodeIndex = targetEp
                    playCurrent(seekTo: resumeSec)
                }
            } else {
                await MainActor.run {
                    guard !isClosed else { return }
                    loadingText = ""
                    errorText = errMsg
                }
            }
        }
    }

    private func playCurrent(seekTo startSec: Double, forceProxy: Bool = false, bypassProxy: Bool = false) {
        guard !isClosed, let ep = currentEpisode else { return }
        if !forceProxy && !bypassProxy {
            usedProxyFallback = false
            usedDirectFallback = false
        }
        statusObservation?.invalidate()
        statusObservation = nil
        playWatchdogToken += 1
        let myWatchdog = playWatchdogToken
        if let obs = endObserver {
            NotificationCenter.default.removeObserver(obs)
            endObserver = nil
        }
        player.pause()
        liveHandle?.close()
        liveHandle = nil
        frameGrabber?.release()
        frameGrabber = FrameThumbnailGrabber(mediaURL: ep.url)
        previewImage = nil
        errorText = ""
        loadingText = "正在缓冲视频…"
        durationSeconds = 0
        currentSeconds = 0
        isSeeking = false
        seekToken += 1
        pendingResumeSeconds = startSec > 1 ? startSec : 0

        let playURL: URL
        if ep.url.hasPrefix("/") {
            playURL = URL(fileURLWithPath: ep.url)
        } else if let localDl = downloader.find(titleName: effectiveTitle.name, episodeName: ep.name),
                  (localDl.status == "done" || localDl.status == "downloading"),
                  let localStream = downloader.streamURL(for: localDl.id) {
            playURL = localStream
        } else if !bypassProxy, (forceProxy || ep.url.lowercased().contains(".m3u8")),
                  let handle = downloader.openLiveStream(mediaUrl: ep.url, startSeconds: startSec) {
            liveHandle = handle
            playURL = handle.url
        } else if let u = URL(string: ep.url) {
            // Direct native AVPlayer streaming for instant first-frame playback (falls back to local proxy automatically if TLS/cert fails)
            playURL = u
        } else {
            errorText = "播放地址无效"
            loadingText = ""
            return
        }

        let item = AVPlayerItem(url: playURL)
        item.preferredForwardBufferDuration = 2.0
        item.canUseNetworkResourcesForLiveStreamingWhilePaused = true
        endObserver = NotificationCenter.default.addObserver(forName: .AVPlayerItemDidPlayToEndTime, object: item, queue: .main) { _ in
            guard !isClosed, player.currentItem === item, let l = currentLine else { return }
            saveWatch()
            if episodeIndex + 1 < l.episodes.count {
                episodeIndex += 1
                playCurrent(seekTo: 0)
            } else {
                isPlaying = false
                loadingText = "播放结束"
            }
        }
        statusObservation = item.observe(\.status, options: [.new]) { observedItem, _ in
            if observedItem.status == .failed {
                DispatchQueue.main.async {
                    guard !isClosed, player.currentItem === observedItem else { return }
                    handlePlaybackFailure(item: observedItem, reasonPrefix: "原片源视频流异常")
                }
            }
        }
        player.replaceCurrentItem(with: item)
        player.playImmediately(atRate: playbackRate)
        isPlaying = true
        if !launch.isOffline {
            DispatchQueue.main.asyncAfter(deadline: .now() + 10.0) {
                guard !isClosed, playWatchdogToken == myWatchdog, player.currentItem === item else { return }
                let stuck = (item.status == .failed) || (durationSeconds <= 0 && player.timeControlStatus != .playing)
                if stuck {
                    handlePlaybackFailure(item: item, reasonPrefix: "原片源缓冲超时")
                }
            }
        }
    }

    private func handleDoubleTap(at location: CGPoint, width: CGFloat) {
        if activeDropdown != nil {
            activeDropdown = nil
            return
        }
        let x = location.x
        if x >= width * 0.20 && x <= width * 0.80 {
            togglePlay()
            return
        }
        guard durationSeconds > 0 else { return }
        let step = x < width * 0.20 ? -5 : 5
        let now = ProcessInfo.processInfo.systemUptime
        let base: Double
        if now - doubleTapAt <= 1.0 {
            base = doubleTapTarget
            doubleTapDelta = (doubleTapDelta * step > 0) ? (doubleTapDelta + step) : step
        } else {
            base = currentSeconds
            doubleTapDelta = step
        }
        let target = max(0, min(durationSeconds, base + Double(step)))
        doubleTapAt = now
        doubleTapTarget = target
        seekTo(target)

        let shown = doubleTapDelta
        gestureHint = shown > 0 ? "+\(shown)s" : "\(shown)s"
        doubleTapHideTask?.cancel()
        doubleTapHideTask = Task {
            try? await Task.sleep(nanoseconds: 700_000_000)
            guard !Task.isCancelled else { return }
            await MainActor.run {
                if !isHolding2x && dragMode == 0 {
                    gestureHint = ""
                }
            }
        }
    }

    private func togglePlay() {
        if player.timeControlStatus != .paused {
            player.pause()
            isPlaying = false
            saveWatch()
        } else {
            player.playImmediately(atRate: playbackRate)
            isPlaying = true
        }
    }

    private func seekTo(_ sec: Double) {
        let clamped = max(0, min(durationSeconds, sec))
        currentSeconds = clamped
        isSeeking = true
        seekToken += 1
        let token = seekToken
        player.seek(to: CMTime(seconds: clamped, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero) { _ in
            DispatchQueue.main.async {
                if seekToken == token {
                    isSeeking = false
                }
            }
        }
    }

    private func saveWatch() {
        guard let ep = currentEpisode, !launch.isOffline else { return }
        var itemToSave = effectiveTitle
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

    private func cleanup(restoreOrientation: Bool = true, clearItem: Bool = true) {
        if isClosed {
            if clearItem {
                player.replaceCurrentItem(with: nil)
            }
            return
        }
        isClosed = true
        doubleTapHideTask?.cancel()
        doubleTapHideTask = nil
        if restoreOrientation && isFullscreen { toggleFullscreen(false) }
        saveWatch()
        library.triggerAutoSyncIfEnabled()
        if let obs = timeObserver {
            player.removeTimeObserver(obs)
            timeObserver = nil
        }
        if let obs = endObserver {
            NotificationCenter.default.removeObserver(obs)
            endObserver = nil
        }
        player.pause()
        pipController.release()
        if clearItem {
            player.replaceCurrentItem(with: nil)
        }
        frameGrabber?.release()
        frameGrabber = nil
        liveHandle?.close()
        liveHandle = nil
    }

    private func requestPreviewFrame(at sec: Double) {
        guard let grabber = frameGrabber else { return }
        if let cached = grabber.getCached(sec) {
            previewImage = cached
            return
        }
        grabber.request(sec) { img in
            if isScrubbing {
                previewImage = img
            }
        }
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
            previewFromSlider = false
            scrubSeconds = next
            requestPreviewFrame(at: next)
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
            frameGrabber?.cancelPending()
            seekTo(scrubSeconds)
            isScrubbing = false
            previewImage = nil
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
}

/// Self-contained 48x48 label so download progress ticks never invalidate PlayerScreen's GeometryReader/AVPlayer tree.
private struct PlayerDownloadLabelView: View {
    let titleName: String
    let episodeName: String
    @State private var labelText = "下载"

    var body: some View {
        Text(labelText)
            .font(.system(size: 12))
            .foregroundStyle(brandBlue)
            .frame(width: 48, height: 48)
            .contentShape(Rectangle())
            .task(id: "\(titleName)|\(episodeName)") {
                while !Task.isCancelled {
                    let next = currentLabel()
                    if next != labelText { labelText = next }
                    try? await Task.sleep(nanoseconds: 400_000_000)
                }
            }
    }

    private func currentLabel() -> String {
        if let t = DownloadEngine.shared.find(titleName: titleName, episodeName: episodeName) {
            switch t.status {
            case "done": return "已下载"
            case "downloading": return "\(Int(t.progress.rounded()))%"
            case "queued": return "排队"
            default: break
            }
        }
        return "下载"
    }
}
