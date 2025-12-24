//
//  AudioUtils.swift
//  tutorprototype
//
//  Created by kam keung pun on 11/12/2025.
//

import AVFoundation
import Accelerate

public enum AudioUtilsError: Error {
    case conversionFailed
}

public struct AudioUtils {
    /// Resamples audio samples from source rate to target rate (e.g. 48k -> 16k)
    /// Whisper requires 16000 Hz.
    public static func resample(source: [Float], sourceRate: Double, targetRate: Double = 16000.0) -> [Float] {
        guard sourceRate != targetRate else { return source }
        
        let ratio = sourceRate / targetRate
        let outputLength = Int(Double(source.count) / ratio)
        var output = [Float](repeating: 0, count: outputLength)
        
        // Linear Interpolation
        // This is efficient enough for real-time chunks (e.g. 0.5s - 3s)
        for i in 0..<outputLength {
            let sourceIndex = Double(i) * ratio
            let index0 = Int(sourceIndex)
            let index1 = min(index0 + 1, source.count - 1)
            let fraction = Float(sourceIndex - Double(index0))
            
            if index0 < source.count {
                let val0 = source[index0]
                let val1 = source[index1]
                output[i] = val0 + (val1 - val0) * fraction
            }
        }
        
        return output
    }
    
    /// Normalizes volume to -1.0...1.0
    public static func normalize(_ samples: [Float]) -> [Float] {
        var result = samples
        var max: Float = 0
        vDSP_maxmgv(samples, 1, &max, vDSP_Length(samples.count))
        
        if max > 0 {
            var scale = 1.0 / max
            vDSP_vsmul(samples, 1, &scale, &result, 1, vDSP_Length(samples.count))
        }
        return result
    }
}
