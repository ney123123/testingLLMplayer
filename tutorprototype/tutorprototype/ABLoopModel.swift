import Combine
import CoreMedia
import Foundation
import OSLog
import QuartzCore

/*
 ABLoopController — Creates and manages a single A/B loop over the Engine timeline
 - Created/terminated by Coordinator only; does not own Engine lifecycle
 - Issues Engine commands (seek/setRate) but Engine remains SSOT for time/state
 - One Loop at a time; adjustments only when paused; debounced tolerant seeks during adjustment
 */

public struct ABLoopState: Equatable, @unchecked Sendable {
    public enum Adjusting: Equatable { case none, a, b }
    public let isActive: Bool
    public let a: CMTime?
    public let b: CMTime?
    public let adjusting: Adjusting
    public let canAdjust: Bool // derived from latest engine state (!isPlaying && canSeek)
    public let gen: UInt64 // loop generation

    public static let inactive = ABLoopState(
        isActive: false,
        a: nil,
        b: nil,
        adjusting: .none,
        canAdjust: false,
        gen: 0
    )
}

public protocol ABLoopControllingForVM: AnyObject {
    var statePublisher: AnyPublisher<ABLoopState, Never> { get }
    var warningPublisher: AnyPublisher<String, Never> { get }
    func snapshot() -> ABLoopState
    func start(at currentTime: CMTime?)
    func cancel()
    func beginAdjustA()
    func beginAdjustB()
    func adjustA(to time: CMTime)
    func adjustB(to time: CMTime)
    func commitAdjust()
    func nudgeA(by seconds: TimeInterval)
    func nudgeB(by seconds: TimeInterval)
    func onPlaybackResumed()
}

public protocol ABLoopLifecycle: AnyObject {
    func teardown()
}

public final class ABLoopController: ABLoopControllingForVM, ABLoopLifecycle {
    // Logger for debugging AB loop state changes
    private let logger = Logger(subsystem: "com.example.VideoPlayerApp", category: "ABLoopController")

    // MARK: - Configuration

    public struct Configuration {
        public let defaultLength: TimeInterval // e.g., 2.0
        public let minLength: TimeInterval // e.g., 0.1
        public let endEpsilon: TimeInterval // keep in sync with Engine
        public let scrubDebounceMs: Int // align with Engine for feel
        public let snapToMarkers: Bool
        public let snapThreshold: TimeInterval
        public init(defaultLength: TimeInterval,
                    minLength: TimeInterval,
                    endEpsilon: TimeInterval,
                    scrubDebounceMs: Int,
                    snapToMarkers: Bool,
                    snapThreshold: TimeInterval)
        {
            self.defaultLength = defaultLength
            self.minLength = minLength
            self.endEpsilon = endEpsilon
            self.scrubDebounceMs = scrubDebounceMs
            self.snapToMarkers = snapToMarkers
            self.snapThreshold = snapThreshold
        }

        public static var `default`: Configuration {
            .init(defaultLength: 2.0,
                  minLength: 0.5,
                  endEpsilon: 0.02,
                  scrubDebounceMs: 15,
                  snapToMarkers: false,
                  snapThreshold: 0.15)
        }
    }

    // MARK: - Internal Loop

    private final class Loop {
        var a: CMTime
        var b: CMTime
        enum Adjusting { case none, a, b }
        var adjusting: Adjusting = .none
        var gen: UInt64 = 0
        init(a: CMTime, b: CMTime) { self.a = a
            self.b = b
        }
    }

    // MARK: - Public state surface (publisher + snapshot)

    public var statePublisher: AnyPublisher<ABLoopState, Never> {
        stateSubject.receive(on: DispatchQueue.main).eraseToAnyPublisher()
    }

    public var warningPublisher: AnyPublisher<String, Never> { warnings.eraseToAnyPublisher() }

    // this one is return the state once immediatley , for if-else or other logic
    // not like statePublisher( continuous update)
    public func snapshot() -> ABLoopState { stateSubject.value }

    // Minimal convenience accessors based on snapshot
    public var isActive: Bool { stateSubject.value.isActive }
    public var range: (a: CMTime, b: CMTime)? {
        let s = stateSubject.value
        guard let a = s.a, let b = s.b else { return nil }
        return (a, b)
    }

    // MARK: - Dependencies

    private let engine: PlayerEngineService
    private let config: Configuration

    // MARK: - Internals

    private var loop: Loop?
    private var cancellables: Set<AnyCancellable> = []
    private var scrubDebounceWorkItem: DispatchWorkItem?
    private var pendingAdjustTime: CMTime?
    private var lastJumpBackAt: CMTime?
    private var lastJumpBackWall: CFTimeInterval?
    private var shouldJumpBackOnResume: Bool = false

    private let warnings = PassthroughSubject<String, Never>()
    private let stateSubject = CurrentValueSubject<ABLoopState, Never>(.inactive)

    private let queue = DispatchQueue(label: "abloop.controller.queue")
    private static let queueKey = DispatchSpecificKey<UInt8>()
    private static let queueContext: UInt8 = 1
    private var lastEngineState: PlaybackState?
    private var loopGenCounter: UInt64 = 0

    // Media-change detection
    private var prevCanSeek: Bool?
    private var prevDuration: CMTime?
    private var mediaChangeCandidate: Bool = false

    // Emission minimization
    private var lastEmittedCanAdjust: Bool?

    // End-of-file epsilon alignment
    private let endEpsilonSeconds: Double

    // MARK: - Lifecycle (Coordinator only)

    public init(engine: PlayerEngineService, config: Configuration = .default, engineEndEpsilonSeconds: Double? = nil) {
        self.engine = engine
        self.config = config
        self.endEpsilonSeconds = engineEndEpsilonSeconds ?? config.endEpsilon
        // Mark queue context for reentrancy checks
        queue.setSpecific(key: Self.queueKey, value: Self.queueContext)
        bind()
    }

    deinit { teardown() }

    public func teardown() {
        // Perform cleanup synchronously on the controller queue to ensure
        // all async captures of self are cancelled before deallocation
        if DispatchQueue.getSpecific(key: Self.queueKey) != Self.queueContext {
            queue.sync { self.teardownLocked() }
        } else {
            teardownLocked()
        }
    }

    private func teardownLocked() {
        self.cancelLocked()
        self.scrubDebounceWorkItem?.cancel()
        self.scrubDebounceWorkItem = nil
        self.pendingAdjustTime = nil
        self.cancellables.removeAll()
    }

    // MARK: - Loop control (VM/UI)

    public func start(at currentTime: CMTime?) {
        onQ {
            let wasPlaying = self.lastEngineState?.isPlaying ?? false
            let latest = currentTime ?? self.lastEngineState?.currentTime ?? .zero
            guard let duration = self.knownDurationLocked() else {
                self.warnings.send("Cannot start AB loop: unknown duration")
                return
            }
            let eps = CMTime(seconds: self.endEpsilonSeconds, preferredTimescale: duration.timescale)
            let a0 = self.clampToRange(latest, lower: .zero, upper: CMTimeSubtract(duration, eps))
            let minLen = max(self.config.minLength, 0.01)
            let bSeconds = CMTimeGetSeconds(a0) + max(self.config.defaultLength, minLen)
            let b0 = self.clampToRange(CMTime(seconds: bSeconds, preferredTimescale: duration.timescale),
                                       lower: CMTimeAdd(
                                           a0,
                                           CMTime(seconds: minLen, preferredTimescale: duration.timescale)
                                       ),
                                       upper: CMTimeSubtract(duration, eps))

            // Replace any existing loop
            self.cancelLocked()
            let l = Loop(a: a0, b: b0)
            self.loopGenCounter &+= 1
            l.gen = self.loopGenCounter
            self.loop = l
            self.emitStateIfChangedLocked()

            // Snap to A; honor previous play intent
            let toSec = CMTimeGetSeconds(a0)
            let fromSec = CMTimeGetSeconds(latest)
            self.engine.seek(to: a0, exact: true, isScrubbing: false)
            if wasPlaying {
                // Delegate to Engine policy; will resume when ready/keepUp
                self.engine.play()
            }
        }
    }

    public func cancel() { onQ { self.cancelLocked() } }

    // Adjust (allowed only when paused)
    public func beginAdjustA() { onQ { self.setAdjustingLocked(.a) } }
    public func beginAdjustB() { onQ { self.setAdjustingLocked(.b) } }

    public func adjustA(to time: CMTime) { onQ { self.adjustLocked(.a, to: time) } }
    public func adjustB(to time: CMTime) { onQ { self.adjustLocked(.b, to: time) } }

    public func commitAdjust() { onQ { self.commitAdjustLocked() } }
    ///
    /// nudge is not using in anywhere for now,( it is generated by AI)
    // /but we will keep it for future use( like fit to the beat/ other ticks marker)
    public func nudgeA(by seconds: TimeInterval) { onQ { self.nudgeLocked(.a, by: seconds) } }
    public func nudgeB(by seconds: TimeInterval) { onQ { self.nudgeLocked(.b, by: seconds) } }

    // MARK: - Binding

    private func bind() {
        engine.statePublisher
            .sink { [weak self] state in
                self?.onQ {
                    guard let self else { return }
                    // Media change detection: canSeek true->false->true, or duration shrink/reset
                    let prevSeek = self.prevCanSeek ?? state.canSeek
                    let prevDur = self.prevDuration ?? state.duration
                    if prevSeek, !state.canSeek { self.mediaChangeCandidate = true }
                    let prevSec = CMTimeGetSeconds(prevDur)
                    let curSec = CMTimeGetSeconds(state.duration)
                    if prevSec.isFinite && prevSec > 0, !curSec.isFinite || curSec <= 0 || curSec < prevSec - 0.5 {
                        self.mediaChangeCandidate = true
                    }

                    self.lastEngineState = state
                    self.handleLocked(state: state)

                    if self.mediaChangeCandidate, state.canSeek {
                        self.cancelLocked()
                        self.mediaChangeCandidate = false
                    }

                    // Only emit when canAdjust toggles (loop mutations emit themselves)
                    let canAdj = (state.canSeek) && (!state.isPlaying)
                    if canAdj != self.lastEmittedCanAdjust {
                        self.emitStateIfChangedLocked()
                        self.lastEmittedCanAdjust = canAdj
                    }

                    self.prevCanSeek = state.canSeek
                    self.prevDuration = state.duration
                }
            }
            .store(in: &cancellables)

        engine.errorPublisher
            .sink { [weak self] err in
                self?.onQ {
                    if case .fatal = err { self?.cancelLocked() }
                }
            }
            .store(in: &cancellables)
    }

    private func handleLocked(state: PlaybackState) {
        guard let l = loop else { return }
        // Only jump when active and playing and seekable
        guard state.canSeek, state.isPlaying else {
            return
        }
        let eps = CMTime(seconds: endEpsilonSeconds, preferredTimescale: state.duration.timescale)
        let nearB = CMTimeSubtract(l.b, eps)
        let currentTime = state.currentTime
        let currentTimeSeconds = CMTimeGetSeconds(currentTime)
        let nearBSeconds = CMTimeGetSeconds(nearB)
        let bSeconds = CMTimeGetSeconds(l.b)
        let aSeconds = CMTimeGetSeconds(l.a)

        if CMTimeCompare(currentTime, nearB) >= 0 {
            // If currently adjusting, defer the jump-back until adjustment is committed
            if l.adjusting != .none {
                shouldJumpBackOnResume = true
                return
            }

            // Cooldown: avoid re-trigger right at A and avoid rapid wall-clock re-triggers
            let now = CACurrentMediaTime()
            if let lastW = lastJumpBackWall, (now - lastW) < 0.08 {
                return
            }
            if let _ = lastJumpBackAt, CMTimeCompare(currentTime, CMTimeAdd(l.a, eps)) <= 0 {
                return
            }
            lastJumpBackAt = l.a
            lastJumpBackWall = now
            let aSeconds = CMTimeGetSeconds(l.a)
            self.engine.seek(to: l.a, exact: true, isScrubbing: false)
        }
    }

    // MARK: - Adjust internals (locked)

    private func setAdjustingLocked(_ which: Loop.Adjusting) {
        guard let l = loop else { return }
        // require paused
        if lastEngineState?.isPlaying ?? false {
            warnings.send("Must pause before adjusting A/B loop")
            return
        }
        l.adjusting = which
        shouldJumpBackOnResume = false // Reset flag when starting new adjustment
        emitStateIfChangedLocked()
    }

    private func adjustLocked(_ which: Loop.Adjusting, to time: CMTime) {
        guard let l = loop else { return }
        guard l.adjusting == which else { return }
        guard let duration = knownDurationLocked() else { return }
        let eps = CMTime(seconds: endEpsilonSeconds, preferredTimescale: duration.timescale)
        let minLen = CMTime(seconds: max(config.minLength, 0.01), preferredTimescale: duration.timescale)

        switch which {
        case .a:
            var newA = clampToRange(time, lower: .zero, upper: CMTimeSubtract(duration, eps))
            if CMTimeCompare(newA, CMTimeSubtract(l.b, minLen)) >= 0 {
                // push B forward to preserve min length
                l.b = clampToRange(CMTimeAdd(newA, minLen), lower: .zero, upper: CMTimeSubtract(duration, eps))
                newA = CMTimeMinimum(newA, CMTimeSubtract(l.b, minLen))
            }
            l.a = newA
            emitStateIfChangedLocked()
            debouncedPreviewSeek(to: newA)
        case .b:
            var newB = clampToRange(time, lower: .zero, upper: CMTimeSubtract(duration, eps))
            if CMTimeCompare(newB, CMTimeAdd(l.a, minLen)) <= 0 {
                // push A backward to preserve min length
                l.a = clampToRange(CMTimeSubtract(newB, minLen), lower: .zero, upper: CMTimeSubtract(duration, eps))
                newB = CMTimeMaximum(newB, CMTimeAdd(l.a, minLen))
            }
            l.b = newB
            emitStateIfChangedLocked()
            debouncedPreviewSeek(to: newB)
        case .none:
            break
        }
    }

    private func commitAdjustLocked() {
        guard let l = loop else { return }
        l.adjusting = .none
        emitStateIfChangedLocked()

        // Check if we need to jump back after adjustment is committed
        if shouldJumpBackOnResume {
            shouldJumpBackOnResume = false
            // Only jump if currently playing and outside the range
            if let state = lastEngineState, state.isPlaying {
                let eps = CMTime(seconds: endEpsilonSeconds, preferredTimescale: state.duration.timescale)
                let nearB = CMTimeSubtract(l.b, eps)
                if CMTimeCompare(state.currentTime, nearB) >= 0 {
                    logger
                        .info(
                            "[abLoopController,seek, reason=jumpBackAfterAdjust, from=\(String(format: "%.2f", CMTimeGetSeconds(state.currentTime))), to=\(String(format: "%.2f", CMTimeGetSeconds(l.a))), exact=true]"
                        )
                    self.engine.seek(to: l.a, exact: true, isScrubbing: false)
                }
            }
        }
    }

    private func nudgeLocked(_ which: Loop.Adjusting, by seconds: TimeInterval) {
        guard let l = loop else { return }
        let duration = knownDurationLocked() ?? lastEngineState?.duration ?? .zero
        let eps = CMTime(seconds: endEpsilonSeconds, preferredTimescale: duration.timescale)
        let delta = CMTime(seconds: seconds, preferredTimescale: duration.timescale)
        switch which {
        case .a:
            let t = clampToRange(CMTimeAdd(l.a, delta), lower: .zero, upper: CMTimeSubtract(duration, eps))
            adjustLocked(.a, to: t)
        case .b:
            let t = clampToRange(CMTimeAdd(l.b, delta), lower: .zero, upper: CMTimeSubtract(duration, eps))
            adjustLocked(.b, to: t)
        case .none:
            break
        }
    }

    // the seek for adjusting a and b bar
    // same as the scrubbing seek, it is a debounced seek
    private func debouncedPreviewSeek(to time: CMTime) {
        scrubDebounceWorkItem?.cancel()
        pendingAdjustTime = time
        let myGen = loop?.gen
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            guard let t = self.pendingAdjustTime else { return }
            guard let gen = myGen, gen == self.loop?.gen else { return }
            self.pendingAdjustTime = nil
            let toSec = CMTimeGetSeconds(t)
            self.logger
                .info("[abLoopController,seek, reason=preview, to=\(String(format: "%.2f", toSec)), exact=false]")
            self.engine.seek(to: t, exact: false, isScrubbing: false)
        }
        scrubDebounceWorkItem = work
        let delay = DispatchTimeInterval.milliseconds(config.scrubDebounceMs)
        queue.asyncAfter(deadline: .now() + delay, execute: work)
    }

    // MARK: - Helpers

    private func onQ(_ work: @escaping () -> Void) { queue.async(execute: work) }

    private func knownDurationLocked() -> CMTime? {
        guard let d = lastEngineState?.duration, !d.isIndefinite, CMTimeGetSeconds(d) > 0 else { return nil }
        return d
    }

    private func clampToRange(_ t: CMTime, lower: CMTime, upper: CMTime) -> CMTime {
        CMTimeMinimum(upper, CMTimeMaximum(lower, t))
    }

    private func emitStateIfChangedLocked() {
        let newState = computeStateLocked()
        if newState != stateSubject.value {
            // Log the state change with current time and all AB loop state variables
            let currentTime = lastEngineState?.currentTime ?? .zero
            let currentTimeSeconds = CMTimeGetSeconds(currentTime)

            let aSeconds = newState.a.map { CMTimeGetSeconds($0) } ?? 0
            let bSeconds = newState.b.map { CMTimeGetSeconds($0) } ?? 0

            logger
                .info(
                    "[abLoopController,ABLoopState, isActive=\(newState.isActive), a=\(String(format: "%.2f", aSeconds)), b=\(String(format: "%.2f", bSeconds)), adjusting=\(String(describing: newState.adjusting)), canAdjust=\(newState.canAdjust), gen=\(newState.gen), currentTime=\(String(format: "%.2f", currentTimeSeconds))]"
                )

            stateSubject.send(newState)
            lastEmittedCanAdjust = newState.canAdjust
        }
    }

    private func computeStateLocked() -> ABLoopState {
        let canAdj = (lastEngineState?.canSeek ?? false) && !(lastEngineState?.isPlaying ?? false)
        guard let l = loop else {
            return ABLoopState(isActive: false, a: nil, b: nil, adjusting: .none, canAdjust: canAdj, gen: 0)
        }
        let adj: ABLoopState.Adjusting = switch l.adjusting { case .none: .none
        case .a: .a
        case .b: .b }
        return ABLoopState(isActive: true, a: l.a, b: l.b, adjusting: adj, canAdjust: canAdj, gen: l.gen)
    }

    private func cancelLocked() {
        loop = nil
        scrubDebounceWorkItem?.cancel()
        scrubDebounceWorkItem = nil
        pendingAdjustTime = nil
        lastJumpBackAt = nil
        lastJumpBackWall = nil
        shouldJumpBackOnResume = false
        emitStateIfChangedLocked()
    }

    // Called when playback resumes to check if we need to jump back
    public func onPlaybackResumed() {
        onQ {
            guard let l = self.loop, self.shouldJumpBackOnResume else { return }
            guard let state = self.lastEngineState, state.isPlaying else { return }

            self.shouldJumpBackOnResume = false
            let eps = CMTime(seconds: self.endEpsilonSeconds, preferredTimescale: state.duration.timescale)
            let nearB = CMTimeSubtract(l.b, eps)
            if CMTimeCompare(state.currentTime, nearB) >= 0 {
                self.logger
                    .info(
                        "[abLoopController,seek, reason=jumpBackOnResume, from=\(String(format: "%.2f", CMTimeGetSeconds(state.currentTime))), to=\(String(format: "%.2f", CMTimeGetSeconds(l.a))), exact=true]"
                    )
                self.engine.seek(to: l.a, exact: true, isScrubbing: false)
            }
        }
    }
}
