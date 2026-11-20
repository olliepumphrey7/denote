import AppKit
import DenoteCore

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private let storage: NoteStorage = {
        if let overridePath = ProcessInfo.processInfo.environment["DENOTE_NOTES_DIRECTORY"],
           overridePath.isEmpty == false {
            let notesURL = URL(fileURLWithPath: overridePath)
            let supportURL = notesURL
                .deletingLastPathComponent()
                .appendingPathComponent("\(notesURL.lastPathComponent)-support")
            return NoteStorage(
                notesDirectory: notesURL,
                appSupportDirectory: supportURL
            )
        }
        return NoteStorage(
            notesDirectory: FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent("Downloads")
                .appendingPathComponent("denote-notes")
        )
    }()
    private let hotKeyManager = GlobalHotKeyManager()
    private var noteController: NoteWindowController?
    private var notchControllers: [NotchController] = []
    private var settingsController: ShortcutSettingsWindowController?
    private var backupController: EncryptedBackupController?

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.mainMenu = makeMainMenu()
        try? storage.prepare()

        let savedState = ProcessInfo.processInfo.environment["DENOTE_NOTES_DIRECTORY"] == nil
            ? storage.readState()
            : AppState()
        let initialState = restoredState(from: savedState) ?? newNoteState(
            preservingWindowStateFrom: savedState.notes.last
        )
        let controller = NoteWindowController(
            storage: storage,
            noteState: initialState,
            onChange: { [weak self] in
                self?.saveState()
                self?.refreshNotches()
            }
        )
        noteController = controller
        rebuildNotchControllers()
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(screenParametersChanged(_:)),
            name: NSApplication.didChangeScreenParametersNotification,
            object: nil
        )

        hotKeyManager.onPressed = { [weak self, weak controller] in
            self?.closeNotchTrays()
            controller?.toggleVisibility()
            self?.refreshNotches()
        }

        saveState()
        let backup = EncryptedBackupController()
        backup.beforeBackup = { [weak self] in
            self?.noteController?.saveCurrentNote()
            self?.saveState()
        }
        backupController = backup
        backup.start()
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }

    func applicationWillTerminate(_ notification: Notification) {
        backupController?.stop()
        noteController?.saveCurrentNote()
        saveState()
        backupController?.finishAfterQuitting()
        notchControllers.forEach { $0.invalidate() }
        NotificationCenter.default.removeObserver(self)
    }

    func application(_ sender: NSApplication, openFile filename: String) -> Bool {
        openNote(at: URL(fileURLWithPath: filename))
    }

    func application(_ application: NSApplication, open urls: [URL]) {
        urls.forEach { _ = openNote(at: $0) }
    }

    @objc func newNote(_ sender: Any?) {
        noteController?.createNewNote()
        saveState()
        closeNotchTrays()
        refreshNotches()
    }

    @objc func showSettings(_ sender: Any?) {
        if settingsController == nil {
            settingsController = ShortcutSettingsWindowController(hotKeyManager: hotKeyManager)
        }
        settingsController?.showSettings()
        refreshNotches()
    }

    @objc func showBackupSettings(_ sender: Any?) {
        backupController?.showSettings()
    }

    @objc func toggleNoteWindow(_ sender: Any?) {
        noteController?.toggleVisibility()
        closeNotchTrays()
        refreshNotches()
    }

    @objc func exportMarkdown(_ sender: Any?) {
        noteController?.exportMarkdown(sender)
    }

    @objc func exportText(_ sender: Any?) {
        noteController?.exportText(sender)
    }

    @objc func exportHTML(_ sender: Any?) {
        noteController?.exportHTML(sender)
    }

    @objc func pasteWithoutFormatting(_ sender: Any?) {
        noteController?.pasteWithoutFormatting(sender)
    }

    @discardableResult
    private func openNote(at url: URL) -> Bool {
        guard url.pathExtension.lowercased() == "json",
              storage.loadDocument(from: url) != nil else {
            return false
        }

        closeNotchTrays()
        noteController?.displayNote(at: url)
        saveState()
        refreshNotches()
        return true
    }

    @objc private func screenParametersChanged(_ notification: Notification) {
        rebuildNotchControllers()
    }

    private func rebuildNotchControllers() {
        notchControllers.forEach { $0.invalidate() }
        notchControllers = NSScreen.screens.map { screen in
            NotchController(
                screen: screen,
                storage: storage,
                activeNoteURL: { [weak self] in
                    self?.noteController?.currentNoteURL ?? initialStateURLFallback()
                },
                activeNoteTitle: { [weak self] in
                    self?.noteController?.currentNoteTitle ?? "Untitled Note"
                },
                noteWindowIsVisible: { [weak self] in
                    self?.noteController?.isNoteWindowVisible ?? false
                },
                shortcutTitle: { [weak self] in
                    guard let self else {
                        return KeyboardShortcut.defaultShortcut.displayName
                    }
                    let suffix = self.hotKeyManager.isRegistered ? "" : " (unavailable)"
                    return self.hotKeyManager.shortcut.displayName + suffix
                },
                onToggleWindow: { [weak self] in
                    self?.closeNotchTrays()
                    self?.noteController?.toggleVisibility()
                    self?.refreshNotches()
                },
                onHideWindow: { [weak self] in
                    self?.closeNotchTrays()
                    self?.noteController?.hideWindow()
                    self?.refreshNotches()
                },
                onNewNote: { [weak self] in
                    self?.newNote(nil)
                },
                onOpenNote: { [weak self] url in
                    self?.openNote(at: url)
                },
                onArchiveNote: { [weak self] url in
                    self?.archiveNote(at: url)
                },
                onOpenSettings: { [weak self] in
                    self?.showSettings(nil)
                },
                onOpenBackup: { [weak self] in
                    self?.showBackupSettings(nil)
                }
            )
        }
    }

    private func refreshNotches() {
        notchControllers.forEach { $0.refresh() }
    }

    private func closeNotchTrays() {
        notchControllers.forEach { $0.closeTray() }
    }

    private func archiveNote(at url: URL) {
        closeNotchTrays()
        do {
            if noteController?.currentNoteURL.standardizedFileURL == url.standardizedFileURL {
                try noteController?.archiveCurrentNote()
            } else {
                try storage.archiveNote(at: url)
            }
            saveState()
            refreshNotches()
        } catch {
            let alert = NSAlert(error: error)
            alert.messageText = "The note couldn’t be archived"
            alert.informativeText = error.localizedDescription
            alert.runModal()
        }
    }

    private func restoredState(from appState: AppState) -> NoteState? {
        for storedState in appState.notes.reversed() {
            guard let existingURL = storage.existingURL(for: storedState) ?? storedState.switcherPaths
                .map({ URL(fileURLWithPath: $0) })
                .first(where: { FileManager.default.fileExists(atPath: $0.path) }) else {
                continue
            }

            var state = storedState
            state.path = existingURL.path
            state.title = NoteStorage.noteTitle(from: existingURL)
            if state.title == "Untitled Note" {
                state.title = storage.randomNoteTitle()
            }
            if let renamedURL = try? storage.renameNote(
                at: URL(fileURLWithPath: state.path),
                id: state.id,
                title: state.title
            ) {
                state.path = renamedURL.path
            }
            state.switcherPaths = []
            state.floatingAnchor = nil
            return state
        }
        return nil
    }

    private func newNoteState(preservingWindowStateFrom oldState: NoteState?) -> NoteState {
        let id = UUID().uuidString
        let title = storage.randomNoteTitle()
        let url = storage.createNoteURL(id: id, title: title)
        return NoteState(
            id: id,
            path: url.path,
            title: title,
            frame: oldState?.frame,
            preset: oldState?.preset ?? NoteWindowController.SizePreset.standard.rawValue,
            isPinned: oldState?.isPinned ?? false
        )
    }

    private func saveState() {
        let notes = noteController?.currentState().map { [$0] } ?? []
        try? storage.writeState(AppState(notes: notes, showsHoverIcons: false))
    }

    private func makeMainMenu() -> NSMenu {
        let main = NSMenu()

        let appMenuItem = NSMenuItem()
        let appMenu = NSMenu()
        let settings = NSMenuItem(
            title: "Settings…",
            action: #selector(showSettings(_:)),
            keyEquivalent: ","
        )
        settings.target = self
        appMenu.addItem(settings)
        let backup = NSMenuItem(title: "Encrypted Backup…", action: #selector(showBackupSettings(_:)), keyEquivalent: "")
        backup.target = self
        appMenu.addItem(backup)
        appMenu.addItem(.separator())
        appMenu.addItem(NSMenuItem(
            title: "Quit Denote",
            action: #selector(NSApplication.terminate(_:)),
            keyEquivalent: "q"
        ))
        appMenuItem.submenu = appMenu
        main.addItem(appMenuItem)

        let fileItem = NSMenuItem()
        let file = NSMenu(title: "File")
        let newNote = NSMenuItem(
            title: "New Note",
            action: #selector(newNote(_:)),
            keyEquivalent: "n"
        )
        newNote.target = self
        file.addItem(newNote)
        file.addItem(.separator())
        let exportMarkdown = NSMenuItem(
            title: "Export as Markdown…",
            action: #selector(exportMarkdown(_:)),
            keyEquivalent: "e"
        )
        exportMarkdown.target = self
        file.addItem(exportMarkdown)
        let exportText = NSMenuItem(
            title: "Export as Text…",
            action: #selector(exportText(_:)),
            keyEquivalent: ""
        )
        exportText.target = self
        file.addItem(exportText)
        let exportHTML = NSMenuItem(
            title: "Export as HTML…",
            action: #selector(exportHTML(_:)),
            keyEquivalent: ""
        )
        exportHTML.target = self
        file.addItem(exportHTML)
        fileItem.submenu = file
        main.addItem(fileItem)

        let editItem = NSMenuItem()
        let edit = NSMenu(title: "Edit")
        edit.addItem(NSMenuItem(title: "Undo", action: Selector(("undo:")), keyEquivalent: "z"))
        edit.addItem(NSMenuItem(title: "Redo", action: Selector(("redo:")), keyEquivalent: "Z"))
        edit.addItem(.separator())
        edit.addItem(NSMenuItem(title: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x"))
        edit.addItem(NSMenuItem(title: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c"))
        edit.addItem(NSMenuItem(title: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v"))
        let pasteWithoutFormatting = NSMenuItem(
            title: "Paste Without Formatting",
            action: #selector(pasteWithoutFormatting(_:)),
            keyEquivalent: "V"
        )
        pasteWithoutFormatting.target = self
        edit.addItem(pasteWithoutFormatting)
        editItem.submenu = edit
        main.addItem(editItem)

        let windowItem = NSMenuItem()
        let window = NSMenu(title: "Window")
        let showHide = NSMenuItem(
            title: "Show or Hide Note",
            action: #selector(toggleNoteWindow(_:)),
            keyEquivalent: ""
        )
        showHide.target = self
        window.addItem(showHide)
        window.addItem(NSMenuItem(
            title: "Toggle Window Size",
            action: #selector(NoteWindowController.toggleSizePreset(_:)),
            keyEquivalent: ""
        ))
        window.addItem(NSMenuItem(
            title: "Toggle Always Hover",
            action: #selector(NoteWindowController.togglePinned(_:)),
            keyEquivalent: "p"
        ))
        windowItem.submenu = window
        main.addItem(windowItem)

        return main
    }
}

private func initialStateURLFallback() -> URL {
    FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Documents")
        .appendingPathComponent("Denote")
        .appendingPathComponent("Untitled Note.note.json")
}
