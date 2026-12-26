# Denote

Denote is a small native macOS menu-bar notes app for focused working notes: summon one note window from anywhere, keep it pinned or compact while you work, capture ideas with local voice transcription, and export cleanly to Markdown or HTML.

Notes are saved in:

```text
~/Downloads/denote-notes
```

App window state is saved in:

```text
~/Library/Application Support/Denote/state.json
```

## Features

### Work from the notch

- Denote places a compact black island at the top of every connected display.
- Hover over the central notch body to reveal a horizontally scrollable tray of recent-note cards; the side buttons remain independent.
- Click any card to open it in the note window; the tray closes automatically.
- When the current note is open, its card becomes a large minimise control that returns the window to the notch.
- Click the current-note icon on the left side of the notch to show or hide it.
- Click the new-note icon on the right side to create and open a note.
- Right-click the island for Settings, the configured shortcut, and Quit.
- Press `Option-Space` to show or hide the current note from anywhere.
- Drag the note title to move the window. Right-click or Control-click the title to rename it, then press Return to save.
- Change the global shortcut from Denote Settings.
- Work with one note window at a time; selecting or creating a note swaps the document in that window.

### Stay visible

- Pin the note window above other windows with the always-hover toggle.
- Toggle the window between standard and small modes.
- Double-click an empty part of the window toolbar to maximise the window or restore its previous size.
- Restore the active note and window position when Denote relaunches.
- Use the same notch interaction on notchless and external displays through a narrower synthetic top-centre island.

### Capture quickly

- Dictate notes with Cohere Transcribe 2 Large on Apple silicon or Whisper Small.
- Autosave every open note as you work.
- Start with a readable, randomly generated note name.

### Edit without fighting paste

- Rich-text editing backed by ProseMirror.
- Better paste handling than native Notes for tables, merged cells, lists, images, and browser-rendered formatting.
- Formatting shortcuts: `Cmd-B`, `Cmd-I`, `Cmd-1`, `Cmd-2`, `Cmd-3`, and `Cmd-0`.
- Backslash heading triggers: `\ `, `\\ `, and `\\\ ` for heading levels 1-3.

### Export cleanly

- Fast export to Markdown, plain text, or HTML.
- Notes are stored locally as `.note.json` files with document structure, rendered HTML, and plain text fallback.

## Requirements

- macOS 14 or later.
- Xcode command line tools with Swift.
- Node.js and npm.

Install the Xcode command line tools if needed:

```sh
xcode-select --install
```

## Install

Clone the repository, install dependencies, build the editor bundle, build the macOS app, and copy it into `/Applications` or `~/Applications`:

```sh
cd ~/Downloads
git clone https://github.com/olliepumphrey7/denote.git
cd denote
npm install
npm run build:editor
./scripts/install-app.sh
```

Open the installed app:

```sh
open -a "Denote"
```

If macOS warns that the app is from an unidentified developer, open System Settings, go to Privacy & Security, and allow the app to open. This project currently builds a local unsigned app.

## Update

Pull the latest code, rebuild, and reinstall:

```sh
cd ~/Downloads/denote
git pull
npm install
npm run build:editor
./scripts/install-app.sh
```

Quit and reopen Denote after updating.

## Local voice transcription

On Apple silicon, Denote defaults to [Cohere Transcribe 2 Large (8-bit MLX)](https://huggingface.co/mlx-community/cohere-transcribe-2.0-8bit) after you install its local runtime and model. Install [uv](https://docs.astral.sh/uv/getting-started/installation/), then run this from the repository:

```sh
./scripts/install-cohere.sh
```

Setup downloads about 2.6 GB of model weights into the Hugging Face cache and creates a dedicated Python environment under `~/.local/share/denote/transcription`. The app reads the published model from disk. Recordings stay on the Mac. Allow microphone access when prompted, then click the microphone to start recording and click again to insert the transcript. The first clip loads the model, which stays in memory for subsequent clips.

Cohere automatically detects which of its 14 supported languages you are speaking. For other languages, enable **Use Whisper Small** in **Denote Settings**. Denote also uses Whisper Small when the Cohere runtime is absent or Cohere reports a transcription error. Whisper Small may download its own model on first use.

## Development

Build and run from the repository:

```sh
npm install
npm run build:editor
swift build
swift run DenoteChecks
npm run test:editor
./scripts/install-app.sh
open -a "Denote"
```

## Notes Format

Each note is stored as a `.note.json` file in `~/Downloads/denote-notes`. The file contains the editor document model, rendered HTML, and plain text fallback. These files are local and are not synced by the app itself.


## Encrypted GitHub backup

This Mac is configured to encrypt notes before uploading them to the private `olliepumphrey7/denote-notes-backup` repository. The repository contains age-encrypted archives, the public recipient and restore instructions. Plaintext note files and private keys stay outside Git.

Open **Encrypted Backup…** from the notch context menu or Denote menu. **Back Up Now** saves the open note and reports the verified remote result. Automatic backups run on launch, hourly while Denote is open and after a normal quit saves the note. Push and remote verification retry three times when GitHub or the network drops the connection. The checkbox pauses automatic and manual uploads through the helper. Offline or rejected pushes leave the local encrypted snapshot intact and retain the last successful backup time. If that verified backup is more than 24 hours old, Denote shows a warning. No force-push or automatic merge is used.

The configuration, status and helper binaries live in `~/Library/Application Support/DenoteBackup`. The private recovery identity starts in its `recovery/denote-recovery-key.txt` file. Use **Show Recovery Key File** to locate it. Store a copy separately from this Mac and outside GitHub. You can then remove the local private key; future backups need only the public recipient. Keep the recipient unchanged to retain access with that recovery identity.

### Storage and recovery

Each Git commit is a complete snapshot. Small notes and app state are packed in `notes.tar.gz.age` with an encrypted list of required parts. Each file of 64 KiB or more gets a separate age-encrypted tar archive. Its opaque filename contains the SHA-256 of the ciphertext. A small change usually replaces only the main archive. Editing or renaming a large note replaces that part, and deleting a note removes it from the next snapshot. Older commits remain recoverable. GitHub can see part sizes, reuse and timing.

The helper keeps a local fingerprint cache under `.git/denote-parts.json`. Losing it causes a fresh encryption on the next run. Restoring needs neither the cache nor the original Mac.

**Restore from a complete checkout of one commit.** Clone the backup repository separately, check out the desired commit and keep all its part files next to the main archive. Use the current helper even for old snapshots. Decrypting only the main archive manually can miss large notes. From this app source checkout, run

```sh
/usr/bin/python3 Sources/Denote/Resources/denote-backup.py restore \
  --age /path/to/age \
  --archive /path/to/backup-checkout/notes.tar.gz.age \
  --identity /path/to/denote-recovery-key.txt \
  --destination /path/to/new-restore-folder
```

The helper checks each required part and decrypts the snapshot before creating the destination. Inspect the recovered files and quit Denote before replacing live files. A missing or damaged part requires a fresh checkout of the same commit or a different recovery point.

Encryption uses the official age v1.3.2 ARM64 helper on this Mac. Its downloaded release asset was checked against the publisher's SHA-256 digest. A new Mac needs age and a configured private backup checkout; preserve the recovery key before changing or removing the setup.

Run the encryption/restore checks with `/usr/bin/python3 Tests/encrypted-backup.test.py`. They use temporary local repositories and generated test keys.
