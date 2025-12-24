//
//  AudioTrackDecoder.swift
//  tutorprototype
//
//  Created by kam keung pun on 11/12/2025.
//

import AVFoundation
import CoreMedia
import Foundation
import OSLog

/// Decodes audio from a video file into AVAudioPCMBuffer chunks.
/// Used to feed AudioPlayerEngine manually (instead of AVPlayer).
public final class AudioTrackDecoder {
    private let logger = Logger(subsystem: "com.tutorprototype", category: "AudioTrackDecoder")
    
    private let asset: AVURLAsset
    private var assetReader: AVAssetReader?
    private var trackOutput: AVAssetReaderTrackOutput?
    private var audioTrack: AVAssetTrack?
    
    // The format we want the reader to output (Linear PCM)
    // We determine this after inspecting the track
    private(set) var outputFormat: AVAudioFormat?
    
    public init(url: URL) async throws {
        let options = [AVURLAssetPreferPreciseDurationAndTimingKey: true]
        self.asset = AVURLAsset(url: url, options: options)
        
        // Load tracks asynchronously
        let tracks = try await asset.loadTracks(withMediaType: .audio)
        guard let track = tracks.first else {
            throw DecoderError.noAudioTrack
        }
        self.audioTrack = track
        
        // Determine output format based on track's native format
        // We generally want Float32 non-interleaved for AVAudioEngine
        // But we should try to match sample rate/channel count to avoid expensive conversion if possible
        // (Though AVAssetReader handles conversion well)
        
        // Just inspect the first format description to guess sample rate/channels
        // The actual AVAssetReader setup will enforce specific PCM settings.
        // We'll build the AVAudioFormat once we start reading or based on settings.
        // For simplicity, we define a standard target format:
        
        // Standard Processing Format: 48kHz (good for VPIO), 2ch, Float32
        // If the source is 44.1, we might stick to 44.1 to avoid resampling artifacts,
        // but VPIO prefers 48k. Let's start with matching source sample rate if possible, or default to 48k.
        // But actually, AVAssetReaderTrackOutput settings dictate the output.
    }
    
    // MARK: - Control
    
    /// Starts (or restarts) decoding from the specified time.
    /// This creates a new AVAssetReader.
    public func start(at time: CMTime = .zero) throws {
        cancel() // Cleanup old reader
        
        guard let track = audioTrack else { throw DecoderError.noAudioTrack }
        
        let reader = try AVAssetReader(asset: asset)
        
        // Configure output settings: Linear PCM, Float32, Non-Interleaved, Stereo
        // Force stereo (2 channels) output - AVAssetReaderTrackOutput will automatically
        // upmix mono sources to stereo. This ensures compatibility with AVAudioUnitTimePitch
        // which may not support mono formats.
        let outputSettings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVLinearPCMBitDepthKey: 32,
            AVLinearPCMIsFloatKey: true,
            AVLinearPCMIsNonInterleaved: true, // AVAudioEngine standard
            AVNumberOfChannelsKey: 2 // Force stereo to avoid format issues with TimePitch
        ]
        
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: outputSettings)
        output.alwaysCopiesSampleData = false // Optimization
        
        if reader.canAdd(output) {
            reader.add(output)
        } else {
            throw DecoderError.cannotAddOutput
        }
        
        // Set time range
        reader.timeRange = CMTimeRange(start: time, duration: .positiveInfinity)
        
        if reader.startReading() == false {
            throw DecoderError.readerStartFailed(reader.error)
        }
        
        self.assetReader = reader
        self.trackOutput = output
        
        logger.info("[AudioTrackDecoder] Started reading at \(time.seconds)s")
    }
    
    public func cancel() {
        if let reader = assetReader, reader.status == .reading {
            reader.cancelReading()
        }
        assetReader = nil
        trackOutput = nil
    }
    
    // MARK: - Fetching
    
    /// Pulls the next buffer from the reader.
    /// Returns nil if EOF or error.
    public func nextBuffer() -> (AVAudioPCMBuffer, CMTime)? {
        guard let output = trackOutput,
              let reader = assetReader,
              reader.status == .reading else {
            return nil
        }
        
        // Copy next sample buffer
        guard let sampleBuffer = output.copyNextSampleBuffer() else {
            // EOF or Error
            if reader.status == .completed {
                logger.info("[AudioTrackDecoder] EOF reached")
            } else if let err = reader.error {
                logger.error("[AudioTrackDecoder] Read error: \(err.localizedDescription)")
            }
            return nil
        }
        
        // Convert CMSampleBuffer -> AVAudioPCMBuffer
        // This helper is needed because AVAudioPlayerNode takes AVAudioPCMBuffer
        return convert(sampleBuffer: sampleBuffer)
    }
    
    // MARK: - Helpers

    /// Inspects the audio track to determine the output format before decoding starts.
    /// This is useful for configuring the AudioPlayerEngine with the correct format (e.g. channel count).
    public func inspectFormat() async throws -> AVAudioFormat? {
        guard let track = audioTrack else { return nil }
        
        // Check format descriptions
        let descriptions = try await track.load(.formatDescriptions)
        guard let desc = descriptions.first else { return nil }
        
        // Convert to AVAudioFormat
        // This gives us the native format (e.g. sample rate, channels)
        return AVAudioFormat(cmAudioFormatDescription: desc)
    }
    
    private func convert(sampleBuffer: CMSampleBuffer) -> (AVAudioPCMBuffer, CMTime)? {
        guard let formatDescription = CMSampleBufferGetFormatDescription(sampleBuffer) else { return nil }
        let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        
        // Create AVAudioFormat from the buffer's format description
        // This ensures the buffer format matches exactly what comes out of the reader
        let audioFormat = AVAudioFormat(cmAudioFormatDescription: formatDescription)
        
        // Lazy initialize our public outputFormat property if mostly consistent
        if self.outputFormat == nil {
            self.outputFormat = audioFormat
        }
        
        // Get sample count
        let numSamples = CMSampleBufferGetNumSamples(sampleBuffer)
        if numSamples == 0 { return nil }
        
        // Create PCM buffer
        guard let pcmBuffer = AVAudioPCMBuffer(pcmFormat: audioFormat, frameCapacity: AVAudioFrameCount(numSamples)) else {
            return nil
        }
        pcmBuffer.frameLength = AVAudioFrameCount(numSamples)
        
        // Copy data from CMSampleBuffer to AVAudioPCMBuffer
        // AudioBufferList structure is tricky.
        // For non-interleaved (which we requested), we have N buffers for N channels.
        // We can access the AudioBufferList directly from CMSampleBuffer
        
        do {
            try sampleBuffer.withAudioBufferList { (audioBufferList, blockBuffer) in
                // audioBufferList is UnsafeMutableAudioBufferListPointer (Collection)
                
                guard let floatChannelData = pcmBuffer.floatChannelData else {
                    return
                }
                
                for (i, buffer) in audioBufferList.enumerated() {
                    if i >= Int(pcmBuffer.format.channelCount) { break }
                    
                    if let srcPtr = buffer.mData {
                        let dstPtr = floatChannelData[i] // UnsafeMutablePointer<Float>
                        let byteCount = Int(buffer.mDataByteSize)
                        
                        // Copy raw bytes
                        let dstRaw = UnsafeMutableRawPointer(dstPtr)
                        dstRaw.copyMemory(from: srcPtr, byteCount: byteCount)
                    }
                }
            }
        } catch {
            logger.error("[AudioTrackDecoder] Failed to copy buffer data: \(error)")
            return nil
        }
        
        return (pcmBuffer, pts)
    }
    
    public enum DecoderError: Error {
        case noAudioTrack
        case cannotAddOutput
        case readerStartFailed(Error?)
    }
}


