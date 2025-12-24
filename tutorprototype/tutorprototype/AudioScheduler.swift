//
//  AudioScheduler.swift
//  tutorprototype
//
//  Created by kam keung pun on 11/12/2025.
//

import AVFoundation
import CoreMedia
import Foundation
import OSLog

/// Bridges AudioTrackDecoder and AudioPlayerEngine.
/// Continuously pulls decoded buffers and schedules them on the player node.
public final class AudioScheduler {
    private let logger = Logger(subsystem: "com.tutorprototype", category: "AudioScheduler")
    
    private let decoder: AudioTrackDecoder
    private let engine: AudioPlayerEngine
    
    private var schedulingTask: Task<Void, Never>?
    private var isScheduling: Bool = false
    
    // Playhead tracking
    private var lastScheduledPTS: CMTime = .zero
    
    // Sync state
    // We need to map Video PTS (CMTime) -> Audio Sample Time (AVAudioTime)
    // For simple scheduling, we just play buffers consecutively (nil time),
    // but for sync we might need precise timestamps.
    // Starting simple: Consecutive scheduling (AVAudioPlayerNode handles timing)
    // We only need precise start time when seeking.
    
    public init(decoder: AudioTrackDecoder, engine: AudioPlayerEngine) {
        self.decoder = decoder
        self.engine = engine
    }
    
    deinit {
        stop()
    }
    
    // MARK: - Control
    
    public func start() {
        guard !isScheduling else { return }
        isScheduling = true
        
        schedulingTask = Task.detached(priority: .userInitiated) { [weak self] in
            await self?.scheduleLoop()
        }
        logger.info("[AudioScheduler] Started scheduling loop")
    }
    
    public func stop() {
        isScheduling = false
        schedulingTask?.cancel()
        schedulingTask = nil
        // Do NOT cancel decoder here, so we can resume playback
        logger.info("[AudioScheduler] Stopped (paused)")
    }
    
    /// Seek logic:
    /// 1. Stop engine node (flush buffers)
    /// 2. Restart decoder at new time
    /// 3. Resume scheduling
    public func seek(to time: CMTime) {
        // Stop the loop temporarily to avoid race conditions
        let wasScheduling = isScheduling
        stop()
        
        do {
            try decoder.start(at: time)
            lastScheduledPTS = time
            
            // Note: In a full implementation, we'd also tell engine to stop/flush
            // But engine.seek() stub handles node manipulation for now
            
            logger.info("[AudioScheduler] Seeked decoder to \(time.seconds)s")
            
            if wasScheduling {
                start()
            }
        } catch {
            logger.error("[AudioScheduler] Seek failed: \(error.localizedDescription)")
        }
    }
    
    // MARK: - Loop
    
    private func scheduleLoop() async {
        logger.debug("[AudioScheduler] Loop entry")
        
        // Pre-fetch a few buffers to fill the pipeline?
        // For now, simple loop
        
        while isScheduling && !Task.isCancelled {
            // 1. Pull next buffer
            guard let (buffer, pts) = decoder.nextBuffer() else {
                // EOF or error
                logger.info("[AudioScheduler] Decoder returned nil (EOF?)")
                isScheduling = false
                break
            }
            
            // 2. Schedule with flow control
            // We moved the schedule call into a helper to handle completion
            scheduleBufferWithFlowControl(buffer)
            
            lastScheduledPTS = pts
            
            // 3. Flow control
            // Throttle to avoid decoding too far ahead
            await waitIfTooManyPendingBuffers()
        }
        
        logger.debug("[AudioScheduler] Loop exit")
    }
    
    // MARK: - Flow Control
    
    private var pendingBufferCount = 0
    private let maxPendingBuffers = 50 // roughly 1-2 seconds of audio depending on buffer size
    private let pendingLock = NSLock()
    
    private func waitIfTooManyPendingBuffers() async {
        // Increment pending count (we just scheduled one)
        pendingLock.lock()
        pendingBufferCount += 1
        let currentCount = pendingBufferCount
        pendingLock.unlock()
        
        if currentCount >= maxPendingBuffers {
            // Wait until count drops
            // Polling sleep for simplicity (could use Semaphore/Condition)
            while true {
                if Task.isCancelled { return }
                
                pendingLock.lock()
                let count = pendingBufferCount
                pendingLock.unlock()
                
                if count < maxPendingBuffers { break }
                try? await Task.sleep(nanoseconds: 10_000_000) // 10ms
            }
        }
        
        // Note: We need to decrement `pendingBufferCount` in the completion block of scheduleBuffer
        // I need to update the schedule call above to capture this logic.
    }
    
    // Helper to wrap the decrement logic into the engine call
    private func scheduleBufferWithFlowControl(_ buffer: AVAudioPCMBuffer) {
        // Increment handled in waitIfTooManyPendingBuffers BEFORE calling this
        // So we assume we have permission to schedule.
        
        engine.scheduleBuffer(buffer, at: nil) { [weak self] in
            guard let self = self else { return }
            self.pendingLock.lock()
            self.pendingBufferCount -= 1
            self.pendingLock.unlock()
        }
    }
}

