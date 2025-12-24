//
//  Helpers.swift
//  tutorprototype
//
//  Created by kam keung pun on 11/12/2025.
//

import Foundation
import SwiftUI

// MARK: - Analytics Stubs
// These are placeholder functions for analytics. Replace with real implementations later.

/// Called when video player starts playback
func videoPlayerStart() {
    // TODO: Implement analytics tracking
    print("[Analytics] videoPlayerStart")
}

/// Called when video player ends playback
func videoPlayerEnd(videoId: String) {
    // TODO: Implement analytics tracking
    print("[Analytics] videoPlayerEnd: \(videoId)")
}

/// Called when a button is clicked for analytics tracking
func logButtonClick(name: String) {
    // TODO: Implement analytics tracking
    print("[Analytics] buttonClick: \(name)")
}

// MARK: - Color Extension

extension Color {
    /// Initialize Color from hex string (e.g., "#FF6A3D" or "FF6A3D")
    init(hex: String) {
        let hex = hex.trimmingCharacters(in: CharacterSet.alphanumerics.inverted)
        var int: UInt64 = 0
        Scanner(string: hex).scanHexInt64(&int)
        let a, r, g, b: UInt64
        switch hex.count {
        case 3: // RGB (12-bit)
            (a, r, g, b) = (255, (int >> 8) * 17, (int >> 4 & 0xF) * 17, (int & 0xF) * 17)
        case 6: // RGB (24-bit)
            (a, r, g, b) = (255, int >> 16, int >> 8 & 0xFF, int & 0xFF)
        case 8: // ARGB (32-bit)
            (a, r, g, b) = (int >> 24, int >> 16 & 0xFF, int >> 8 & 0xFF, int & 0xFF)
        default:
            (a, r, g, b) = (255, 0, 0, 0)
        }
        self.init(
            .sRGB,
            red: Double(r) / 255,
            green: Double(g) / 255,
            blue: Double(b) / 255,
            opacity: Double(a) / 255
        )
    }
}

// MARK: - ActionTimer

/// Simple timer utility for measuring durations
public final class ActionTimer {
    private var startTime: Date?
    
    public init() {}
    
    /// Start the timer
    public func start() {
        startTime = Date()
    }
    
    /// Stop the timer and return elapsed seconds
    @discardableResult
    public func stop() -> TimeInterval {
        guard let start = startTime else { return 0 }
        let elapsed = Date().timeIntervalSince(start)
        startTime = nil
        return elapsed
    }
    
    /// Check if timer is currently running
    public var isRunning: Bool {
        startTime != nil
    }
}

// MARK: - RecordMode

/// Recording mode for camera capture
public enum RecordMode: String, Codable {
    case normal
    case slowMotion
    case timelapse
}

