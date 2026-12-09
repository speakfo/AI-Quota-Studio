//
//  AIQuotaStudioApp.swift
//  AI Quota Studio
//

import AppKit
import SwiftUI

@main
struct AIQuotaStudioApp: App {
    init() {
        // Writes the effective language to both places: the defaults may be
        // empty while settings.json says "ru" (a new bundle ID, reset
        // preferences) and the Picker would show English over a Russian UI,
        // or settings.json may be gone and the widget would switch to English.
        L10n.language = L10n.language
        QuotaBridge.shared.start()
    }

    var body: some Scene {
        MenuBarExtra("AI Quota Studio", systemImage: "gauge.medium") {
            MenuBarContentView()
        }
        .menuBarExtraStyle(.window)

        Window("AI Quota Studio", id: "settings") {
            SettingsView()
        }
        .windowResizability(.contentSize)
        .defaultPosition(.center)
    }
}
