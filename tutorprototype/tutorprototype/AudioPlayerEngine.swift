//
//  AudioPlayerEngine.swift
//  tutorprototype
//
//  Created by kam keung pun on 11/12/2025.
//

import AVFoundation
import Foundation
import OSLog

/// AudioPlayerEngine: Manages the unified audio graph for AEC-compatible playback & recording.
/// - Owns AVAudioEngine (single graph for both playback and mic)
/// - Plays video audio via AVAudioPlayerNode (so VPIO can see it as reference)
/// - Captures mic via InputNode (with VPIO enabled)
public final class AudioPlayerEngine: ObservableObject {
    private let logger = Logger(subsystem: "com.tutorprototype", category: "AudioPlayerEngine")
    
    // MARK: - Core Audio Objects
    public let engine = AVAudioEngine()
    public let playerNode = AVAudioPlayerNode()
    
    // Time-pitch for rate control
    private let timePitchNode = AVAudioUnitTimePitch()
    
    // MARK: - State
    @Published public private(set) var isPlaying: Bool = false
    @Published public private(set) var rate: Float = 1.0
    
    // MARK: - Init & Setup
    
    public init() {
        setupEngine()
    }
    
    deinit {
        stop()
    }
    
    private func setupEngine() {
        // 1. Attach nodes
        engine.attach(playerNode)
        engine.attach(timePitchNode)
        
        // 2. Connect Playback Chain: Player -> TimePitch -> MainMixer
        engine.connect(playerNode, to: timePitchNode, format: nil)
        engine.connect(timePitchNode, to: engine.mainMixerNode, format: nil)
        
        // NOTE: Do NOT call engine.prepare() here!
        // VPIO must be enabled before prepare() is called.
        // prepare() will be called in start() after VPIO is configured.
        
        logger.info("[AudioPlayerEngine] Engine setup complete. Nodes attached.")
    }
    
    /// Configures the shared AVAudioSession for VPIO (AEC).
    /// MUST be called before engine.start()
    public func configureAudioSession() throws {
        let session = AVAudioSession.sharedInstance()
        
        logger.info("[AudioPlayerEngine] Configuring AudioSession for VPIO...")
        
        // VPIO requirements:
        try session.setCategory(
            .playAndRecord,
            mode: .voiceChat,
            options: [.defaultToSpeaker, .allowBluetooth, .mixWithOthers]
        )
        
        // VPIO prefers 48kHz usually
        try session.setPreferredSampleRate(48000)
        try session.setPreferredIOBufferDuration(0.02)
        try session.setActive(true, options: .notifyOthersOnDeactivation)
        
        logger.info("[AudioPlayerEngine] AudioSession configured. SampleRate=\(session.sampleRate)")
    }
    
    /// Enables VPIO on the input node and installs a tap for recording.
    public func enableVoiceProcessing(tapBlock: @escaping (AVAudioPCMBuffer, AVAudioTime) -> Void) {
        let input = engine.inputNode
        do {
            // 1. Enable VPIO (Hardware AEC)
            try input.setVoiceProcessingEnabled(true)
            logger.info("[AudioPlayerEngine] VPIO enabled on InputNode ✅")
            
            // 2. Install Tap to get AEC-processed audio
            // Use 0 bus for input
            // 48kHz / 1024 frames is typical
            let format = input.outputFormat(forBus: 0)
            
            // Remove existing tap if any
            input.removeTap(onBus: 0)
            
            input.installTap(onBus: 0, bufferSize: 1024, format: format) { buffer, time in
                tapBlock(buffer, time)
            }
            logger.info("[AudioPlayerEngine] Mic tap installed")
            
        } catch {
            logger.error("[AudioPlayerEngine] Failed to enable VPIO: \(error.localizedDescription) ❌")
        }
    }
    
    public func disableVoiceProcessing() {
        let input = engine.inputNode
        input.removeTap(onBus: 0)
        // Note: We typically don't disable VPIO dynamically as it might reset the graph
    }
    
    // MARK: - Playback Control
    
    public func start() {
        guard !engine.isRunning else { return }
        do {
            engine.prepare()  // Prepare AFTER VPIO is enabled, BEFORE start
            try engine.start()
            logger.info("[AudioPlayerEngine] Engine started")
        } catch {
            logger.error("[AudioPlayerEngine] Engine start failed: \(error.localizedDescription)")
        }
    }
    
    public func stop() {
        if engine.isRunning {
            engine.stop()
            logger.info("[AudioPlayerEngine] Engine stopped")
        }
    }
    
    public func play() {
        if !engine.isRunning { start() }
        
        if !playerNode.isPlaying {
            playerNode.play()
        }
        isPlaying = true
        logger.info("[AudioPlayerEngine] Play")
    }
    
    public func pause() {
        if playerNode.isPlaying {
            playerNode.pause()
        }
        isPlaying = false
        logger.info("[AudioPlayerEngine] Pause")
    }
    
    public func setRate(_ newRate: Float) {
        let clamped = max(0.1, min(4.0, newRate))
        self.rate = clamped
        timePitchNode.rate = clamped
        logger.info("[AudioPlayerEngine] SetRate: \(clamped)")
    }
    
    public func seek(to time: CMTime) {
        logger.info("[AudioPlayerEngine] Seek requested to \(time.seconds)s")
        playerNode.stop() 
        if isPlaying {
            playerNode.play()
        }
    }
    
    // MARK: - Format Reconfiguration
    
    /// Reconnects playback nodes with specific format.
    /// Call this if input buffer format differs from engine default.
    public func reconnectNodes(format: AVAudioFormat) {
        logger.info("[AudioPlayerEngine] Reconnecting nodes with format: \(format)")
        
        // Pause engine while rewiring
        let wasRunning = engine.isRunning
        if wasRunning { engine.pause() }
        
        engine.disconnectNodeInput(timePitchNode)
        engine.disconnectNodeInput(engine.mainMixerNode)
        
        // Reconnect with explicit format for the source chain
        engine.connect(playerNode, to: timePitchNode, format: format)
        
        // Connect TimePitch to Mixer with implicit format (nil).
        // This allows the Mixer to handle format conversion (e.g. 1ch -> 2ch) if needed.
        // Forcing 1ch input to Mixer when Output is 2ch might fail in VPIO mode.
        engine.connect(timePitchNode, to: engine.mainMixerNode, format: nil)
        
        if wasRunning {
            try? engine.start()
        }
    }
    
    // MARK: - Scheduling
    
    public func scheduleBuffer(_ buffer: AVAudioPCMBuffer, at when: AVAudioTime?, completion: (() -> Void)? = nil) {
        if completion != nil {
            playerNode.scheduleBuffer(buffer, at: when, options: [], completionHandler: completion)
        } else {
            playerNode.scheduleBuffer(buffer, at: when, options: [], completionHandler: nil)
        }
    }
}
