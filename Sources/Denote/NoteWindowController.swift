import AppKit
import DenoteCore

@MainActor
final class NoteWindowController: NSWindowController, NSWindowDelegate, NSTextFieldDelegate {
    private static let minimumWindowSize = NSSize(width: 260, height: 260)
    private static let toolbarSymbolConfiguration = NSImage.SymbolConfiguration(
        pointSize: 12,
        weight: .regular
    )

    enum SizePreset: String {
        case standard
        case small

        static func storedValue(_ value: String) -> SizePreset {
            value == "small" || value == "minimised" ? .small : .standard
        }

        var size: NSSize {
            switch self {
            case .standard: NSSize(width: 660, height: 560)
            case .small: NSSize(width: 440, height: 260)
            }
        }

        var next: SizePreset {
            switch self {
            case .standard: .small
            case .small: .standard
            }
        }

        var label: String {
            switch self {
            case .standard: "Standard"
            case .small: "Small"
            }
        }

        var symbolName: String {
            switch self {
            case .standard: "rectangle.compress.vertical"
            case .small: "rectangle"
            }
        }
    }

    private let storage: NoteStorage
    private var noteID: String
    private var noteURL: URL
    private let onChange: () -> Void
    private let editorView = BlockEditorView()
    private let voiceTranscriber = VoiceTranscriber()
    private let titleLabel = NoteTitleLabel()
    private let titleMicrophoneButton = HoverButton()
    private let titleField = NSTextField()
    private weak var sizeButton: NSButton?
    private weak var pinButton: NSButton?
    private var titlePopover: NSPopover?
    private var noteTitle: String
    private var preset: SizePreset
    private var isPinned: Bool
    private var autosaveTimer: Timer?

    init(
        storage: NoteStorage,
        noteState: NoteState,
        onChange: @escaping () -> Void
    ) {
        self.storage = storage
        self.noteID = noteState.id
        self.noteURL = URL(fileURLWithPath: noteState.path)
        self.noteTitle = noteState.title
        self.preset = SizePreset.storedValue(noteState.preset)
        self.isPinned = noteState.isPinned
        self.onChange = onChange

        let rect: NSRect
        if let frame = noteState.frame {
            rect = Self.visibleRect(from: NSRectFromString(frame), fallbackSize: preset.size)
        } else {
            rect = NSRect(origin: .zero, size: preset.size)
        }

        let window = NoteWindow(
            contentRect: rect,
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.minSize = Self.minimumWindowSize
        window.title = noteTitle
        window.titleVisibility = .hidden
        window.toolbarStyle = .unifiedCompact
        window.titlebarSeparatorStyle = .none
        window.titlebarAppearsTransparent = true
        window.appearance = NSAppearance(named: .aqua)
        window.backgroundColor = DenoteWindowPalette.background
        window.isOpaque = false
        window.hasShadow = true
        super.init(window: window)
        window.delegate = self
        [.closeButton, .miniaturizeButton, .zoomButton].forEach {
            window.standardWindowButton($0)?.isHidden = true
        }
        window.onMiniaturize = { [weak self] in
            self?.hideWindow()
            return true
        }
        if noteState.frame == nil {
            window.center()
        }
        setupContent()
        setupVoiceTranscription()
        setupToolbar()
        applyPinnedState()
        loadContent()
    }

    required init?(coder: NSCoder) {
        nil
    }

    var currentNoteURL: URL {
        noteURL
    }

    var currentNoteTitle: String {
        noteTitle
    }

    var isNoteWindowVisible: Bool {
        window?.isVisible == true
    }

    func currentState() -> NoteState? {
        guard let window else { return nil }
        return NoteState(
            id: noteID,
            path: noteURL.path,
            title: noteTitle,
            frame: NSStringFromRect(window.frame),
            preset: preset.rawValue,
            isPinned: isPinned
        )
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        saveNow()
        sender.orderOut(nil)
        onChange()
        return false
    }

    @objc func toggleSizePreset(_ sender: Any?) {
        setPreset(preset.next)
    }

    @objc func minimiseToNotch(_ sender: Any?) {
        hideWindow()
    }

    @objc func togglePinned(_ sender: Any?) {
        isPinned.toggle()
        applyPinnedState()
        updatePinButton()
        onChange()
    }

    @objc func pasteAndMergeFormatting(_ sender: Any?) {
        editorView.pasteAndMergeFormatting(sender)
    }

    @objc func pasteWithoutFormatting(_ sender: Any?) {
        editorView.pasteWithoutFormatting(sender)
    }

    @objc func applyNormalStyle(_ sender: Any?) {
        editorView.applyNormalStyle(sender)
    }

    @objc func toggleVoiceTranscription(_ sender: Any?) {
        voiceTranscriber.toggleRecording()
    }

    @objc func exportMarkdown(_ sender: Any?) {
        export(content: MarkdownExporter.markdown(from: editorView.currentDocument()), fileExtension: "md")
    }

    @objc func exportText(_ sender: Any?) {
        export(content: editorView.currentDocument().plainText, fileExtension: "txt")
    }

    @objc func exportHTML(_ sender: Any?) {
        export(content: Self.fullHTMLDocument(body: editorView.currentDocument().html, title: noteTitle), fileExtension: "html")
    }

    @objc func showExportMenu(_ sender: NSButton) {
        let menu = NSMenu()
        let markdown = NSMenuItem(title: "Markdown...", action: #selector(exportMarkdown(_:)), keyEquivalent: "")
        markdown.target = self
        menu.addItem(markdown)
        let text = NSMenuItem(title: "Text...", action: #selector(exportText(_:)), keyEquivalent: "")
        text.target = self
        menu.addItem(text)
        let html = NSMenuItem(title: "HTML...", action: #selector(exportHTML(_:)), keyEquivalent: "")
        html.target = self
        menu.addItem(html)
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: sender.bounds.maxY + 2), in: sender)
    }

    @objc private func titleChanged(_ sender: NSTextField) {
        updateTitle(from: sender.stringValue)
        titlePopover?.close()
    }

    private func showTitlePopover(relativeTo sender: NSView) {
        guard titlePopover?.isShown != true else { return }
        let popover = NSPopover()
        popover.behavior = .transient
        popover.contentSize = NSSize(width: 360, height: 78)

        let viewController = NSViewController()
        let container = NSView(frame: NSRect(origin: .zero, size: popover.contentSize))
        let nameLabel = NSTextField(labelWithString: "Name:")

        nameLabel.font = NSFont.systemFont(ofSize: 13, weight: .semibold)
        nameLabel.textColor = .secondaryLabelColor
        nameLabel.alignment = .right
        nameLabel.translatesAutoresizingMaskIntoConstraints = false

        titleField.stringValue = noteTitle
        titleField.font = NSFont.systemFont(ofSize: 15)
        titleField.target = self
        titleField.action = #selector(titleChanged(_:))
        titleField.delegate = self
        titleField.translatesAutoresizingMaskIntoConstraints = false

        container.addSubview(nameLabel)
        container.addSubview(titleField)
        NSLayoutConstraint.activate([
            nameLabel.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 18),
            nameLabel.widthAnchor.constraint(equalToConstant: 58),
            nameLabel.centerYAnchor.constraint(equalTo: titleField.centerYAnchor),

            titleField.leadingAnchor.constraint(equalTo: nameLabel.trailingAnchor, constant: 10),
            titleField.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -18),
            titleField.topAnchor.constraint(equalTo: container.topAnchor, constant: 22),
            titleField.heightAnchor.constraint(equalToConstant: 28)
        ])

        viewController.view = container
        popover.contentViewController = viewController
        titlePopover = popover
        popover.show(relativeTo: sender.bounds, of: sender, preferredEdge: .maxY)

        DispatchQueue.main.async { [weak self, weak popover] in
            guard let self, popover?.isShown == true else { return }
            self.titleField.selectText(nil)
        }
    }

    func controlTextDidEndEditing(_ notification: Notification) {
        guard notification.object as? NSTextField === titleField else { return }
        updateTitle(from: titleField.stringValue)
    }

    private func updateTitle(from rawTitle: String) {
        let trimmed = rawTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed != noteTitle else { return }
        noteTitle = trimmed.isEmpty ? storage.randomNoteTitle() : trimmed
        if editorView.currentDocument().isBlank == false {
            noteURL = (try? storage.renameNote(at: noteURL, id: noteID, title: noteTitle)) ?? noteURL
        } else {
            noteURL = storage.createNoteURL(id: noteID, title: noteTitle)
        }
        updateTitleButton()
        window?.title = noteTitle
        saveNow()
        onChange()
    }

    private func setupContent() {
        guard let window else { return }
        let container = NSStackView()
        container.orientation = .vertical
        container.spacing = 0
        container.distribution = .fill
        container.wantsLayer = true
        container.layer?.backgroundColor = DenoteWindowPalette.background.cgColor

        editorView.translatesAutoresizingMaskIntoConstraints = false
        editorView.onDocumentChanged = { [weak self] in self?.scheduleAutosave() }

        container.addArrangedSubview(editorView)
        window.contentView = container
    }

    private func setupVoiceTranscription() {
        voiceTranscriber.onTranscript = { [weak self] text in
            guard let self else { return }
            self.editorView.insertText(text)
            self.scheduleAutosave()
        }
        voiceTranscriber.onStateChanged = { [weak self] state in
            self?.updateMicButton(for: state)
        }
    }

    private func setupToolbar() {
        let toolbar = NSToolbar(identifier: "NoteToolbar")
        toolbar.delegate = self
        toolbar.displayMode = .iconOnly
        toolbar.sizeMode = .small
        toolbar.allowsUserCustomization = false
        window?.toolbar = toolbar
    }

    private func configureTitleControls() {
        titleLabel.font = NSFont.systemFont(ofSize: 13, weight: .medium)
        titleLabel.textColor = DenoteWindowPalette.primaryText
        titleLabel.alignment = .center
        titleLabel.lineBreakMode = .byTruncatingTail
        titleLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        titleLabel.toolTip = "Drag to move the window. Right-click to rename."
        titleLabel.setAccessibilityHelp("Activate to rename this note")
        titleLabel.onRename = { [weak self] in
            guard let self else { return }
            self.showTitlePopover(relativeTo: self.titleLabel)
        }

        titleMicrophoneButton.isBordered = false
        titleMicrophoneButton.bezelStyle = .inline
        titleMicrophoneButton.imagePosition = .imageOnly
        titleMicrophoneButton.controlSize = .small
        titleMicrophoneButton.target = self
        titleMicrophoneButton.action = #selector(toggleVoiceTranscription(_:))
        titleMicrophoneButton.setAccessibilityLabel("Voice Transcription")
        titleMicrophoneButton.configureMacAppearance()
        updateMicButton()
        updateTitleButton()
    }

    func displayNote(at url: URL) {
        guard url.standardizedFileURL != noteURL.standardizedFileURL else {
            showAndActivate()
            return
        }
        autosaveTimer?.invalidate()
        saveNow()

        noteID = UUID().uuidString
        noteURL = url
        noteTitle = NoteStorage.noteTitle(from: url)
        updateTitleButton()
        window?.title = noteTitle
        loadContent()
        onChange()
        showAndActivate()
    }

    func createNewNote() {
        autosaveTimer?.invalidate()
        saveNow()

        noteID = UUID().uuidString
        noteTitle = storage.randomNoteTitle()
        noteURL = storage.createNoteURL(id: noteID, title: noteTitle)
        updateTitleButton()
        window?.title = noteTitle
        editorView.load(document: EditorDocument())
        onChange()
        showAndActivate()
    }

    func archiveCurrentNote() throws {
        autosaveTimer?.invalidate()
        saveNow()
        try storage.archiveNote(at: noteURL)

        noteID = UUID().uuidString
        noteTitle = storage.randomNoteTitle()
        noteURL = storage.createNoteURL(id: noteID, title: noteTitle)
        updateTitleButton()
        window?.title = noteTitle
        editorView.load(document: EditorDocument())
        onChange()
        hideWindow()
    }

    func toggleVisibility() {
        guard let window else { return }
        if window.isVisible, NSApp.isActive, window.isKeyWindow {
            hideWindow()
        } else {
            showAndActivate()
        }
    }

    func showAndActivate() {
        guard let window else { return }
        if window.isMiniaturized {
            window.deminiaturize(nil)
        }
        window.orderFrontRegardless()
        showWindow(nil)
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
        DispatchQueue.main.async { [weak window] in
            guard let window else { return }
            window.orderFrontRegardless()
            window.makeKeyAndOrderFront(nil)
        }
    }

    func hideWindow() {
        saveNow()
        window?.orderOut(nil)
    }

    func saveCurrentNote() {
        autosaveTimer?.invalidate()
        saveNow()
    }

    private func loadContent() {
        if let document = storage.loadDocument(from: noteURL) {
            editorView.load(document: document)
            return
        }

        let markdown = storage.loadMarkdown(from: noteURL)
        if noteTitle == "Untitled Note", let firstLine = markdown.components(separatedBy: .newlines).first(where: { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }) {
            noteTitle = String(firstLine.trimmingCharacters(in: CharacterSet(charactersIn: "#* -\t")))
            noteURL = (try? storage.renameNote(at: noteURL, id: noteID, title: noteTitle)) ?? noteURL
            updateTitleButton()
            window?.title = noteTitle
        }
        editorView.load(document: EditorDocument(html: Self.html(fromMarkdown: markdown), plainText: markdown))
    }

    private func scheduleAutosave() {
        autosaveTimer?.invalidate()
        autosaveTimer = Timer.scheduledTimer(withTimeInterval: 0.6, repeats: false) { [weak self] _ in
            Task { @MainActor in
                self?.saveNow()
            }
        }
    }

    private func saveNow() {
        let document = editorView.currentDocument()
        try? storage.save(document: document, to: noteURL)
        onChange()
    }

    private func setPreset(_ newPreset: SizePreset) {
        preset = newPreset
        guard let window else { return }
        editorView.captureViewportAnchor()
        var frame = window.frame
        frame.origin.y += frame.height - newPreset.size.height
        frame.size = newPreset.size
        window.setFrame(frame, display: true, animate: true)
        restoreViewportAnchorAfterResize()
        updateSizeButton()
        onChange()
    }

    func windowWillStartLiveResize(_ notification: Notification) {
        editorView.captureViewportAnchor()
    }

    func windowDidResize(_ notification: Notification) {
        editorView.restoreViewportAnchor()
    }

    func windowDidMove(_ notification: Notification) {}

    func windowDidEndLiveResize(_ notification: Notification) {
        restoreViewportAnchorAfterResize()
        onChange()
    }

    private func restoreViewportAnchorAfterResize() {
        editorView.restoreViewportAnchor()
        DispatchQueue.main.async { [weak self] in
            self?.editorView.restoreViewportAnchor()
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { [weak self] in
            self?.editorView.restoreViewportAnchor()
        }
    }

    private func applyPinnedState() {
        window?.level = isPinned ? .floating : .normal
        updatePinButton()
    }

    private func updatePinButton() {
        guard let pinButton else { return }
        let label = isPinned ? "Always Hover On" : "Always Hover Off"
        pinButton.state = isPinned ? .on : .off
        pinButton.image = Self.toolbarImage(
            isPinned ? "pin.fill" : "pin",
            accessibilityDescription: label
        )
        pinButton.contentTintColor = isPinned ? .controlAccentColor : .secondaryLabelColor
        pinButton.toolTip = label
    }

    private func updateSizeButton() {
        guard let sizeButton else { return }
        let label = "Window Size: \(preset.label)"
        sizeButton.image = Self.toolbarImage(
            preset.symbolName,
            accessibilityDescription: label
        )
        sizeButton.toolTip = label
    }

    private func updateMicButton(for state: VoiceTranscriber.State = .idle) {
        let label: String
        let symbol: String
        let tint: NSColor
        let isEnabled: Bool

        switch state {
        case .idle:
            label = "Start Transcription"
            symbol = "mic"
            tint = .secondaryLabelColor
            isEnabled = true
        case .recording:
            label = "Stop Recording"
            symbol = "stop.circle.fill"
            tint = .systemRed
            isEnabled = true
        case .transcribing:
            label = "Transcribing..."
            symbol = "waveform"
            tint = .controlAccentColor
            isEnabled = false
        case .failed(let message):
            label = "Transcription Failed: \(message)"
            symbol = "exclamationmark.triangle"
            tint = .systemOrange
            isEnabled = true
        }

        titleMicrophoneButton.image = Self.toolbarImage(
            symbol,
            accessibilityDescription: label
        )
        titleMicrophoneButton.contentTintColor = tint
        titleMicrophoneButton.toolTip = label
        titleMicrophoneButton.isEnabled = isEnabled
    }

    private func updateTitleButton() {
        titleLabel.stringValue = noteTitle
        titleLabel.setAccessibilityLabel(noteTitle)
        titleField.stringValue = noteTitle
    }

    private func export(content: String, fileExtension: String) {
        saveNow()
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "\(Self.safeFileName(noteTitle)).\(fileExtension)"
        panel.canCreateDirectories = true
        panel.beginSheetModal(for: window!) { response in
            guard response == .OK, let url = panel.url else { return }
            try? content.write(to: url, atomically: true, encoding: .utf8)
        }
    }

    private static func safeFileName(_ value: String) -> String {
        NoteStorage.safeFileName(value)
    }

    private static func toolbarImage(
        _ symbolName: String,
        accessibilityDescription: String
    ) -> NSImage {
        let image = NSImage(
            systemSymbolName: symbolName,
            accessibilityDescription: accessibilityDescription
        ) ?? NSImage(
            systemSymbolName: "circle",
            accessibilityDescription: accessibilityDescription
        ) ?? NSImage()
        return image.withSymbolConfiguration(toolbarSymbolConfiguration) ?? image
    }

    private static func fullHTMLDocument(body: String, title: String) -> String {
        """
        <!doctype html>
        <html>
        <head>
          <meta charset="utf-8">
          <title>\(escapeHTML(title))</title>
          <style>
            body { font: 14px -apple-system, BlinkMacSystemFont, "SF Pro Text", sans-serif; line-height: 1.48; }
            table { border-collapse: collapse; }
            td, th { border: 1px solid #c7c7c7; padding: 5px 8px; vertical-align: top; }
          </style>
        </head>
        <body>
        \(body)
        </body>
        </html>
        """
    }

    private static func html(fromMarkdown markdown: String) -> String {
        markdown
            .replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .components(separatedBy: .newlines)
            .map { line in
                if line.hasPrefix("- ") || line.hasPrefix("* ") {
                    return "<ul><li>\(String(line.dropFirst(2)))</li></ul>"
                }
                return line.isEmpty ? "<p><br></p>" : "<p>\(line)</p>"
            }
            .joined()
    }

    private static func visibleRect(from rect: NSRect, fallbackSize: NSSize) -> NSRect {
        guard let visibleFrame = NSScreen.screens.map(\.visibleFrame).first(where: { $0.intersects(rect) }) else {
            let screenFrame = NSScreen.main?.visibleFrame ?? NSRect(origin: .zero, size: fallbackSize)
            return NSRect(
                x: screenFrame.midX - fallbackSize.width / 2,
                y: screenFrame.midY - fallbackSize.height / 2,
                width: fallbackSize.width,
                height: fallbackSize.height
            )
        }

        var adjusted = rect
        adjusted.size.width = max(
            min(adjusted.width, visibleFrame.width),
            minimumWindowSize.width
        )
        adjusted.size.height = max(
            min(adjusted.height, visibleFrame.height),
            minimumWindowSize.height
        )
        if adjusted.maxX < visibleFrame.minX + 80 { adjusted.origin.x = visibleFrame.minX + 40 }
        if adjusted.minX > visibleFrame.maxX - 80 { adjusted.origin.x = visibleFrame.maxX - adjusted.width - 40 }
        if adjusted.maxY < visibleFrame.minY + 80 { adjusted.origin.y = visibleFrame.minY + 40 }
        if adjusted.minY > visibleFrame.maxY - 80 { adjusted.origin.y = visibleFrame.maxY - adjusted.height - 40 }
        return adjusted
    }

    private static func escapeHTML(_ value: String) -> String {
        value
            .replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;")
    }
}

extension NoteWindowController: NSToolbarDelegate {
    func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        [
            .minimiseToNotch,
            .sizePreset,
            .noteTitle,
            .pin,
            .export,
            .flexibleSpace
        ]
    }

    func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        [
            .minimiseToNotch,
            .sizePreset,
            .flexibleSpace,
            .noteTitle,
            .flexibleSpace,
            .pin,
            .export
        ]
    }

    func toolbar(_ toolbar: NSToolbar, itemForItemIdentifier itemIdentifier: NSToolbarItem.Identifier, willBeInsertedIntoToolbar flag: Bool) -> NSToolbarItem? {
        switch itemIdentifier {
        case .minimiseToNotch:
            return minimiseToNotchItem(id: itemIdentifier)
        case .sizePreset:
            return sizePresetItem(id: itemIdentifier)
        case .noteTitle:
            return titleItem(id: itemIdentifier)
        case .pin:
            return pinItem(id: itemIdentifier)
        case .export:
            return exportItem(id: itemIdentifier)
        default:
            return nil
        }
    }

    private func minimiseToNotchItem(id: NSToolbarItem.Identifier) -> NSToolbarItem {
        let item = NSToolbarItem(itemIdentifier: id)
        item.label = "Minimise to Notch"
        item.paletteLabel = "Minimise to Notch"
        item.toolTip = "Minimise to Notch"
        item.visibilityPriority = .high
        item.isBordered = false

        let image = Self.toolbarImage(
            "minus",
            accessibilityDescription: "Minimise to Notch"
        )
        let button = HoverButton(
            image: image,
            target: self,
            action: #selector(minimiseToNotch(_:))
        )
        styleToolbarButton(button)
        item.view = button
        return item
    }

    private func sizePresetItem(id: NSToolbarItem.Identifier) -> NSToolbarItem {
        let item = NSToolbarItem(itemIdentifier: id)
        item.label = "Size"
        item.paletteLabel = "Toggle Window Size"
        item.visibilityPriority = .high
        item.isBordered = false

        let button = HoverButton(image: NSImage(), target: self, action: #selector(toggleSizePreset(_:)))
        styleToolbarButton(button)

        sizeButton = button
        updateSizeButton()
        item.toolTip = button.toolTip
        item.view = button
        return item
    }

    private func pinItem(id: NSToolbarItem.Identifier) -> NSToolbarItem {
        let item = NSToolbarItem(itemIdentifier: id)
        item.label = "Always Hover"
        item.paletteLabel = "Always Hover"
        item.visibilityPriority = .standard
        item.isBordered = false

        let button = HoverButton(image: NSImage(), target: self, action: #selector(togglePinned(_:)))
        button.setButtonType(.toggle)
        styleToolbarButton(button)

        pinButton = button
        updatePinButton()
        item.toolTip = button.toolTip
        item.view = button
        return item
    }

    private func titleItem(id: NSToolbarItem.Identifier) -> NSToolbarItem {
        let item = NSToolbarItem(itemIdentifier: id)
        item.label = "Note Title"
        item.paletteLabel = "Note Title"
        item.visibilityPriority = .high
        item.isBordered = false

        configureTitleControls()
        let container = NSView(frame: NSRect(x: 0, y: 0, width: 150, height: 24))
        container.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        titleLabel.translatesAutoresizingMaskIntoConstraints = false
        titleMicrophoneButton.translatesAutoresizingMaskIntoConstraints = false
        if titleLabel.superview !== container {
            titleLabel.removeFromSuperview()
            container.addSubview(titleLabel)
        }
        if titleMicrophoneButton.superview !== container {
            titleMicrophoneButton.removeFromSuperview()
            container.addSubview(titleMicrophoneButton)
        }
        let preferredWidth = container.widthAnchor.constraint(equalToConstant: 150)
        preferredWidth.priority = .defaultHigh
        NSLayoutConstraint.activate([
            preferredWidth,
            container.widthAnchor.constraint(greaterThanOrEqualToConstant: 76),
            container.widthAnchor.constraint(lessThanOrEqualToConstant: 150),
            container.heightAnchor.constraint(equalToConstant: 24),
            titleLabel.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 6),
            titleLabel.centerYAnchor.constraint(equalTo: container.centerYAnchor),
            titleMicrophoneButton.leadingAnchor.constraint(equalTo: titleLabel.trailingAnchor, constant: 2),
            titleMicrophoneButton.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            titleMicrophoneButton.centerYAnchor.constraint(equalTo: container.centerYAnchor),
            titleMicrophoneButton.widthAnchor.constraint(equalToConstant: 28),
            titleMicrophoneButton.heightAnchor.constraint(equalToConstant: 24)
        ])

        item.view = container
        return item
    }

    private func exportItem(id: NSToolbarItem.Identifier) -> NSToolbarItem {
        let item = NSToolbarItem(itemIdentifier: id)
        item.label = "Export"
        item.paletteLabel = "Export"
        item.toolTip = "Export"
        item.isBordered = false

        let button = HoverButton(
            image: Self.toolbarImage(
                "square.and.arrow.up",
                accessibilityDescription: "Export"
            ),
            target: self,
            action: #selector(showExportMenu(_:))
        )
        styleToolbarButton(button)

        let container = NSView(frame: NSRect(x: 0, y: 0, width: 46, height: 24))
        container.translatesAutoresizingMaskIntoConstraints = false
        button.removeFromSuperview()
        container.addSubview(button)
        NSLayoutConstraint.activate([
            container.widthAnchor.constraint(equalToConstant: 46),
            container.heightAnchor.constraint(equalToConstant: 24),
            button.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            button.centerYAnchor.constraint(equalTo: container.centerYAnchor)
        ])

        item.view = container
        item.visibilityPriority = .low
        return item
    }

    private func styleToolbarButton(_ button: HoverButton) {
        button.contentTintColor = DenoteWindowPalette.secondaryText
        button.configureMacAppearance()
        button.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            button.widthAnchor.constraint(equalToConstant: 28),
            button.heightAnchor.constraint(equalToConstant: 24)
        ])
    }
}

private extension NSToolbarItem.Identifier {
    static let minimiseToNotch = NSToolbarItem.Identifier("minimiseToNotch")
    static let sizePreset = NSToolbarItem.Identifier("sizePreset")
    static let noteTitle = NSToolbarItem.Identifier("noteTitle")
    static let pin = NSToolbarItem.Identifier("pin")
    static let export = NSToolbarItem.Identifier("export")
}

private enum DenoteWindowPalette {
    static let background = NSColor(
        calibratedRed: 0.975,
        green: 0.975,
        blue: 0.98,
        alpha: 1
    )
    static let primaryText = NSColor(
        calibratedRed: 0.12,
        green: 0.12,
        blue: 0.14,
        alpha: 1
    )
    static let secondaryText = NSColor(
        calibratedRed: 0.38,
        green: 0.38,
        blue: 0.42,
        alpha: 1
    )
}

@MainActor
private final class HoverButton: NSButton {
    private var trackingAreaReference: NSTrackingArea?
    private var isPointerInside = false

    override var intrinsicContentSize: NSSize {
        NSSize(width: 28, height: 24)
    }

    func configureMacAppearance() {
        isBordered = false
        bezelStyle = .inline
        imagePosition = .imageOnly
        imageScaling = .scaleProportionallyDown
        controlSize = .small
        focusRingType = .none
        wantsLayer = true
        layer?.cornerRadius = 6
        layer?.cornerCurve = .continuous
        layer?.backgroundColor = NSColor.clear.cgColor
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingAreaReference {
            removeTrackingArea(trackingAreaReference)
        }
        let tracking = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .activeInActiveApp, .inVisibleRect],
            owner: self
        )
        addTrackingArea(tracking)
        trackingAreaReference = tracking
    }

    override func mouseEntered(with event: NSEvent) {
        guard isEnabled else { return }
        isPointerInside = true
        applyUnderlay(alpha: 0.13)
    }

    override func mouseExited(with event: NSEvent) {
        isPointerInside = false
        applyUnderlay(alpha: 0)
    }

    override func mouseDown(with event: NSEvent) {
        guard isEnabled else {
            super.mouseDown(with: event)
            return
        }
        applyUnderlay(alpha: 0.22)
        super.mouseDown(with: event)
        applyUnderlay(alpha: isPointerInside ? 0.13 : 0)
    }

    private func applyUnderlay(alpha: CGFloat) {
        layer?.backgroundColor = alpha == 0
            ? NSColor.clear.cgColor
            : NSColor.systemGray.withAlphaComponent(alpha).cgColor
    }
}

@MainActor
private final class NoteWindow: NSWindow {
    var onMiniaturize: (() -> Bool)?

    override func sendEvent(_ event: NSEvent) {
        if event.type == .rightMouseDown ||
            (event.type == .leftMouseDown && event.modifierFlags.contains(.control)),
           let title = titleBarControl(at: event.locationInWindow) as? NoteTitleLabel {
            title.onRename?()
            return
        }
        if event.type == .leftMouseDown, event.clickCount == 2,
           event.locationInWindow.y >= contentLayoutRect.maxY,
           titleBarControl(at: event.locationInWindow) == nil {
            performZoom(nil)
            return
        }
        super.sendEvent(event)
    }

    private func titleBarControl(at point: NSPoint) -> NSControl? {
        guard point.y >= contentLayoutRect.maxY, let frameView = contentView?.superview else {
            return nil
        }

        var view = frameView.hitTest(frameView.superview?.convert(point, from: nil) ?? point)
        while let hit = view, hit !== frameView {
            if let control = hit as? NSControl { return control }
            view = hit.superview
        }
        return nil
    }

    override func miniaturize(_ sender: Any?) {
        if onMiniaturize?() == true { return }
        super.miniaturize(sender)
    }
}

private final class NoteTitleLabel: NSTextField {
    var onRename: (() -> Void)?

    init() {
        super.init(frame: .zero)
        isEditable = false
        isSelectable = false
        isBordered = false
        isBezeled = false
        drawsBackground = false
        setAccessibilityRole(.button)
    }

    required init?(coder: NSCoder) {
        nil
    }

    override var mouseDownCanMoveWindow: Bool { false }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func mouseDown(with event: NSEvent) {
        window?.performDrag(with: event)
    }

    override func accessibilityPerformPress() -> Bool {
        guard let onRename else { return false }
        onRename()
        return true
    }
}
