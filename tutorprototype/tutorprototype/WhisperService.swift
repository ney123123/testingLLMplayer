//
//  WhisperService.swift
//  tutorprototype
//
//  Created by kam keung pun on 11/12/2025.
//

import Foundation
import OSLog
import SwiftWhisper

public actor WhisperService {
    private let logger = Logger(subsystem: "com.tutorprototype", category: "WhisperService")
    
    private var whisper: Whisper?
    private var isBusy = false
    
    // DateFormatter is expensive, keep a static one or create once?
    // Actor-isolated formatter is safe.
    private let dateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss.SSS"
        return formatter
    }()
    
    private func timestamp() -> String {
        return dateFormatter.string(from: Date())
    }
    
    public init() {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss.SSS"
        let ts = formatter.string(from: Date())
        
        logger.info("[\(ts)] [WhisperService] Initializing with SwiftWhisper ...")
        
        #if targetEnvironment(simulator)
        logger.warning("[\(ts)] [WhisperService] ⚠️ Running on Simulator. Whisper may fail to initialize or run very slowly. Real device is recommended.")
        #endif
        
        if let modelPath = Bundle.main.path(forResource: "ggml-base.en", ofType: "bin") {
            let modelUrl = URL(fileURLWithPath: modelPath)
            
            // Check file size and existence
            do {
                let attr = try FileManager.default.attributesOfItem(atPath: modelPath)
                if let size = attr[.size] as? UInt64 {
                    logger.info("[\(ts)] [WhisperService] Model found at \(modelPath), size: \(ByteCountFormatter.string(fromByteCount: Int64(size), countStyle: .file))")
                    if size < 10000000 { // Less than 10MB
                        logger.error("[\(ts)] [WhisperService] ❌ Model file is too small! It might be an LFS pointer. Please download the actual binary.")
                    }
                }
            } catch {
                logger.error("[\(ts)] [WhisperService] ❌ Failed to read model file attributes: \(error.localizedDescription)")
            }

            self.whisper = Whisper(fromFileURL: modelUrl)
            
            if self.whisper == nil {
                 logger.error("[\(ts)] [WhisperService] ❌ Whisper(fromFileURL:) returned nil. Context initialization failed.")
            } else {
                // Configure params - Force English
                self.whisper?.params.language = .english
                self.whisper?.params.translate = false
                
                logger.info("[\(ts)] [WhisperService] Whisper initialized successfully (Model: base.en).")
            }
        } else {
            self.whisper = nil
            logger.error("[\(ts)] [WhisperService] ❌ Model ggml-base.en.bin not found in Bundle! Please add it to Copy Bundle Resources.")
        }
    }
    
    /// Transcribes 16kHz float audio samples to text
    public func transcribe(samples: [Float]) async -> String {
        guard let whisper = whisper else {
            logger.error("[\(self.timestamp())] [WhisperService] Whisper instance is nil (initialization failed)")
            return ""
        }
        
        if isBusy {
            logger.warning("[\(self.timestamp())] [WhisperService] ⚠️ Service is busy processing previous request. Dropping new request.")
            return ""
        }
        
        // Ensure samples are not empty
        guard !samples.isEmpty else {
            logger.warning("[\(self.timestamp())] [WhisperService] Empty samples array")
            return ""
        }
        
        isBusy = true
        defer { isBusy = false }
        
        let startTime = CFAbsoluteTimeGetCurrent()
        let tsStart = self.timestamp()
        logger.info("[\(tsStart)] [WhisperService] Start transcribing \(samples.count) samples...")
        
        return await withCheckedContinuation { continuation in
            whisper.transcribe(audioFrames: samples) { result in
                let duration = CFAbsoluteTimeGetCurrent() - startTime
                // NOTE: We are in a closure here, so 'self' access needs care, but logger is thread-safe.
                // Re-creating timestamp here might be slightly off if we want 'self.timestamp()', but we can make a local formatter or just use a simple one.
                // Or capture self.
                
                let tsEnd = self.dateFormatter.string(from: Date())
                
                switch result {
                case .success(let segments):
                    let text = segments.map { $0.text }.joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
                    self.logger.info("[\(tsEnd)] [WhisperService] ✅ Done in \(String(format: "%.3f", duration))s. Result: \"\(text)\"")
                    continuation.resume(returning: text)
                    
                case .failure(let error):
                    self.logger.error("[\(tsEnd)] [WhisperService] ❌ Transcribe error after \(String(format: "%.3f", duration))s: \(error.localizedDescription) (Code: \(error))")
                    continuation.resume(returning: "")
                }
            }
        }
    }
}
