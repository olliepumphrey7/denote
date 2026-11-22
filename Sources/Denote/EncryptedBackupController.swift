import AppKit
import Foundation

// The payload is an immutable value, owned by each completed subprocess call.
private struct EncryptedBackupMessage: @unchecked Sendable {
    let text: String
    let warning: String?
}

private actor EncryptedBackupRunner {
    func run(_ action: String) -> EncryptedBackupMessage {
        makeMessage(action)
    }

    private func makeMessage(_ action: String) -> EncryptedBackupMessage {
        guard let script = Bundle.module.url(forResource: "denote-backup", withExtension: "py") else {
            return EncryptedBackupMessage(text: "Backup helper is missing from this build.", warning: nil)
        }
        let process = Process()
        let output = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        process.arguments = [script.path, action]
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        do {
            try process.run()
            let data = output.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            guard let result = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                return EncryptedBackupMessage(text: "Could not read backup status.", warning: nil)
            }
            var message = result["message"] as? String ?? "Backup status unavailable."
            if let last = result["lastSuccess"] as? String {
                message += "\nLast successful backup: \(last)"
            }
            let warning = (result["warning"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let visibleWarning = (warning?.isEmpty == false) ? warning : nil
            if let visibleWarning {
                message += "\n\n" + visibleWarning
            }
            return EncryptedBackupMessage(text: message, warning: visibleWarning)
        } catch {
            return EncryptedBackupMessage(text: "Could not start backup. Check the helper and your GitHub sign-in.", warning: nil)
        }
    }
}

@MainActor
final class EncryptedBackupController: NSWindowController {
    private let runner = EncryptedBackupRunner()
    private var timer: Timer?
    private var busy = false
    private var didWarn = false
    private let status = NSTextField(wrappingLabelWithString: "Checking backup status…")
    private let backUp = NSButton(title: "Back Up Now", target: nil, action: nil)
    private let enabled = NSButton(checkboxWithTitle: "Enable backups (on launch, hourly and on quit)", target: nil, action: nil)
    var beforeBackup: (() -> Void)?
    private var root: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/DenoteBackup")
    }

    init() {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 480, height: 340), styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.title = "Encrypted Backup"
        window.isReleasedWhenClosed = false
        super.init(window: window)
        let title = NSTextField(labelWithString: "Denote notes backup")
        title.font = .systemFont(ofSize: 15, weight: .semibold)
        let detail = NSTextField(wrappingLabelWithString: "Notes are encrypted on this Mac before being sent to your private GitHub repository. Keep the recovery key somewhere separate from this Mac.")
        detail.font = .systemFont(ofSize: 12)
        detail.textColor = .secondaryLabelColor
        status.font = .systemFont(ofSize: 12)
        enabled.font = .systemFont(ofSize: 12)
        enabled.target = self
        enabled.action = #selector(toggleEnabled)
        backUp.target = self
        backUp.action = #selector(backUpNow)
        let key = NSButton(title: "Show Recovery Key File", target: self, action: #selector(showKey))
        let repository = NSButton(title: "Open GitHub", target: self, action: #selector(openRepository))
        let buttons = NSStackView(views: [backUp, repository, key])
        buttons.orientation = .horizontal
        buttons.spacing = 8
        let stack = NSStackView(views: [title, detail, enabled, status, buttons])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 16
        stack.translatesAutoresizingMaskIntoConstraints = false
        let content = NSView()
        window.contentView = content
        content.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 20),
            stack.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -20),
            stack.topAnchor.constraint(equalTo: content.topAnchor, constant: 20),
            stack.bottomAnchor.constraint(lessThanOrEqualTo: content.bottomAnchor, constant: -20)
        ])
        refreshEnabled()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func start() {
        guard ProcessInfo.processInfo.environment["DENOTE_NOTES_DIRECTORY"] == nil else { return }
        timer = Timer.scheduledTimer(withTimeInterval: 3600, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.performBackup() }
        }
        performBackup()
    }

    func stop() { timer?.invalidate(); timer = nil }

    func finishAfterQuitting() {
        guard ProcessInfo.processInfo.environment["DENOTE_NOTES_DIRECTORY"] == nil,
              let script = Bundle.module.url(forResource: "denote-backup", withExtension: "py") else { return }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        process.arguments = [script.path, "snapshot"]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        // The helper's lock prevents overlapping work. It finishes the saved snapshot independently of the UI.
        try? process.run()
    }

    func showSettings() {
        refreshEnabled()
        window?.center()
        showWindow(nil)
        NSApp.activate(ignoringOtherApps: true)
        Task { applyStatus(await runner.run("status"), notify: false) }
    }

    private func refreshEnabled() {
        let file = root.appendingPathComponent("config.json")
        let data = try? Data(contentsOf: file)
        let config = data.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
        enabled.state = (config?["enabled"] as? Bool == true) ? .on : .off
        enabled.isEnabled = config != nil
        backUp.isEnabled = config != nil && !busy
        if config == nil { status.stringValue = "Encrypted backup has not been configured on this Mac." }
    }

    @objc private func toggleEnabled() {
        let file = root.appendingPathComponent("config.json")
        do {
            var config = try JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any] ?? [:]
            config["enabled"] = enabled.state == .on
            try JSONSerialization.data(withJSONObject: config, options: [.prettyPrinted, .sortedKeys]).write(to: file, options: .atomic)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        } catch { status.stringValue = "Could not save the backup setting."; refreshEnabled() }
    }

    @objc private func backUpNow() { performBackup() }

    private func performBackup() {
        guard !busy else { return }
        beforeBackup?()
        busy = true
        backUp.isEnabled = false
        status.stringValue = "Encrypting and checking backup…"
        Task {
            applyStatus(await runner.run("snapshot"), notify: true)
            busy = false
            refreshEnabled()
        }
    }

    private func applyStatus(_ message: EncryptedBackupMessage, notify: Bool) {
        status.stringValue = message.text
        status.textColor = message.warning == nil ? .labelColor : .systemRed
        guard notify, let warning = message.warning, !didWarn else { return }
        didWarn = true
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "Notes have not been backed up recently"
        alert.informativeText = warning
        alert.addButton(withTitle: "Show Backup")
        alert.addButton(withTitle: "Later")
        if alert.runModal() == .alertFirstButtonReturn {
            window?.center()
            showWindow(nil)
            NSApp.activate(ignoringOtherApps: true)
        }
    }

    @objc private func showKey() {
        let key = root.appendingPathComponent("recovery/denote-recovery-key.txt")
        if FileManager.default.fileExists(atPath: key.path) {
            NSWorkspace.shared.activateFileViewerSelecting([key])
        } else {
            let alert = NSAlert()
            alert.messageText = "Recovery key is not on this Mac"
            alert.informativeText = "Use the separate copy you stored safely. Encryption can continue using the public recipient."
            alert.runModal()
        }
    }

    @objc private func openRepository() {
        guard let data = try? Data(contentsOf: root.appendingPathComponent("config.json")),
              let config = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let raw = config["repositoryURL"] as? String,
              let url = URL(string: raw), url.scheme == "https", url.host == "github.com" else { return }
        NSWorkspace.shared.open(url)
    }
}
