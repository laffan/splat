// SplatApp.swift

import SwiftUI

@main
struct SplatApp: App {
    var body: some Scene {
        WindowGroup {
            CanvasContainer()
                .ignoresSafeArea()
                .statusBarHidden(true)
                .persistentSystemOverlays(.hidden)
                // A Photoshop file sent to Splat (share sheet, Files).
                .onOpenURL { IncomingFiles.receive($0) }
        }
    }
}

/// Hosts the UIKit canvas controller (UIKit gives direct access to
/// coalesced Apple Pencil touches).
struct CanvasContainer: UIViewControllerRepresentable {
    func makeUIViewController(context: Context) -> CanvasViewController {
        CanvasViewController()
    }

    func updateUIViewController(_ controller: CanvasViewController, context: Context) {}
}

/// Files handed to Splat by other apps, kept until the canvas controller
/// is ready for them (a file can arrive at launch, before it exists).
enum IncomingFiles {
    static let arrived = Notification.Name("SplatIncomingFileArrived")
    private(set) static var pending: [URL] = []

    static func receive(_ url: URL) {
        guard url.isFileURL else { return }
        pending.append(url)
        NotificationCenter.default.post(name: arrived, object: nil)
    }

    static func take() -> URL? {
        pending.isEmpty ? nil : pending.removeFirst()
    }
}
