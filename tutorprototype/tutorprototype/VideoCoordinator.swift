/*
 VideoCoordinator — Flow & Assembly
 - Preflight: validate media/JSON, gather metadata; route to error on failure
 - Assembly (happy path): Engine → ViewModel → View; then present FullscreenShell
 - Holds strong reference to Engine for session lifetime; calls engine.teardown() on exit
 - Presents shell quickly with placeholder and swaps in VideoPlayerView on readiness
 - Single composition point: owns creation and dependency injection; others do not create these
 */
@preconcurrency import AVFoundation
import Combine
import Foundation
import OSLog
import SwiftUI
import UIKit

public struct PreflightInputs: @unchecked Sendable {
    public let mediaURL: URL
    public let json: MediaJson?

    public init(mediaURL: URL, json: MediaJson?) {
        self.mediaURL = mediaURL
        self.json = json
    }
}

public enum PreflightError: Error {
    case invalidFormat(String)
    case missingPermissions
    case metadataUnavailable
    case other(String)
}

@MainActor
public final class VideoCoordinator: ObservableObject {
    // Logger for debugging and flow tracking
    private let logger = Logger(subsystem: "com.example.VideoPlayerApp", category: "VideoCoordinator")

    // State Management
    public enum ShellState: Equatable {
        case placeholder
        case timeout
        case error(String)
        case player

        public static func == (lhs: VideoCoordinator.ShellState, rhs: VideoCoordinator.ShellState) -> Bool {
            switch (lhs, rhs) {
            case (.placeholder, .placeholder): true
            case (.timeout, .timeout): true
            case let (.error(l), .error(r)): l == r
            case (.player, .player): true
            default: false
            }
        }
    }

    private enum PresentationState {
        case idle
        case presenting
        case presented
        case dismissing
    }

    // Single instance guarantee: one engine/controller per coordinator session, held via protocols
    private var engine: PlayerEngineService?
    private var abLoopController: (ABLoopLifecycle & ABLoopControllingForVM)?
    private var cancellables: Set<AnyCancellable> = []
    private var engineConfig = DefaultPlayerEngineService.Configuration.default
    private var abLoopConfig = ABLoopController.Configuration.default

    // Dependencies
    private let spm: StorageProcessingManager?
    private var targetId: UUID?
    private var directURL: URL?  // For playing bundled/demo videos directly
    private let onReleased: (() -> Void)?

    // Presentation state
    @Published fileprivate(set) var shellState: ShellState = .placeholder
    private var presentationState: PresentationState = .idle
    private var lastInputs: PreflightInputs?
    fileprivate var playerView: VideoPlayerView?
    private weak var hostingController: UIHostingController<AnyView>?
    private var presentationStartTime: Date?
    private var preflightGeneration: UInt64 = 0
    private var pendingReady: Bool = false

    private var perfStartTs: Date?
    public func setPerfStart(_ ts: Date) { perfStartTs = ts }

    private var isAudioSessionActive: Bool = false

    private func activateAudioSessionIfNeeded() {
        guard !isAudioSessionActive else {
            return
        }

        let t0 = Date()
        do {
            try AVAudioSession.sharedInstance().setActive(true, options: [])
        } catch {
            print("[Audio] activate failed: \(error.localizedDescription)")
        }
        let t1 = Date()
        isAudioSessionActive = true
    }

    private func deactivateAudioSessionIfActive() {
        guard isAudioSessionActive else {
            return
        }

        let t0 = Date()
        do { try AVAudioSession.sharedInstance().setActive(false, options: []) } catch {
            print("[Audio] deactivate failed: \(error.localizedDescription)")
        }
        let t1 = Date()
        isAudioSessionActive = false
    }

    /// Initialize with StorageProcessingManager and media ID (for library videos)
    public init(spm: StorageProcessingManager, id: UUID, onReleased: @escaping () -> Void = {}) {
        self.spm = spm
        self.targetId = id
        self.directURL = nil
        self.onReleased = onReleased
        // Configure audio session for video playback
        configureAudioSession()
    }

    /// Initialize with a direct URL (for bundled/demo videos)
    public init(directURL: URL, onReleased: @escaping () -> Void = {}) {
        self.spm = nil
        self.targetId = nil
        self.directURL = directURL
        self.onReleased = onReleased
        // Configure audio session for video playback
        configureAudioSession()
    }

    public func setTarget(id: UUID) {
        self.targetId = id
        self.directURL = nil
    }

    public func setDirectURL(_ url: URL) {
        self.directURL = url
        self.targetId = nil
    }

    public func startPlayback() {
        let t0 = perfStartTs ?? Date()
        Task {
            await startPlaybackAsync()
        }
    }

    private func startPlaybackAsync() async {
        let t0 = perfStartTs ?? Date()

        // If a session is already presented or in the process of presenting, dismiss it first,
        // and then restart the playback flow with the new inputs once dismissal is complete.
        if presentationState != .idle {
            await withCheckedContinuation { continuation in
                onDismiss {
                    continuation.resume()
                }
            }
        }

        // Guard against starting a new session while one is already being torn down.
        guard presentationState == .idle else {
            return
        }
        presentationState = .presenting

        do {
            let p0 = Date()
            let inputs = try await preflight()
            lastInputs = inputs
            assembleAndPresent(with: inputs)
        } catch let error as PreflightError {
            presentationState = .idle
            // 2. Show preflight failure in the shell instead of just printing
            shellState = .error(error.localizedDescription)
        } catch {
            presentationState = .idle
            shellState = .error(error.localizedDescription)
        }
    }

    private func preflight() async throws -> PreflightInputs {
        // If we have a direct URL, use it (for bundled/demo videos)
        if let directURL = directURL {
            return PreflightInputs(mediaURL: directURL, json: nil)
        }
        
        // Otherwise, resolve through StorageProcessingManager
        guard let spm = spm, let targetId = targetId else {
            throw PreflightError.other("No media source configured")
        }
        let url = try await spm.mediaURL(for: targetId)
        let json = try? await spm.json(for: targetId)
        return PreflightInputs(mediaURL: url, json: json)
    }

    private func assembleAndPresent(with inputs: PreflightInputs) {
        // Present the initial UI shell first for maximum perceived speed.
        presentShellInitially()
        let t0 = perfStartTs ?? Date()
        print("[Perf] shell presented (request) (+\(Int(Date().timeIntervalSince(t0) * 1000))ms)")

        // Defer heavy assembly to the next main actor task (more reliable than raw GCD for SwiftUI)
        Task { @MainActor [weak self] in
            guard let self else { return }
            print("[Perf] assembly task started (+\(Int(Date().timeIntervalSince(t0) * 1000))ms)")

            let a0 = Date()
            // Preload tags concurrently with engine construction (only if we have spm and targetId)
            let preloadId = self.targetId
            let preloadSpm = self.spm
            let preloadTagsTask = Task.detached { () async -> [Tag] in
                guard let spm = preloadSpm, let id = preloadId else {
                    print("[Coordinator] skipping tag preload - no spm or id (demo mode)")
                    return []
                }
                let records = await(try? spm.getTagRecords(for: id)) ?? []
                print("[Coordinator] preload fetched TagRecords count=\(records.count) for id=\(id)")
                return records.map { Tag(time: $0.time, name: $0.name, notes: $0.notes) }
            }

            // 1. Create the core components
            let engine = DefaultPlayerEngineService(configuration: self.engineConfig, mediaURL: inputs.mediaURL)
            let abLoopController = ABLoopController(
                engine: engine,
                config: self.abLoopConfig,
                engineEndEpsilonSeconds: self.engineConfig.endOfFileEpsilonSeconds
            )
            self.engine = engine
            self.abLoopController = abLoopController
            print(
                "[Perf] engine+abloop constructed in \(Int(Date().timeIntervalSince(a0) * 1000))ms (+\(Int(Date().timeIntervalSince(t0) * 1000))ms)"
            )

            // 2. Create the UI components
            let v0 = Date()
            let initialTagsObjects = await preloadTagsTask.value
            print("[Coordinator] passing initial Tags to VM count=\(initialTagsObjects.count)")
            
            // Use targetId if available, otherwise generate a demo UUID
            let mediaId = self.targetId ?? UUID()
            
            let viewModel = VideoPlayerViewModel(spm: self.spm,
                                                 engine: engine,
                                                 abLoopController: abLoopController,
                                                 timescale: self.engineConfig.timebaseTimescale,
                                                 minLoopLengthSeconds: self.abLoopConfig.minLength,
                                                 onExit: { [weak self] in self?.onDismiss() },
                                                 id: mediaId,
                                                 initialTags: initialTagsObjects,
                                                 mediaURL: inputs.mediaURL)
            let view = VideoPlayerView(viewModel: viewModel)
            self.playerView = view
            print(
                "[Perf] viewModel+view built in \(Int(Date().timeIntervalSince(v0) * 1000))ms (+\(Int(Date().timeIntervalSince(t0) * 1000))ms)"
            )

            // 3. Subscribe to engine events and then load the media
            self.setupEngineObserversAndLoad(inputs: inputs)
        }
    }

    private func presentShellInitially() {
        // Ensure this runs on the main thread for UI operations
        DispatchQueue.main.async { [weak self] in
            guard let self else {
                return
            }
            guard self.hostingController == nil else {
                return
            }

            self.presentationStartTime = Date()
            self.shellState = .placeholder

            // Activate audio now so background music pauses as the shell appears
            self.activateAudioSessionIfNeeded()

            let rootView = CoordinatorRootView(coordinator: self)
            let hostingController = UIHostingController(rootView: AnyView(rootView))
            hostingController.modalPresentationStyle = .overFullScreen
            hostingController.modalTransitionStyle = .crossDissolve
            self.hostingController = hostingController

            guard let topVC = self.getTopViewController() else {
                self.presentationState = .idle // Abort
                return
            }
            topVC.present(hostingController, animated: true) { [weak self] in
                self?.presentationState = .presented
                // If engine readiness arrived before presentation, transition now
                if let self, self.pendingReady {
                    self.pendingReady = false
                    if self.shellState == .placeholder || self.shellState == .timeout {
                        self.shellState = .player
                    }
                }
            }
        }
    }

    private func setupEngineObserversAndLoad(inputs _: PreflightInputs) {
        guard let engine else { return }
        let t0 = perfStartTs ?? Date()

        // 1. Timeout race guard: increment generation token
        preflightGeneration &+= 1
        let currentGeneration = preflightGeneration

        // Subscribe to engine errors
        engine.errorPublisher
            .receive(on: DispatchQueue.main)
            .sink { [weak self] error in
                guard let self, self.presentationState == .presented else { return }
                switch error {
                case let .warning(message):
                    self.showWarningToast(message)
                case let .fatal(message):
                    self.shellState = .error(message)
                    self.engine?.teardown()
                    self.abLoopController?.teardown()
                }
            }
            .store(in: &cancellables)

        // On the first signal that the engine is ready, switch the view
        engine.statePublisher
            .first { $0.canSeek }
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                guard let self else { return }
                if self.presentationState == .presented {
                    if self.shellState == .placeholder || self.shellState == .timeout {
                        self.shellState = .player
                    }
                } else {
                    // Defer transition until presentation completes
                    self.pendingReady = true
                }
            }
            .store(in: &cancellables)

        // Timeout handling with generation guard
        DispatchQueue.main.asyncAfter(deadline: .now() + 8.0) { [weak self] in
            guard let self, self.presentationState == .presented else { return }
            guard currentGeneration == self.preflightGeneration else { return }
            if self.shellState == .placeholder {
                self.shellState = .timeout
            }
        }

        // Now, load the media
        engine.load()
        
    }

    fileprivate func retryLoad() {
        guard let engine, let inputs = lastInputs else {
            return
        }
        shellState = .placeholder
        presentationStartTime = Date() // Reset timer for timeout

        // Reset A/B loop state for a clean slate
        abLoopController?.cancel()

        // Clear old subscriptions and set up new ones before loading again
        cancellables.removeAll()
        setupEngineObserversAndLoad(inputs: inputs)
    }

    private func showWarningToast(_ message: String) {
        logger.warning("Engine warning: \(message)")
    }

    public func onDismiss(completion: (() -> Void)? = nil) {
        guard presentationState == .presented || presentationState == .presenting else {
            completion?()
            return
        }
        presentationState = .dismissing

        abLoopController?.teardown()
        abLoopController = nil
        engine?.teardown()
        engine = nil

        DispatchQueue.main.async { [weak self] in
            guard let self else { completion?()
                return
            }

            let cleanup = {
                self.hostingController = nil
                // Deactivate audio session so other apps remain paused (no notify to resume)
                self.deactivateAudioSessionIfActive()
                self.resetStateForNextSession()
                completion?()
                // Notify owner (AppCoordinator) that this coordinator can be released
                self.onReleased?()
            }

            if let hc = self.hostingController {
                hc.dismiss(animated: true, completion: cleanup)
            } else {
                
                cleanup()
            }
        }
    }

    private func resetStateForNextSession() {
        shellState = .placeholder
        presentationState = .idle
        lastInputs = nil
        playerView = nil
        presentationStartTime = nil
        preflightGeneration = 0
        cancellables.removeAll()
        pendingReady = false
    }

    public func pausePlayback() {
        engine?.pause()
    }

    private func routeToError(_ error: PreflightError) {
        // 2. Show preflight failure in the shell instead of just printing
        shellState = .error(error.localizedDescription)
    }

    // Audio session configuration
    private func configureAudioSession() {
        let audioSession = AVAudioSession.sharedInstance()
        do {
            try audioSession.setCategory(.playback, mode: .moviePlayback, options: [])

        } catch {
            do {
                try audioSession.setActive(false, options: [])
            } catch {
                print("[Audio] deactivate failed: \(error.localizedDescription)")
            }

            do {
                try audioSession.setCategory(.playback, mode: .moviePlayback, options: [])
            } catch {
                print("[Audio] setCategory failed: \(error.localizedDescription)")
            }
        }
    }

    private func getTopViewController(base: UIViewController? = nil) -> UIViewController? {
        let baseVC = base ?? {
            guard let windowScene = UIApplication.shared.connectedScenes
                .compactMap({ $0 as? UIWindowScene })
                .first(where: { $0.activationState == .foregroundActive }),
                let window = windowScene.windows.first(where: { $0.isKeyWindow })
            else { return nil }
            return window.rootViewController
        }()

        if let nav = baseVC as? UINavigationController {
            return getTopViewController(base: nav.visibleViewController)
        }
        if let tab = baseVC as? UITabBarController, let selected = tab.selectedViewController {
            return getTopViewController(base: selected)
        }
        if let presented = baseVC?.presentedViewController {
            return getTopViewController(base: presented)
        }
        return baseVC
    }

    public func flushTagsIfNeeded() {
        // forward to VM to flush any pending debounced writes
        if let vm = playerView?.viewModelRef { // add an accessor in view to expose VM weakly
            Task { await vm.flushPendingTagWrite() }
        }
    }

    // MARK: - Direct Playback Controls (forwarded to ViewModel)

    /// Jump forward by the configured jump range
    public func jumpForward() {
        playerView?.viewModelRef.jumpForward()
    }

    /// Jump backward by the configured jump range
    public func jumpBackward() {
        playerView?.viewModelRef.jumpBackward()
    }

    /// Set playback rate to slow motion (0.7x)
    public func setSlowRate() {
        playerView?.viewModelRef.changeRate(to: 0.7)
    }

    /// Pause playback
    public func pause() {
        playerView?.viewModelRef.pause()
    }

    /// Resume/start playback
    public func play() {
        playerView?.viewModelRef.play()
    }
}

private struct CoordinatorRootView: View {
    @ObservedObject var coordinator: VideoCoordinator

    var body: some View {
        FullscreenShell(
            onRequestDismiss: {
                coordinator.onDismiss()
            },
            onSystemInterrupt: {
                coordinator.pausePlayback()
            }
        ) {
            Group {
                switch coordinator.shellState {
                case .placeholder:
                    PlaceholderView()
                case .timeout:
                    TimeoutView(
                        onRetry: { coordinator.retryLoad() },
                        onBack: { coordinator.onDismiss() }
                    )
                case let .error(message):
                    ErrorView(
                        message: message,
                        onDismiss: { coordinator.onDismiss() }
                    )
                case .player:
                    // The player view is created once and held by the coordinator
                    if let playerView = coordinator.playerView {
                        playerView
                    } else {
                        // This should not happen if the state logic is correct,
                        // but provides a safe fallback.
                        Color.black.ignoresSafeArea()
                    }
                }
            }
            // Animate transitions between the different shell states
            .animation(.easeIn(duration: 0.25), value: coordinator.shellState)
        }
    }
}

// --- Preflight Logic ---

// Legacy fixture-based preflight kept for reference (unused in current flow)
private actor FixtureInputResolver {
    private struct Annotations: Decodable {
        let beats: [Double]
        let tag: [String]
    }

    private let timescale: CMTimeScale
    init(timescale: CMTimeScale) { self.timescale = timescale }
    func resolve() async throws -> PreflightInputs { throw PreflightError.other("Legacy fixture preflight is disabled")
    }
}
