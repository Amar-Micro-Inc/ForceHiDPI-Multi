import AppKit

/// The same signed release can run in Alpha, UpdaterQA or Applications.
/// Show the launch location and configured feed independently. Neither
/// identifies which server provided the download or proves publication.
enum RunningCopy {
    static func label(bundle: URL, feed: String?) -> String {
        guard bundle.pathExtension == "app" else { return "Standalone" }
        let folder = bundle.deletingLastPathComponent()
        let location: String
        switch Array(folder.pathComponents.suffix(2)) {
        case ["Development", "Alpha"]: location = "Alpha"
        case ["Development", "UpdaterQA"]: location = "Updater QA"
        default:
            if folder.path == "/Applications" || folder.path == URL.homeDirectory.appendingPathComponent("Applications").path {
                location = "Installed"
            } else if folder.lastPathComponent == "Development" {
                location = "Development"
            } else {
                location = "Local copy"
            }
        }
        switch feed {
        case nil, "": return location
        case "https://apps.amar.com/forcehidpi-multi/releases/appcast.xml": return location + " · Live feed"
        case "https://apps.hq.amar.com/forcehidpi-multi/releases/appcast.xml": return location + " · Dev feed"
        default: return location + " · Custom feed"
        }
    }
}

/// Menu bar commands can arrive before activation, with the last key window
/// on another display. Resolve the primary screen afresh for each presentation.
@MainActor
enum PopupPresentation {
    static func configure(_ window: NSWindow, modal: Bool = false) {
        window.level = modal ? .modalPanel : .floating
        window.hidesOnDeactivate = false
        window.collectionBehavior.remove(.canJoinAllSpaces)
        window.collectionBehavior.remove(.fullScreenPrimary)
        window.collectionBehavior.remove(.fullScreenNone)
        window.collectionBehavior.formUnion([.moveToActiveSpace, .fullScreenAuxiliary])
    }

    nonisolated static func centered(_ size: NSSize, in visible: NSRect) -> NSRect {
        NSRect(x: (visible.midX - size.width / 2).rounded(),
               y: (visible.midY - size.height / 2).rounded(), width: size.width, height: size.height)
    }

    static func center(_ window: NSWindow) {
        guard let visible = NSScreen.screens.first?.visibleFrame else { return }
        let frame = centered(window.frame.size, in: visible)
        if window.frame != frame { window.setFrameOrigin(frame.origin) }
    }

    static func show(_ window: NSWindow, modal: Bool = false) {
        configure(window, modal: modal)
        if window.isMiniaturized { window.deminiaturize(nil) }
        center(window)
        NSApp.activate()
        window.makeKeyAndOrderFront(nil)
    }

    static func choose(_ panel: NSOpenPanel) -> NSApplication.ModalResponse {
        configure(panel, modal: true)
        NSApp.activate()
        // The system picker determines its final size when its modal loop starts.
        RunLoop.main.perform(inModes: [.modalPanel]) { [weak panel] in
            MainActor.assumeIsolated {
                guard let panel, panel.isVisible else { return }
                center(panel)
            }
        }
        return panel.runModal()
    }

    private static weak var about: NSWindow?

    static func showAbout(options: [NSApplication.AboutPanelOptionKey: Any]) {
        // AppKit owns the standard About panel and returns no window handle.
        // Only adopt the panel it just brought forward, never another open window.
        let visible = NSApp.windows.filter(\.isVisible)
        NSApp.activate()
        NSApp.orderFrontStandardAboutPanel(options: options)
        guard let panel = NSApp.windows.first(where: {
            $0 is NSPanel && $0.isVisible && ($0 === about || !visible.contains($0))
        }) else { return }
        about = panel
        show(panel)
    }
}

extension NSAlert {
    @discardableResult
    func presentInFront() -> NSApplication.ModalResponse {
        layout()
        PopupPresentation.show(window, modal: true)
        return runModal()
    }
}
