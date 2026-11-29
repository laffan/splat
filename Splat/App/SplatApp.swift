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
