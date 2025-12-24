//
//  AppCoordinator.swift
//  tutorprototype
//
//  Created by kam keung pun on 11/12/2025.
//

import Foundation
import OSLog
import SwiftUI
import UIKit

@MainActor
public final class AppCoordinator: ObservableObject {
    public let storageController: StorageControllerService
    public let storageProcessingManager: (any StorageProcessingManager)?

    // Logger for debugging and flow tracking
    private let logger = Logger(subsystem: "com.tutorprototype", category: "AppCoordinator")

    // Session-scoped components (created when needed, share same lifecycle)
    public var videoCoordinator: VideoCoordinator?

    private var memoryWarningToken: NSObjectProtocol?

    public init(
        storageController: StorageControllerService,
        storageProcessingManager: (any StorageProcessingManager)? = nil
    ) {
        self.storageController = storageController
        self.storageProcessingManager = storageProcessingManager

        // Listen for memory pressure to defensively dismiss heavy player UI
        memoryWarningToken = NotificationCenter.default.addObserver(
            forName: UIApplication.didReceiveMemoryWarningNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            guard let self else { return }
            // Proactive cleanup under pressure
            self.videoCoordinator?.onDismiss()
            self.videoCoordinator = nil
        }
    }

    deinit {
        if let tok = memoryWarningToken { NotificationCenter.default.removeObserver(tok) }
    }

    public static func makeDefault() throws -> AppCoordinator {
        let controller = try LocalStorageController()
        let spm = DefaultStorageProcessingManager(storageController: controller)
        return AppCoordinator(
            storageController: controller,
            storageProcessingManager: spm
        )
    }

    // MARK: - Video Player

    /// Present the video player for a given video ID
    public func presentPlayer(id: UUID) {
        let tapTs = Date()
        logger.debug("[AppCoordinator,presentPlayer,start id=\(id) @ \(tapTs.timeIntervalSince1970)]")

        if let existing = videoCoordinator {
            existing.setTarget(id: id)
            existing.setPerfStart(tapTs)
        } else {
            if let spm = storageProcessingManager {
                videoCoordinator = VideoCoordinator(
                    spm: spm,
                    id: id,
                    onReleased: { [weak self] in
                        self?.releaseVideoIfInactive()
                    }
                )
                videoCoordinator?.setPerfStart(tapTs)
            }
        }
        videoCoordinator?.startPlayback()
    }

    /// Present the video player with a bundled demo video (e.g., T.mp4)
    public func presentDemoVideo() {
        let tapTs = Date()
        logger.debug("[AppCoordinator,presentDemoVideo,start @ \(tapTs.timeIntervalSince1970)]")

        // Get the bundled video URL
        guard let demoURL = Bundle.main.url(forResource: "T", withExtension: "mp4") else {
            logger.error("[AppCoordinator,presentDemoVideo,error: T.mp4 not found in bundle]")
            return
        }

        if let existing = videoCoordinator {
            existing.setDirectURL(demoURL)
            existing.setPerfStart(tapTs)
        } else {
            videoCoordinator = VideoCoordinator(
                directURL: demoURL,
                onReleased: { [weak self] in
                    self?.releaseVideoIfInactive()
                }
            )
            videoCoordinator?.setPerfStart(tapTs)
        }
        videoCoordinator?.startPlayback()
    }

    // MARK: - Scene Lifecycle

    /// Scene lifecycle handling: pause/dismiss media as appropriate
    public func handleScenePhase(_ phase: ScenePhase) {
        switch phase {
        case .active:
            dismissStaleUIActivityViewController()
        case .inactive:
            // Pause only; keep coordinator and hostingController alive
            videoCoordinator?.pausePlayback()
        case .background:
            // Pause only; do not dismiss the player when app backgrounds
            videoCoordinator?.pausePlayback()
        @unknown default:
            break
        }
    }

    // UIActivityViewController (i.e. share sheet) gets stuck after sharing to Instagram
    // It needs to be dismissed manually
    private func dismissStaleUIActivityViewController() {
        guard let scene = UIApplication.shared.connectedScenes
            .first(where: { $0.activationState == .foregroundActive }) as? UIWindowScene,
            let root = scene.windows.first(where: { $0.isKeyWindow })?.rootViewController else { return }
        var top = root
        // find the top most view controller, and if it is a UIActivityViewController, dismiss it
        while let presented = top.presentedViewController {
            top = presented
        }
        if top is UIActivityViewController {
            top.dismiss(animated: false)
        }
    }

    // MARK: - Cleanup

    /// Release video coordinator reference after video session has fully torn down
    public func releaseVideoIfInactive() {
        videoCoordinator = nil
    }
}
