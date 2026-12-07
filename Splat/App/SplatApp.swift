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
///
/// Each is copied at once, while the URL iPadOS handed over is still good,
/// to a private file with a plain name (its own name, whatever characters
/// it holds, is kept apart for the scrap), so nothing later depends on
/// the shared file's name or on it still being in the Inbox.
enum IncomingFiles {
    static let arrived = Notification.Name("SplatIncomingFileArrived")

    struct Item {
        /// The file's own name, without its extension.
        let name: String
        /// Its extension, lowercased ("" if it has none).
        let ext: String
        /// The private copy, or nil when it could not be made.
        let copy: URL?
        /// What went wrong copying it.
        let failure: String?
        /// The URL iPadOS handed over (its Inbox copy is removed once read).
        let original: URL
    }

    private(set) static var pending: [Item] = []

    static func receive(_ url: URL) {
        guard url.isFileURL else { return }
        let name = url.deletingPathExtension().lastPathComponent
        let ext = url.pathExtension.lowercased()
        let access = url.startAccessingSecurityScopedResource()
        defer { if access { url.stopAccessingSecurityScopedResource() } }
        let fm = FileManager.default
        let folder = fm.temporaryDirectory.appendingPathComponent("Incoming", isDirectory: true)
        var copy: URL?, failure: String?
        do {
            try fm.createDirectory(at: folder, withIntermediateDirectories: true)
            let target = folder.appendingPathComponent(UUID().uuidString).appendingPathExtension("psd")
            try fm.copyItem(at: url, to: target)
            copy = target
        } catch {
            failure = error.localizedDescription
        }
        pending.append(Item(name: name, ext: ext, copy: copy, failure: failure, original: url))
        NotificationCenter.default.post(name: arrived, object: nil)
    }

    static func take() -> Item? {
        pending.isEmpty ? nil : pending.removeFirst()
    }

    /// Whether the file starts as a Photoshop file does ("8BPS"), whatever
    /// its name says.
    static func isPhotoshop(_ url: URL) -> Bool {
        guard let h = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? h.close() }
        return (try? h.read(upToCount: 4)) == Data("8BPS".utf8)
    }
}
