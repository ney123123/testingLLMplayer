/*
 PlayerEngine / PlaybackSession — Single Source of Truth (SSOT)
 - Owns AVPlayer, AVPlayerItem, observers, timers, notifications
 - Exposes: statePublisher (snapshot stream), errorPublisher (warning/fatal)
 - Accepts: commands (load, play, pause, seek, setRate)
 - Processes commands on a single serial queue; debounces dense seeks
 - Responsible for teardown(): stop, remove observers, release resources
 - No UI or navigation responsibilities; does not know about Coordinator/ViewModel/View
 */
import AVFoundation
import Combine
import CoreMedia
import Foundation
import OSLog

public struct PlaybackState: Equatable {
    // rate semantics: this is the actual output rate from the player (not the intended targetRate)
    public var currentTime: CMTime
    public var duration: CMTime
    public var isPlaying: Bool
    public var rate: Float
    public var isBuffering: Bool
    public var canSeek: Bool
    public let version: Int

    public init(currentTime: CMTime,
                duration: CMTime,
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
        /// buffering is for handle the intention from user can't not be furfill temporarily because of issue of
        /// hardware/decoding of the video
        self.isBuffering = isBuffering
        self.canSeek = canSeek
        self.version = version
    }
}

public enum PlayerEngineError: Error, Equatable {
    case warning(message: String)
    case fatal(message: String)
}

public protocol PlayerEngineService: AnyObject {
    var statePublisher: AnyPublisher<PlaybackState, Never> { get }
    var errorPublisher: AnyPublisher<PlayerEngineError, Never> { get }

    // Read-only player for rendering purposes
    var renderPlayer: AVPlayer { get }

    func load()
    func play()
    func pause()
    func seek(to time: CMTime, exact: Bool, isScrubbing: Bool)
    func setRate(_ rate: Float)
    func teardown()
}

public final class DefaultPlayerEngineService: PlayerEngineService {
    private let stateSubject: CurrentValueSubject<PlaybackState, Never>
    private let errorSubject = PassthroughSubject<PlayerEngineError, Never>()
    private let commandQueue = DispatchQueue(label: "player.engine.service.commands", qos: .userInitiated)

    /// Engine configuration. Centralizes tunables so callers can adjust behavior without touching internals.
    /// Keeping these immutable per-instance makes threading simpler and behavior predictable.
    public struct Configuration {
        public let timeUpdateHz: Int
        public let seekToleranceBefore: TimeInterval
        public let seekToleranceAfter: TimeInterval
        public let scrubbingDebounceMs: Int
        public let initialRate: Float
        public let timebaseTimescale: CMTimeScale
        // Reset semantics at different lifecycle moments
        public let resetStateOnLoadStart: Bool
        public let resetStateOnTeardown: Bool
        // Epsilon controls
        public let endOfFileEpsilonSeconds: Double
        public let seekEqualityEpsilonSeconds: Double
        // Optional preroll policy for paused exact seeks
        public let enablePausedExactPreroll: Bool
        // Rate controls
        public let maxRate: Float
        public let rateEqualityEpsilon: Float
        // Start policy
        public let startPlaybackOnlyWhenLikelyToKeepUp: Bool

        public init(timeUpdateHz: Int,
                    seekToleranceBefore: TimeInterval,
                    seekToleranceAfter: TimeInterval,
                    scrubbingDebounceMs: Int,
                    initialRate: Float,
                    timebaseTimescale: CMTimeScale,
                    resetStateOnLoadStart: Bool,
                    resetStateOnTeardown: Bool,
                    endOfFileEpsilonSeconds: Double,
                    seekEqualityEpsilonSeconds: Double,
                    enablePausedExactPreroll: Bool,
                    maxRate: Float,
                    rateEqualityEpsilon: Float,
                    startPlaybackOnlyWhenLikelyToKeepUp: Bool)
        {
            self.timeUpdateHz = timeUpdateHz
            self.seekToleranceBefore = seekToleranceBefore
            self.seekToleranceAfter = seekToleranceAfter
            self.scrubbingDebounceMs = scrubbingDebounceMs
            self.initialRate = initialRate
            self.timebaseTimescale = timebaseTimescale
            self.resetStateOnLoadStart = resetStateOnLoadStart
            self.resetStateOnTeardown = resetStateOnTeardown
            self.endOfFileEpsilonSeconds = endOfFileEpsilonSeconds
            self.seekEqualityEpsilonSeconds = seekEqualityEpsilonSeconds
            self.enablePausedExactPreroll = enablePausedExactPreroll
            self.maxRate = maxRate
            self.rateEqualityEpsilon = rateEqualityEpsilon
            self.startPlaybackOnlyWhenLikelyToKeepUp = startPlaybackOnlyWhenLikelyToKeepUp
        }

        public static var `default`: Configuration {
            Configuration(timeUpdateHz: 30,
                          seekToleranceBefore: 0.05,
                          seekToleranceAfter: 0.10,
                          scrubbingDebounceMs: 120,
                          initialRate: 1.0,
                          timebaseTimescale: 600,
                          resetStateOnLoadStart: false,
                          resetStateOnTeardown: true,
                          endOfFileEpsilonSeconds: 0.02,
                          seekEqualityEpsilonSeconds: 0.05,
                          enablePausedExactPreroll: false,
                          maxRate: 4.0,
                          rateEqualityEpsilon: 0.01,
                          startPlaybackOnlyWhenLikelyToKeepUp: true)
        }
    }

    private let configuration: Configuration
    private let player: AVPlayer
    private var playerItem: AVPlayerItem?

    // Engine identity and intent
    private let engineID = UUID()
    private var targetRate: Float
    private var loadGen: UInt64 = 0
    // Intended vs actual rate: targetRate represents the desired rate; PlaybackState.rate carries actual output rate
    private var wantsToPlay: Bool { targetRate > 0 }
    private var deferredSeek: (time: CMTime, exact: Bool)?
    private var scrubDebounceWorkItem: DispatchWorkItem?
    private var pendingSeekTime: CMTime?
    private var pendingSeekExact: Bool?
    private var lastIssuedSeekTime: CMTime?
    private var currentMediaURL: URL?
    private var lastNonZeroRate: Float

    // Observation tokens / storage
    private var timeObserverToken: Any?
    private var kvoObservations: [NSKeyValueObservation] = []
    private var cancellables: Set<AnyCancellable> = []

    private var hasEmittedFatal: Bool = false
    private var noteTokens: [NSObjectProtocol] = []
    private var lastIsPlaybackLikelyToKeepUp: Bool = false
    private var lastIsPlaybackBufferEmpty: Bool = false
    private var isAtEndOfVideo: Bool = false

    // Queue assertion key
    private let queueKey = DispatchSpecificKey<Void>()

    // Observability scaffold
    private let logger = Logger(subsystem: "com.example.videoplayer", category: "PlayerEngineService")

    /// subscribed by ViewModel, getting the state of the player
    public var statePublisher: AnyPublisher<PlaybackState, Never> {
        stateSubject
            .receive(on: DispatchQueue.main)
            .eraseToAnyPublisher()
    }

    /// subscribed by ViewModel/ coordinator, getting the error of the player
    public var errorPublisher: AnyPublisher<PlayerEngineError, Never> {
        errorSubject
            .receive(on: DispatchQueue.main)
            .eraseToAnyPublisher()
    }

    /// Stable identity useful for logging and linkage checks in Coordinator/ViewModel.
    public var id: UUID { engineID }

    /// Initializes the playback core and policies (actionAtItemEnd, stalling behavior), but does NOT create an
    /// AVPlayerItem.
    /// Deferring item creation to load() reduces observer churn and makes lifecycle well-defined.
    public init(configuration: Configuration = .default, mediaURL: URL) {
        self.configuration = configuration
        self.player = AVPlayer()
        self.currentMediaURL = mediaURL
        self.targetRate = configuration.initialRate
        self.lastNonZeroRate = configuration.initialRate

        // Initial snapshot (version 0) so subscribers have immediate state upon subscription.
        let initial = PlaybackState(currentTime: .zero,
                                    duration: .zero,
                                    isPlaying: false,
                                    rate: 0.0,
                                    isBuffering: false,
                                    canSeek: false,
                                    version: 0)
        self.stateSubject = CurrentValueSubject<PlaybackState, Never>(initial)

        self.player.actionAtItemEnd = .pause
        self.player.automaticallyWaitsToMinimizeStalling = true

        // Configure audio session for video playback

        // Tag the command queue for assertions (and possible preconditions) to ensure deterministic
        // ordering/debuggability.
        commandQueue.setSpecific(key: queueKey, value: ())

        // Do not create AVPlayerItem here; load() will manage it
    }

    deinit {
        // Ensure teardown executes synchronously before deallocation to avoid leaking observers/time observers.
        if DispatchQueue.getSpecific(key: queueKey) != nil {
            _teardownOnQueue()
        } else {
            commandQueue.sync { _teardownOnQueue() }
        }
    }

    /// ensure the operation is on the commandQueue
    /// what is commandQueue? it is a serial queue being a single source of truth, for the command from viewModel/
    /// coordinator come in in multiple thread
    private func assertOnCommandQueue(file: StaticString = #file, line: UInt = #line) {
        #if DEBUG
            dispatchPrecondition(condition: .onQueue(commandQueue))
            assert(
                DispatchQueue.getSpecific(key: queueKey) != nil,
                "Must execute on commandQueue",
                file: file,
                line: line
            )
        #endif
    }

    /// Unified timescale and conversion helpers to ensure all CMTimes are comparable/precise across operations.
    private var ts: CMTimeScale { configuration.timebaseTimescale }
    private func t(_ seconds: TimeInterval) -> CMTime { CMTime(seconds: seconds, preferredTimescale: ts) }
    /// as method above, it is for the commandQueue
    private func onQ(_ work: @escaping () -> Void) {
        if DispatchQueue.getSpecific(key: queueKey) != nil { work() }
        else { commandQueue.async(execute: work) }
    }

    // CMTime helpers
    private func normalize(_ time: CMTime) -> CMTime { CMTimeConvertScale(time, timescale: ts, method: .default) }
    private func seconds(_ time: CMTime) -> Double {
        let s = CMTimeGetSeconds(time)
        if s.isNaN || s.isInfinite { return 0 }
        return s
    }

    private func approximatelyEqual(_ a: CMTime, _ b: CMTime, epsilonSeconds: Double) -> Bool {
        let diff = CMTimeSubtract(normalize(a), normalize(b))
        return fabs(seconds(diff)) <= epsilonSeconds
    }

    // Epsilon is for avoid the time get at / get out of the end of the video
    private func clampToDurationWithEndEpsilon(_ time: CMTime, duration: CMTime) -> CMTime {
        let zero = CMTime.zero
        let d = duration
        if d.isIndefinite || seconds(d) <= 0 { return CMTimeMaximum(normalize(time), zero) }
        let eps = t(configuration.endOfFileEpsilonSeconds)
        let endMinusEps = CMTimeMaximum(zero, CMTimeSubtract(d, eps))
        return CMTimeMinimum(endMinusEps, CMTimeMaximum(zero, normalize(time)))
    }

    // Rate helpers
    private func clampRate(_ r: Float) -> Float { max(0, min(configuration.maxRate, r)) }
    private func approxEqualRate(_ a: Float, _ b: Float) -> Bool { fabsf(a - b) <= configuration.rateEqualityEpsilon }

    /// update the state of the player
    private func updateState(_ mutate: (inout PlaybackState) -> Void) {
        assertOnCommandQueue()
        let before = stateSubject.value
        var s = before
        mutate(&s)
        guard s != before else { return }
        let bumped = PlaybackState(currentTime: s.currentTime,
                                   duration: s.duration,
                                   isPlaying: s.isPlaying,
                                   rate: s.rate,
                                   isBuffering: s.isBuffering,
                                   canSeek: s.canSeek,
                                   version: s.version + 1)
        stateSubject.send(bumped)
    }

    // Compute buffering from both keepUp and bufferEmpty in one place to avoid flip-flop between signals.
    private func recomputeBufferingState() {
        assertOnCommandQueue()
        let previous = stateSubject.value.isBuffering
        let newBuffering: Bool = if !wantsToPlay {
            false
        } else {
            // Buffering when we intend to play but either we are not likely to keep up or buffer is empty
            !lastIsPlaybackLikelyToKeepUp || lastIsPlaybackBufferEmpty
        }
        if newBuffering != previous {
            updateState { s in
                s.isBuffering = newBuffering
                // isPlaying remains intent-based (reflect wantsToPlay)
                s.isPlaying = self.wantsToPlay
            }
            if newBuffering == false, wantsToPlay {
                // Re-assert rate after buffering recovers
                maybeApplyHardwareRate(targetRate)
            }
        }
    }

    // the method that actually apply the rate in 底層AVPlayer
    private func maybeApplyHardwareRate(_ r: Float) {
        assertOnCommandQueue()
        guard stateSubject.value.canSeek else { return }
        if r == 0 {
            player.pause()
            return
        }
        let okToStart = !configuration.startPlaybackOnlyWhenLikelyToKeepUp || lastIsPlaybackLikelyToKeepUp
        if okToStart { player.rate = r }
    }

    /// load the URL( build in while init), and load the key, then build the AVPlayerItem
    public func load() {
        onQ { [weak self] in
            guard let self else { return }
            self.assertOnCommandQueue()

            // Phase A: Prologue & cleanup
            self.loadGen &+= 1 // overflow-tolerant increment
            let myGen = self.loadGen
            self.hasEmittedFatal = false

            self.lastIssuedSeekTime = nil
            self.lastIsPlaybackLikelyToKeepUp = false
            self.lastIsPlaybackBufferEmpty = false
            self.isAtEndOfVideo = false
            self.scrubDebounceWorkItem?.cancel()
            self.scrubDebounceWorkItem = nil
            self.pendingSeekTime = nil
            self.pendingSeekExact = nil
            self.deferredSeek = nil
            // Detach old observers/time observers and release previous item
            self.player.pause()
            self.playerItem?.cancelPendingSeeks()
            if let token = self.timeObserverToken {
                self.player.removeTimeObserver(token)
                self.timeObserverToken = nil
            }
            self.kvoObservations.forEach { $0.invalidate() }
            self.kvoObservations.removeAll()
            self.noteTokens.forEach { NotificationCenter.default.removeObserver($0) }
            self.noteTokens.removeAll()
            NotificationCenter.default.removeObserver(self)
            self.player.replaceCurrentItem(with: nil)
            self.playerItem = nil

            // Policy: player starts paused on new load
            self.targetRate = 0

            // Optional reset at load start; reflect paused intent (no buffering yet) and locked seek until ready
            self.updateState { s in
                if self.configuration.resetStateOnLoadStart {
                    s.currentTime = .zero
                    s.duration = .zero
                }
                s.isPlaying = false
                s.rate = 0
                s.isBuffering = false
                s.canSeek = false
            }

            // Phase B: Asset + key loading
            let options: [String: Any] = [AVURLAssetPreferPreciseDurationAndTimingKey: true]
            guard let url = self.currentMediaURL else {
                self.emitFatalOnceAndCleanupOnQueue("Missing media URL")
                return
            }
            let asset = AVURLAsset(url: url, options: options)
            let keys = ["playable", "hasProtectedContent", "duration", "tracks"]
            let keyLoadStart = Date()
            asset.loadValuesAsynchronously(forKeys: keys) { [weak self] in
                let elapsedMsTotal = Int(Date().timeIntervalSince(keyLoadStart) * 1000)
                self?.onQ { [weak self] in
                    guard let self else { return }
                    self.assertOnCommandQueue()
                    guard myGen == self.loadGen else { return } // generation guard

                    // Re-validate keys and build richer error if any fails
                    var failingKey: String?
                    var failingStatus: AVKeyValueStatus = .unknown
                    var failingError: NSError?
                    var statusDump: [(String, String)] = []
                    for key in keys {
                        var err: NSError?
                        let status = asset.statusOfValue(forKey: key, error: &err)
                        statusDump.append((key, String(describing: status)))
                        if status != .loaded {
                            failingKey = key
                            failingStatus = status
                            failingError = err
                            break
                        }
                    }
                    if let key = failingKey {
                        let reason = failingError?.localizedDescription ?? "unknown error"
                        self.logger
                            .error(
                                "Asset key loading failed url=\(url.absoluteString, privacy: .public) key=\(key) status=\(String(describing: failingStatus)) error=\(reason)"
                            )
                        self
                            .emitFatalOnceAndCleanupOnQueue(
                                "Asset key loading failed for key=\(key), status=\(failingStatus), error=\(reason)"
                            )
                        return
                    }

                    if asset.hasProtectedContent {
                        self.logger.error("Protected content not supported url=\(url.absoluteString, privacy: .public)")
                        self.emitFatalOnceAndCleanupOnQueue("Protected content is not supported")
                        return
                    }

                    let assetDuration = asset.duration
                    if assetDuration.isIndefinite == false, CMTimeGetSeconds(assetDuration) <= 0 {
                        self.logger.error("Invalid media duration url=\(url.absoluteString, privacy: .public)")
                        self.emitFatalOnceAndCleanupOnQueue("Invalid media duration")
                        return
                    }

                    // Publish duration early if known
                    if assetDuration.isIndefinite == false {
                        self.updateState { s in s.duration = assetDuration }
                    }

                    // Phase C: Create & replace AVPlayerItem
                    let item = DispatchQueue.main.sync {
                        AVPlayerItem(asset: asset, automaticallyLoadedAssetKeys: keys)
                    }
                    item.audioTimePitchAlgorithm = .timeDomain
                    self.playerItem = item

                    // Phase D: Observers & time observer (public KVO key paths)
                    let keepUpObs = item.observe(\.isPlaybackLikelyToKeepUp, options: [.new]) { [weak self] _, change in
                        self?.onQ { [weak self] in
                            guard let self else { return }
                            self.assertOnCommandQueue()
                            guard myGen == self.loadGen else { return }
                            self.lastIsPlaybackLikelyToKeepUp = change.newValue ?? false
                            self.recomputeBufferingState()
                        }
                    }
                    self.kvoObservations.append(keepUpObs)

                    let emptyObs = item.observe(\.isPlaybackBufferEmpty, options: [.new]) { [weak self] _, change in
                        self?.onQ { [weak self] in
                            guard let self else { return }
                            self.assertOnCommandQueue()
                            guard myGen == self.loadGen else { return }
                            guard myGen == self.loadGen else { return }
                            self.lastIsPlaybackBufferEmpty = change.newValue ?? false
                            self.recomputeBufferingState()
                        }
                    }
                    self.kvoObservations.append(emptyObs)

                    let statusObs = item.observe(\.status, options: [.new]) { [weak self] item, _ in
                        self?.onQ { [weak self] in
                            guard let self else { return }
                            self.assertOnCommandQueue()
                            guard myGen == self.loadGen else { return }
                            switch item.status {
                            case .readyToPlay:
                                // Gate canSeek on readiness; republish duration if it was unknown
                                self.updateState { s in
                                    s.canSeek = true
                                    if s.duration == .zero || s.duration.isIndefinite { s.duration = asset.duration }
                                    s.isPlaying = false // start paused policy
                                    s.isBuffering = false
                                    s.rate = 0
                                }
                                // Apply any deferred seek that arrived before readiness
                                self.applyDeferredSeekIfAny()
                            case .failed:
                                self.logger
                                    .error(
                                        "Player item failed url=\(url.absoluteString, privacy: .public) error=\(item.error?.localizedDescription ?? "unknown error")"
                                    )
                                self
                                    .emitFatalOnceAndCleanupOnQueue(
                                        "Player item failed to load: \(item.error?.localizedDescription ?? "unknown error")"
                                    )
                            default:
                                break
                            }
                        }
                    }
                    self.kvoObservations.append(statusObs)

                    // Notifications
                    let endTok = NotificationCenter.default.addObserver(
                        forName: .AVPlayerItemDidPlayToEndTime,
                        object: item,
                        queue: nil
                    ) { [weak self] _ in
                        self?.onQ { [weak self] in
                            guard let self else { return }
                            self.assertOnCommandQueue()
                            guard myGen == self.loadGen else { return }
                            self.isAtEndOfVideo = true
                            self.updateState { s in
                                s.isPlaying = false
                                s.rate = 0
                                s.isBuffering = false
                                // keep canSeek = true so the user can scrub back
                            }
                        }
                    }
                    self.noteTokens.append(endTok)

                    let failTok = NotificationCenter.default.addObserver(
                        forName: .AVPlayerItemFailedToPlayToEndTime,
                        object: item,
                        queue: nil
                    ) { [weak self] _ in
                        self?.onQ { [weak self] in
                            guard let self else { return }
                            self.assertOnCommandQueue()
                            guard myGen == self.loadGen else { return }
                            self.errorSubject.send(.warning(message: "Failed to play to end"))
                        }
                    }
                    self.noteTokens.append(failTok)

                    // Replace current item after observers are ready
                    self.player.replaceCurrentItem(with: item)

                    // Periodic time observer
                    let interval = CMTime(
                        seconds: 1.0 / Double(self.configuration.timeUpdateHz),
                        preferredTimescale: self.ts
                    )
                    self.timeObserverToken = self.player.addPeriodicTimeObserver(
                        forInterval: interval,
                        queue: self.commandQueue
                    ) { [weak self] time in
                        self?.onQ { [weak self] in
                            guard let self else { return }
                            self.assertOnCommandQueue()
                            guard myGen == self.loadGen else { return }
                            let actualRate = self.player.rate
                            self.updateState { s in
                                s.currentTime = time
                                s.rate = actualRate
                                // isPlaying is intent-based; do not overwrite here
                            }
                        }
                    }
                }
            }
        }
    }

    /// it is actually setting rate of video to the last Non-Zero rate( for resuming)
    // or 1.0( for the first play behaviour),
    // also seek to the beginning if at the end
    /// and update the state
    public func play() {
        onQ { [weak self] in
            guard let self else { return }
            self.assertOnCommandQueue()

            // If at the end of video, seek to beginning first
            if self.isAtEndOfVideo {
                self.isAtEndOfVideo = false
                self.seek(to: .zero, exact: true, isScrubbing: false)
            }

            let desired = (self.lastNonZeroRate > 0) ? self.lastNonZeroRate : self.configuration.initialRate
            self.setRate(desired)
        }
    }

    /// setting rate to 0, and update the state
    public func pause() {
        onQ { [weak self] in
            guard let self else { return }
            self.assertOnCommandQueue()
            if self.targetRate == 0 { // early-out
                // optional: if already paused, ensure isPlaying/isBuffering are correct
                self.updateState { s in s.isPlaying = false
                    s.isBuffering = false
                    s.rate = 0
                }
                return
            }
            self.targetRate = 0
            self.player.pause()
            self.updateState { s in
                s.isPlaying = false
                s.isBuffering = false
                s.rate = 0
            }
        }
    }

    /// Public API. Serializes seek requests and allows for exact vs tolerant seeks. Debouncing should occur internally.

    /// set the rate of the video, and update the state
    public func setRate(_ rate: Float) {
        onQ { [weak self] in
            guard let self else { return }
            self.assertOnCommandQueue()
            let clamped = self.clampRate(rate)
            if self.approxEqualRate(self.targetRate, clamped) { return }
            self.targetRate = clamped
            if clamped > 0 { self.lastNonZeroRate = clamped }
            self.updateState { s in s.isPlaying = (clamped > 0) }
            self.recomputeBufferingState()
            self.maybeApplyHardwareRate(clamped)
        }
    }

    public func resetRate() {
        // Reset to 1.0x speed
        setRate(1.0)
    }

    /// go the the time of the video
    public func seek(to time: CMTime, exact: Bool, isScrubbing: Bool) {
        onQ { [weak self] in
            guard let self else { return }
            self.assertOnCommandQueue()
            self.handleSeekRequest(time: time, exact: exact, isScrubbing: isScrubbing)
        }
    }

    /// Public API. Enqueues a safe, idempotent teardown on the command queue; internal cleanup is synchronous on that
    /// queue.
    public func teardown() {
        onQ { [weak self] in
            guard let self else { return }
            self.assertOnCommandQueue()
            self._teardownOnQueue()
        }
    }

    //
    private func handleSeekRequest(time: CMTime, exact: Bool, isScrubbing: Bool) {
        assertOnCommandQueue()
        // only record the latest seek request if the player is not in CanSeek state
        guard stateSubject.value.canSeek else {
            deferredSeek = (time: time, exact: exact)
            return
        }

        // Clamp to [0, duration-eps] if known
        let duration = stateSubject.value.duration
        let clamped = clampToDurationWithEndEpsilon(time, duration: duration)

        // Reset end-of-video flag when seeking to any position
        isAtEndOfVideo = false

        /// exact is used for manual seeking/ jumping behaviour, higher accuracy
        /// !exact is for scrubbing behavior
        if exact == false {
            // Immediate scrubbing: no debouncing
            scrubDebounceWorkItem?.cancel()
            scrubDebounceWorkItem = nil
            pendingSeekTime = nil
            pendingSeekExact = nil
            let myGen = loadGen
            issueSeek(to: clamped, exact: false, isScrubbing: isScrubbing, gen: myGen)
        } else {
            // Discrete jumps: cancel any pending scrub and seek immediately
            scrubDebounceWorkItem?.cancel()
            scrubDebounceWorkItem = nil
            pendingSeekTime = nil
            pendingSeekExact = nil
            let myGen = loadGen
            issueSeek(to: clamped, exact: true, isScrubbing: isScrubbing, gen: myGen)
        }
    }

    /// actually apply the seek to底層AvPlayer，and 抑制重複 seek before apply it
    private func issueSeek(to time: CMTime, exact: Bool, isScrubbing: Bool, gen: UInt64) {
        assertOnCommandQueue()
        let duration = stateSubject.value.duration
        let clamped = clampToDurationWithEndEpsilon(time, duration: duration)
        // Dedupe identical seeks unless the playhead has drifted away from the target
        if let last = lastIssuedSeekTime, approximatelyEqual(
            last,
            clamped,
            epsilonSeconds: configuration.seekEqualityEpsilonSeconds
        ) {
            let current = stateSubject.value.currentTime
            // If we're still effectively at the target, skip; otherwise allow re-seek (e.g., AB jump-back)
            if approximatelyEqual(current, clamped, epsilonSeconds: configuration.seekEqualityEpsilonSeconds) {
                return
            }
        }
        lastIssuedSeekTime = clamped
        playerItem?.cancelPendingSeeks()

        // Use larger tolerances during scrubbing for smoother seeking
        let toleranceBefore: CMTime
        let toleranceAfter: CMTime
        if exact {
            toleranceBefore = .zero
            toleranceAfter = .zero
        } else if isScrubbing {
            // Larger tolerances during scrubbing for smoother seeking
            toleranceBefore = CMTime(seconds: 0.1, preferredTimescale: ts)
            toleranceAfter = CMTime(seconds: 0.1, preferredTimescale: ts)
        } else {
            // Default tolerances for non-scrubbing seeks
            toleranceBefore = CMTime(seconds: configuration.seekToleranceBefore, preferredTimescale: ts)
            toleranceAfter = CMTime(seconds: configuration.seekToleranceAfter, preferredTimescale: ts)
        }
        #if DEBUG
            let s = self.stateSubject.value
            let ct = String(format: "%.2f", self.seconds(s.currentTime))
            let dur = String(format: "%.2f", self.seconds(s.duration))
            let rate = String(format: "%.2f", s.rate)
            let target = String(format: "%.2f", self.seconds(clamped))
            let tolBsec = String(format: "%.2f", self.seconds(toleranceBefore))
            let tolAsec = String(format: "%.2f", self.seconds(toleranceAfter))
            self.logger
                .debug(
                    "[PlayerEngineService, seeking, currentTime=\(ct), duration=\(dur), isPlaying=\(s.isPlaying), rate=\(rate), isBuffering=\(s.isBuffering), canSeek=\(s.canSeek), version=\(s.version), target=\(target), exact=\(exact), isScrubbing=\(isScrubbing), tolB=\(tolBsec), tolA=\(tolAsec)]"
                )
        #endif
        player.seek(to: clamped, toleranceBefore: toleranceBefore, toleranceAfter: toleranceAfter) { [weak self] _ in
            self?.onQ { [weak self] in
                guard let self else { return }
                self.assertOnCommandQueue()
                guard gen == self.loadGen else { return }
                if exact, !self.wantsToPlay, self.configuration.enablePausedExactPreroll {
                    self.player.preroll(atRate: 0) { _ in }
                }
                if self.wantsToPlay {
                    self.maybeApplyHardwareRate(self.targetRate)
                    // Update isPlaying state after seek completion to reflect current intent
                    self.updateState { s in s.isPlaying = true }
                }
            }
        }
    }

    /// apply the seek request that from the period of !readyToPlay
    private func applyDeferredSeekIfAny() {
        assertOnCommandQueue()
        guard stateSubject.value.canSeek else { return }
        guard let request = deferredSeek else { return }
        deferredSeek = nil
        let myGen = loadGen
        let duration = stateSubject.value.duration
        let clamped = clampToDurationWithEndEpsilon(request.time, duration: duration)
        issueSeek(to: clamped, exact: request.exact, isScrubbing: false, gen: myGen)
    }

    /// Internal, synchronous teardown. Must run on commandQueue. Removes observers/time observers, clears tokens,
    /// releases the current item, and (optionally) resets state depending on Configuration.resetStateOnLoadStart.
    private func _teardownOnQueue() {
        assertOnCommandQueue()
        // Stop playback immediately and cancel pending seeks before releasing the item
        player.pause()
        playerItem?.cancelPendingSeeks()
        scrubDebounceWorkItem?.cancel()
        scrubDebounceWorkItem = nil
        pendingSeekTime = nil
        pendingSeekExact = nil
        deferredSeek = nil
        lastIssuedSeekTime = nil
        currentMediaURL = nil
        if let token = timeObserverToken {
            player.removeTimeObserver(token)
            timeObserverToken = nil
        }
        kvoObservations.forEach { $0.invalidate() }
        kvoObservations.removeAll()
        noteTokens.forEach { NotificationCenter.default.removeObserver($0) }
        noteTokens.removeAll()
        NotificationCenter.default.removeObserver(self)
        cancellables.removeAll()
        player.replaceCurrentItem(with: nil)
        playerItem = nil
        hasEmittedFatal = false

        // Audio session is managed by VideoCoordinator; no deactivation here
        // Reset semantics: typically we reset on teardown to clear UI; configurable
        if configuration.resetStateOnTeardown {
            updateState { s in
                s.currentTime = .zero
                s.duration = .zero
                s.isPlaying = false
                s.rate = 0
                s.isBuffering = false
                s.canSeek = false
            }
        }
    }

    /// Emits a fatal error once and cleans to a predictable state (no item, no observers).
    private func emitFatalOnceAndCleanupOnQueue(_ message: String) {
        assertOnCommandQueue()
        guard hasEmittedFatal == false else { return }
        hasEmittedFatal = true
        errorSubject.send(.fatal(message: message))
        _teardownOnQueue()
    }

    public var renderPlayer: AVPlayer { player }
}
