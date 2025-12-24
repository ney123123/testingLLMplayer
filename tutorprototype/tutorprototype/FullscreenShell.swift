/*
 FullscreenShell — Container & System Policy
 - Hosts VideoPlayerView content; no playback logic
 - Manages orientation lock, status bar appearance, idle timer while visible
 - Restores policies on disappear; content can be swapped without recreating VM/Engine
 */
import OSLog
import SwiftUI
import UIKit

public struct FullscreenShell<Content: View>: View {
    private let content: () -> Content
    private let onRequestDismiss: () -> Void
    private let onSystemInterrupt: () -> Void

    // Logger for debugging system policy changes
    private let logger = Logger(subsystem: "com.example.VideoPlayerApp", category: "FullscreenShell")

    public init(
        onRequestDismiss: @escaping () -> Void,
        onSystemInterrupt: @escaping () -> Void,
        @ViewBuilder content: @escaping () -> Content
    ) {
        self.content = content
        self.onRequestDismiss = onRequestDismiss
        self.onSystemInterrupt = onSystemInterrupt
        logger.info("FullscreenShell initialized")
    }

    public var body: some View {
        ZStack {
            content()
        }
        .statusBar(hidden: true)
        .onAppear {
            logger.info("FullscreenShell appeared - enabling fullscreen policies")
            enableFullscreenPolicies()
        }
        .onDisappear {
            logger.info("FullscreenShell disappeared - restoring policies")
            restorePolicies()
        }
    }

    private func enableFullscreenPolicies() {
        logger.info("Enabling fullscreen policies")

        // --- Idle Timer ---
        // Prevents the screen from dimming or locking while video is playing.
        UIApplication.shared.isIdleTimerDisabled = true
        logger.info("Idle timer disabled")

        // --- Orientation Lock (Prototype) ---
        // In a real app, this is more complex. You would typically:
        // 1. Create a custom UIHostingController subclass.
        // 2. Override `supportedInterfaceOrientations` to return `.landscape`.
        // 3. Set `UIViewController.attemptRotationToDeviceOrientation()` when appearing.
        // For this prototype, we'll just log the intent.
        logger.info("Orientation lock intent: landscape")
    }

    private func restorePolicies() {
        logger.info("Restoring system policies")

        // --- Idle Timer ---
        // Re-enable the idle timer when the view disappears.
        UIApplication.shared.isIdleTimerDisabled = false
        logger.info("Idle timer re-enabled")

        // --- Orientation Lock (Prototype) ---
        // Restore portrait orientation.
        logger.info("Orientation restore intent: portrait")
    }
}
