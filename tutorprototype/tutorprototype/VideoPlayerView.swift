/*
 VideoPlayerView — UI only
 - Created with a ViewModel (dependency injection only)
 - Binds to @Published state; emits user intents via ViewModel API
 - Contains no playback logic, no timers; draws timeline/controls only
 */
import AVFoundation
import CoreMedia
import SwiftUI
import UIKit

public struct VideoPlayerView: View {
    @ObservedObject private var viewModel: VideoPlayerViewModel
    // Expose a weak accessor for coordinator flush without strong retain cycles
    var viewModelRef: VideoPlayerViewModel { viewModel }

    // Orientation model
    public enum Orientation { case portrait, landscape }

    // Relative anchor within the view (0...1 in both axes)
    public struct Anchor: Equatable {
        public let x: CGFloat
        public let y: CGFloat
        public init(x: CGFloat, y: CGFloat) { self.x = x
            self.y = y
        }
    }

    // Layout spec containing relative anchors for key UI nodes
    public struct LayoutSpec: Equatable {
        public let controlsAnchor: Anchor
        public let timelineAnchor: Anchor
        public init(controlsAnchor: Anchor, timelineAnchor: Anchor) {
            self.controlsAnchor = controlsAnchor
            self.timelineAnchor = timelineAnchor
        }
    }

    // Layout specs (injected/built at init)
    private let portraitSpec: LayoutSpec
    private let landscapeSpec: LayoutSpec

    enum DragMode { case inactive, scrubbing, zooming }

    // View state
    @State private var orientation: Orientation
    @State private var activeSpec: LayoutSpec
    @State private var dragStartProgress: Double? = nil
    @State private var lastScrubTime: Date = .init()
    @State private var gestureStartZoomScale: Double = 1.0
    @State private var timelineDragMode: DragMode = .inactive

    // State for new UI
    @State private var showingSettings = false
    @State private var showingAddTag = false
    @State private var newTagName = ""
    @State private var newTagNotes = ""

    // Tag editing state
    @State private var showingEditTag = false
    @State private var editingTagId: UUID? = nil
    @State private var editTagName: String = ""
    @State private var editTagNotes: String = ""

    // Transient note banner
    @State private var noteBannerText: String = ""
    @State private var noteBannerVisible: Bool = false

    // Inline dropdown for many tags
    @State private var isTagsDropdownOpen: Bool = false

    // Remember last non-zero playback rate for display while paused
    @State private var lastNonZeroRate: Float = 1.0

    // Top-bar audio controls
    @State private var showVolumeSlider: Bool = false
    @State private var localVolume: Float = 1.0
    @State private var lastNonZeroVolume: Float = 1.0

    // Flag to indicate if heavy UI elements are ready to be rendered
    @State private var postAppearReady: Bool = false

    // Video name for title
    @State private var videoName: String = "Video Player"

    // Metadata for settings
    @State private var createdAtText: String = ""
    @State private var durationText: String = ""

    // Video pinch-zoom & pan (step 1)
    @State private var videoZoomScale: CGFloat = 1.0
    @State private var videoOffset: CGSize = .zero
    @State private var isPinching: Bool = false
    @State private var isPanning: Bool = false

    // State for pinch gesture anchor point
    @State private var pinchAnchor: CGPoint = .zero
    @State private var pinchStartVideoZoomScale: CGFloat = 1.0
    @State private var pinchStartVideoOffset: CGSize = .zero
    @State private var pinchRecognizerScale: CGFloat = 1.0

    // State for pan gesture
    @State private var panTranslation: CGSize = .zero
    @State private var panStartVideoOffset: CGSize = .zero
    // Pan rebase snapshot to compute residual on PanEnd after PinchEnd
    @State private var panRebaseTranslation: CGSize = .zero
    // Debug: last observed pinch centroid (for end-of-gesture logs)
    @State private var lastPinchLocation: CGPoint = .zero

    // Debug: last logged spec to coalesce logs
    @State private var showOnboarding: Bool

    @StateObject private var onboardingPM = OnboardingPositionManager()
    @State private var layoutDebouncer = LayoutUpdateDebouncer()

    public init(viewModel: VideoPlayerViewModel) {
        self.viewModel = viewModel
        // Build layout specs (could be config-driven; constants for now)
        let portrait = LayoutSpec(
            controlsAnchor: Anchor(x: 0.5, y: 0.90),
            timelineAnchor: Anchor(x: 0.5, y: 0.80)
        )
        let landscape = LayoutSpec(
            controlsAnchor: Anchor(x: 0.5, y: 0.90),
            timelineAnchor: Anchor(x: 0.5, y: 0.75)
        )
        self.portraitSpec = portrait
        self.landscapeSpec = landscape
        // Initial states
        self._orientation = State(initialValue: .portrait)
        self._activeSpec = State(initialValue: portrait)
        self._showOnboarding = State(initialValue: viewModel.onboard)
    }

    public var body: some View {
        GeometryReader { proxy in
            ZStack {
                // Lightweight placeholder first; real player swaps in immediately after appear
                if postAppearReady {
                    playerLayer(proxy: proxy)
                } else {
                    Color.black
                        .overlay(
                            ProgressView().progressViewStyle(CircularProgressViewStyle(tint: .white))
                        )
                }

                // Container size updates for positioning engine
                Color.clear
                    .frame(width: 0, height: 0)
                    .onAppear { onboardingPM.updateContainerSize(proxy.size) }
                    .onChange(of: orientation) { _ in onboardingPM.updateContainerSize(proxy.size) }

                // Gesture overlay: refined pinch-centroid + double-tap
                // we need to put the gesture capture view on top of the player layer, to manage the gesture recognition
                GestureCaptureView(
                    // the issue of pan and pinch is that when the pinch ends, the pan is not reset, so the pan is
                    // applied to the video offset
                    // so we need to reset the pan when the pinch ends

                    // also, in real case, each gesture action always contains both pinch and pan( there must be slight
                    // movement)
                    // which mean that within one action( before release the fingers), the pan and pinch are always
                    // happening alternately and together
                    // so we need to handle the situation to reset the pan when the pinch ends, vice versa
                    onPinchBegan: { location in
                        isPinching = true
                        pinchRecognizerScale = 1.0
                        pinchStartVideoZoomScale = videoZoomScale
                        pinchStartVideoOffset = videoOffset
                        pinchAnchor = location
                    },
                    onPinchChanged: { scale, location in
                        pinchRecognizerScale = scale
                        lastPinchLocation = location
                    },
                    // the key issue is on the end of the gesture

                    onPinchEnded: { finalScale in
                        // Calculate final state using the same logic as the live preview
                        let finalZoomScale = max(1.0, min(4.0, pinchStartVideoZoomScale * finalScale))
                        var finalOffset: CGSize

                        let viewSize = proxy.size
                        let contentAnchor = CGPoint(
                            x: (pinchAnchor.x - pinchStartVideoOffset.width - viewSize.width / 2) /
                                pinchStartVideoZoomScale + viewSize.width / 2,
                            y: (pinchAnchor.y - pinchStartVideoOffset.height - viewSize.height / 2) /
                                pinchStartVideoZoomScale + viewSize.height / 2
                        )
                        let pinchOffsetX = pinchAnchor
                            .x - (contentAnchor.x - viewSize.width / 2) * finalZoomScale - viewSize.width / 2
                        let pinchOffsetY = pinchAnchor
                            .y - (contentAnchor.y - viewSize.height / 2) * finalZoomScale - viewSize.height / 2
                        finalOffset = CGSize(width: pinchOffsetX, height: pinchOffsetY)

                        // If panning was also happening, add its translation
                        if isPanning {
                            finalOffset.width += panTranslation.width
                            finalOffset.height += panTranslation.height
                        }

                        // Log preview (pre-clamp) vs committed (post-clamp)
                        let previewBeforeClamp = finalOffset
                        // Commit final state
                        videoZoomScale = finalZoomScale
                        videoOffset = clampOffset(finalOffset, scale: finalZoomScale, viewSize: viewSize)
                        print(
                            "[PinchEnd] anchor=\(pinchAnchor) centroid=\(lastPinchLocation) scale=\(finalZoomScale) previewOffset=\(previewBeforeClamp) committedOffset=\(videoOffset) panTranslation=\(panTranslation)"
                        )

                        // Reset pinch state
                        isPinching = false
                        pinchRecognizerScale = 1.0

                        // If panning ended, its state is reset in onPanEnded.
                        // If it's still ongoing, we need to update its base offset so it continues smoothly.
                        if isPanning {
                            panStartVideoOffset = videoOffset
                            panRebaseTranslation = panTranslation
                            panTranslation = .zero
                        }
                    },
                    onDoubleTapAt: { _ in
                        // Toggle 1.0 <-> 2.0 around tap location
                        let targetScale: CGFloat = (videoZoomScale <= 1.01) ? 2.0 : 1.0
                        if targetScale == 1.0 {
                            videoZoomScale = 1.0
                            videoOffset = .zero
                        } else {
                            // Center-anchored toggle
                            videoZoomScale = targetScale
                            videoOffset = clampOffset(videoOffset, scale: targetScale, viewSize: proxy.size)
                        }
                    },
                    // single tap( to hide controls)
                    onSingleTap: {
                        if isPinching || isPanning || showingSettings { return }
                        if showVolumeSlider {
                            withAnimation { showVolumeSlider = false }
                            return
                        }
                        if isTagsDropdownOpen {
                            isTagsDropdownOpen = false
                            return
                        }
                        viewModel.controlsVisible.toggle()
                    },
                    onTwoFingerDoubleTap: {
                        // Reset
                        videoZoomScale = 1.0
                        videoOffset = .zero
                    },
                    onPanChanged: { translation in
                        if !isPanning {
                            isPanning = true
                            panStartVideoOffset = videoOffset
                        }
                        panTranslation = translation
                    },
                    onPanEnded: { translation in
                        var finalOffset = panStartVideoOffset
                        // If a pinch is active, the base offset for the pan is the one being calculated by the pinch
                        if isPinching {
                            let currentScale = pinchStartVideoZoomScale * pinchRecognizerScale
                            let viewSize = proxy.size
                            let contentAnchor = CGPoint(
                                x: (pinchAnchor.x - pinchStartVideoOffset.width - viewSize.width / 2) /
                                    pinchStartVideoZoomScale + viewSize.width / 2,
                                y: (pinchAnchor.y - pinchStartVideoOffset.height - viewSize.height / 2) /
                                    pinchStartVideoZoomScale + viewSize.height / 2
                            )
                            let pinchOffsetX = pinchAnchor
                                .x - (contentAnchor.x - viewSize.width / 2) * currentScale - viewSize.width / 2
                            let pinchOffsetY = pinchAnchor
                                .y - (contentAnchor.y - viewSize.height / 2) * currentScale - viewSize.height / 2
                            finalOffset = CGSize(width: pinchOffsetX, height: pinchOffsetY)
                        }

                        finalOffset.width += translation.width
                        finalOffset.height += translation.height

                        // Clamp with the correct scale. If pinching, use the live pinch scale.
                        let scaleForClamping = isPinching ? (pinchStartVideoZoomScale * pinchRecognizerScale) :
                            videoZoomScale
                        // If we re-based during pinch end, subtract rebase to avoid double-applying
                        let residual = CGSize(width: translation.width - panRebaseTranslation.width,
                                              height: translation.height - panRebaseTranslation.height)
                        var previewBeforeClamp = finalOffset
                        previewBeforeClamp.width = previewBeforeClamp.width - translation.width + residual.width
                        previewBeforeClamp.height = previewBeforeClamp.height - translation.height + residual.height
                        videoOffset = clampOffset(previewBeforeClamp, scale: scaleForClamping, viewSize: proxy.size)
                        print(
                            "[PanEnd] translation=\(translation) rebase=\(panRebaseTranslation) residual=\(residual) scaleForClamp=\(scaleForClamping) previewOffset=\(previewBeforeClamp) committedOffset=\(videoOffset) isPinching=\(isPinching)"
                        )

                        isPanning = false
                        panTranslation = .zero
                        panRebaseTranslation = .zero

                        // If pinch is still ongoing, re-base it on the new committed state
                        if isPinching {
                            pinchStartVideoZoomScale = scaleForClamping
                            pinchStartVideoOffset = videoOffset
                            pinchRecognizerScale = 1.0
                        }
                    }
                )
                .allowsHitTesting(true)

                // Top-center transient note banner
                VStack {
                    if noteBannerVisible, !noteBannerText.isEmpty {
                        Text(noteBannerText)
                            .font(.subheadline)
                            .foregroundColor(.white)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 8)
                            .background(Color.black.opacity(0.7))
                            .cornerRadius(8)
                            .transition(.opacity)
                            .padding(.top, proxy.safeAreaInsets.top + 8)
                    }
                    Spacer()
                }
                .animation(.easeInOut(duration: 0.25), value: noteBannerVisible)

                // Heavy UI (controls, timeline, tag UIs) gated until after first frame
                if postAppearReady {
                    mainOverlayUI(proxy: proxy)
                }
            }
            .coordinateSpace(name: "VideoPlayerRoot")
            .background(Color.black)
            .ignoresSafeArea()
        }
        .onAppear {
            updateOrientationFromInterface()
            let v = viewModel.renderPlayer.volume
            localVolume = v
            if v > 0 { lastNonZeroVolume = v }
            Task { await loadVideoName() }
            Task { await loadMetadataForSettings() }
        }

        .onReceive(NotificationCenter.default.publisher(for: UIDevice.orientationDidChangeNotification)) { _ in
            updateOrientationFromInterface()
        }
        .onChange(of: viewModel.state.rate) { newRate in if newRate > 0.001 { lastNonZeroRate = newRate } }
        .task {
            // Defer heavy UI swap until after first frame to improve perceived responsiveness
            await MainActor.run { postAppearReady = true }
        }
        .onPreferenceChange(TargetElementPreferenceKey.self) { dict in
            onboardingPM.updateTargetPositions(dict)
        }
        .overlay(modalOverlays())
    }

    @ViewBuilder
    private func mainOverlayUI(proxy: GeometryProxy) -> some View {
        // Heavy UI (controls, timeline, tag UIs) gated until after first frame
        VStack {
            // --- Top Bar: Title, Settings, Add Tag ---
            HStack {
                Button(action: { print("[VideoPlayerView] Back tapped")
                    viewModel.exit()
                }) {
                    Image(systemName: "chevron.backward")
                        .foregroundColor(.white)
                        .font(.system(size: 24, weight: .medium))
                        .padding(8)
                }
                
                if !viewModel.segmentInfoText.isEmpty {
                    Text(viewModel.segmentInfoText)
                        .font(.system(size: 14, weight: .bold))
                        .foregroundColor(.white)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(Color.black.opacity(0.5))
                        .cornerRadius(4)
                }
                
                Spacer()
                if videoZoomScale > 1.001 || abs(gestureStartZoomScale - 1.0) > 0.001 || abs(videoOffset.width) > 0.5 ||
                    abs(videoOffset.height) > 0.5 || abs(panTranslation.width) > 0.5 || abs(panTranslation.height) >
                    0.5
                {
                    Button(action: {
                        videoZoomScale = 1.0
                        videoOffset = .zero
                    }) {
                        Text("Reset Zoom")
                            .foregroundColor(.white)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6)
                            .background(Color(hex: "#FF6A3D"))
                            .cornerRadius(8)
                    }
                }
                PositionTrackingView(id: "add-tag-button") {
                    Button(action: { if showingAddTag { showingAddTag = false
                        newTagName = ""
                        newTagNotes = ""
                    } else { showingAddTag = true } }) {
                        Image(systemName: "tag.fill")
                            .foregroundColor(.white)
                    }
                }
                .padding(.horizontal, 8)

                ZStack(alignment: .top) {
                    Button(action: { toggleMuteTop() }) {
                        Image(systemName: (localVolume <= 0.001) ? "speaker.slash.fill" : "speaker.wave.2.fill")
                            .foregroundColor(.white)
                            .frame(width: 28, height: 28)
                    }
                    // comment the volume slider for now
                    /* .simultaneousGesture(LongPressGesture(minimumDuration: 0.4).onEnded { _ in
                         withAnimation { showVolumeSlider.toggle() }
                     })
                     if showVolumeSlider {
                         verticalVolumeSliderTop()
                             .offset(y: 30)
                             .transition(.opacity)
                     }*/
                }
                .padding(.horizontal, 8)
                PositionTrackingView(id: "settings-button") {
                    Button(action: {
                        withAnimation { showingSettings.toggle() }
                    }) {
                        Image(systemName: "gearshape.fill")
                            .foregroundColor(.white)
                    }
                }
                // Inline overlay used instead of system sheet
            }
            .padding(.horizontal)
            .padding(.top, proxy.safeAreaInsets.top + (orientation == .landscape ? 20 : 0))

            // --- Tag List ---
            if viewModel.tags.count <= 4 {
                if !viewModel.tags.isEmpty {
                    tagListView()
                        .padding(.horizontal)
                }
            } else {
                HStack {
                    Button(action: { withAnimation { isTagsDropdownOpen.toggle() } }) {
                        Text("Tags list")
                            .foregroundColor(.white)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6)
                            .background(Color.blue.opacity(0.7))
                            .cornerRadius(8)
                    }
                    .simultaneousGesture(LongPressGesture(minimumDuration: 0.01))
                    Spacer()
                }
                .padding(.horizontal)
                if isTagsDropdownOpen {
                    HStack {
                        tagsDropdownView()
                            .frame(maxWidth: min(proxy.size.width * 0.6, 280), alignment: .leading)
                        Spacer()
                    }
                    .padding(.horizontal)
                    .transition(.opacity)
                }
            }

            Spacer()

            if !showingSettings {
                ControlsOverlay(
                    viewModel: viewModel,
                    spec: activeSpec,
                    timelineWidth: proxy.size.width,
                    onShowNote: { text in
                        showNoteBanner(text)
                    }
                )
            }
        }
        .opacity(viewModel.controlsVisible ? 1.0 : 0.0)
        .allowsHitTesting(viewModel.controlsVisible)
        .animation(.easeInOut(duration: 0.2), value: viewModel.controlsVisible)

        // Edge jump buttons shown only when AB loop inactive
        if !viewModel.isABLoopActive, !showingSettings {
            HStack {
                Button(action: { viewModel.jumpBackward() }) { jumpIconView(isForward: false) }
                    .background(Color.black.opacity(0.4))
                    .clipShape(Capsule())
                    .padding(.leading, orientation == .landscape ? 40 : 8)
                Spacer()
                Button(action: { viewModel.jumpForward() }) { jumpIconView(isForward: true) }
                    .background(Color.black.opacity(0.4))
                    .clipShape(Capsule())
                    .padding(.trailing, orientation == .landscape ? 40 : 8)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
            .transition(.opacity)
        }
    }

    @ViewBuilder
    private func modalOverlays() -> some View {
        Group {
            if showingAddTag { addTagOverlay() }
            if showingEditTag { editTagOverlay() }
            if showingSettings { settingsOverlayCard() }
            if showOnboarding { OnboardingOverlayView(isPresented: $showOnboarding, manager: onboardingPM) }
        }
    }

    private func playerLayer(proxy: GeometryProxy) -> some View {
        // Determine the live scale, starting with the committed scale
        var currentScale = videoZoomScale
        if isPinching {
            currentScale = pinchStartVideoZoomScale * pinchRecognizerScale
        }

        // Determine the live offset
        var currentOffset = videoOffset
        if isPinching {
            let viewSize = proxy.size
            let halfW = viewSize.width / 2
            let halfH = viewSize.height / 2

            let baseX = pinchAnchor.x - pinchStartVideoOffset.width - halfW
            let baseY = pinchAnchor.y - pinchStartVideoOffset.height - halfH

            let contentAnchorX = baseX / pinchStartVideoZoomScale + halfW
            let contentAnchorY = baseY / pinchStartVideoZoomScale + halfH
            let contentXFromCenter = contentAnchorX - halfW
            let contentYFromCenter = contentAnchorY - halfH

            let pinchOffsetX = pinchAnchor.x - contentXFromCenter * currentScale - halfW
            let pinchOffsetY = pinchAnchor.y - contentYFromCenter * currentScale - halfH
            currentOffset = CGSize(width: pinchOffsetX, height: pinchOffsetY)
        }

        if isPanning {
            // Add pan translation to the current offset (whether it's from pinch or the base)
            currentOffset.width += panTranslation.width
            currentOffset.height += panTranslation.height
        }

        let scaleX = viewModel.isMirrored ? -currentScale : currentScale
        let clampedOffset = clampOffset(currentOffset, scale: currentScale, viewSize: proxy.size)

        return PlayerLayerView(player: viewModel.renderPlayer)
            .scaleEffect(x: scaleX, y: currentScale, anchor: .center)
            .offset(clampedOffset)
            .clipped()
            .allowsHitTesting(false)
    }

    private func loadVideoName() async {
        let name = await viewModel.getVideoName()
        await MainActor.run {
            videoName = name
        }
    }

    private func loadMetadataForSettings() async {
        // created/import date
        let created = await viewModel.getCreatedAt()
        // duration from engine state
        let durationSeconds = viewModel.state.duration
        let durationString: String = {
            if durationSeconds <= 0 { return "--" }
            let formatter = DateComponentsFormatter()
            formatter.allowedUnits = [.hour, .minute, .second]
            formatter.zeroFormattingBehavior = .pad
            return formatter.string(from: durationSeconds) ?? String(format: "%.0fs", durationSeconds)
        }()
        let createdString: String = {
            guard let d = created else { return "--" }
            let df = DateFormatter()
            df.dateStyle = .medium
            df.timeStyle = .short
            return df.string(from: d)
        }()
        await MainActor.run {
            self.createdAtText = createdString
            self.durationText = durationString
        }
    }

    // Clamp offset so panned content stays within bounds for the given scale
    private func clampOffset(_ offset: CGSize, scale: CGFloat, viewSize: CGSize) -> CGSize {
        let scaledWidth = viewSize.width * scale
        let scaledHeight = viewSize.height * scale
        let maxX = max(0, (scaledWidth - viewSize.width) / 2)
        let maxY = max(0, (scaledHeight - viewSize.height) / 2)
        let clampedX = min(max(offset.width, -maxX), maxX)
        let clampedY = min(max(offset.height, -maxY), maxY)
        return CGSize(width: clampedX, height: clampedY)
    }

    // Fallback to generic symbols for seconds that lack numbered variants (e.g., 1s, 2s)
    private func backSymbolName() -> String {
        let seconds = Int(viewModel.jumpRangeSeconds)
        switch seconds {
        case 5: return "gobackward.5"
        default: return "gobackward"
        }
        
    }

    private func forwardSymbolName() -> String {
        let seconds = Int(viewModel.jumpRangeSeconds)
        switch seconds {
        case 5: return "goforward.5"
        default: return "goforward"
        }
        
    }

    private func jumpIconView(isForward: Bool) -> some View {
        let seconds = Int(viewModel.jumpRangeSeconds)
        return HStack(spacing: 6) {
            if isForward {
                Text("\(seconds)")
                    .font(.system(size: 13, weight: .bold))
                    .foregroundColor(.white)
                Image(systemName: "arrow.forward")
                    .foregroundColor(.white)
            } else {
                Image(systemName: "arrow.backward")
                    .foregroundColor(.white)
                Text("\(seconds)")
                    .font(.system(size: 13, weight: .bold))
                    .foregroundColor(.white)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
    }

    private func updateOrientationFromInterface() {
        // Prefer interface orientation from the active key window's scene
        guard let windowScene = UIApplication.shared.connectedScenes
            .compactMap({ $0 as? UIWindowScene })
            .first(where: { $0.activationState == .foregroundActive })
        else { return }
        let io = windowScene.interfaceOrientation
        let previous = orientation
        switch io {
        case .landscapeLeft, .landscapeRight:
            orientation = .landscape
            activeSpec = landscapeSpec
        case .portrait, .portraitUpsideDown:
            orientation = .portrait
            activeSpec = portraitSpec
        default:
            // Ignore unknown and other non-UI orientations
            return
        }
        if previous != orientation {
            print("[VideoPlayerView] Layout switched: \(previous) -> \(orientation)")
        }
    }

    // legacy settings overlay removed; using settingsOverlayCard()

    private func addTagView() -> some View {
        VStack(spacing: 20) {
            Text("Add Tag")
                .font(.headline)

            TextField("Tag Name (1-10 chars)", text: $newTagName)
                .textFieldStyle(RoundedBorderTextFieldStyle())
                .onChange(of: newTagName) { newValue in
                    if newValue.count > 10 {
                        newTagName = String(newValue.prefix(10))
                    }
                }

            TextEditor(text: $newTagNotes)
                .frame(height: 100)
                .border(Color.gray, width: 1)
                .onChange(of: newTagNotes) { newValue in
                    if newValue.count > 50 {
                        newTagNotes = String(newValue.prefix(50))
                    }
                }

            HStack(spacing: 20) {
                Button("Cancel") {
                    showingAddTag = false
                    newTagName = ""
                    newTagNotes = ""
                }

                Button("Save") {
                    addTag()
                }
                .disabled(newTagName.isEmpty)
            }
        }
        .padding()
    }

    private func tagListView() -> some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack {
                ForEach(viewModel.tags) { tag in
                    Button(action: {
                        let target = viewModel.state.isPlaying ? max(0.0, tag.time - 1.0) : tag.time
                        viewModel.seek(to: target, exact: true, isScrubbing: false)
                        if !tag.notes.isEmpty { showNoteBanner(tag.notes) }
                    }) {
                        Text(tag.name)
                            .font(.caption)
                            .padding(8)
                            .background(Color.white.opacity(0.3))
                            .foregroundColor(.white)
                            .cornerRadius(8)
                    }
                    .contextMenu {
                        Button("Edit") {
                            editingTagId = tag.id
                            editTagName = tag.name
                            editTagNotes = tag.notes
                            showingEditTag = true
                        }
                        Button("Delete", role: .destructive) {
                            viewModel.deleteTag(tagId: tag.id)
                        }
                    }
                }
            }
        }
    }

    private func _legacy_editTagView() -> some View {
        VStack(spacing: 20) {
            Text("Edit Tag")
                .font(.headline)

            TextField("Tag Name (1-10 chars)", text: $editTagName)
                .textFieldStyle(RoundedBorderTextFieldStyle())
                .onChange(of: editTagName) { newValue in
                    if newValue.count > 10 { editTagName = String(newValue.prefix(10)) }
                }

            TextEditor(text: $editTagNotes)
                .frame(height: 100)
                .border(Color.gray, width: 1)
                .onChange(of: editTagNotes) { newValue in
                    if newValue.count > 50 { editTagNotes = String(newValue.prefix(50)) }
                }

            HStack(spacing: 20) {
                Button("Cancel") {
                    showingEditTag = false
                    editingTagId = nil
                }
                Button("Save") {
                    if let id = editingTagId {
                        viewModel.editTag(tagId: id, newName: editTagName, newNotes: editTagNotes)
                    }
                    showingEditTag = false
                    editingTagId = nil
                }
            }
        }
        .padding()
    }

    // MARK: - User Intents

    private func addTag() {
        guard !newTagName.isEmpty else { return }
        let ok = viewModel.addTag(name: newTagName, notes: newTagNotes)
        if !ok {
            showNoteBanner("Max 20 tags reached")
            return
        }
        // Reset and dismiss
        newTagName = ""
        newTagNotes = ""
        showingAddTag = false
    }

    private func showNoteBanner(_ text: String) {
        noteBannerText = text
        noteBannerVisible = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) {
            withAnimation { noteBannerVisible = false }
        }
    }

    // SwiftUI overlay state & builders
    private func addTagOverlay() -> some View {
        OverlayCard(title: "Add Tag",
                    name: $newTagName,
                    notes: $newTagNotes,
                    onCancel: {
                        showingAddTag = false
                        newTagName = ""
                        newTagNotes = ""
                    },
                    onSave: {
                        let name = String(newTagName.prefix(10)).trimmingCharacters(in: .whitespacesAndNewlines)
                        let notes = String(newTagNotes.prefix(50))
                        guard !name.isEmpty else { return }
                        let ok = viewModel.addTag(name: name, notes: notes)
                        if !ok { showNoteBanner("Max 20 tags reached") }
                        showingAddTag = false
                        newTagName = ""
                        newTagNotes = ""
                    },
                    isLandscape: orientation == .landscape)
    }

    private func editTagOverlay() -> some View {
        OverlayCard(title: "Edit Tag",
                    name: $editTagName,
                    notes: $editTagNotes,
                    onCancel: {
                        showingEditTag = false
                        editingTagId = nil
                    },
                    onSave: {
                        guard let id = editingTagId else { return }
                        let name = String(editTagName.prefix(10))
                        let notes = String(editTagNotes.prefix(50))
                        viewModel.editTag(tagId: id, newName: name, newNotes: notes)
                        showingEditTag = false
                        editingTagId = nil
                    },
                    isLandscape: orientation == .landscape)
    }

    private func settingsOverlayCard() -> some View {
        ZStack {
            Color.black.opacity(0.45).ignoresSafeArea()
                .onTapGesture { withAnimation { showingSettings = false } }
            VStack(alignment: .leading, spacing: 16) {
                Text("Settings")
                    .font(.custom("Poppins", size: 24))
                    .foregroundColor(.white)
                VStack(alignment: .leading, spacing: 8) {
                    HStack { Text("Name:").foregroundColor(.white.opacity(0.8))
                        Text(videoName).foregroundColor(.white)
                    }
                    HStack { Text("Imported:").foregroundColor(.white.opacity(0.8))
                        Text(createdAtText).foregroundColor(.white)
                    }
                    HStack { Text("Duration:").foregroundColor(.white.opacity(0.8))
                        Text(durationText).foregroundColor(.white)
                    }
                }
                .font(.custom("Poppins", size: 14))
                Toggle(isOn: Binding(get: { viewModel.isMirrored }, set: { viewModel.setMirrored($0) })) {
                    Text("Mirror")
                        .font(.custom("Poppins", size: 16))
                        .foregroundColor(.white)
                }
                .toggleStyle(SwitchToggleStyle(tint: .green))
                HStack(spacing: 12) {
                    Text("Jump range")
                        .font(.custom("Poppins", size: 16))
                        .foregroundColor(.white)
                    jumpRangePickerView()
                }
                HStack {
                    Spacer()
                    Button(action: { withAnimation { showingSettings = false } }) {
                        Image(systemName: "checkmark")
                            .foregroundColor(.white)
                            .font(.system(size: 16, weight: .medium))
                            .frame(width: 32, height: 32)
                            .background(Color.gray.opacity(0.6))
                            .cornerRadius(16)
                    }
                }
            }
            .padding()
            .frame(maxWidth: 360)
            .background(Color(hex: "#171F24").opacity(0.85))
            .cornerRadius(16)
        }
    }

    private func jumpRangePickerView() -> some View {
        let selected = Int(viewModel.jumpRangeSeconds)
        let options = [1, 2, 5]
        return HStack(spacing: 8) {
            ForEach(options, id: \.self) { opt in
                let isSelected = (opt == selected)
                Button(action: { viewModel.setJumpRange(seconds: TimeInterval(opt)) }) {
                    Text("\(opt)s")
                        .font(.custom("Poppins", size: 14))
                        .foregroundColor(isSelected ? .white : Color(hex: "#B0B0B0"))
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .background(
                            RoundedRectangle(cornerRadius: 8)
                                .fill(isSelected ? Color.white.opacity(0.2) : Color.white.opacity(0.08))
                        )
                }
                .buttonStyle(.plain)
            }
        }
    }

    private struct OverlayCard: View {
        let title: String
        @Binding var name: String
        @Binding var notes: String
        let onCancel: () -> Void
        let onSave: () -> Void
        let isLandscape: Bool
        var body: some View {
            ZStack {
                Color.black.opacity(0.45).ignoresSafeArea()
                VStack(alignment: .leading, spacing: 16) {
                    Text(title)
                        .font(.custom("Poppins", size: CGFloat(isLandscape ? 15 : 20)))
                        .foregroundColor(.white)
                    TextField("Tag Name (1-10 chars)", text: $name)
                        .textFieldStyle(RoundedBorderTextFieldStyle())
                        .onChange(of: name) { v in if v.count > 10 { name = String(v.prefix(10)) } }
                    TextEditor(text: $notes)
                        .frame(height: isLandscape ? 55 : 100)
                        .border(Color.gray, width: 1)
                        .onChange(of: notes) { v in if v.count > 50 { notes = String(v.prefix(50)) } }
                    HStack {
                        Spacer()
                        Button("Cancel", action: onCancel)
                            .foregroundColor(.white)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 6)
                            .background(Color.gray.opacity(0.6))
                            .cornerRadius(8)
                        Button("Save", action: onSave)
                            .foregroundColor(.white)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 6)
                            .background(Color.gray.opacity(0.6))
                            .cornerRadius(8)
                    }
                }
                .padding()
                .frame(maxWidth: isLandscape ? 520 : 360)
                .background(Color.black.opacity(0.85))
                .cornerRadius(14)
            }
        }
    }

    private func tagsDropdownView() -> some View {
        let isLandscape = (orientation == .landscape)
        if isLandscape {
            // Horizontal scroll in landscape
            return AnyView(
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        ForEach(viewModel.tags) { tag in
                            Button(action: {
                                viewModel.seekToTag(tag)
                                if !tag.notes.isEmpty { showNoteBanner(tag.notes) }
                            }) {
                                Text(tag.name)
                                    .font(.caption)
                                    .foregroundColor(.white)
                                    .padding(.horizontal, 8)
                                    .padding(.vertical, 4)
                                    .background(Color.black.opacity(0.7))
                                    .cornerRadius(8)
                            }
                            .contextMenu {
                                Button("Edit") {
                                    editingTagId = tag.id
                                    editTagName = tag.name
                                    editTagNotes = tag.notes
                                    showingEditTag = true
                                }
                                Button("Delete", role: .destructive) {
                                    viewModel.deleteTag(tagId: tag.id)
                                }
                            }
                        }
                    }
                    .padding(6)
                }
                .frame(height: 40)
            )
        } else {
            // Vertical scroll in portrait
            return AnyView(
                ScrollView(.vertical, showsIndicators: false) {
                    VStack(alignment: .leading, spacing: 6) {
                        ForEach(viewModel.tags) { tag in
                            Button(action: {
                                viewModel.seekToTag(tag)
                                if !tag.notes.isEmpty { showNoteBanner(tag.notes) }
                            }) {
                                Text(tag.name)
                                    .font(.caption)
                                    .foregroundColor(.white)
                                    .padding(.horizontal, 8)
                                    .padding(.vertical, 4)
                                    .background(Color.black.opacity(0.7))
                                    .cornerRadius(8)
                            }
                            .contextMenu {
                                Button("Edit") {
                                    editingTagId = tag.id
                                    editTagName = tag.name
                                    editTagNotes = tag.notes
                                    showingEditTag = true
                                }
                                Button("Delete", role: .destructive) {
                                    viewModel.deleteTag(tagId: tag.id)
                                }
                            }
                        }
                    }
                    .padding(6)
                }
                .frame(maxHeight: 160)
            )
        }
    }

    private func buildScrubGesture(width: CGFloat) -> some Gesture {
        DragGesture(minimumDistance: 0)
            .onChanged { value in
                if dragStartProgress == nil {
                    dragStartProgress = viewModel.progress
                    viewModel.scrubBegan()
                }
                let start = dragStartProgress ?? 0
                let delta = width > 0 ? Double(value.translation.width / width) : 0
                let fraction = min(1.0, max(0.0, start + delta))
                viewModel.scrubChanged(fraction: fraction)
            }
            .onEnded { _ in
                dragStartProgress = nil
                viewModel.scrubEnded(commitExact: true)
            }
    }

    // Audio helpers (top bar)
    private func toggleMuteTop() {
        if localVolume <= 0.001 {
            let restored = lastNonZeroVolume > 0 ? lastNonZeroVolume : 1.0
            localVolume = restored
            viewModel.renderPlayer.volume = restored
        } else {
            lastNonZeroVolume = localVolume
            localVolume = 0.0
            viewModel.renderPlayer.volume = 0.0
        }
    }

    private func verticalVolumeSliderTop() -> some View {
        ZStack {
            RoundedRectangle(cornerRadius: 8)
                .fill(Color.black.opacity(0.6))
                .frame(width: 36, height: 140)
            Slider(value: Binding(get: { Double(localVolume) }, set: { newVal in
                let f = max(0.0, min(1.0, Float(newVal)))
                localVolume = f
                viewModel.renderPlayer.volume = f
                if f > 0 { lastNonZeroVolume = f }
            }), in: 0 ... 1)
                .rotationEffect(.degrees(-90))
                .frame(width: 120)
        }
    }
}

// MARK: - GestureCaptureView (UIKit-powered gesture centroid + double-tap)

private struct GestureCaptureView: UIViewRepresentable {
    var onPinchBegan: (CGPoint) -> Void
    var onPinchChanged: (CGFloat, CGPoint) -> Void
    var onPinchEnded: (CGFloat) -> Void
    var onDoubleTapAt: (CGPoint) -> Void
    var onSingleTap: () -> Void
    var onTwoFingerDoubleTap: () -> Void
    var onPanChanged: (CGSize) -> Void
    var onPanEnded: (CGSize) -> Void

    func makeUIView(context: Context) -> UIView {
        let view = UIView()
        view.isMultipleTouchEnabled = true

        // Pinch recognizer
        let pinch = UIPinchGestureRecognizer(
            target: context.coordinator,
            action: #selector(Coordinator.handlePinch(_:))
        )
        pinch.delegate = context.coordinator
        pinch.cancelsTouchesInView = false
        view.addGestureRecognizer(pinch)

        // Pan recognizer
        let pan = UIPanGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.handlePan(_:)))
        pan.delegate = context.coordinator
        pan.minimumNumberOfTouches = 2
        pan.maximumNumberOfTouches = 2
        pan.cancelsTouchesInView = false
        view.addGestureRecognizer(pan)

        // Double tap (one finger)
        let doubleTap = UITapGestureRecognizer(
            target: context.coordinator,
            action: #selector(Coordinator.handleDoubleTap(_:))
        )
        doubleTap.numberOfTapsRequired = 2
        doubleTap.numberOfTouchesRequired = 1
        doubleTap.delegate = context.coordinator
        // Ensure taps yield to pinch/pan so they don't fire mid-pinch
        doubleTap.require(toFail: pinch)
        doubleTap.require(toFail: pan)
        view.addGestureRecognizer(doubleTap)

        // Single tap (one finger)
        let singleTap = UITapGestureRecognizer(
            target: context.coordinator,
            action: #selector(Coordinator.handleSingleTap(_:))
        )
        singleTap.numberOfTapsRequired = 1
        singleTap.numberOfTouchesRequired = 1
        singleTap.delegate = context.coordinator
        // Prefer double-tap if it happens; avoid firing during pinch/pan
        singleTap.require(toFail: doubleTap)
        singleTap.require(toFail: pinch)
        singleTap.require(toFail: pan)
        view.addGestureRecognizer(singleTap)

        // Two-finger double tap (reset)
        let twoFingerDouble = UITapGestureRecognizer(
            target: context.coordinator,
            action: #selector(Coordinator.handleTwoFingerDoubleTap(_:))
        )
        twoFingerDouble.numberOfTapsRequired = 2
        twoFingerDouble.numberOfTouchesRequired = 2
        twoFingerDouble.delegate = context.coordinator
        // Ensure two-finger double-tap yields to pinch/pan
        twoFingerDouble.require(toFail: pinch)
        twoFingerDouble.require(toFail: pan)
        view.addGestureRecognizer(twoFingerDouble)

        return view
    }

    func updateUIView(_: UIView, context _: Context) {}

    func makeCoordinator() -> Coordinator { Coordinator(parent: self) }

    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        let parent: GestureCaptureView
        private var baseScale: CGFloat = 1.0
        private var lastScale: CGFloat = 1.0
        private var panStart: CGPoint = .zero

        init(parent: GestureCaptureView) { self.parent = parent }

        @objc func handlePinch(_ g: UIPinchGestureRecognizer) {
            switch g.state {
            case .began:
                lastScale = 1.0
                let location = g.location(in: g.view)
                parent.onPinchBegan(location)
            case .changed:
                let scale = g.scale
                lastScale = scale
                let location = g.location(in: g.view)
                parent.onPinchChanged(scale, location)
            case .ended, .cancelled, .failed:
                parent.onPinchEnded(lastScale)
            default: break
            }
        }

        @objc func handlePan(_ g: UIPanGestureRecognizer) {
            switch g.state {
            case .began:
                panStart = .zero
                fallthrough
            case .changed:
                let t = g.translation(in: g.view)
                parent.onPanChanged(CGSize(width: t.x, height: t.y))
            case .ended, .cancelled, .failed:
                let t = g.translation(in: g.view)
                parent.onPanEnded(CGSize(width: t.x, height: t.y))
            default: break
            }
        }

        @objc func handleDoubleTap(_ g: UITapGestureRecognizer) {
            let p = g.location(in: g.view)
            parent.onDoubleTapAt(p)
        }

        @objc func handleSingleTap(_: UITapGestureRecognizer) {
            parent.onSingleTap()
        }

        @objc func handleTwoFingerDoubleTap(_: UITapGestureRecognizer) {
            parent.onTwoFingerDoubleTap()
        }

        // Allow pinch and pan to recognize simultaneously for Photos-like behavior
        func gestureRecognizer(
            _ gestureRecognizer: UIGestureRecognizer,
            shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer
        ) -> Bool {
            let isPinchPanCombo =
                (gestureRecognizer is UIPinchGestureRecognizer && otherGestureRecognizer is UIPanGestureRecognizer) ||
                (gestureRecognizer is UIPanGestureRecognizer && otherGestureRecognizer is UIPinchGestureRecognizer)
            return isPinchPanCombo
        }
    }
}

// MARK: - Placeholder subviews

// Replaced placeholder with real PlayerLayerView
private struct PlayerLayerView: UIViewRepresentable {
    let player: AVPlayer

    func makeUIView(context _: Context) -> PlayerContainerView {
        let view = PlayerContainerView()
        view.playerLayer.player = player
        view.playerLayer.videoGravity = .resizeAspect
        return view
    }

    func updateUIView(_ uiView: PlayerContainerView, context _: Context) {
        if uiView.playerLayer.player !== player {
            uiView.playerLayer.player = player
        }
    }
}

private final class PlayerContainerView: UIView {
    override class var layerClass: AnyClass { AVPlayerLayer.self }
    var playerLayer: AVPlayerLayer { layer as! AVPlayerLayer }
}

private struct ControlsOverlay: View {
    @ObservedObject var viewModel: VideoPlayerViewModel
    let spec: VideoPlayerView.LayoutSpec
    let timelineWidth: CGFloat
    let onShowNote: (String) -> Void

    // State for timeline drag gesture (scrub/zoom)
    @State private var gestureDragOffset: CGSize = .zero
    @State private var gestureStartProgress: Double = 0.0
    @State private var gestureStartZoomScale: Double = 1.0
    @State private var isDraggingTimeline: Bool = false
    @State private var timelineDragMode: VideoPlayerView.DragMode = .inactive
    @State private var lastTimelineScrubTime: Date = .init()

    // State for A/B handle dragging
    @State private var aHandleDragOffset: CGFloat = 0
    @State private var bHandleDragOffset: CGFloat = 0
    // Capture the fraction at drag-start so movement = start + delta (prevents compounding)
    @State private var aDragStartFraction: Double? = nil
    @State private var bDragStartFraction: Double? = nil

    // Remember last non-zero rate to display while paused
    @State private var lastNonZeroRateForDisplay: Float = 1.0
    // Allow changing rate while paused without resuming; applied on play
    @State private var pendingRateWhilePaused: Float? = nil

    // Audio control state (top bar)
    @State private var showVolumeSlider: Bool = false
    @State private var localVolume: Float = 1.0
    @State private var lastNonZeroVolume: Float = 1.0

    // Cache last preview position while paused & AB active; clear on resume
    @State private var pausedPreviewPosition: TimeInterval? = nil

    // Min width for ABLoop/Cancel button to avoid layout jumps
    @State private var abMinWidth: CGFloat = 0
    @Environment(\.sizeCategory) private var sizeCategory

    // Debug: coalesce tick-spec logs inside this overlay

    var body: some View {
        GeometryReader { proxy in
            ZStack {
                // Timeline aligned to spec.timelineAnchor
                PositionTrackingView(id: "timeline-area") {
                    timelineView(width: timelineWidth)
                }
                .position(x: proxy.size.width * spec.timelineAnchor.x,
                          y: proxy.size.height * spec.timelineAnchor.y)

                // Basic controls aligned to spec.controlsAnchor
                controlsView
                    .position(x: proxy.size.width * spec.controlsAnchor.x,
                              y: proxy.size.height * spec.controlsAnchor.y)
            }
        }
        .onChange(of: viewModel.state.rate) { newRate in
            if newRate > 0.001 { lastNonZeroRateForDisplay = newRate }
        }
        .onChange(of: viewModel.state.isPlaying) { playing in
            if playing { pausedPreviewPosition = nil }
        }
        .onChange(of: viewModel.scrubPreviewTime) { newVal in
            if !viewModel.state.isPlaying, viewModel.isABLoopActive {
                pausedPreviewPosition = newVal
            }
        }
        .onAppear { computeABMinWidth() }
        .onChange(of: sizeCategory) { _ in computeABMinWidth() }
    }

    private var controlsView: some View {
        HStack(spacing: 16) {
            // Play/Pause
            Button(action: {
                if viewModel.state.isPlaying {
                    viewModel.pause()
                } else {
                    // If AB loop active, seek to A first
                    if viewModel.isABLoopActive, let range = viewModel.abLoopRange {
                        let a = range.a
                        let b = range.b
                        let t = viewModel.state.currentTime
                        let tol: TimeInterval = 0.05
                        if t < a - tol || t > b + tol { // outside window → snap to A
                            viewModel.seek(to: a, exact: true, isScrubbing: false)
                        }
                    }
                    // Apply any pending rate before resuming
                    let target = clampRate(pendingRateWhilePaused ?? lastNonZeroRateForDisplay)
                    viewModel.changeRate(to: target)
                    viewModel.play()
                    pendingRateWhilePaused = nil
                }
            }) {
                Image(systemName: viewModel.state.isPlaying ? "pause.fill" : "play.fill")
                    .foregroundColor(.white)
            }

            // Audio controls moved to top bar

            // RateMenu: turtle (slow down) and rabbit (speed up)
            Button(action: {
                if viewModel.state.isPlaying {
                    changeRate(by: -0.1)
                } else {
                    let base = pendingRateWhilePaused ?? lastNonZeroRateForDisplay
                    let next = clampRate(base - 0.1)
                    pendingRateWhilePaused = next
                    lastNonZeroRateForDisplay = next
                }
            }) {
                Image(systemName: "tortoise.fill")
                    .foregroundColor(.white)
            }

            Button(action: {
                if viewModel.state.isPlaying {
                    viewModel.normalizeRateToOne()
                } else {
                    pendingRateWhilePaused = 1.0
                    lastNonZeroRateForDisplay = 1.0
                }
            }) {
                Text(String(format: "%.1fx", displayRate()))
                    .foregroundColor(.white)
                    .font(.footnote)
            }

            Button(action: {
                if viewModel.state.isPlaying {
                    changeRate(by: 0.1)
                } else {
                    let base = pendingRateWhilePaused ?? lastNonZeroRateForDisplay
                    let next = clampRate(base + 0.1)
                    pendingRateWhilePaused = next
                    lastNonZeroRateForDisplay = next
                }
            }) {
                Image(systemName: "hare.fill")
                    .foregroundColor(.white)
            }

            // Current time in seconds with 2 decimals

            // AB Buttons: toggle between Start (green) and Cancel (red)
            if viewModel.isABLoopActive {
                PositionTrackingView(id: "ab-loop-button") {
                    Button(action: { viewModel.cancelABLoop() }) {
                        Text("Cancel")
                            .font(.custom("Roboto Mono", size: 12, relativeTo: .footnote))
                            .foregroundColor(.white)
                            .frame(minWidth: abMinWidth)
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(Color.red)
                    .cornerRadius(6)
                }
            } else {
                PositionTrackingView(id: "ab-loop-button") {
                    Button(action: { viewModel.startABLoop() }) {
                        Text("ABLoop")
                            .font(.custom("Roboto Mono", size: 12, relativeTo: .footnote))
                            .foregroundColor(.white)
                            .frame(minWidth: abMinWidth)
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(Color.green)
                    .cornerRadius(6)
                }
            }
            ZStack(alignment: .trailing) {
                Text("0000.0s")
                    .font(.custom("Roboto Mono", size: 12))
                    .opacity(0)
                Text(String(format: "%.1fs", viewModel.state.currentTime))
                    .foregroundColor(.gray)
                    .font(.custom("Roboto Mono", size: 12))
            }
        }
        .padding(8)
        .background(Color.black.opacity(0.4))
        .cornerRadius(8)
    }

    private func clampRate(_ r: Float) -> Float {
        max(0.5, min(1.0, r))
    }

    private func displayRate() -> Float {
        if viewModel.state.isPlaying {
            let r = viewModel.state.rate
            return r > 0.001 ? r : (pendingRateWhilePaused ?? lastNonZeroRateForDisplay)
        } else {
            return pendingRateWhilePaused ?? lastNonZeroRateForDisplay
        }
    }

    private func toggleMute() { // legacy (not used anymore)
        if localVolume <= 0.001 {
            let restored = lastNonZeroVolume > 0 ? lastNonZeroVolume : 1.0
            localVolume = restored
            viewModel.renderPlayer.volume = restored
        } else {
            lastNonZeroVolume = localVolume
            localVolume = 0.0
            viewModel.renderPlayer.volume = 0.0
        }
    }

    private func verticalVolumeSlider() -> some View {
        ZStack {
            RoundedRectangle(cornerRadius: 8)
                .fill(Color.black.opacity(0.6))
                .frame(width: 36, height: 160)

            Slider(value: Binding(get: { Double(localVolume) }, set: { newVal in
                let f = max(0.0, min(1.0, Float(newVal)))
                localVolume = f
                viewModel.renderPlayer.volume = f
                if f > 0 { lastNonZeroVolume = f }
            }), in: 0 ... 1)
                .rotationEffect(.degrees(-90))
                .frame(width: 140) // rotated width becomes height visually
        }
    }

    // Fixed playhead timeline: center needle, scrolling content underneath
    // Dual playhead system: timeline position stays frozen during AB adjustment while video previews continue
    private func timelineView(width: CGFloat) -> some View {
        let trackWidth = max(100, width - 80) * viewModel.timelineZoomScale // Apply zoom scale
        
        // Use Segment Duration instead of full video duration
        let duration = viewModel.segmentDuration
        let range = viewModel.currentSegmentRange
        
        let displayProgress: Double = {
            if isDraggingTimeline, duration > 0 {
                // During scrubbing, map absolute preview time to relative progress
                let relativePreview = max(0, viewModel.scrubPreviewTime - range.start)
                return min(1.0, max(0.0, relativePreview / duration))
            } else if !viewModel.state.isPlaying, viewModel.isABLoopActive {
                // When paused with AB active, prefer last cached preview; clear on resume
                let position = pausedPreviewPosition ?? viewModel.displayTimelinePosition
                let relativePos = max(0, position - range.start)
                return min(1.0, max(0.0, relativePos / duration))
            } else {
                // Normal progress (already relative 0-1 from ViewModel)
                return viewModel.progress
            }
        }()
        let offsetX = (0.5 - displayProgress) * trackWidth

        return ZStack {
            // Scrolling content (track, markers, AB shading)
            ZStack(alignment: .leading) {
                // Track background
                RoundedRectangle(cornerRadius: 2)
                    .fill(Color.white.opacity(0.25))
                    .frame(width: trackWidth, height: 4)

                // Time ticks and labels (seconds) using adaptive spec
                // Use segmentDuration for effective duration
                let spec = pickTickSpec(effectiveDuration: duration, trackWidth: trackWidth)
                if spec.minorStep > 0, duration > 0 {
                    let ticks = stride(from: 0.0, through: duration, by: spec.minorStep)
                        .prefix(600)
                    ForEach(Array(ticks.enumerated()), id: \.offset) { pair in
                        let sec = pair.element
                        let x = CGFloat(sec / duration) * trackWidth

                        // Calculate marker properties based on spec
                        let isBiggerMarker = calculateIsBiggerMarker(sec: sec, spec: spec)
                        let shouldShowLabel = calculateShouldShowLabel(sec: sec, spec: spec)

                        TickMarkView(
                            sec: sec,
                            x: x,
                            tickStep: spec.labelStep,
                            isBiggerMarker: isBiggerMarker,
                            shouldShowLabel: shouldShowLabel,
                            formatSeconds: formatSeconds
                        )
                    }

                    // Tag markers rendered in the same coordinate space as ticks
                    if !viewModel.tags.isEmpty {
                        ForEach(viewModel.tags) { tag in
                            // Filter tags to only show those inside current segment range
                            if tag.time >= range.start && tag.time <= range.end {
                                let relativeTagTime = tag.time - range.start
                                let x = CGFloat(relativeTagTime / duration) * trackWidth
                                
                                let markerWidth: CGFloat = 3
                                VStack(spacing: 2) {
                                    Rectangle()
                                        .fill(Color.yellow)
                                        .frame(width: markerWidth, height: 14)
                                    Text(tag.name)
                                        .font(.system(size: 9))
                                        .foregroundColor(.yellow)
                                        .lineLimit(1)
                                        .fixedSize()
                                }
                                // Center-align tag marker and label on the exact time x
                                .position(x: x, y: 10)
                                .onTapGesture {
                                    // Tag time is absolute, seekToTag handles it
                                    viewModel.seekToTag(tag)
                                    if !tag.notes.isEmpty { onShowNote(tag.notes) }
                                }
                            }
                        }
                    }
                }

                // AB shaded range and draggable handles (center-positioned, same pass)
                if viewModel.isABLoopActive,
                   let abRange = viewModel.abLoopRange,
                   duration > 0
                {
                    // Map absolute AB range to relative segment space
                    // Clamp visual range to current segment bounds
                    let effectiveA = max(range.start, min(range.end, abRange.a))
                    let effectiveB = max(range.start, min(range.end, abRange.b))
                    
                    let relA = effectiveA - range.start
                    let relB = effectiveB - range.start
                    
                    let aX = CGFloat(relA / duration) * trackWidth
                    let bX = CGFloat(relB / duration) * trackWidth
                    let barCenterX = (aX + bX) / 2
                    let barWidth = max(0, bX - aX)

                    Rectangle()
                        .fill(Color.green.opacity(0.25))
                        .frame(width: barWidth, height: 8)
                        .position(x: barCenterX, y: 10)

                    // A Handle (centered)
                    abHandleView(isA: true)
                        .position(x: aX, y: 10)
                        .gesture(buildABHandleGesture(isA: true, trackWidth: trackWidth, duration: duration))
                        .disabled(!viewModel.canAdjustABLoop)

                    // B Handle (centered)
                    abHandleView(isA: false)
                        .position(x: bX, y: 10)
                        .gesture(buildABHandleGesture(isA: false, trackWidth: trackWidth, duration: duration))
                        .disabled(!viewModel.canAdjustABLoop)
                }
            }
            .frame(width: trackWidth, height: 20)
            .offset(x: offsetX)
            // 5. Kill implicit animations on the scrolling track
            .animation(nil, value: viewModel.progress)
            .animation(nil, value: viewModel.scrubPreviewTime)

            // Center needle - show different color when in AB adjustment mode
            Rectangle()
                .fill(viewModel.isInAdjustmentMode ? Color.orange : Color.red)
                .frame(width: 2, height: 40)
        }
        .contentShape(Rectangle())
        .gesture(timelineDragGesture(trackWidth: trackWidth, duration: duration, displayProgress: displayProgress))
    }

    private func timelineDragGesture(trackWidth: CGFloat, duration: TimeInterval,
                                     displayProgress: Double) -> some Gesture
    {
        DragGesture(minimumDistance: 0)
            .onChanged { value in
                // --- 1. Gesture Start ---
                if !isDraggingTimeline {
                    isDraggingTimeline = true
                    gestureStartProgress = displayProgress // Use initial display progress
                    gestureStartZoomScale = viewModel.timelineZoomScale
                    viewModel.scrubBegan()
                }

                gestureDragOffset = value.translation
                // Update cached preview while dragging (paused+AB)
                if !viewModel.state.isPlaying, viewModel.isABLoopActive {
                    pausedPreviewPosition = viewModel.scrubPreviewTime
                }

                // --- 2. Dead-zone & Mode Detection ---
                if timelineDragMode == .inactive {
                    let horizontal = abs(gestureDragOffset.width)
                    let vertical = abs(gestureDragOffset.height)
                    let deadZone: CGFloat = 5.0

                    if horizontal > deadZone || vertical > deadZone {
                        if horizontal > vertical {
                            timelineDragMode = .scrubbing
                        } else {
                            timelineDragMode = .zooming
                        }
                    }
                }

                // --- 3. Process Gesture Based on Mode ---
                switch timelineDragMode {
                case .scrubbing:
                    guard duration > 0 else { return }
                    let delta = trackWidth > 0 ? gestureDragOffset.width / trackWidth : 0
                    var fraction = gestureStartProgress - delta // Changed from + to -

                    // Clamp to AB loop if active and playing
                    if viewModel.isABLoopActive, viewModel.state.isPlaying, !viewModel.isAdjustingABLoop {
                        if let fractions = viewModel.abLoopRangeFractions {
                            fraction = min(max(fraction, fractions.a), fractions.b)
                        }
                    }

                    viewModel.updateScrubPreview(fraction: fraction) // Always update UI preview

                    // Throttle the actual seek calls to the engine
                    let now = Date()
                    if now.timeIntervalSince(lastTimelineScrubTime) >= 1.0 / 30.0 {
                        viewModel.scrubChanged(fraction: fraction)
                        lastTimelineScrubTime = now
                    }

                case .zooming:
                    let verticalDrag = gestureDragOffset.height
                    let sensitivity: CGFloat = 200.0 // Higher value = less sensitive zoom
                    let zoomDelta = -verticalDrag / sensitivity
                    let newScale = gestureStartZoomScale + zoomDelta
                    viewModel.setTimelineZoom(scale: newScale)

                case .inactive:
                    // Do nothing while in the dead-zone
                    break
                }
            }
            .onEnded { _ in
                if timelineDragMode == .scrubbing {
                    viewModel.scrubEnded(commitExact: true)
                }
                // --- Reset Gesture State ---
                isDraggingTimeline = false
                timelineDragMode = .inactive
                gestureDragOffset = .zero
            }
    }

    // View for the draggable A/B handles
    private func abHandleView(isA _: Bool) -> some View {
        Capsule()
            .fill(Color.green)
            .frame(width: 8, height: 24)
            .overlay(
                Capsule().stroke(Color.white, lineWidth: 1)
            )
            .shadow(radius: 2)
            // 1. Use canAdjust for opacity
            .opacity(viewModel.canAdjustABLoop ? 1.0 : 0.5)
            // 6. Expand hit targets
            .padding(.horizontal, 8)
            .contentShape(Rectangle())
    }

    // Time formatting and tick step helpers
    private func formatSeconds(_ sec: Double, tickStep: Double) -> String {
        // When label step < 1s, show decimal seconds
        if tickStep < 1.0 {
            let tenths = (sec * 10).rounded()
            let value = tenths / 10.0
            if value.truncatingRemainder(dividingBy: 1.0) == 0 {
                return String(format: "%.0f", value)
            } else {
                return String(format: "%.1f", value)
            }
        }
        // When label step < 2s, show integer seconds
        if tickStep < 2.0 {
            return String(Int(sec.rounded()))
        }
        // Otherwise show mm:ss
        let s = Int(sec.rounded())
        let m = s / 60
        let r = s % 60
        return String(format: "%d:%02d", m, r)
    }

    private struct TickSpec { let minorStep: Double
        let majorStep: Double
        let labelStep: Double
    }

    private func pickTickSpec(effectiveDuration: Double, trackWidth: CGFloat) -> TickSpec {
        let pxPerSecond: CGFloat = effectiveDuration > 0 ? trackWidth / CGFloat(effectiveDuration) : 0
        guard pxPerSecond > 0 else { return TickSpec(minorStep: 1, majorStep: 5, labelStep: 10) }

        let p = Double(pxPerSecond)
        let minor: Double
        let major: Double
        let label: Double

        if p < 0.1 {
            minor = 240
            major = 480
            label = 480
        } else if p < 0.2 {
            minor = 120
            major = 240
            label = 240
        } else if p < 0.3 {
            minor = 60
            major = 120
            label = 120
        } else if p < 1 {
            minor = 20
            major = 60
            label = 60
        } else if p < 3.5 {
            minor = 10
            major = 30
            label = 30
        } else if p < 6.5 {
            minor = 5
            major = 20
            label = 20
        } else if p < 10.5 {
            minor = 5
            major = 10
            label = 10
        } else if p < 15.5 {
            minor = 1
            major = 5
            label = 5
        } else if p < 20.5 {
            minor = 0.5
            major = 2
            label = 2
        } else if p < 30.5 {
            minor = 0.5
            major = 1
            label = 1
        } else if p < 40.5 {
            minor = 0.25
            major = 1
            label = 1
        } else {
            minor = 0.25
            major = 0.5
            label = 0.5
        }

        // Log changes (coalesced)

        return TickSpec(minorStep: minor, majorStep: major, labelStep: label)
    }

    // Gesture for A/B handle dragging
    private func buildABHandleGesture(isA: Bool, trackWidth: CGFloat, duration: TimeInterval) -> some Gesture {
        DragGesture(minimumDistance: 0)
            .onChanged { value in
                if isA {
                    viewModel.startAdjustingA()
                } else {
                    viewModel.startAdjustingB()
                }

                // 1) Capture stable start fraction once at first movement
                guard let fractions = viewModel.abLoopRangeFractions else { return }
                if isA {
                    if aDragStartFraction == nil { aDragStartFraction = fractions.a }
                } else {
                    if bDragStartFraction == nil { bDragStartFraction = fractions.b }
                }

                // 2) Compute start + delta (avoid compounding drift)
                let startFraction = isA ? (aDragStartFraction ?? fractions.a) : (bDragStartFraction ?? fractions.b)
                let deltaFraction = trackWidth > 0 ? Double(value.translation.width / trackWidth) : 0
                var newFraction = startFraction + deltaFraction

                // 3) Clamp by min loop length
                let minLoopLengthSeconds = viewModel.minLoopLengthSeconds
                let minFraction = duration > 0 ? minLoopLengthSeconds / duration : 0
                if isA {
                    newFraction = min(newFraction, fractions.b - minFraction)
                } else {
                    newFraction = max(newFraction, fractions.a + minFraction)
                }

                let newTime = max(0, min(duration, newFraction * duration))
                if isA {
                    viewModel.adjustA(to: newTime)
                } else {
                    viewModel.adjustB(to: newTime)
                }
            }
            .onEnded { _ in
                // Reset drag-start anchors
                aDragStartFraction = nil
                bDragStartFraction = nil
                viewModel.commitABAdjust()
            }
    }

    private func changeRate(by delta: Float) {
        let newRate = viewModel.state.rate + delta
        viewModel.changeRate(to: newRate)
    }

    private func computeABMinWidth() {
        // Base custom font for measurement; fallback to a monospaced system font if unavailable
        let base = UIFont(name: "RobotoMono-Regular", size: 12) ?? UIFont.monospacedSystemFont(
            ofSize: 12,
            weight: .regular
        )
        // Scale with Dynamic Type using the same text style as the SwiftUI font (footnote)
        let scaled = UIFontMetrics(forTextStyle: .footnote).scaledFont(for: base)
        let wCancel = ("Cancel" as NSString).size(withAttributes: [.font: scaled]).width
        let wLoop = ("ABLoop" as NSString).size(withAttributes: [.font: scaled]).width
        // Add horizontal padding used by the button (.padding(.horizontal, 8))
        abMinWidth = ceil(max(wCancel, wLoop))
    }

    // Helper functions for tick marker calculations
    private func calculateIsBiggerMarker(sec: Double, spec: TickSpec) -> Bool {
        let eps = 0.0001
        let isMajor = abs(sec.truncatingRemainder(dividingBy: spec.majorStep)) < eps
        return isMajor
    }

    private func calculateShouldShowLabel(sec: Double, spec: TickSpec) -> Bool {
        let eps = 0.0001
        return abs(sec.truncatingRemainder(dividingBy: spec.labelStep)) < eps
    }
}

// Separate view for tick marks to avoid view builder issues
private struct TickMarkView: View {
    let sec: Double
    let x: CGFloat
    let tickStep: Double
    let isBiggerMarker: Bool
    let shouldShowLabel: Bool
    let formatSeconds: (Double, Double) -> String

    var body: some View {
        ZStack(alignment: .leading) {
            Rectangle()
                .fill(isBiggerMarker ? Color.red : Color.white.opacity(0.35))
                .frame(width: isBiggerMarker ? 2 : 1, height: isBiggerMarker ? 12 : 8)
                .offset(x: x)

            if shouldShowLabel {
                let isIntegerLabel = (tickStep < 2.0)
                let labelView = Text(formatSeconds(sec, tickStep))
                    .font(.system(size: isBiggerMarker ? 10 : 9))
                    .foregroundColor(isBiggerMarker ? .red : .white.opacity(0.8))
                    .fixedSize()
                if isIntegerLabel {
                    labelView
                        .position(x: x, y: 20) // center label under tick
                } else {
                    labelView
                        .offset(x: x - 12, y: 10)
                }
            }
        }
    }
}

// Simple flexible wrap layout for small tag buttons
private struct FlexibleTagWrap<TagItem, Content: View>: View {
    let tags: [TagItem]
    let content: (TagItem) -> Content

    init(tags: [TagItem], @ViewBuilder content: @escaping (TagItem) -> Content) {
        self.tags = tags
        self.content = content
    }

    var body: some View {
        GeometryReader { geometry in
            self.generateContent(in: geometry)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func generateContent(in geometry: GeometryProxy) -> some View {
        var width = CGFloat.zero
        var height = CGFloat.zero

        return ZStack(alignment: .topLeading) {
            ForEach(Array(tags.enumerated()), id: \.offset) { _, tag in
                content(tag)
                    .alignmentGuide(.leading, computeValue: { d in
                        if abs(width - d.width) > geometry.size.width {
                            width = 0
                            height -= d.height
                        }
                        let result = width
                        if tag is Any {} // no-op to keep compiler happy
                        width -= d.width
                        return result
                    })
                    .alignmentGuide(.top, computeValue: { _ in
                        let result = height
                        return result
                    })
            }
        }
    }
}
