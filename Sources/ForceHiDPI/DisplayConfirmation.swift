import AppKit

enum DisplaySetup: String {
    case pending, accepted, reverted

    var needsConfirmation: Bool {
        self != .accepted
    }
}

struct DisplayConfirmation {
    enum Decision: Equatable {
        case revert
        case keep(windowsRestored: Bool)
    }

    static func review(restoreWindows: () -> Bool, ask: () -> Bool) -> Decision {
        let restored = restoreWindows()
        return ask() ? .keep(windowsRestored: restored) : .revert
    }

    static let changeTitle = "Monitor Change Detected"
    static let duration = 30
    let deadline: ContinuousClock.Instant

    init(now: ContinuousClock.Instant = .now) {
        deadline = now.advanced(by: .seconds(Self.duration))
    }

    func secondsRemaining(at now: ContinuousClock.Instant) -> Int {
        let remaining = now.duration(to: deadline)
        guard remaining > .zero else { return 0 }
        let parts = remaining.components
        return Int(parts.seconds) + (parts.attoseconds > 0 ? 1 : 0)
    }

    static func countdownUnit(_ seconds: Int) -> String {
        seconds == 1 ? "second" : "seconds"
    }

    static func countdownText(_ seconds: Int) -> String {
        "Reverting in \(seconds) \(countdownUnit(seconds))"
    }

    func accepts(keep: Bool, ready: Bool, at now: ContinuousClock.Instant) -> Bool {
        keep && ready && now < deadline
    }

    @MainActor
    static func ask(restoringGroup: Bool = false, ready: @escaping @MainActor () -> Bool) -> Bool {
        guard ready() else { return false }
        let prompt = DisplayTrialPrompt(restoringGroup: restoringGroup)
        NSApp.activate()
        prompt.centerOnPrimaryScreen()
        prompt.window.makeKeyAndOrderFront(nil)
        defer { prompt.window.orderOut(nil) }

        // AppKit runs a modal event loop here. Use a monotonic deadline that
        // includes sleep and recheck on Keep even if a timer tick was delayed.
        let trial = DisplayConfirmation()
        let timer = Timer(timeInterval: 0.25, repeats: true) { _ in
            MainActor.assumeIsolated {
                let left = trial.secondsRemaining(at: .now)
                guard left > 0 && ready() else {
                    if NSApp.modalWindow === prompt.window { NSApp.stopModal(withCode: .cancel) }
                    return
                }
                prompt.centerOnPrimaryScreen()
                prompt.updateCountdown(left)
            }
        }
        RunLoop.main.add(timer, forMode: .modalPanel)
        defer { timer.invalidate() }
        let response = NSApp.runModal(for: prompt.window)
        return trial.accepts(keep: response == .OK, ready: ready(), at: .now)
    }
}

/// A trial can replace the screen containing the last key window. Anchor the
/// decision to the current menu-bar screen, even when the pointer is elsewhere.
@MainActor
final class DisplayTrialPrompt: NSObject {
    let window: NSPanel
    let countdown = NSTextField(labelWithString: "")
    private let unitLabel = NSTextField(labelWithString: "")
    private var displayedSeconds: Int?

    init(restoringGroup: Bool) {
        window = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 640, height: 320),
                         styleMask: [.titled, .fullSizeContentView], backing: .buffered, defer: false)
        super.init()
        window.title = "ForceHiDPI-Multi"
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.setAccessibilityLabel("ForceHiDPI-Multi — " + DisplayConfirmation.changeTitle)
        window.isReleasedWhenClosed = false
        window.isMovable = false
        window.hidesOnDeactivate = false
        window.level = .modalPanel
        window.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
        guard let content = window.contentView else { return }

        let banner = NSBox()
        banner.boxType = .custom
        banner.borderWidth = 0
        banner.fillColor = NSColor(srgbRed: 0.06, green: 0.19, blue: 0.39, alpha: 1)
        let icon = NSImageView()
        icon.image = NSImage(systemSymbolName: "display.2", accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 15, weight: .medium))
        icon.contentTintColor = .white
        let brand = NSTextField(labelWithString: "ForceHiDPI-Multi")
        brand.font = .systemFont(ofSize: 15, weight: .semibold)
        brand.textColor = .white
        let caption = NSTextField(labelWithString: "Reverting in")
        for label in [caption, unitLabel] {
            label.font = .systemFont(ofSize: 16, weight: .medium)
            label.textColor = .white
            label.setAccessibilityElement(false)
        }
        countdown.font = .monospacedDigitSystemFont(ofSize: 50, weight: .bold)
        countdown.textColor = .white
        countdown.alignment = .center
        updateCountdown(DisplayConfirmation.duration)

        let change = NSTextField(labelWithString: DisplayConfirmation.changeTitle)
        change.font = .systemFont(ofSize: 29, weight: .bold)
        change.textColor = NSColor(srgbRed: 1, green: 0.76, blue: 0.25, alpha: 1)
        let question = NSTextField(labelWithString: "Keep these display settings?")
        question.font = .systemFont(ofSize: 23, weight: .semibold)
        question.textColor = .white
        let message = NSTextField(wrappingLabelWithString: restoringGroup
            ? "Check every screen. Choose Keep to save this layout. Revert or wait for the timer to restore your previous display group."
            : "Check every screen. Choose Keep to save this layout. Revert or wait for the timer to restore your previous settings and leave Multi inactive.")
        message.font = .systemFont(ofSize: 17)
        let keep = NSButton(title: "Keep", target: self, action: #selector(accept))
        let revert = NSButton(title: "Revert", target: self, action: #selector(cancel))
        keep.keyEquivalent = "\r"
        revert.keyEquivalent = "\u{1b}"
        for button in [keep, revert] {
            button.bezelStyle = .rounded
            button.controlSize = .large
            button.font = .systemFont(ofSize: 16, weight: .medium)
            button.imagePosition = .imageLeading
            button.imageHugsTitle = true
        }
        keep.image = NSImage(systemSymbolName: "checkmark.circle.fill", accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(paletteColors: [.white, .systemGreen]))
        revert.image = NSImage(systemSymbolName: "arrow.uturn.backward.circle.fill", accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(paletteColors: [.white, .systemIndigo]))
        for view in [banner, icon, brand, change, caption, countdown, unitLabel, question, message, keep, revert] as [NSView] {
            view.translatesAutoresizingMaskIntoConstraints = false
            content.addSubview(view)
        }
        NSLayoutConstraint.activate([
            banner.topAnchor.constraint(equalTo: content.topAnchor),
            banner.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            banner.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            banner.heightAnchor.constraint(equalToConstant: 138),
            icon.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 26),
            icon.centerYAnchor.constraint(equalTo: brand.centerYAnchor),
            brand.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: 7),
            brand.topAnchor.constraint(equalTo: banner.topAnchor, constant: 20),
            change.topAnchor.constraint(equalTo: brand.bottomAnchor, constant: 12),
            change.leadingAnchor.constraint(equalTo: icon.leadingAnchor),
            question.leadingAnchor.constraint(equalTo: change.leadingAnchor),
            question.topAnchor.constraint(equalTo: change.bottomAnchor, constant: 5),
            countdown.centerXAnchor.constraint(equalTo: banner.trailingAnchor, constant: -94),
            countdown.centerYAnchor.constraint(equalTo: banner.centerYAnchor),
            caption.centerXAnchor.constraint(equalTo: countdown.centerXAnchor),
            caption.bottomAnchor.constraint(equalTo: countdown.topAnchor, constant: -1),
            unitLabel.centerXAnchor.constraint(equalTo: countdown.centerXAnchor),
            unitLabel.topAnchor.constraint(equalTo: countdown.bottomAnchor, constant: 1),
            message.leadingAnchor.constraint(equalTo: question.leadingAnchor),
            message.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -26),
            message.topAnchor.constraint(equalTo: banner.bottomAnchor, constant: 22),
            keep.trailingAnchor.constraint(equalTo: message.trailingAnchor),
            keep.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -24),
            keep.widthAnchor.constraint(greaterThanOrEqualToConstant: 118),
            revert.trailingAnchor.constraint(equalTo: keep.leadingAnchor, constant: -14),
            revert.widthAnchor.constraint(equalTo: keep.widthAnchor),
            revert.centerYAnchor.constraint(equalTo: keep.centerYAnchor)
        ])
    }

    func updateCountdown(_ seconds: Int) {
        guard displayedSeconds != seconds else { return }
        displayedSeconds = seconds
        countdown.stringValue = String(seconds)
        unitLabel.stringValue = DisplayConfirmation.countdownUnit(seconds)
        countdown.setAccessibilityLabel(DisplayConfirmation.countdownText(seconds))
    }

    func centerOnPrimaryScreen() {
        guard let visible = NSScreen.screens.first?.visibleFrame else { return }
        let width = min(max(584, visible.width - 32), 640)
        let size = window.frameRect(forContentRect: NSRect(x: 0, y: 0, width: width, height: 320)).size
        let frame = Self.centered(size, in: visible)
        guard window.frame != frame else { return }
        window.setFrame(frame, display: true)
    }

    nonisolated static func centered(_ size: NSSize, in visible: NSRect) -> NSRect {
        NSRect(x: (visible.midX - size.width / 2).rounded(),
               y: (visible.midY - size.height / 2).rounded(), width: size.width, height: size.height)
    }

    @objc private func accept() { NSApp.stopModal(withCode: .OK) }
    @objc private func cancel() { NSApp.stopModal(withCode: .cancel) }
}
