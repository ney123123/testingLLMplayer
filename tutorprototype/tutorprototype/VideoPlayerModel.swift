/*
 VideoPlayerViewModel: Presentation logic for the video player
 - Dependency injection only: init(engine: PlayerEngineService)
 - Subscribes to engine's statePublisher; transforms PlaybackState -> UI-ready properties
 - Provides API for user intents (play, pause, seek, etc.) which are mapped to engine commands
 */
import AVFoundation
import Combine
import CoreMedia
import Foundation
import OSLog

// MARK: - Video Segmentation Models
struct VideoSubSegment: Decodable {
    let start: Double
    let end: Double
}

struct VideoSegmentGroup: Decodable {
    let index: Int
    let part: Int?
    let type: String?
    let next: Int?
    let last: Int?
    let target: String?
    let segments: [VideoSubSegment]
    
    var range: (start: Double, end: Double) {
        guard let first = segments.first, let last = segments.last else { return (0, 0) }
        return (first.start, last.end)
    }
}

public struct ViewPlaybackState: Equatable {
    public let currentTime: TimeInterval
    public let duration: TimeInterval
    public let isPlaying: Bool
    public let rate: Float
    public let isBuffering: Bool
    public let canSeek: Bool
    public let version: Int

    public init(currentTime: TimeInterval,
                duration: TimeInterval,
                isPlaying: Bool,
                rate: Float,
                isBuffering: Bool,
                canSeek: Bool,
                version: Int)
    {
        self.currentTime = currentTime
        self.duration = duration
        self.isPlaying = isPlaying
        self.rate = rate
        self.isBuffering = isBuffering
        self.canSeek = canSeek
        self.version = version
    }
}

@MainActor
public final class VideoPlayerViewModel: ObservableObject {
    public var playingTime: TimeInterval = 0.0
    private let engine: PlayerEngineService
    private let spm: StorageProcessingManager?  // Optional for demo/bundled videos
    private let mediaId: UUID
    private let abLoopController: ABLoopControllingForVM
    private var cancellables: Set<AnyCancellable> = []
    private let onExit: (() -> Void)?
    private var tagSaveTask: Task<Void, Never>?
    
    // BackendAPI for voice commands (owns same lifecycle as ViewModel)
    private var backendAPI: BackendAPI?
    
    // Unified Audio Engine (Phase 5: Introduced for VPIO/AEC)
    private let audioPlayerEngine = AudioPlayerEngine()
    
    // Phase 6: Unified Audio Graph Components
    private var audioDecoder: AudioTrackDecoder?
    private var audioScheduler: AudioScheduler?
    private let mediaURL: URL?

    // Video Segmentation Data
    private var segmentGroups: [VideoSegmentGroup] = []
    
    // Track video time when speech started
    private var speechStartVideoTime: TimeInterval?
    
    @Published public private(set) var currentSegmentIndex: Int = 0
    
    public var currentSegmentRange: (start: Double, end: Double) {
        if let group = segmentGroups.first(where: { $0.index == currentSegmentIndex }) {
            return group.range
        }
        return (0.0, state.duration > 0 ? state.duration : 1.0)
    }
    
    public var segmentDuration: TimeInterval {
        let range = currentSegmentRange
        return max(0.1, range.end - range.start)
    }

    
    // Synchronous playback intent to handle async state updates (prevents audio resume race condition)
    private var isPlayingIntent: Bool = false

    // Logger
    private let logger = Logger(subsystem: "com.example.VideoPlayerApp", category: "VideoPlayerViewModel")

    // Use injected timescale for consistency with engine
    private let timescale: CMTimeScale

    // Public AB-loop UI rule surfaced from controller config
    public let minLoopLengthSeconds: TimeInterval

    // Locale-aware time formatter (cached for performance)
    private let timeFormatter: DateComponentsFormatter = {
        let formatter = DateComponentsFormatter()
        formatter.allowedUnits = [.hour, .minute, .second]
        formatter.zeroFormattingBehavior = .pad
        return formatter
    }()

    @Published public private(set) var state: ViewPlaybackState = .init(currentTime: 0,
                                                                        duration: 0,
                                                                        isPlaying: false,
                                                                        rate: 1.0,
                                                                        isBuffering: false,
                                                                        canSeek: false,
                                                                        version: 0)

    @Published public private(set) var abLoopState: ABLoopState = .inactive

    // UI-friendly derived outputs
    @Published public private(set) var progress: Double = 0.0
    @Published public private(set) var positionText: String = "00:00"
    @Published public private(set) var durationText: String = "00:00"
    @Published public private(set) var rateText: String = "1.0x"
    @Published public private(set) var segmentInfoText: String = ""

    // Scrubbing state
    @Published public private(set) var isScrubbing: Bool = false
    @Published public private(set) var scrubPreviewTime: TimeInterval = 0.0
    @Published public private(set) var scrubPreviewText: String = "00:00"

    // Controls visibility (moved from View-local state to ViewModel to persist across view re-creations)
    @Published public var controlsVisible: Bool = true

    // Timeline zoom state
    @Published public private(set) var timelineZoomScale: Double = 1.0

    // Playback UI preferences
    @Published public var isMirrored: Bool = false
    @Published public var jumpRangeSeconds: TimeInterval = 2.0
    // for analytics
    private var playingTimeForAnalytics: TimeInterval = 0.0
    private let playingTimeTimer = ActionTimer()
    private func InsideModelplayingTimeStart() {
        playingTimeTimer.start()
    }

    private func InsideModelplayingTimeEnd() {
        let durationSeconds = playingTimeTimer.stop()
        playingTimeForAnalytics += durationSeconds
    }

    // Dual playhead system: timeline position stays frozen during AB adjustment
    // Simple rule: AB loop exists + video paused = adjustment mode
    private var frozenTimelinePosition: TimeInterval = 0.0

    public var renderPlayer: AVPlayer { engine.renderPlayer }

    @Published public var tags: [Tag] = []
    public let onboard: Bool
    
    // Feedback Audio Player
    private var feedbackPlayer: AVAudioPlayer?

    public init(
        spm: StorageProcessingManager?,  // Optional for demo/bundled videos
        engine: PlayerEngineService,
        abLoopController: ABLoopControllingForVM,
        timescale: CMTimeScale,
        minLoopLengthSeconds: TimeInterval,
        onExit: (() -> Void)? = nil,
        id: UUID,
        initialTags: [Tag] = [],
        mediaURL: URL? = nil,
        onboard: Bool = false
    ) {
        self.engine = engine
        self.spm = spm
        self.mediaId = id
        self.abLoopController = abLoopController
        self.timescale = timescale
        self.minLoopLengthSeconds = minLoopLengthSeconds
        self.onExit = onExit
        self.onboard = onboard
        self.mediaURL = mediaURL
        if !initialTags.isEmpty {
            self.tags = initialTags
            logger
                .info(
                    "[VM] initialized tags (full) count=\(initialTags.count) snapshot=\(initialTags.map { "\($0.name)@\($0.time)" }.joined(separator: ", "))"
                )
        } else {
            logger.info("[VM] initialized with no incoming tags")
        }
        bind()
        
        // Load segmentation data
        loadSegmentData()
        
        // Setup BackendAPI for voice commands
        setupBackendAPI()
        
        if let url = mediaURL {
            Task { await setupUnifiedAudio(url: url) }
        }
    }
    
    private func loadSegmentData() {
        guard let url = Bundle.main.url(forResource: "T", withExtension: "json") else {
            logger.warning("[VM] T.json not found in Bundle")
            return
        }
        
        do {
            let data = try Data(contentsOf: url)
            self.segmentGroups = try JSONDecoder().decode([VideoSegmentGroup].self, from: data)
            
            logger.info("[VM] Loaded \(self.segmentGroups.count) segment groups from T.json.")
            
            // Initialize to first segment if available
            if let first = self.segmentGroups.first {
                self.currentSegmentIndex = first.index
                // Seek to start of first segment initially? Maybe not forced, but good for "Segment Mode"
                // self.seek(to: first.range.start, exact: true, isScrubbing: false) 
            }
        } catch {
            logger.error("[VM] Failed to parse T.json: \(error.localizedDescription)")
        }
    }
    
    // MARK: - BackendAPI Setup
    
    private func setupBackendAPI() {
        backendAPI = BackendAPI(audioEngine: audioPlayerEngine)
        backendAPI?.delegate = self
        backendAPI?.startListening()
        logger.info("[VM,BackendAPI,started]")
    }

    private func setupUnifiedAudio(url: URL) async {
        logger.info("[VM] Setting up Unified Audio Graph for \(url.lastPathComponent)")
        do {
            let decoder = try await AudioTrackDecoder(url: url)
            
            // AudioTrackDecoder now forces stereo output, so no need to reconfigure engine.
            // Just log the original track format for debugging.
            if let format = try await decoder.inspectFormat() {
                logger.info("[VM] Original Audio Track Format: \(format) (will be converted to stereo)")
            }
            
            self.audioDecoder = decoder
            
            let scheduler = AudioScheduler(decoder: decoder, engine: audioPlayerEngine)
            self.audioScheduler = scheduler
            
            // Mute AVPlayer (Video Only) - relying on engine.renderPlayer
            engine.renderPlayer.isMuted = true
            
            // Prime the scheduler (start decoder at 0)
            scheduler.seek(to: .zero)
            
            logger.info("[VM] Unified Audio Graph Ready ✅")
        } catch {
            logger.error("[VM] Unified Audio Setup Failed: \(error.localizedDescription)")
        }
    }
    
    private func playFeedbackSound(_ name: String) {
        var url = Bundle.main.url(forResource: name, withExtension: "wav")
        if url == nil {
            url = Bundle.main.url(forResource: name, withExtension: "wav", subdirectory: "wav")
        }
        
        guard let soundURL = url else {
            logger.error("[VM] Feedback sound '\(name).wav' not found in Bundle")
            return
        }
        
        do {
            feedbackPlayer = try AVAudioPlayer(contentsOf: soundURL)
            feedbackPlayer?.volume = 1.0
            feedbackPlayer?.play()
        } catch {
            logger.error("[VM] Failed to play feedback sound: \(error.localizedDescription)")
        }
    }

    deinit {
        // Note: Cannot call @MainActor methods from deinit
        // Cleanup is handled in exit() which should be called before deallocation
        cancellables.forEach { $0.cancel() }
    }

    // Exit hook for UI - also handles BackendAPI cleanup
    public func exit() {
        // Stop BackendAPI before exiting
        backendAPI?.stopListening()
        backendAPI = nil
        
        // Stop Shared Audio Engine
        audioPlayerEngine.stop()
        
        onExit?()
    }

    // Get video name for UI display
    public func getVideoName() async -> String {
        guard let spm = spm else { return "Demo Video" }
        do {
            let mediaJson = try await spm.json(for: mediaId)
            return mediaJson.meta.originalFilename ?? "Video Player"
        } catch {
            logger.error("Failed to load video name: \(error)")
            return "Video Player"
        }
    }

    public func getCreatedAt() async -> Date? {
        guard let spm = spm else { return nil }
        do {
            let mediaJson = try await spm.json(for: mediaId)
            return mediaJson.meta.createdAt
        } catch {
            logger.error("Failed to load createdAt: \(error)")
            return nil
        }
    }

    public func setTimelineZoom(scale: Double) {
        // Clamp zoom scale to a reasonable range, e.g., 1x to 10x
        self.timelineZoomScale = min(10.0, max(1.0, scale))
    }

    private func bind() {
        // Subscribe to engine state publisher and map to ViewPlaybackState
        engine.statePublisher
            .map { engineState in
                ViewPlaybackState(
                    currentTime: Self.safeSeconds(engineState.currentTime),
                    duration: Self.safeSeconds(engineState.duration),
                    isPlaying: engineState.isPlaying,
                    rate: engineState.rate,
                    isBuffering: engineState.isBuffering,
                    canSeek: engineState.canSeek,
                    version: engineState.version
                )
            }
            .removeDuplicates { previous, current in
                // Custom deduplication: ignore version, tolerate small time/rate jitter
                let timeDiff = abs(previous.currentTime - current.currentTime)
                let rateDiff = abs(previous.rate - current.rate)
                let durationDiff = abs(previous.duration - current.duration)

                return timeDiff < 0.033 && // ~1 frame at 30fps
                    rateDiff < 0.01 && // Small rate jitter
                    durationDiff < 0.001 && // Duration rarely changes
                    previous.isPlaying == current.isPlaying &&
                    previous.isBuffering == current.isBuffering &&
                    previous.canSeek == current.canSeek
            }
            // Throttle to ~30 Hz for heavy UI (scheduler already delivers on main)
            .throttle(for: .milliseconds(33), scheduler: DispatchQueue.main, latest: true)
            .sink { [weak self] newState in
                guard let self else { return }
                
                // --- Segment Boundary Logic ---
                if newState.isPlaying {
                    let range = self.currentSegmentRange
                    // Check if we reached the end of the current segment
                    // Use a small epsilon to catch it before it overshoots too much
                    if range.end > 0 && newState.currentTime >= range.end - 0.05 {
                        self.handleSegmentEnd()
                    }
                }
                
                // --- Update Segment Info Text ---
                if let group = self.segmentGroups.first(where: { $0.index == self.currentSegmentIndex }) {
                    self.segmentInfoText = "Segment \(group.index) (\(group.type ?? "?"))"
                } else {
                    self.segmentInfoText = ""
                }
                // ------------------------------
                
                // Log when time reaches or exceeds duration - end reached
                if newState.duration > 0, abs(newState.currentTime - newState.duration) <= 0.033 {
                    let ct = String(format: "%.2f", newState.currentTime)
                    let dur = String(format: "%.2f", newState.duration)
                    let rate = String(format: "%.2f", newState.rate)
                    self.logger
                        .info(
                            "[viewModel,EngineStateEnd, currentTime=\(ct), duration=\(dur), isPlaying=\(newState.isPlaying), rate=\(rate), isBuffering=\(newState.isBuffering), canSeek=\(newState.canSeek), version=\(newState.version)]"
                        )
                }
                self.state = newState
                self.updateDerivedOutputs(from: newState)
            }
            .store(in: &cancellables)

        // Subscribe to AB loop state publisher with deduplication
        abLoopController.statePublisher
            .removeDuplicates()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] state in
                self?.abLoopState = state
            }
            .store(in: &cancellables)
    }

    // Static helper to safely convert CMTime to TimeInterval, avoiding self capture
    private static func safeSeconds(_ time: CMTime) -> TimeInterval {
        let seconds = CMTimeGetSeconds(time)
        if seconds.isNaN || seconds.isInfinite {
            return 0.0
        }
        return max(0.0, seconds)
    }

    // Simple dual playhead logic: freeze timeline when AB loop exists and video is paused
    public var isInAdjustmentMode: Bool {
        abLoopState.isActive && !state.isPlaying
    }

    // Update UI-friendly derived outputs
    private func updateDerivedOutputs(from state: ViewPlaybackState) {
        let range = currentSegmentRange
        let duration = range.end - range.start
        
        // Progress (0.0 to 1.0) within the current segment
        if duration > 0 {
            // Use current time relative to segment start
            let relativeTime = max(0, state.currentTime - range.start)
            progress = min(1.0, max(0.0, relativeTime / duration))
        } else {
            progress = 0.0
        }

        // Formatted time strings using locale-aware formatter
        // Show relative time for position (00:00 relative to start of segment)
        let relativeTime = max(0, state.currentTime - range.start)
        positionText = formatTime(relativeTime)
        durationText = formatTime(duration)

        // Rate text (clamped to 1 decimal for stability)
        let clampedRate = round(state.rate * 10) / 10
        rateText = String(format: "%.1fx", clampedRate)
    }

    // Locale-aware time formatting
    private func formatTime(_ time: TimeInterval) -> String {
        timeFormatter.string(from: time) ?? "00:00"
    }

    public func seek(to seconds: TimeInterval, exact: Bool, isScrubbing: Bool) {
        // Clamp to valid range [0, duration]
        let clampedToDuration = max(0, min(seconds, state.duration))

        // AB clamp: handle optional CMTime values and adjust logic for A/B adjustment
        let finalSeconds: TimeInterval
        if abLoopState.isActive {
            let aSeconds = abLoopState.a.map { CMTimeGetSeconds($0) } ?? 0
            let bSeconds = abLoopState.b.map { CMTimeGetSeconds($0) } ?? state.duration

            if abLoopState.adjusting != .none {
                // While adjusting, only clamp to the opposite endpoint to allow crossing
                if abLoopState.adjusting == .a {
                    // Adjusting A: clamp to B (but allow A to cross B)
                    finalSeconds = min(clampedToDuration, bSeconds)
                } else {
                    // Adjusting B: clamp to A (but allow B to cross A)
                    finalSeconds = max(clampedToDuration, aSeconds)
                }
            } else {
                // When playing: clamp to [A, B]. When paused: allow scrubbing freely outside the loop.
                if state.isPlaying {
                    finalSeconds = max(aSeconds, min(clampedToDuration, bSeconds))
                } else {
                    finalSeconds = clampedToDuration
                }
            }
        } else {
            finalSeconds = clampedToDuration
        }

        // Convert to CMTime using injected timescale
        let cmTime = CMTime(seconds: finalSeconds, preferredTimescale: timescale)

        // Forward to engine with scrubbing state
        engine.seek(to: cmTime, exact: exact, isScrubbing: isScrubbing)
        
        // Phase 6: Seek Unified Audio
        if isScrubbing {
            // Dragging: Stop audio immediately
            audioScheduler?.stop()
            audioPlayerEngine.pause()
        } else {
            // Release: Seek and Restart
            audioScheduler?.seek(to: cmTime)
            audioPlayerEngine.seek(to: cmTime)
            
            // If we are supposed to be playing (checking intent to avoid stale state race), resume audio
            if isPlayingIntent {
                audioPlayerEngine.play()
                audioScheduler?.start()
            }
        }
    }

    // MARK: - Scrubbing Intents

    public func scrubBegan() {
        isScrubbing = true
        scrubPreviewTime = state.currentTime
        scrubPreviewText = positionText
    }

    public func scrubChanged(fraction: Double) {
        // 2. Fraction clamping & zero-duration guard
        let range = currentSegmentRange
        let duration = range.end - range.start
        guard duration > 0 else { return }

        // Prevent scrubbing conflicts during AB loop adjustment
        if abLoopState.adjusting != .none { return }

        let clampedFraction = max(0.0, min(1.0, fraction))
        
        // Map fraction back to absolute time within segment
        let newTime = range.start + (clampedFraction * duration)

        // Send immediate seek to engine (no debouncing)
        seek(to: newTime, exact: false, isScrubbing: true)
    }

    public func scrubEnded(commitExact: Bool = true) {
        isScrubbing = false

        if commitExact {
            // Commit the final position with exact seek
            seek(to: scrubPreviewTime, exact: true, isScrubbing: false)
        }
    }

    // Update scrub preview without seeking (for throttled UI updates)
    public func updateScrubPreview(fraction: Double) {
        let range = currentSegmentRange
        let duration = range.end - range.start
        guard duration > 0 else { return }

        let clampedFraction = max(0.0, min(1.0, fraction))
        let newTime = range.start + (clampedFraction * duration)

        // Update scrub preview immediately for responsive UI
        scrubPreviewTime = newTime
        // Show relative preview time
        scrubPreviewText = formatTime(newTime - range.start)
    }

    // MARK: - Playback Intents

    public func play() {
        isPlayingIntent = true
        
        // Start Unified Audio
        audioPlayerEngine.play()
        audioScheduler?.start()
        
        engine.play()
        InsideModelplayingTimeStart()
        // Notify AB loop controller that playback resumed (for deferred jump-back)
        abLoopController.onPlaybackResumed()
    }

    public func pause() {
        isPlayingIntent = false
        
        // Pause Unified Audio
        audioScheduler?.stop()
        audioPlayerEngine.pause()
        
        engine.pause()
        InsideModelplayingTimeEnd()
    }

    // 5. Convenient toggle for UI bindings
    public func togglePlayPause() {
        if state.isPlaying {
            pause()
        } else {
            play()
        }
    }

    public func changeRate(to rate: Float) {
        // Manual speed control: clamp to 0.5x - 1.0x range
        let clampedRate = max(0.5, min(1.0, rate))
        engine.setRate(clampedRate)
        audioPlayerEngine.setRate(clampedRate)
    }

    public func normalizeRateToOne() {
        if state.isPlaying {
            engine.setRate(1.0)
        } else {
            // When paused, set engine to 1.0 but keep paused; UI will resume at 1.0
            engine.setRate(1.0)
        }
        audioPlayerEngine.setRate(1.0)
    }

    // MARK: - Mirror & Jump Controls

    public func setMirrored(_ mirrored: Bool) {
        
        isMirrored = mirrored
    }

    public func setJumpRange(seconds: TimeInterval) {
        let allowed: [TimeInterval] = [1, 2, 5]
        jumpRangeSeconds = allowed.contains(seconds) ? seconds : 2
    }

    public func jumpForward() {
        guard let group = segmentGroups.first(where: { $0.index == currentSegmentIndex }) else { return }
        if let next = group.next, next != 999 {
            jumpToSegment(index: next)
        }
    }

    public func jumpBackward() {
        guard let group = segmentGroups.first(where: { $0.index == currentSegmentIndex }) else { return }
        if let last = group.last, last != 999 {
            jumpToSegment(index: last)
        }
    }
    
    public func jumpToSegment(index: Int) {
        guard let group = segmentGroups.first(where: { $0.index == index }) else { 
            logger.warning("[VM] jumpToSegment failed: index \(index) not found")
            return 
        }
        logger.info("[VM] Jumping to segment \(index) (range: \(group.range.start)-\(group.range.end))")
        currentSegmentIndex = index
        seek(to: group.range.start, exact: true, isScrubbing: false)
        play()
    }
    
    private func handleSegmentEnd() {
        guard let group = segmentGroups.first(where: { $0.index == currentSegmentIndex }) else { return }
        
        if let nextIndex = group.next, nextIndex != 999 {
            // Jump to next segment
            logger.info("[VM] Auto-advancing to segment \(nextIndex)")
            jumpToSegment(index: nextIndex)
        } else {
            // End of sequence (999), do nothing or pause?
            // "If next == 999 just do nothing" - User request.
            // But if we do *literally* nothing, video continues playing past segment end.
            // "time line operation range defined as current segment start to end" -> We should probably loop or stop.
            // I will PAUSE to prevent playing into "void".
            logger.info("[VM] Segment sequence ended (999). Pausing.")
            pause()
        }
    }

    public func seekToTag(_ tag: Tag) {
        let target = state.isPlaying ? max(0.0, tag.time - 1.0) : tag.time
        seek(to: target, exact: true, isScrubbing: false)
    }

    // MARK: - AB Loop Convenience Intents

    public func startABLoop(at seconds: TimeInterval? = nil) {
        let time = seconds ?? state.currentTime
        abLoopController.start(at: CMTime(seconds: time, preferredTimescale: timescale))
        // firebase analytics
        
        // Ensure dual playhead freezes at current position immediately if paused
        if !state.isPlaying {
            frozenTimelinePosition = state.currentTime
        }
    }

    public func cancelABLoop() {
        // firebase analytics
        if let a = abLoopState.a, let b = abLoopState.b {
            let loopLengthSeconds = (CMTimeGetSeconds(b) - CMTimeGetSeconds(a))
            
        }
        abLoopController.cancel()
    }

    public func beginAdjustA() {
        abLoopController.beginAdjustA()
    }

    public func beginAdjustB() {
        abLoopController.beginAdjustB()
    }

    public func adjustA(to seconds: TimeInterval) {
        abLoopController.adjustA(to: CMTime(seconds: seconds, preferredTimescale: timescale))
    }

    public func adjustB(to seconds: TimeInterval) {
        abLoopController.adjustB(to: CMTime(seconds: seconds, preferredTimescale: timescale))
    }

    public func commitABAdjust() {
        abLoopController.commitAdjust()
    }

    public func nudgeA(by seconds: TimeInterval) {
        abLoopController.nudgeA(by: seconds)
    }

    public func nudgeB(by seconds: TimeInterval) {
        abLoopController.nudgeB(by: seconds)
    }

    // MARK: - AB Loop UI Convenience Methods

    public func startAdjustingA() {
        // Only start adjusting A if not already adjusting A
        if abLoopState.adjusting != .a {
            abLoopController.beginAdjustA()
        }
    }

    public func startAdjustingB() {
        // Only start adjusting B if not already adjusting B
        if abLoopState.adjusting != .b {
            abLoopController.beginAdjustB()
        }
    }

    // MARK: - AB Loop UI State Properties

    // AB Loop active state
    public var isABLoopActive: Bool { abLoopState.isActive }

    // AB Loop adjustment state
    public var isAdjustingABLoop: Bool { abLoopState.adjusting != .none }

    // AB Loop can be adjusted (paused and seekable)
    public var canAdjustABLoop: Bool { abLoopState.canAdjust }

    // AB Loop range (as TimeInterval for UI)
    public var abLoopRange: (a: TimeInterval, b: TimeInterval)? {
        guard let a = abLoopState.a, let b = abLoopState.b else { return nil }
        return (CMTimeGetSeconds(a), CMTimeGetSeconds(b))
    }

    // AB Loop range fractions (0.0 to 1.0 for UI positioning)
    public var abLoopRangeFractions: (a: Double, b: Double)? {
        guard state.duration > 0,
              let range = abLoopRange else { return nil }
        return (range.a / state.duration, range.b / state.duration)
    }

    // Dual playhead: timeline position that should be displayed (frozen during adjustment)
    public var displayTimelinePosition: TimeInterval {
        isInAdjustmentMode ? frozenTimelinePosition : state.currentTime
    }

    // Effective duration for AB loop UI calculations (accounting for endEpsilonSeconds)
    public var effectiveDurationForABLoop: TimeInterval {
        max(0.1, state.duration - 0.02) // 0.02 is endEpsilonSeconds from ABLoopController config
    }

    // MARK: - Tag Management

    /// Adds a new tag at the current playback time. Returns true on success, false if rejected (e.g., max tags
    /// reached).
    @discardableResult
    public func addTag(name: String, notes: String) -> Bool {
        // Enforce a hard cap on the number of tags
        if tags.count >= 20 {
            logger.warning("Rejected addTag: max tags (20) reached")
            return false
        }

        let currentTime = state.currentTime
        guard currentTime.isFinite, currentTime >= 0 else {
            logger.warning("Cannot add tag, invalid current time: \(currentTime)")
            return false
        }
        let trimmedName = String(name.prefix(10))
        let trimmedNotes = String(notes.prefix(50))
        let newTag = Tag(time: currentTime, name: trimmedName, notes: trimmedNotes)
        tags.append(newTag)
        // Sort tags by time, useful for display
        tags.sort { $0.time < $1.time }
        // firebase analytics
        
        logger.info("Added tag '\(trimmedName)' at time \(currentTime)")
        scheduleTagSave()
        return true
    }

    /// Edits an existing tag.
    public func editTag(tagId: UUID, newName: String, newNotes: String) {
        guard let index = tags.firstIndex(where: { $0.id == tagId }) else {
            logger.warning("Cannot edit tag, ID not found: \(tagId)")
            return
        }
        tags[index].name = newName
        tags[index].notes = newNotes
        logger.info("Edited tag '\(newName)'")
        scheduleTagSave()
    }

    /// Deletes a tag by its ID.
    public func deleteTag(tagId: UUID) {
        tags.removeAll { $0.id == tagId }
        logger.info("Deleted tag with ID \(tagId)")
        scheduleTagSave()
    }

    // MARK: - Tag persistence

    private func asRecords() -> [TagRecord] {
        tags.enumerated().map { _, t in
            // Use stable per-session order as fallback id (0 means assign inside storage)
            TagRecord(id: 0, name: t.name, notes: t.notes, time: t.time)
        }
    }

    private func scheduleTagSave(delayMs: Int = 350) {
        guard let spm = spm else {
            logger.info("[VM] skipping tag save - no spm (demo mode)")
            return
        }
        tagSaveTask?.cancel()
        if tagSaveTask != nil {
            logger.info("[VM] rescheduling tag save (debounced) in \(delayMs)ms")
        } else {
            logger.info("[VM] scheduling tag save (debounced) in \(delayMs)ms")
        }
        tagSaveTask = Task { [weak self] in
            guard let self else { return }
            do {
                try await Task.sleep(nanoseconds: UInt64(delayMs) * 1_000_000)
                let records = self.asRecords()
                self.logger
                    .info(
                        "[VM] saving TagRecords count=\(records.count) snapshot=\(records.map { "\($0.id):\($0.name)@\($0.time)" }.joined(separator: ", "))"
                    )
                _ = try await spm.syncTagRecords(for: self.mediaId, records)
                self.logger.info("TagRecords synced (\(records.count)) for id=\(self.mediaId)")
            } catch { /* cancelled or sleep interrupted */ }
        }
    }

    public func flushPendingTagWrite() async {
        guard let spm = spm else {
            logger.info("[VM] skipping tag flush - no spm (demo mode)")
            return
        }
        let records = asRecords()
        tagSaveTask?.cancel()
        logger
            .info(
                "[VM] flushPendingTagWrite TagRecords count=\(records.count) snapshot=\(records.map { "\($0.id):\($0.name)@\($0.time)" }.joined(separator: ", "))"
            )
        do { _ = try await spm.syncTagRecords(for: mediaId, records) } catch {
            logger.warning("Tag flush failed: \(error.localizedDescription)")
        }
        logger.info("[VM] flushed TagRecords count=\(records.count)")
    }
}

// MARK: - BackendAPIDelegate

extension VideoPlayerViewModel: BackendAPIDelegate {
    public func backendAPI(_ api: BackendAPI, didReceiveCommand command: VideoCommand, content: String?) {
        logger.info("[VM,BackendAPIDelegate,didReceiveCommand,command=\(command.rawValue),content=\(content ?? "nil")]")
        executeVideoCommand(command, content: content)
    }
    
    public func backendAPI(_ api: BackendAPI, didEncounterError error: Error) {
        logger.error("[VM,BackendAPIDelegate,didEncounterError,error=\(error.localizedDescription)]")
    }
    
    public func backendAPIDidStartListening(_ api: BackendAPI) {
        logger.info("[VM,BackendAPIDelegate,didStartListening]")
    }
    
    public func backendAPIDidStopListening(_ api: BackendAPI) {
        logger.info("[VM,BackendAPIDelegate,didStopListening]")
    }
    
    public func backendAPI(_ api: BackendAPI, didDetectSpeech isSpeaking: Bool) {
        let status = isSpeaking ? "🎤 SPEAKING" : "🔇 SILENT"
        logger.info("[VM,BackendAPIDelegate,didDetectSpeech,\(status)]")
        if isSpeaking {
            self.speechStartVideoTime = self.state.currentTime
            logger.info("[VM] Captured speech start video time: \(String(format: "%.2f", self.state.currentTime))s")
        }
    }
    
    public func backendAPI(_ api: BackendAPI, didCaptureAudioData data: Data, duration: TimeInterval) {
        logger.info("[VM,BackendAPIDelegate,didCaptureAudioData,size=\(data.count) bytes,duration=\(String(format: "%.2f", duration))s]")
        // TODO: Send audio data to your AWS backend for transcription
    }
    
    // MARK: - Execute Video Commands from BackendAPI
    
    private func executeVideoCommand(_ command: VideoCommand, content: String?) {
        switch command {
        case .jumpForward, .nextSegment:
            jumpForward()
            
        case .jumpBackward:
            // "Backward" -> Jump to last segment
            logger.info("[VM] Executing backward command (jump to last segment)")
            jumpBackward()
            
        case .replaySegment:
            logger.info("[VM] Executing replaySegment with feedback")
            Task {
                
                
                // Seek to current segment start
                seek(to: currentSegmentRange.start, exact: true, isScrubbing: false)
                
            }
            
        case .slowRate:
            logger.info("[VM] Executing slowRate command with feedback (content=\(content ?? "nil"))")
            
            guard let group = segmentGroups.first(where: { $0.index == currentSegmentIndex }) else { return }
            let type = group.type ?? ""
            
            // If current is FM75 or FM100 -> Jump Backward
            if type == "FM75" || type == "FM100" {
                logger.info("[VM] slowRate: current is \(type), jumping backward")
                jumpBackward()
            } else {
                // Else: Reduce speed by 0.1
                var requestedRate: Float?
                if let t = content, let r = Float(t.replacingOccurrences(of: "x", with: "")) {
                    requestedRate = r
                }

                Task {
                    
                    
                    let currentRate = state.rate
                    let newRate = requestedRate ?? max(0.5, min(1.0, currentRate - 0.1))
                    
                    changeRate(to: newRate)
                    logger.info("[VM] Slowing rate from \(String(format: "%.1f", currentRate)) to \(String(format: "%.1f", newRate))")
                    
                    
                }
            }
            
        case .resumeRate:
            logger.info("[VM] Executing resumeRate (setRate=1.0)")
            changeRate(to: 1.0)
            play() // Ensure playback resumes synchronously with audio engine
            
        case .pause:
            logger.info("[VM] Executing Pause")
            pause()
            
        case .play:
            logger.info("[VM] Executing Play")
            play()
            
        case .playMusic:
            logger.info("[VM] Executing Play Music (content: \(content ?? "nil"))")
            
            guard let group = segmentGroups.first(where: { $0.index == currentSegmentIndex }) else { return }
            let type = group.type ?? ""
            let currentTarget = group.target ?? "F" // Default to F if missing
            let currentPart = group.part
            
            // If already in music mode, do nothing
            if ["FM50", "FM75", "FM100"].contains(type) {
                logger.info("[VM] playMusic: Already in music mode (\(type)), doing nothing.")
                return
            }
            
            // Find target FM50 segment with matching view target (F or B) and same part
            if let targetGroup = segmentGroups.first(where: { ($0.type == "FM50") && ($0.target == currentTarget) && ($0.part == currentPart) }) {
                logger.info("[VM] playMusic: Jumping to segment \(targetGroup.index) (FM50, \(currentTarget), part: \(currentPart ?? -1))")
                jumpToSegment(index: targetGroup.index)
            } else {
                logger.warning("[VM] playMusic: No matching FM50 segment found for target \(currentTarget) in part \(currentPart ?? -1)")
            }
             
        case .demonstrate:
            logger.info("[VM] Executing Demonstrate")
            guard let group = segmentGroups.first(where: { $0.index == currentSegmentIndex }) else { return }
            let currentPart = group.part
            
            // Jump to type == D within same part
            if let targetGroup = segmentGroups.first(where: { $0.type == "D" && $0.part == currentPart }) {
                logger.info("[VM] demonstrate: Jumping to segment \(targetGroup.index) (type: D, part: \(currentPart ?? -1))")
                jumpToSegment(index: targetGroup.index)
            } else {
                logger.warning("[VM] demonstrate: No segment with type D found in part \(currentPart ?? -1).")
            }
             
        case .turnAround:
            logger.info("[VM] Executing Turn Around")
            guard let group = segmentGroups.first(where: { $0.index == currentSegmentIndex }) else { return }
            let type = group.type ?? ""
            let currentPart = group.part
            
            // If current segment type == D, do nothing
            if type == "D" {
                logger.info("[VM] turnAround: Current type is D, doing nothing.")
                return
            }
            
            let currentTarget = group.target ?? "F"
            let newTarget = (currentTarget == "F") ? "B" : "F"
            
            // Jump to same type but different target within same part
            if let targetGroup = segmentGroups.first(where: { $0.type == type && $0.target == newTarget && $0.part == currentPart }) {
                logger.info("[VM] turnAround: Jumping to segment \(targetGroup.index) (type: \(type), target: \(newTarget), part: \(currentPart ?? -1))")
                jumpToSegment(index: targetGroup.index)
            } else {
                logger.warning("[VM] turnAround: No matching segment found for type \(type), target \(newTarget) in part \(currentPart ?? -1)")
            }
             
        case .explain:
            logger.info("[VM] Executing Explain (content: \(content ?? "nil"))")
            guard let group = segmentGroups.first(where: { $0.index == currentSegmentIndex }) else { return }
            let currentTarget = group.target ?? "F"
            let currentPart = group.part
            
            let targetType: String
            if content == "legs" {
                targetType = "EL"
            } else if content == "arms" {
                targetType = "EU"
            } else {
                targetType = "EF"
            }
            
            // Jump to calculated type with same target within same part
            if let targetGroup = segmentGroups.first(where: { $0.type == targetType && $0.target == currentTarget && $0.part == currentPart }) {
                logger.info("[VM] explain: Jumping to segment \(targetGroup.index) (type: \(targetType), target: \(currentTarget), part: \(currentPart ?? -1))")
                jumpToSegment(index: targetGroup.index)
            } else {
                logger.warning("[VM] explain: No matching segment found for type \(targetType), target \(currentTarget) in part \(currentPart ?? -1)")
            }
            
        case .followAlong:
            logger.info("[VM] Executing Follow Along (content: \(content ?? "nil"))")
            guard let group = segmentGroups.first(where: { $0.index == currentSegmentIndex }) else { return }
            let currentTarget = group.target ?? "F"
            let currentPart = group.part
            
            var targetType: String? = nil
            if content == "counts" {
                targetType = "FC"
            } else if content == "lyrics" {
                targetType = "FL"
            }
            
            if let type = targetType {
                if let targetGroup = segmentGroups.first(where: { $0.type == type && $0.target == currentTarget && $0.part == currentPart }) {
                    logger.info("[VM] followAlong: Jumping to segment \(targetGroup.index) (type: \(type), target: \(currentTarget), part: \(currentPart ?? -1))")
                    jumpToSegment(index: targetGroup.index)
                } else {
                    logger.warning("[VM] followAlong: No matching segment found for type \(type), target \(currentTarget) in part \(currentPart ?? -1)")
                }
            } else {
                logger.warning("[VM] followAlong: Unknown content '\(content ?? "nil")', doing nothing.")
            }
            
        case .openEnd:
            logger.info("[VM] Executing Open Ended Question (content: \(content ?? "nil"))")
        }
    }
}
