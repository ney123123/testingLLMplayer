//
//  BackendAPI.swift
//  tutorprototype
//
//  Created by kam keung pun on 11/12/2025.
//

import AVFoundation
import Foundation
import OSLog
// Removed Speech import as we are using RMS-only VAD

// MARK: - Video Command Enum

public enum VideoCommand: String, Codable {
    case jumpForward = "jump_forward"
    case jumpBackward = "jump_backward"
    case slowRate = "slow_rate"
    case resumeRate = "resume_rate"
    case pause = "pause"
    case play = "play"
    case replaySegment = "replay_segment"
    case nextSegment = "next_segment"
    case playMusic = "play_music"
    case demonstrate = "demonstrate"
    case turnAround = "turn_around"
    case explain = "explain"
    case openEnd = "open_end"
    case followAlong = "follow_along"
}

// MARK: - BackendAPI Delegate Protocol

public protocol BackendAPIDelegate: AnyObject {
    func backendAPI(_ api: BackendAPI, didReceiveCommand command: VideoCommand, content: String?)
    func backendAPI(_ api: BackendAPI, didEncounterError error: Error)
    func backendAPIDidStartListening(_ api: BackendAPI)
    func backendAPIDidStopListening(_ api: BackendAPI)
    func backendAPI(_ api: BackendAPI, didDetectSpeech isSpeaking: Bool)
    func backendAPI(_ api: BackendAPI, didCaptureAudioData data: Data, duration: TimeInterval)
}

public extension BackendAPIDelegate {
    func backendAPI(_ api: BackendAPI, didDetectSpeech isSpeaking: Bool) {}
    func backendAPI(_ api: BackendAPI, didCaptureAudioData data: Data, duration: TimeInterval) {}
}

// MARK: - BackendAPI Errors

public enum BackendAPIError: Error, LocalizedError {
    case microphonePermissionDenied
    case audioEngineSetupFailed(String)
    case backendUploadFailed(String)
    case realtimeNotConfigured
    case realtimeConnectionFailed(String)
    
    public var errorDescription: String? {
        switch self {
        case .microphonePermissionDenied:
            return "Microphone permission denied"
        case .audioEngineSetupFailed(let message):
            return "Audio engine setup failed: \(message)"
        case .backendUploadFailed(let message):
            return "Backend upload failed: \(message)"
        case .realtimeNotConfigured:
            return "OpenAI Realtime is not configured (missing API key)"
        case .realtimeConnectionFailed(let message):
            return "OpenAI Realtime connection failed: \(message)"
        }
    }
}

// MARK: - BackendAPI

/// BackendAPI: RMS-only VAD (Voice Activity Detection).
/// Uses shared AudioPlayerEngine for audio input to support AEC.
/// Continuously monitors RMS. If RMS > threshold, captures audio and sends to backend.
@MainActor
public final class BackendAPI {
    // MARK: - Properties
    
    private let logger = Logger(subsystem: "com.tutorprototype", category: "BackendAPI")
    
    // MARK: - Upload endpoint (API Gateway -> Lambda -> S3)
    private let uploadURL: URL
    private let uploadToken: String
    
    public weak var delegate: BackendAPIDelegate?
    
    // Shared Audio Engine (Injected)
    private let sharedAudioEngine: AudioPlayerEngine
    private let whisperService = WhisperService()
    
    // Intent backend selection:
    // - .openAIRealtime: stream audio to OpenAI Realtime and receive tool-call intent {command, content}
    // - .whisperAndLambda: local Whisper STT -> Lambda NLU (legacy)
    public enum IntentBackend {
        case openAIRealtime
        case whisperAndLambda
    }
    
    private let intentBackend: IntentBackend
    private var realtimeClient: OpenAIRealtimeClient?
    private var isListening: Bool = false
    private var recordingSampleRate: Double = 48000 // VPIO default
    
    // MARK: - RMS-based VAD (command segmentation)
    
    private let rmsThreshold: Float = 0.025   // Adjust based on testing
    private let rmsOnsetFrames: Int = 2      // ~40ms to trigger start (if buffer is small)
    private let rmsOffsetFrames: Int = 10    // 1.0s silence to trigger end (assuming ~0.1s buffers)
    private var rmsOnsetCount: Int = 0
    private var rmsOffsetCount: Int = 0
    
    // VAD State
    private var isSpeaking: Bool = false
    private var speechStartTime: Date?
    
    // Candidate intent scheduling (during utterance)
    private let candidateDelaysSec: [TimeInterval] = [0.8, 1.6]
    private var candidateStage: Int = 0
    private var candidateInFlight: Bool = false
    private var finalInFlight: Bool = false
    
    // Audio buffers
    private var rawAudioBuffer: [Float] = []
    private var preBuffer: [Float] = []
    private let bufferLock = NSLock()
    private let preBufferDuration: TimeInterval = 0.5  // Keep 0.5s history
    
    // Logging throttle (0.5s)
    private var lastRmsLogTime: Date = Date.distantPast
    
    // Date Formatter for Logging
    private let dateFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss.SSS"
        return f
    }()
    
    private func timestamp() -> String {
        return dateFormatter.string(from: Date())
    }
    
    // MARK: - Init
    
    public init(
        audioEngine: AudioPlayerEngine,
        uploadURL: URL = URL(string: "https://wmt3aex3kfhreigaqubwhjemza0ntiia.lambda-url.us-east-1.on.aws/")!,
        uploadToken: String = "4f498476d5a8c6099ee0594ee8118467"
    ) {
        self.sharedAudioEngine = audioEngine
        self.uploadURL = uploadURL
        self.uploadToken = uploadToken
        
        // Default behavior:
        // - If OPENAI_REALTIME_ENABLED is true AND OPENAI_API_KEY is present in Info.plist, use Realtime
        // - Otherwise fallback to the legacy Whisper→Lambda flow
        if !OpenAIRealtimeConfig.isEnabled || OpenAIRealtimeConfig.apiKey.isEmpty {
            self.intentBackend = .whisperAndLambda
        } else {
            self.intentBackend = .openAIRealtime
        }
        // Init logger not available in init unless called, using print for init
        print("[\(Date())] [BackendAPI,init,mode=\(self.intentBackend == .openAIRealtime ? "openai_realtime" : "whisper_lambda")]")
    }
    
    deinit {
        print("[BackendAPI,deinit]")
    }
    
    // MARK: - Public API
    
    public func startListening() {
        guard !isListening else {
            logger.warning("[\(self.timestamp())] [BackendAPI,startListening,already listening]")
            return
        }
        
        Task {
            await requestPermissionsAndStart()
        }
    }
    
    public func stopListening() {
        guard isListening else { return }
        
        logger.info("[\(self.timestamp())] [BackendAPI,stopListening]")
        
        isListening = false
        isSpeaking = false
        
        realtimeClient?.disconnect()
        
        delegate?.backendAPIDidStopListening(self)
    }
    
    public var isCurrentlyListening: Bool {
        return isListening
    }
    
    // MARK: - Permission Handling
    
    private func requestPermissionsAndStart() async {
        // Microphone permission
        let micStatus = AVAudioApplication.shared.recordPermission
        
        switch micStatus {
        case .granted:
            break
        case .denied:
            delegate?.backendAPI(self, didEncounterError: BackendAPIError.microphonePermissionDenied)
            return
        case .undetermined:
            let granted = await withCheckedContinuation { continuation in
                AVAudioApplication.requestRecordPermission { granted in
                    continuation.resume(returning: granted)
                }
            }
            if !granted {
                delegate?.backendAPI(self, didEncounterError: BackendAPIError.microphonePermissionDenied)
                return
            }
        @unknown default:
            delegate?.backendAPI(self, didEncounterError: BackendAPIError.microphonePermissionDenied)
            return
        }
        
        await setupAndStart()
    }
    
    // MARK: - Audio Setup
    
    private func setupAndStart() async {
        logger.info("[\(self.timestamp())] [BackendAPI,setupAndStart]")
        
        do {
            // Configure Audio Session via Shared Engine
            try sharedAudioEngine.configureAudioSession()
            
            // Enable VPIO and install tap
            sharedAudioEngine.enableVoiceProcessing { [weak self] buffer, time in
                Task { @MainActor [weak self] in
                    self?.processAudioBuffer(buffer)
                }
            }
            
            // Start engine (if not already running)
            sharedAudioEngine.start()
            
            isListening = true
            logger.info("[\(self.timestamp())] [BackendAPI,started,mode=RMS-only]")
            
            delegate?.backendAPIDidStartListening(self)
            
            if intentBackend == .openAIRealtime {
                await ensureRealtimeConnected()
            }
            
        } catch {
            logger.error("[\(self.timestamp())] [BackendAPI,setup failed: \(error.localizedDescription)]")
            delegate?.backendAPI(self, didEncounterError: BackendAPIError.audioEngineSetupFailed(error.localizedDescription))
        }
    }
    
    private func ensureRealtimeConnected() async {
        guard intentBackend == .openAIRealtime else { return }
        guard !OpenAIRealtimeConfig.apiKey.isEmpty else {
            logger.error("[\(self.timestamp())] [BackendAPI,ensureRealtimeConnected,missing_api_key]")
            delegate?.backendAPI(self, didEncounterError: BackendAPIError.realtimeNotConfigured)
            return
        }
        
        if realtimeClient == nil {
            let client = OpenAIRealtimeClient(
                apiKey: OpenAIRealtimeConfig.apiKey,
                model: OpenAIRealtimeConfig.model,
                logger: logger
            )
            client.onIntent = { [weak self] intent in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    self.handleRealtimeIntent(intent)
                }
            }
            client.onError = { [weak self] message in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    self.logger.error("[\(self.timestamp())] [BackendAPI,RealtimeClient,error=\(message)]")
                }
            }
            realtimeClient = client
        }
        
        do {
            try await realtimeClient?.connect(
                instructions: OpenAIRealtimePrompts.systemInstructions,
                tools: OpenAIRealtimePrompts.tools
            )
            logger.info("[\(self.timestamp())] [BackendAPI,ensureRealtimeConnected,connected]")
        } catch {
            logger.error("[\(self.timestamp())] [BackendAPI,ensureRealtimeConnected,failed=\(error.localizedDescription)]")
            delegate?.backendAPI(self, didEncounterError: BackendAPIError.realtimeConnectionFailed(error.localizedDescription))
        }
    }
    
    // MARK: - Audio Processing
    
    private func processAudioBuffer(_ buffer: AVAudioPCMBuffer) {
        guard isListening else { return }
        guard let channelData = buffer.floatChannelData else { return }
        
        let frameLength = Int(buffer.frameLength)
        let samples = Array(UnsafeBufferPointer(start: channelData[0], count: frameLength))
        
        // Always keep a short pre-buffer
        bufferLock.lock()
        preBuffer.append(contentsOf: samples)
        let maxPreSamples = Int(recordingSampleRate * preBufferDuration)
        if preBuffer.count > maxPreSamples {
            preBuffer.removeFirst(preBuffer.count - maxPreSamples)
        }
        bufferLock.unlock()
        
        // Calculate RMS
        let rms = calculateRMS(samples)
        
        // Log RMS every 0.5s
        let now = Date()
        if now.timeIntervalSince(lastRmsLogTime) >= 0.5 {
            //logger.info("[\(self.timestamp())] [BackendAPI] RMS: \(String(format: "%.4f", rms)) (Threshold: \(self.rmsThreshold))")
            lastRmsLogTime = now
        }
        
        let isVoiceFrame = rms > rmsThreshold
        updateVADState(isVoiceFrame: isVoiceFrame, rms: rms, samples: samples)
    }
    
    private func calculateRMS(_ samples: [Float]) -> Float {
        guard !samples.isEmpty else { return 0 }
        var sum: Float = 0
        for s in samples { sum += s * s }
        return sqrt(sum / Float(samples.count))
    }
    
    private func updateVADState(isVoiceFrame: Bool, rms: Float, samples: [Float]) {
        bufferLock.lock()
        defer { bufferLock.unlock() }
        
        if isVoiceFrame {
            rmsOffsetCount = 0
            rmsOnsetCount += 1
            
            if !isSpeaking && rmsOnsetCount >= rmsOnsetFrames {
                // SILENT → SPEAKING
                isSpeaking = true
                speechStartTime = Date()
                candidateStage = 0
                candidateInFlight = false
                finalInFlight = false
                
                // Start capturing with pre-buffer
                rawAudioBuffer = preBuffer
                preBuffer.removeAll()
                
                logger.notice("[\(self.timestamp())] [BackendAPI,VAD,🟢 SPEECH_START,RMS=\(String(format: "%.4f", rms))]")
                
                Task { @MainActor [weak self] in
                    guard let self = self else { return }
                    self.delegate?.backendAPI(self, didDetectSpeech: true)
                }
            }
            
            if isSpeaking {
                rawAudioBuffer.append(contentsOf: samples)
                
                // Limit to 30 seconds
                let maxSamples = Int(recordingSampleRate * 30)
                if rawAudioBuffer.count > maxSamples {
                    rawAudioBuffer.removeFirst(rawAudioBuffer.count - maxSamples)
                }
                
                // Candidate intents during speech (non-executing)
                if intentBackend == .openAIRealtime {
                    scheduleCandidateIfNeeded()
                }
            }
        } else {
            rmsOnsetCount = 0
            rmsOffsetCount += 1
            
            if isSpeaking {
                // Still accumulate during offset period
                rawAudioBuffer.append(contentsOf: samples)
                
                if rmsOffsetCount >= rmsOffsetFrames {
                    // SPEAKING → SILENT
                    isSpeaking = false
                    
                    let capturedSamples = rawAudioBuffer
                    rawAudioBuffer.removeAll()
                    
                    let duration = Double(capturedSamples.count) / recordingSampleRate
                    
                    logger.notice("[\(self.timestamp())] [BackendAPI,VAD,🔴 SPEECH_END,samples=\(capturedSamples.count),duration=\(String(format: "%.2f", duration))s]")
                    
                    Task { @MainActor [weak self] in
                        guard let self = self else { return }
                        self.delegate?.backendAPI(self, didDetectSpeech: false)
                        
                        if !capturedSamples.isEmpty && duration >= 0.3 {
                            if self.intentBackend == .openAIRealtime {
                                await self.sendFinalIntentRealtime(samples48k: capturedSamples)
                            } else {
                                // Legacy: Hybrid Architecture: Local STT + Cloud NLU
                                // 1. Resample (48k -> 16k)
                                let samples16k = AudioUtils.resample(source: capturedSamples, sourceRate: self.recordingSampleRate)
                                
                                // 2. Local Whisper
                                let text = await self.whisperService.transcribe(samples: samples16k)
                                self.logger.info("[\(self.timestamp())] [BackendAPI] Local STT: \"\(text)\"")
                                
                                // 3. Send Text to Lambda
                                if !text.isEmpty {
                                    self.sendTextToBackend(text: text)
                                }
                            }
                        }
                    }
                }
            }
        }
    }
    
    private func scheduleCandidateIfNeeded() {
        guard intentBackend == .openAIRealtime else { return }
        guard !finalInFlight else { return }
        guard !candidateInFlight else { return }
        guard let speechStartTime else { return }
        guard candidateStage < candidateDelaysSec.count else { return }
        
        let elapsed = Date().timeIntervalSince(speechStartTime)
        let nextDelay = candidateDelaysSec[candidateStage]
        guard elapsed >= nextDelay else { return }
        
        // Snapshot audio so far. We cap to the last 5s to keep candidate requests small.
        let maxCandidateSec: TimeInterval = 5.0
        let maxSamples = Int(recordingSampleRate * maxCandidateSec)
        let snapshot: [Float]
        if rawAudioBuffer.count > maxSamples {
            snapshot = Array(rawAudioBuffer.suffix(maxSamples))
        } else {
            snapshot = rawAudioBuffer
        }
        
        candidateInFlight = true
        candidateStage += 1
        
        Task { @MainActor [weak self] in
            guard let self else { return }
            await self.sendCandidateIntentRealtime(samples48k: snapshot, elapsed: elapsed)
        }
    }
    
    private func sendCandidateIntentRealtime(samples48k: [Float], elapsed: TimeInterval) async {
        guard intentBackend == .openAIRealtime else { return }
        await ensureRealtimeConnected()
        guard let realtimeClient else {
            candidateInFlight = false
            return
        }
        
        do {
            let pcm16 = OpenAIRealtimeAudio.encodePCM16Base64(samples48k: samples48k, sourceRate: recordingSampleRate)
            logger.info("[\(self.timestamp())] [BackendAPI,Realtime,candidate_request,elapsed=\(String(format: "%.2f", elapsed))s,bytes=\(pcm16.estimatedBytes)]")
            try await realtimeClient.requestIntentFromAudioBase64(
                pcm16Base64: pcm16.base64,
                isFinal: false
            )
        } catch {
            logger.error("[\(self.timestamp())] [BackendAPI,Realtime,candidate_request_failed=\(error.localizedDescription)]")
        }
        
        candidateInFlight = false
    }
    
    private func sendFinalIntentRealtime(samples48k: [Float]) async {
        guard intentBackend == .openAIRealtime else { return }
        guard !finalInFlight else { return }
        finalInFlight = true
        
        await ensureRealtimeConnected()
        guard let realtimeClient else {
            finalInFlight = false
            return
        }
        
        do {
            let pcm16 = OpenAIRealtimeAudio.encodePCM16Base64(samples48k: samples48k, sourceRate: recordingSampleRate)
            logger.info("[\(self.timestamp())] [BackendAPI,Realtime,final_request,bytes=\(pcm16.estimatedBytes)]")
            try await realtimeClient.requestIntentFromAudioBase64(
                pcm16Base64: pcm16.base64,
                isFinal: true
            )
        } catch {
            logger.error("[\(self.timestamp())] [BackendAPI,Realtime,final_request_failed=\(error.localizedDescription)]")
            
            // Fallback to legacy path (Whisper→Lambda) if final request fails
            let samples16k = AudioUtils.resample(source: samples48k, sourceRate: recordingSampleRate)
            let text = await whisperService.transcribe(samples: samples16k)
            logger.info("[\(self.timestamp())] [BackendAPI,fallback_whisper,text=\"\(text)\"]")
            if !text.isEmpty {
                sendTextToBackend(text: text)
            }
        }
        
        finalInFlight = false
    }
    
    private func handleRealtimeIntent(_ intent: OpenAIRealtimeIntent) {
        // Candidate = log only. Final = execute.
        if intent.isFinal {
            logger.info("[\(self.timestamp())] [BackendAPI,Realtime,intent_final,command=\(intent.command),content=\(intent.content ?? "nil"),confidence=\(intent.confidence.map { String(format: "%.2f", $0) } ?? "nil")]")
            
            // Normalize commands
            var cmdStr = intent.command
            if cmdStr == "stop" { cmdStr = "pause" }
            if cmdStr.contains("play_music") { cmdStr = "play_music" } // catch play_relaxing_music
            
            if let cmd = VideoCommand(rawValue: cmdStr) {
                handleBackendCommand(cmd, content: intent.content)
            } else {
                logger.warning("[\(self.timestamp())] [BackendAPI,Realtime,unknown_command=\(intent.command)]")
            }
        } else {
            logger.info("[\(self.timestamp())] [BackendAPI,Realtime,intent_candidate,command=\(intent.command),content=\(intent.content ?? "nil"),confidence=\(intent.confidence.map { String(format: "%.2f", $0) } ?? "nil")]")
        }
    }
    
    // MARK: - Audio Conversion
    
    private func convertToWAV(_ samples: [Float]) -> Data {
        var wavData = Data()
        
        let sampleRate: UInt32 = UInt32(recordingSampleRate)
        let numChannels: UInt16 = 1
        let bitsPerSample: UInt16 = 16
        let byteRate: UInt32 = sampleRate * UInt32(numChannels) * UInt32(bitsPerSample / 8)
        let blockAlign: UInt16 = numChannels * (bitsPerSample / 8)
        let dataSize: UInt32 = UInt32(samples.count * 2)
        let fileSize: UInt32 = 36 + dataSize
        
        // RIFF header
        wavData.append(contentsOf: "RIFF".utf8)
        wavData.append(contentsOf: withUnsafeBytes(of: fileSize.littleEndian) { Array($0) })
        wavData.append(contentsOf: "WAVE".utf8)
        
        // fmt chunk
        wavData.append(contentsOf: "fmt ".utf8)
        wavData.append(contentsOf: withUnsafeBytes(of: UInt32(16).littleEndian) { Array($0) })
        wavData.append(contentsOf: withUnsafeBytes(of: UInt16(1).littleEndian) { Array($0) })
        wavData.append(contentsOf: withUnsafeBytes(of: numChannels.littleEndian) { Array($0) })
        wavData.append(contentsOf: withUnsafeBytes(of: sampleRate.littleEndian) { Array($0) })
        wavData.append(contentsOf: withUnsafeBytes(of: byteRate.littleEndian) { Array($0) })
        wavData.append(contentsOf: withUnsafeBytes(of: blockAlign.littleEndian) { Array($0) })
        wavData.append(contentsOf: withUnsafeBytes(of: bitsPerSample.littleEndian) { Array($0) })
        
        // data chunk
        wavData.append(contentsOf: "data".utf8)
        wavData.append(contentsOf: withUnsafeBytes(of: dataSize.littleEndian) { Array($0) })
        
        for sample in samples {
            let clamped = max(-1.0, min(1.0, sample))
            let int16 = Int16(clamped * 32767)
            wavData.append(contentsOf: withUnsafeBytes(of: int16.littleEndian) { Array($0) })
        }
        
        return wavData
    }
    
    // MARK: - Backend Communication
    
    private func sendTextToBackend(text: String) {
        logger.info("[\(self.timestamp())] [BackendAPI,sendTextToBackend, text=\"\(text)\"]")
        
        struct TextUploadBody: Encodable {
            let text: String
        }
        
        // Response structure
        struct BackendResponse: Decodable {
            let transcription: String?
            let command: String?
            let content: String?
            let has_command: Bool
        }
        
        let body = TextUploadBody(text: text)
        
        Task {
            do {
                var req = URLRequest(url: uploadURL)
                req.httpMethod = "POST"
                req.setValue("application/json", forHTTPHeaderField: "Content-Type")
                req.setValue(uploadToken, forHTTPHeaderField: "x-upload-token")
                req.httpBody = try JSONEncoder().encode(body)
                
                let (data, resp) = try await URLSession.shared.data(for: req)
                let status = (resp as? HTTPURLResponse)?.statusCode ?? -1
                
                if status != 200 {
                    logger.error("[\(self.timestamp())] [BackendAPI,sendTextToBackend,http status=\(status)]")
                    return
                }
                
                // Log Raw Response String for debugging
                if let responseString = String(data: data, encoding: .utf8) {
                    logger.info("[\(self.timestamp())] [BackendAPI] Raw Response: \(responseString)")
                }
                
                // Parse JSON response
                let response = try JSONDecoder().decode(BackendResponse.self, from: data)
                logger.info("[\(self.timestamp())] [BackendAPI,backend_response, cmd=\(response.command ?? "none"), content=\(response.content ?? "none")]")
                
                if response.has_command, let commandStr = response.command, let command = VideoCommand(rawValue: commandStr) {
                    await MainActor.run {
                        self.handleBackendCommand(command, content: response.content)
                    }
                }
            } catch {
                logger.error("[\(self.timestamp())] [BackendAPI,sendTextToBackend,error=\(error.localizedDescription)]")
            }
        }
    }

    private func sendToBackend(audioData: Data, duration: TimeInterval) {
        logger.info("[\(self.timestamp())] [BackendAPI,sendToBackend,size=\(audioData.count) bytes,duration=\(String(format: "%.2f", duration))s]")
        
        struct UploadBody: Encodable {
            let key: String?
            let wavBase64: String
        }
        
        // Response structure from Lambda
        struct BackendResponse: Decodable {
            let transcription: String?
            let command: String?
            let content: String?
            let has_command: Bool
        }
        
        // NOTE: API Gateway/Lambda expects JSON { key?, wavBase64 }
        let key = "uploads/ios-\(ISO8601DateFormatter().string(from: Date())).wav"
        let body = UploadBody(key: key, wavBase64: audioData.base64EncodedString())
        
        Task {
            do {
                var req = URLRequest(url: uploadURL)
                req.httpMethod = "POST"
                req.setValue("application/json", forHTTPHeaderField: "Content-Type")
                req.setValue(uploadToken, forHTTPHeaderField: "x-upload-token")
                req.httpBody = try JSONEncoder().encode(body)
                
                let (data, resp) = try await URLSession.shared.data(for: req)
                let status = (resp as? HTTPURLResponse)?.statusCode ?? -1
                
                if status != 200 {
                    let payload = String(data: data, encoding: .utf8) ?? "<non-utf8>"
                    logger.error("[\(self.timestamp())] [BackendAPI,sendToBackend,http status=\(status),body=\(payload)]")
                    delegate?.backendAPI(self, didEncounterError: BackendAPIError.backendUploadFailed("HTTP \(status)"))
                    return
                }
                
                // Parse JSON response
                let response = try JSONDecoder().decode(BackendResponse.self, from: data)
                logger.info("[\(self.timestamp())] [BackendAPI,backend_response, transcription=\"\(response.transcription ?? "")\", command=\(response.command ?? "none"), content=\(response.content ?? "none")]")
                
                if response.has_command, let commandStr = response.command, let command = VideoCommand(rawValue: commandStr) {
                    await MainActor.run {
                        self.handleBackendCommand(command, content: response.content)
                    }
                }
            } catch {
                logger.error("[\(self.timestamp())] [BackendAPI,sendToBackend,error=\(error.localizedDescription)]")
                delegate?.backendAPI(self, didEncounterError: BackendAPIError.backendUploadFailed(error.localizedDescription))
            }
        }
    }
    
    // MARK: - Command Handling
    
    public func simulateBackendCommand(_ command: VideoCommand, content: String? = nil, afterSeconds: TimeInterval = 0) {
        logger.info("[\(self.timestamp())] [BackendAPI,simulateBackendCommand,\(command.rawValue),content=\(content ?? "nil")]")
        
        if afterSeconds > 0 {
            Task {
                try? await Task.sleep(nanoseconds: UInt64(afterSeconds * 1_000_000_000))
                await MainActor.run { self.handleBackendCommand(command, content: content) }
            }
        } else {
            handleBackendCommand(command, content: content)
        }
    }
    
    private func handleBackendCommand(_ command: VideoCommand, content: String?) {
        delegate?.backendAPI(self, didReceiveCommand: command, content: content)
    }
}

// MARK: - OpenAI Realtime (Client + Prompt + Audio Helpers)

private enum OpenAIRealtimeConfig {
    static var apiKey: String {
        return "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"
    }
    
    static var isEnabled: Bool {
        return true
    }
    
    static var model: String {
        // Optional Info.plist override, e.g. "gpt-realtime"
        (Bundle.main.object(forInfoDictionaryKey: "OPENAI_REALTIME_MODEL") as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        ?? "gpt-realtime"
    }
}

private enum OpenAIRealtimePrompts {
    /// System instructions: tuned for your product goals:
    /// - listen like a human
    /// - semantic completion
    /// - fast intent output
    /// - candidates allowed, but final must be safe
    static let systemInstructions: String = """
You are a video player control assistant.
Your task is to map user speech to specific player commands, and content.
User is a dance student, so the commands are related to dance.

Available Tools/Commands:
- replay_segment: User wants to "do it again", "replay", "re-watch", or any phrases in similar meaning.
- jump_backward: User wants to "go back", "go back to the previous segment", "go back to the previous step", or any phrases in similar meaning.
- slow_rate: User wants to play slower, "too fast", "I can't follow", "slow down", or any phrases in similar meaning.
- pause: User wants to "stop", "wait", "hold on", "pause", or any phrases in similar meaning..
- play: User wants to "resume", "keep going", "play", "start", or any phrases in similar meaning.
- resume_rate: User wants to "play it in normal speed", "resume speed", "normal speed", "back to normal".
- play_music: User wants" play music", "do it with music", "let's try music", or any phrases in similar meaning.
- demonstrate: User wants to "demonstrate", "show me how to do it", "show me the demo", or any phrases in similar meaning.
- turn_around: User wants to "turn around", "watch it from the other side", "watch it from the other angle","watch it from the back", or any phrases in similar meaning.
- explain : user says "explain", or says something like "can you talk in detail", "how to do it", "i don't know how to do it", "i don't understand", or phrases with similar meaning.
- open_end : user ask any open-ended questions , and you can't classify into the above commands.
- follow_along: User wants to "follow along", "dance with you", "follow along with you","follow your steps","dance together", or any phrases in similar meaning, or mention about words "counts" or "lyrics" .
- jump_forward: User wants to "skip", "fast forward", "skip forward","continue", "next","next segment", or any phrases in similar meaning.


if you already confirmed the command is "follow_along", set the content accroding this rules:
    - if the user mentions about "counts", "steps count",set the content to "counts".
    - if the user mentions about "beats", "singing","lyrics" set the content to "lyrics".
    - if the user didn't mention any specific mode of following-along, or can't classify into the above categories, set the content to "default".


if you already confirmed the command is "explain", set the content accroding this rules:
    - if the user mention about "legs" or lower body", set the content to "legs".
    - if the user mention about "arms" or upper body", set the content to "arms".
    - if the user mention about "head" or face", set the content to "head".
    - if the user mention about "hands", set the content to "hands".
    - if the user didn't mention any specific body part or can't classify into the above categories, set the content to "default".

if you already confirmed the command is "slow_rate", set the content accroding this rules:
    - if the user mention about the speed specifically like 0.5x/0.75x, set the content to the speed.
    - if the user didn't mention any specific speed or can't classify into the above categories, set the content to "default".
    

Important:Since that the text is transcribed from audio, it may be not accurate. If you can't classify the command, try to guess the command from the text in similar pronunciation,and set the command to the guessed command and set the content to "guess".


unless you are very confident it is not a command or it is blank, otherwise you try you best to guess instead of returning {"command": null, "content": null}

Output Rules:
Output MUST be via the tool `emit_command` with:
- command: one of the allowed commands (STRICTLY use the exact enum string below)
- content: optional string
- is_final: boolean
- confidence: number 0..1

Rules for Realtime:
- Prefer fast candidate intents when unsure, but mark them is_final=false.
- When the utterance appears complete, output one final intent with is_final=true.
- If the user says "stop", map it to "pause".
- If the user says "play music" with adjectives (e.g. relaxing), map it to "play_music".
- If you are unsure, default to "open_end".
"""
    
    static let tools: [[String: Any]] = [
        [
            "type": "function",
            "name": "emit_command",
            "description": "Emit a structured intent for the video player to execute (final) or preview (candidate).",
            "parameters": [
                "type": "object",
                "properties": [
                    "command": ["type": "string"],
                    "content": ["type": "string"],
                    "is_final": ["type": "boolean"],
                    "confidence": ["type": "number"]
                ],
                "required": ["command", "is_final"]
            ]
        ]
    ]
}

private struct OpenAIRealtimeIntent: Decodable {
    let command: String
    let content: String?
    let isFinal: Bool
    let confidence: Double?
    
    enum CodingKeys: String, CodingKey {
        case command
        case content
        case isFinal = "is_final"
        case confidence
    }
}

private enum OpenAIRealtimeAudio {
    struct PCM16Payload {
        let base64: String
        let estimatedBytes: Int
    }
    
    static func encodePCM16Base64(samples48k: [Float], sourceRate: Double) -> PCM16Payload {
        // Resample to 16kHz float using existing helper.
        let samples16k = AudioUtils.resample(source: samples48k, sourceRate: sourceRate)
        
        // Float [-1,1] -> Int16 PCM little-endian
        var data = Data(capacity: samples16k.count * 2)
        data.reserveCapacity(samples16k.count * 2)
        for s in samples16k {
            let clamped = max(-1.0, min(1.0, s))
            let int16 = Int16(clamped * 32767.0)
            var le = int16.littleEndian
            withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
        }
        
        return PCM16Payload(base64: data.base64EncodedString(), estimatedBytes: data.count)
    }
}

private final class OpenAIRealtimeClient: NSObject {
    private let apiKey: String
    private let model: String
    private let logger: Logger
    
    private var task: URLSessionWebSocketTask?
    private var receiveLoopTask: Task<Void, Never>?
    private var isConnected: Bool = false
    
    var onIntent: ((OpenAIRealtimeIntent) -> Void)?
    var onError: ((String) -> Void)?
    
    init(apiKey: String, model: String, logger: Logger) {
        self.apiKey = apiKey
        self.model = model
        self.logger = logger
        super.init()
    }
    
    deinit {
        receiveLoopTask?.cancel()
        task?.cancel(with: .goingAway, reason: nil)
    }
    
    func disconnect() {
        receiveLoopTask?.cancel()
        receiveLoopTask = nil
        task?.cancel(with: .goingAway, reason: nil)
        task = nil
        isConnected = false
        logger.info("[OpenAIRealtimeClient,disconnect]")
    }
    
    func connect(instructions: String, tools: [[String: Any]]) async throws {
        if isConnected { return }
        
        var components = URLComponents()
        components.scheme = "wss"
        components.host = "api.openai.com"
        components.path = "/v1/realtime"
        components.queryItems = [
            URLQueryItem(name: "model", value: model)
        ]
        guard let url = components.url else {
            throw URLError(.badURL)
        }
        
        var req = URLRequest(url: url)
        req.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        req.setValue("realtime=v1", forHTTPHeaderField: "OpenAI-Beta")
        
        let session = URLSession(configuration: .default, delegate: self, delegateQueue: nil)
        let ws = session.webSocketTask(with: req)
        ws.resume()
        self.task = ws
        
        // Start receive loop
        receiveLoopTask = Task { [weak self] in
            await self?.receiveLoop()
        }
        
        // Configure session (system prompt + tools)
        try await sendJSON([
            "type": "session.update",
            "session": [
                "instructions": instructions,
                "tools": tools,
                "tool_choice": "auto"
            ]
        ])
        
        isConnected = true
        logger.info("[OpenAIRealtimeClient,connect,ok,model=\(self.model)]")
    }
    
    private var isResponseInProgress = false
    
    func requestIntentFromAudioBase64(pcm16Base64: String, isFinal: Bool) async throws {
        guard let task else { throw URLError(.notConnectedToInternet) }
        _ = task // silence unused in older compilers
        
        if isResponseInProgress {
            if isFinal {
                // Force cancel previous response if we need to send final
                try await sendJSON(["type": "response.cancel"])
                // We don't reset isResponseInProgress here because we are about to start a new one
            } else {
                // Drop candidate if busy
                logger.info("[OpenAIRealtimeClient,dropped_candidate_busy]")
                return
            }
        }
        
        isResponseInProgress = true
        lastResponseStart = Date()
        lastResponseKind = isFinal ? "final" : "candidate"
        
        // Create an audio message item
        try await sendJSON([
            "type": "conversation.item.create",
            "item": [
                "type": "message",
                "role": "user",
                "content": [
                    [
                        "type": "input_audio",
                        "audio": pcm16Base64
                    ]
                ]
            ]
        ])
        
        // Ask for a tool-only response. We add a lightweight override to control final/candidate behavior.
        let override = isFinal
        ? "This is the final pass. Emit exactly one `emit_command` with is_final=true."
        : "This is a mid-utterance candidate pass. Emit at most one `emit_command` with is_final=false."
        
        try await sendJSON([
            "type": "response.create",
            "response": [
                "modalities": ["text"],
                "instructions": override
            ]
        ])
    }
    
    private func sendJSON(_ obj: [String: Any]) async throws {
        guard let task else { throw URLError(.notConnectedToInternet) }
        let data = try JSONSerialization.data(withJSONObject: obj, options: [])
        let text = String(data: data, encoding: .utf8) ?? "{}"
        try await task.send(.string(text))
    }
    
    private func receiveLoop() async {
        guard let task else { return }
        while !Task.isCancelled {
            do {
                let msg = try await task.receive()
                switch msg {
                case .string(let text):
                    handleIncoming(text: text)
                case .data(let data):
                    if let text = String(data: data, encoding: .utf8) {
                        handleIncoming(text: text)
                    } else {
                        logger.warning("[OpenAIRealtimeClient,receiveLoop,non_utf8_data,size=\(data.count)]")
                    }
                @unknown default:
                    break
                }
            } catch {
                onError?("WebSocket receive failed: \(error.localizedDescription)")
                break
            }
        }
    }
    
    private var toolCallNameById: [String: String] = [:]
    private var toolCallArgsBufferById: [String: String] = [:]
    
    // Lightweight latency diagnostics (best-effort, since events may interleave)
    private var lastResponseStart: Date = .distantPast
    private var lastResponseKind: String = "unknown"
    
    private func handleIncoming(text: String) {
        guard
            let data = text.data(using: .utf8),
            let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
            let type = obj["type"] as? String
        else {
            logger.warning("[OpenAIRealtimeClient,handleIncoming,invalid_json]")
            return
        }
        
        switch type {
        case "error":
            let message = (obj["error"] as? [String: Any])?["message"] as? String ?? "unknown error"
            // If error is about active response, treat as completion of current turn
            isResponseInProgress = false
            onError?(message)
            
        case "response.done":
            isResponseInProgress = false
            
        case "response.text.delta":
            if let delta = obj["delta"] as? String {
               // Accumulate if needed, or just log short snippets
               // logger.info("[OpenAIRealtimeClient,text_delta] \(delta)")
            }
            
        case "response.text.done":
             if let text = obj["text"] as? String {
                 logger.info("[OpenAIRealtimeClient,text_done] \"\(text)\"")
             }
             
        // Function-call streaming (common pattern)
        case "response.function_call_arguments.delta":
            if
                let callId = obj["call_id"] as? String,
                let delta = obj["delta"] as? String
            {
                toolCallArgsBufferById[callId, default: ""] += delta
            }
            
        case "response.function_call_arguments.done":
            if
                let callId = obj["call_id"] as? String,
                let name = obj["name"] as? String
            {
                toolCallNameById[callId] = name
                finalizeToolCallIfPossible(callId: callId)
            }
            
        // Output item added/done (another common pattern)
        case "response.output_item.added":
            // Try to capture function call metadata if present
            if
                let item = obj["item"] as? [String: Any],
                let itemType = item["type"] as? String
            {
                if itemType == "function_call" {
                    let callId = item["call_id"] as? String
                    let name = item["name"] as? String
                    if let callId, let name {
                        toolCallNameById[callId] = name
                        if let args = item["arguments"] as? String, !args.isEmpty {
                            toolCallArgsBufferById[callId] = args
                            finalizeToolCallIfPossible(callId: callId)
                        }
                    }
                }
            }
            
        case "response.output_item.done":
            if
                let item = obj["item"] as? [String: Any],
                let itemType = item["type"] as? String,
                itemType == "function_call",
                let callId = item["call_id"] as? String
            {
                if let name = item["name"] as? String {
                    toolCallNameById[callId] = name
                }
                if let args = item["arguments"] as? String, !args.isEmpty {
                    toolCallArgsBufferById[callId] = args
                }
                finalizeToolCallIfPossible(callId: callId)
            }
            
        default:
            // Keep logs low-noise; uncomment if you want full tracing.
            // logger.info("[OpenAIRealtimeClient,event,type=\(type)]")
            break
        }
    }
    
    private func finalizeToolCallIfPossible(callId: String) {
        guard let name = toolCallNameById[callId] else { return }
        guard name == "emit_command" else { return }
        guard let argsString = toolCallArgsBufferById[callId] else { return }
        
        guard let data = argsString.data(using: .utf8) else { return }
        do {
            let intent = try JSONDecoder().decode(OpenAIRealtimeIntent.self, from: data)
            let latencyMs = Int(Date().timeIntervalSince(lastResponseStart) * 1000.0)
            logger.info("[OpenAIRealtimeClient,intent_received,kind=\(self.lastResponseKind),latencyMs=\(latencyMs),command=\(intent.command),is_final=\(intent.isFinal)]")
            onIntent?(intent)
        } catch {
            onError?("Failed to decode tool args: \(error.localizedDescription) args=\(argsString)")
        }
        
        toolCallNameById.removeValue(forKey: callId)
        toolCallArgsBufferById.removeValue(forKey: callId)
    }
}

extension OpenAIRealtimeClient: URLSessionWebSocketDelegate {
    func urlSession(_ session: URLSession, webSocketTask: URLSessionWebSocketTask, didOpenWithProtocol protocol: String?) {
        logger.info("[OpenAIRealtimeClient,ws,didOpen]")
    }
    
    func urlSession(_ session: URLSession, webSocketTask: URLSessionWebSocketTask, didCloseWith closeCode: URLSessionWebSocketTask.CloseCode, reason: Data?) {
        let reasonStr = reason.flatMap { String(data: $0, encoding: .utf8) } ?? "nil"
        logger.warning("[OpenAIRealtimeClient,ws,didClose,code=\(closeCode.rawValue),reason=\(reasonStr)]")
        isConnected = false
    }
}
