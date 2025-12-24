//
//  tutorprototypeApp.swift
//  tutorprototype
//
//  Created by kam keung pun on 10/12/2025.
//

import SwiftUI

@main
struct tutorprototypeApp: App {
    let persistenceController = PersistenceController.shared
    @AppStorage("hasCompletedOnboarding") private var hasCompletedOnboarding = false
    @Environment(\.scenePhase) private var scenePhase

    // App Coordinator - central navigation and service management
    @StateObject private var appCoordinator: AppCoordinator = {
        do {
            return try AppCoordinator.makeDefault()
        } catch {
            fatalError("[tutorprototypeApp,init,Failed to create AppCoordinator: \(error)]")
        }
    }()

    var body: some Scene {
        WindowGroup {
            
                OnboardingView(hasCompletedOnboarding: $hasCompletedOnboarding)
                    .environmentObject(appCoordinator)
            
        }
        .onChange(of: scenePhase) { _, newPhase in
            appCoordinator.handleScenePhase(newPhase)
        }
    }
}
