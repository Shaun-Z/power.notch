//
//  PowerNotchWidgetsPreviewHostApp.swift
//  PowerNotchWidgetsPreviewHost
//
//  Debug-only macOS host app for live Xcode Canvas previews (#Preview)
//  and interactive desktop-widget testing without polluting powerNotch.app.
//

import SwiftUI

@main
struct PowerNotchWidgetsPreviewHostApp: App {
    init() {
        let arguments = CommandLine.arguments
        if let index = arguments.firstIndex(of: "--render-trend-previews"), index + 1 < arguments.count {
            do {
                try renderLargeTrendPreviews(to: URL(fileURLWithPath: arguments[index + 1], isDirectory: true))
                exit(EXIT_SUCCESS)
            } catch {
                fputs("Could not render widget previews: \(error)\n", stderr)
                exit(EXIT_FAILURE)
            }
        }
    }

    var body: some Scene {
        WindowGroup("PowerNotch Widgets Preview") {
            PowerNotchWidgetsPreviewGalleryView()
        }
        .defaultSize(width: 740, height: 500)
    }
}
