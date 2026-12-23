import AppKit

// Measure the desktop apps draw on. A panel's native-mode eligibility
// also checks refresh rate and workspace size, neither of which defines HiDPI.
enum DisplayRendering {
    static func label(for id: CGDirectDisplayID, route: String) -> String {
        let mirror = CGDisplayMirrorsDisplay(id)
        let desktop = mirror == kCGNullDirectDisplay ? id : mirror
        let screen = NSScreen.screens.first {
            ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value == desktop
        }
        return label(route: route, scale: screen?.backingScaleFactor)
    }

    static func label(route: String, scale: CGFloat?) -> String {
        guard let scale, scale > 0 else { return route + " (scale unknown)" }
        let density = scale > 1 ? "HiDPI " : ""
        return "\(route) \(density)\(scale.formatted())×"
    }
}

enum NativeFallback {
    static let explanation = "Native HiDPI is unavailable with the current setup. Virtual HiDPI is active."

    static func marked(_ title: String, multiline: Bool = false) -> NSAttributedString {
        let font = multiline ? NSFont.systemFont(ofSize: 13) : NSFont.menuFont(ofSize: 0)
        let result = NSMutableAttributedString(string: title + (multiline ? "\n" : "  "), attributes: [.font: font])
        result.append(NSAttributedString(string: "*", attributes: [
            .foregroundColor: NSColor.systemRed,
            .font: NSFont.boldSystemFont(ofSize: font.pointSize)
        ]))
        result.append(NSAttributedString(string: " Native unavailable", attributes: [.font: font]))
        return result
    }

    static func mark(_ item: NSMenuItem) {
        let markedTitle = marked(item.title)
        item.title = markedTitle.string
        item.attributedTitle = markedTitle
        item.toolTip = explanation
        item.setAccessibilityLabel(markedTitle.string + ". " + explanation)
    }
}

enum DisplayPreference: Int, CaseIterable {
    case native, virtual, macOS

    var label: String {
        switch self {
        case .native: return "Native"
        case .virtual: return "Virtual"
        case .macOS: return "macOS"
        }
    }
}

// NSSegmentedControl has one selection tint. For a fallback, separate
// AppKit buttons let us mark the requested and running routes independently.
final class DisplayPreferenceControl: NSStackView {
    private let segments = NSSegmentedControl(labels: DisplayPreference.allCases.map(\.label),
                                              trackingMode: .selectOne, target: nil, action: nil)
    private var buttons: [NSButton] = []
    var onChange: (() -> Void)?
    var isEnabled = true {
        didSet {
            segments.isEnabled = isEnabled
            for button in buttons { button.isEnabled = isEnabled }
        }
    }

    // Apply reads this choice, never the blue checkmark on the active route.
    var choice: DisplayPreference {
        get { DisplayPreference(rawValue: segments.selectedSegment) ?? .macOS }
        set {
            segments.selectedSegment = newValue.rawValue
            let showFallback = !buttons.isEmpty && newValue == .native
            segments.isHidden = showFallback
            for button in buttons { button.isHidden = !showFallback }
        }
    }

    init(_ value: DisplayPreference, title: String, fallback: Bool = false, allowsNative: Bool = true) {
        super.init(frame: .zero)
        orientation = .horizontal
        spacing = 4
        alignment = .centerY
        segments.target = self
        segments.action = #selector(selected)
        segments.font = .systemFont(ofSize: 13)
        segments.setAccessibilityLabel("Display management for " + title)
        segments.setToolTip(allowsNative ? "Prefer native HiDPI with virtual fallback" :
                            "Uses virtual HiDPI until you select 2× at 60 Hz", forSegment: 0)
        segments.setToolTip("Always use a virtual desktop", forSegment: 1)
        segments.setToolTip("Leave this display to macOS", forSegment: 2)
        for index in 0..<segments.segmentCount { segments.setWidth(74, forSegment: index) }
        addArrangedSubview(segments)
        if fallback {
            for option in DisplayPreference.allCases {
                let button = NSButton(title: option.label, target: self, action: #selector(selected))
                button.tag = option.rawValue
                button.bezelStyle = .push
                button.font = .systemFont(ofSize: 13)
                let hint: String
                switch option {
                case .native:
                    button.bezelColor = .systemOrange
                    button.image = NSImage(systemSymbolName: "exclamationmark.triangle.fill", accessibilityDescription: nil)
                    hint = allowsNative ? "Native unavailable. Deactivate, then activate to retry." :
                        "Native requires 2× at 60 Hz."
                case .virtual:
                    button.bezelColor = .systemBlue
                    button.image = NSImage(systemSymbolName: "checkmark", accessibilityDescription: nil)
                    hint = "Virtual is active. Select to always use Virtual."
                case .macOS:
                    hint = "Leave this display to macOS."
                }
                if button.image != nil { button.imagePosition = .imageLeading }
                button.toolTip = hint
                button.setAccessibilityLabel(title + ", " + hint)
                buttons.append(button)
                addArrangedSubview(button)
            }
        }
        choice = value
    }

    required init?(coder: NSCoder) { fatalError("Display preferences are created programmatically") }

    @objc private func selected(_ sender: NSControl) {
        let index = sender === segments ? segments.selectedSegment : sender.tag
        guard let option = DisplayPreference(rawValue: index) else { return }
        choice = option
        onChange?()
    }
}

struct ManagedDisplay {
    let selector: DisplaySelector
    let name: String
    let connected: Bool
    let main: Bool
    let mode: String
    let detail: String
    let tuning: DisplayTuning
    var use: Bool
    var custom: String
    var native: Bool
    // Snapshot the applied preference separately from unsaved control edits.
    var nativeFallback = false
    var panel: DisplayTarget?

    // Preserve the previous routing preference while this panel is unmanaged.
    var preference: DisplayPreference {
        get { use ? (native ? .native : .virtual) : .macOS }
        set {
            guard connected else { return }
            use = newValue != .macOS
            if use { native = newValue == .native }
        }
    }
}

struct DisplayGroup {
    var rows: [ManagedDisplay]
    let configuration: String
    var otherDisplays: [(name: String, reason: String)] = []
    var previewingLayout = false
    var monitorChanged = false

    var selected: [DisplaySelector] { rows.filter(\.use).map(\.selector) }
    var connectedSelection: [ManagedDisplay] { rows.filter { $0.use && $0.connected } }
    // An explicit trial includes the selected connected monitors and
    // preserves offline selections without requesting any modes for them.
    mutating func includeForTrial(_ selector: DisplaySelector) -> Bool {
        guard selector.unit != nil,
              let index = rows.firstIndex(where: { $0.selector == selector && $0.connected && !$0.use }) else { return false }
        rows[index].use = true
        return true
    }

    var hasConnectedDisplays: Bool { rows.contains(where: \.connected) }

    // Only carry unsaved edits across a refresh while the same panel is
    // continuously present. A disconnect restores its last saved choices.
    mutating func preserveEdits(from old: DisplayGroup) {
        for i in rows.indices where rows[i].connected {
            guard let prior = old.rows.first(where: { $0.connected && $0.selector == rows[i].selector }) else { continue }
            rows[i].use = prior.use
            rows[i].custom = prior.custom
            rows[i].native = prior.native
        }
        previewingLayout = old.previewingLayout && analysisKey == old.analysisKey
    }

    var analysisKey: String {
        let settings = connectedSelection.map {
            "\($0.selector)/\($0.main)/\($0.tuning.scale)/\($0.tuning.refreshKey)/\($0.tuning.compositeSDR)"
        }
        return StartupRouting.digest(([configuration] + settings).joined(separator: "|"))
    }

    mutating func recommend(_ result: DisplayAnalysis, index: Int = 0) {
        guard result.key == analysisKey, result.count == connectedSelection.count, result.verified.indices.contains(index) else { return }
        previewingLayout = true
        let best = result.verified[index]
        let ids = connectedSelection.map(\.selector)
        for i in rows.indices {
            if let index = ids.firstIndex(of: rows[i].selector) { rows[i].native = best.contains(index) }
        }
    }
}

@MainActor
final class ManageDisplaysWindow: NSWindowController, NSWindowDelegate {
    private var draft: DisplayGroup
    private var report: DisplayAnalysis?
    private var analysisLabels: [DisplaySelector: NSTextField] = [:]
    private var busy = false
    private var grid = NSGridView()
    private let scroll = NSScrollView()
    private let changeNotice = NSTextField(labelWithString: DisplayConfirmation.changeTitle)
    private let summary = NSTextField(wrappingLabelWithString: "")
    private let note = NSTextField(wrappingLabelWithString: "")
    private let detail = NSButton(checkboxWithTitle: "Show details", target: nil, action: nil)
    private let analyze = NSButton(title: "Determine Capabilities…", target: nil, action: nil)
    private let recommend = NSButton(title: "Use Recommended", target: nil, action: nil)
    private let apply = NSButton(title: "Apply", target: nil, action: nil)
    private let cancel = NSButton(title: "Cancel", target: nil, action: nil)
    private let layouts = NSPopUpButton(frame: .zero, pullsDown: false)
    private var controls: [(name: NSTextField, preference: DisplayPreferenceControl)] = []
    var onAnalyze: ((DisplayGroup) -> Void)?
    var onStop: (() -> Void)?
    var onApply: ((DisplayGroup) -> Bool)?
    var onClose: (() -> Void)?

    init(group: DisplayGroup) {
        draft = group
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 940, height: 550),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable],
                              backing: .buffered, defer: false)
        super.init(window: window)
        window.title = "Manage Displays"
        PopupPresentation.configure(window)
        window.isReleasedWhenClosed = false
        window.delegate = self
        window.contentMinSize = NSSize(width: 845, height: 490)
        configure(window.contentView!)
        window.contentView?.layoutSubtreeIfNeeded()
        reloadRows()
        updateReport()
    }

    required init?(coder: NSCoder) { fatalError("Manage Displays is created programmatically") }

    func present() {
        guard let window else { return }
        scroll.documentView?.scroll(.zero)
        PopupPresentation.show(window)
    }

    private func label(_ text: String, heading: Bool = false) -> NSTextField {
        let field = NSTextField(labelWithString: text)
        field.font = heading ? .systemFont(ofSize: 15, weight: .semibold) : .systemFont(ofSize: 13)
        field.lineBreakMode = .byTruncatingTail
        field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        field.toolTip = text
        return field
    }

    private func configure(_ content: NSView) {
        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 12
        stack.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 22),
            stack.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -22),
            stack.topAnchor.constraint(equalTo: content.topAnchor, constant: 18),
            stack.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -18)
        ])
        func add(_ view: NSView) {
            stack.addArrangedSubview(view)
            view.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        }
        func bar(_ views: [NSView]) -> NSStackView {
            let row = NSStackView(views: views)
            row.spacing = 10
            row.alignment = .centerY
            return row
        }
        let intro = NSTextField(wrappingLabelWithString:
            "Native tries 2× at 60 Hz, starting with the main display, and falls back to virtual HiDPI. Virtual always uses a virtual desktop. macOS leaves the display under system control.")
        for text in [intro, summary, note] { text.font = .systemFont(ofSize: 13) }
        note.textColor = .secondaryLabelColor
        detail.target = self
        detail.action = #selector(toggleDetails)
        detail.font = .systemFont(ofSize: 13)
        changeNotice.font = .systemFont(ofSize: 15, weight: .bold)
        changeNotice.textColor = .systemOrange
        add(bar([label("Displays", heading: true), changeNotice, NSView(), detail]))
        add(intro)
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = true
        scroll.autohidesScrollers = true
        scroll.borderType = .bezelBorder
        scroll.backgroundColor = .controlBackgroundColor
        let document = FlippedDocument()
        scroll.documentView = document
        scroll.heightAnchor.constraint(greaterThanOrEqualToConstant: 105).isActive = true
        scroll.setContentHuggingPriority(.defaultLow, for: .vertical)
        add(scroll)
        add(label("Display capabilities", heading: true))
        add(summary)
        layouts.font = .systemFont(ofSize: 13)
        layouts.setAccessibilityLabel("Verified native combinations")
        layouts.target = self
        layouts.action = #selector(selectLayout)
        add(layouts)
        for button in [analyze, recommend, cancel, apply] {
            button.target = self
            button.font = .systemFont(ofSize: 13)
        }
        analyze.action = #selector(beginAnalysis)
        recommend.action = #selector(useRecommended)
        cancel.action = #selector(cancelOrStop)
        apply.action = #selector(applyChanges)
        apply.keyEquivalent = "\r"
        cancel.keyEquivalent = "\u{1b}"
        add(bar([analyze, recommend, NSView()]))
        add(note)
        let separator = NSBox()
        separator.boxType = .separator
        add(separator)
        add(bar([NSView(), cancel, apply]))
        scroll.contentView.postsFrameChangedNotifications = true
        NotificationCenter.default.addObserver(self, selector: #selector(sizeGrid),
            name: NSView.frameDidChangeNotification, object: scroll.contentView)
    }

    private final class FlippedDocument: NSView { override var isFlipped: Bool { true } }

    @objc private func sizeGrid() {
        guard grid.numberOfRows > 0 else { return }
        let size = scroll.contentSize
        let width = max(770, size.width - 28)
        grid.setFrameSize(NSSize(width: width, height: grid.fittingSize.height))
        grid.setFrameOrigin(NSPoint(x: 12, y: 12))
        scroll.documentView?.setFrameSize(NSSize(width: width + 24, height: max(size.height, grid.frame.height + 24)))
    }

    private func reloadRows() {
        changeNotice.isHidden = !draft.monitorChanged
        controls.removeAll()
        analysisLabels.removeAll()
        let records = detail.state == .on ? PanelAttributes.records(includeTimings: true) : []
        // AppKit cannot remove rows containing merged informational cells.
        grid.removeFromSuperview()
        grid = NSGridView(frame: NSRect(x: 12, y: 12, width: max(770, scroll.contentSize.width - 28), height: 120))
        grid.columnSpacing = 16
        grid.rowSpacing = 14
        grid.yPlacement = .center
        grid.xPlacement = .leading
        scroll.documentView?.addSubview(grid)
        let headers = ["Monitor", "Custom name", "Current mode", "Display management"]
        grid.addRow(with: headers.map { label($0, heading: true) })
        // Keep controls in saved order for edits and analysis. Only the grid
        // puts connected displays ahead of saved displays from other desks.
        var nextConnected = 1
        for row in draft.rows {
            let title = row.name + (row.main ? " • Main" : "")
            let name = NSTextField(string: row.custom)
            name.placeholderString = "Name"
            name.font = .systemFont(ofSize: 14)
            name.target = self
            name.action = #selector(updateNames)
            name.cell?.isScrollable = true
            name.cell?.wraps = false
            name.setAccessibilityLabel("Custom name for " + title)
            let preference = DisplayPreferenceControl(row.preference, title: title,
                                                      fallback: row.nativeFallback, allowsNative: row.tuning.allowsNative)
            preference.onChange = { [weak self] in self?.changeSelection() }
            let mode = label(row.connected ? row.mode : "Saved · Offline")
            mode.maximumNumberOfLines = 0
            mode.lineBreakMode = .byWordWrapping
            mode.preferredMaxLayoutWidth = 126
            if row.nativeFallback {
                mode.attributedStringValue = NativeFallback.marked(row.mode, multiline: true)
                mode.toolTip = NativeFallback.explanation
                mode.setAccessibilityLabel(row.mode + ". " + NativeFallback.explanation)
            }
            let monitor = label(title)
            if !row.connected {
                monitor.textColor = .disabledControlTextColor
                mode.textColor = .disabledControlTextColor
                name.placeholderString = "—"
            }
            let column = NSStackView(views: [monitor])
            column.orientation = .vertical
            column.alignment = .leading
            column.spacing = 3
            if detail.state == .on {
                var text = row.detail
                if let panel = row.panel {
                    let live = PanelCapabilities.read(panel.identity, size: panel.panelSize, records: records)
                    text += "\n\nCurrent readings\n" + live.details
                }
                let info = label(text)
                info.textColor = row.connected ? .secondaryLabelColor : .disabledControlTextColor
                info.font = .systemFont(ofSize: 12)
                column.addArrangedSubview(info)
                info.maximumNumberOfLines = 0
                info.lineBreakMode = .byWordWrapping
                info.preferredMaxLayoutWidth = 210
                if row.connected {
                    let saved = label("")
                    saved.font = info.font
                    saved.textColor = .secondaryLabelColor
                    saved.maximumNumberOfLines = 0
                    saved.lineBreakMode = .byWordWrapping
                    saved.preferredMaxLayoutWidth = 210
                    column.addArrangedSubview(saved)
                    analysisLabels[row.selector] = saved
                }
            }
            controls.append((name, preference))
            let position = row.connected ? nextConnected : grid.numberOfRows
            grid.insertRow(at: position, with: [column, name, mode, preference])
            grid.cell(atColumnIndex: 1, rowIndex: position).xPlacement = .fill
            if row.connected { nextConnected += 1 }
        }
        func informationalRow(_ title: String, reason: String) {
            let text = label(reason)
            text.maximumNumberOfLines = 0
            text.lineBreakMode = .byWordWrapping
            text.preferredMaxLayoutWidth = 286
            text.font = .systemFont(ofSize: 12)
            text.textColor = .secondaryLabelColor
            let empty = NSGridCell.emptyContentView
            let preference = DisplayPreferenceControl(.macOS, title: title)
            preference.isEnabled = false
            let row = grid.insertRow(at: nextConnected, with: [label(title), text, empty, preference])
            nextConnected += 1
            row.mergeCells(in: NSRange(location: 1, length: 2))
        }
        for other in draft.otherDisplays { informationalRow(other.name, reason: other.reason) }
        if draft.rows.isEmpty && draft.otherDisplays.isEmpty {
            grid.addRow(with: [label("No displays detected")])
        }
        grid.column(at: 1).width = 160
        grid.column(at: 2).width = 126
        grid.column(at: 3).width = 245
        sizeGrid()
        enableControls()
    }

    private func readDraft() {
        for (i, row) in controls.enumerated() where draft.rows[i].connected {
            draft.rows[i].preference = row.preference.choice
            draft.rows[i].custom = row.name.stringValue
        }
    }

    func refresh(_ group: DisplayGroup, message: String? = nil) {
        guard !busy else { return }
        readDraft()
        var updated = group
        updated.preserveEdits(from: draft)
        draft = updated
        reloadRows()
        updateReport()
        if let message { note.stringValue = message }
    }

    private func enableControls() {
        for (i, row) in controls.enumerated() {
            let editable = !busy && draft.rows[i].connected
            row.preference.isEnabled = editable
            row.name.isEnabled = editable && draft.rows[i].selector.unit != nil
        }
        let selected = draft.connectedSelection
        detail.isEnabled = !busy
        analyze.isEnabled = !busy && !selected.isEmpty && selected.allSatisfy { $0.selector.unit != nil }
        recommend.isEnabled = !busy && report?.best != nil
        layouts.isEnabled = recommend.isEnabled
        apply.isEnabled = !busy && draft.hasConnectedDisplays
        cancel.title = busy ? "Stop Analysis" : "Cancel"
    }

    private func updateReport() {
        let panels = draft.connectedSelection
        report = DisplayAnalysis.load(key: draft.analysisKey, count: panels.count)
        updateAnalysisDetails()
        layouts.removeAllItems()
        layouts.addItem(withTitle: "Review verified combinations…")
        layouts.isHidden = report?.best == nil
        if let report {
            let date = report.date.formatted(date: .abbreviated, time: .shortened)
            if let best = report.best {
                summary.stringValue = "Best verified: \(best.count) native + \(panels.count - best.count) virtual   ·   \(report.tested) layouts tested   ·   \(date)"
                let names = panels.map { $0.custom.isEmpty ? $0.name : $0.custom }
                let eligible = panels.indices.filter { panels[$0].tuning.allowsNative }
                for line in report.nativeFindings(names: names, eligible: eligible) {
                    summary.stringValue += "\n" + line
                }
                for (index, layout) in report.verified.enumerated() {
                    let title = layout.isEmpty ? "All virtual" : "Native: " + layout.map { names[$0] }.joined(separator: ", ")
                    layouts.addItem(withTitle: "\(index + 1). " + title)
                }
            } else { summary.stringValue = "No stable layout verified. Last analysis: \(date)" }
        } else {
            summary.stringValue = panels.isEmpty ? "Choose Native or Virtual for a connected monitor to analyze it." :
                "No analysis saved for this selection. Testing is optional."
        }
        analyze.title = report == nil ? "Determine Capabilities…" : "Reanalyze Capabilities…"
        note.stringValue = draft.rows.isEmpty ? "Multi needs an identifiable external monitor." : draft.selected.isEmpty ? "Apply to leave all displays under macOS control." :
            "Testing briefly blanks screens. Manual trials require Keep before saving."
        if !draft.rows.isEmpty && !draft.hasConnectedDisplays {
            note.stringValue = "Reconnect a saved display to change its settings."
        }
        enableControls()
    }

    private func updateAnalysisDetails() {
        guard !analysisLabels.isEmpty else { return }
        for field in analysisLabels.values { field.isHidden = true }
        let panels = draft.connectedSelection
        if let readings = report?.beforeTrials, readings.count == panels.count {
            for (panel, reading) in zip(panels, readings) {
                guard let field = analysisLabels[panel.selector] else { continue }
                field.stringValue = "Last analysis before trials\n" + reading.details
                field.isHidden = false
            }
        }
        sizeGrid()
    }

    @objc private func toggleDetails(_ sender: NSButton) {
        readDraft()
        detail.state = sender.state
        reloadRows()
        updateAnalysisDetails()
    }
    @objc private func changeSelection() { readDraft(); draft.previewingLayout = false; updateReport() }
    @objc private func updateNames() {
        guard !busy else { return }
        readDraft()
        updateReport()
    }
    @objc private func useRecommended() { chooseLayout(0) }
    @objc private func selectLayout() { chooseLayout(layouts.indexOfSelectedItem - 1) }
    private func chooseLayout(_ index: Int) {
        guard let report, report.verified.indices.contains(index) else { return }
        readDraft()
        draft.recommend(report, index: index)
        for i in controls.indices { controls[i].preference.choice = draft.rows[i].preference }
        layouts.selectItem(at: index + 1)
        note.stringValue = "Review the display preferences above. Apply to switch displays."
    }

    @objc private func beginAnalysis() {
        guard !busy else { return }
        readDraft()
        onAnalyze?(draft)
    }

    func progress(_ message: String) {
        busy = true
        enableControls()
        note.stringValue = message
    }

    func finished(_ message: String, group: DisplayGroup? = nil) {
        busy = false
        cancel.isEnabled = true
        if let group { refresh(group) } else { updateReport() }
        scroll.documentView?.scroll(.zero)
        note.stringValue = message
    }

    @objc private func applyChanges() {
        guard !busy, draft.hasConnectedDisplays else { return }
        readDraft()
        if onApply?(draft) == true { close() }
    }

    @objc private func cancelOrStop() {
        if busy {
            onStop?()
            note.stringValue = "Stopping and restoring the previous layout…"
            cancel.isEnabled = false
        } else { close() }
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        if busy { cancelOrStop(); return false }
        return true
    }
    func windowWillClose(_ notification: Notification) { onClose?() }
}
