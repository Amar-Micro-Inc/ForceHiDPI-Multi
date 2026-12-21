import AppKit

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
            "\($0.selector)/\($0.main)/\($0.tuning.scale)/\($0.tuning.refresh)/\($0.tuning.compositeSDR)"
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
    private var controls: [(name: NSTextField, preference: NSSegmentedControl)] = []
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
        window.isReleasedWhenClosed = false
        window.delegate = self
        window.contentMinSize = NSSize(width: 845, height: 490)
        window.center()
        configure(window.contentView!)
        window.contentView?.layoutSubtreeIfNeeded()
        reloadRows()
        updateReport()
    }

    required init?(coder: NSCoder) { fatalError("Manage Displays is created programmatically") }

    func present() {
        NSApp.activate()
        showWindow(nil)
        window?.makeKeyAndOrderFront(nil)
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

    private func preferenceControl(_ value: DisplayPreference, title: String) -> NSSegmentedControl {
        let control = NSSegmentedControl(labels: DisplayPreference.allCases.map(\.label),
                                         trackingMode: .selectOne, target: self, action: #selector(changeSelection))
        control.font = .systemFont(ofSize: 13)
        control.selectedSegment = value.rawValue
        control.setAccessibilityLabel("Display management for " + title)
        control.setToolTip("Prefer native HiDPI with virtual fallback", forSegment: 0)
        control.setToolTip("Always use a virtual desktop", forSegment: 1)
        control.setToolTip("Leave this display to macOS", forSegment: 2)
        for index in 0..<control.segmentCount { control.setWidth(74, forSegment: index) }
        return control
    }

    private func reloadRows() {
        changeNotice.isHidden = !draft.monitorChanged
        controls.removeAll()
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
        for (i, row) in draft.rows.enumerated() {
            let title = row.name + (row.main ? " • Main" : "")
            let name = NSTextField(string: row.custom)
            name.placeholderString = "Name"
            name.font = .systemFont(ofSize: 14)
            name.target = self
            name.action = #selector(updateNames)
            name.cell?.isScrollable = true
            name.cell?.wraps = false
            name.setAccessibilityLabel("Custom name for " + title)
            let preference = preferenceControl(row.preference, title: title)
            if !row.tuning.allowsNative {
                preference.setToolTip("Uses virtual HiDPI until you select 2× at 60 Hz", forSegment: 0)
            }
            let mode = label(row.mode)
            let monitor = label(title)
            if !row.connected {
                monitor.textColor = .disabledControlTextColor
                mode.textColor = .disabledControlTextColor
                name.placeholderString = "Offline"
            }
            let column = NSStackView(views: [monitor])
            column.orientation = .vertical
            column.alignment = .leading
            column.spacing = 3
            if detail.state == .on {
                let info = label(row.detail)
                info.textColor = row.connected ? .secondaryLabelColor : .disabledControlTextColor
                info.font = .systemFont(ofSize: 12)
                column.addArrangedSubview(info)
                info.maximumNumberOfLines = 0
                info.lineBreakMode = .byCharWrapping
                info.preferredMaxLayoutWidth = 210
            }
            controls.append((name, preference))
            grid.addRow(with: [column, name, mode, preference])
            grid.cell(atColumnIndex: 1, rowIndex: i + 1).xPlacement = .fill
        }
        func informationalRow(_ title: String, reason: String) {
            let text = label(reason)
            text.maximumNumberOfLines = 0
            text.lineBreakMode = .byWordWrapping
            text.preferredMaxLayoutWidth = 286
            text.font = .systemFont(ofSize: 12)
            text.textColor = .secondaryLabelColor
            let empty = NSGridCell.emptyContentView
            let preference = preferenceControl(.macOS, title: title)
            preference.isEnabled = false
            let row = grid.addRow(with: [label(title), text, empty, preference])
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
            if let choice = DisplayPreference(rawValue: row.preference.selectedSegment) {
                draft.rows[i].preference = choice
            }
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
        layouts.removeAllItems()
        layouts.addItem(withTitle: "Review verified combinations…")
        layouts.isHidden = report?.best == nil
        if let report {
            let date = report.date.formatted(date: .abbreviated, time: .shortened)
            if let best = report.best {
                summary.stringValue = "Best verified: \(best.count) native + \(panels.count - best.count) virtual   ·   \(report.tested) layouts tested   ·   \(date)"
                for (index, layout) in report.verified.enumerated() {
                    let names = layout.map { panels[$0].custom.isEmpty ? panels[$0].name : panels[$0].custom }
                    let title = names.isEmpty ? "All virtual" : "Native: " + names.joined(separator: ", ")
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

    @objc private func toggleDetails(_ sender: NSButton) {
        readDraft()
        detail.state = sender.state
        reloadRows()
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
        for i in controls.indices { controls[i].preference.selectedSegment = draft.rows[i].preference.rawValue }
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
