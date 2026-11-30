# Paddock

Paddock runs Windows programs and Steam games on a Mac, a bit like CrossOver.
It keeps each setup in its own **bottle** (a separate pretend-Windows install), and it can install Steam into a bottle with one click.

## Install

You need a Mac with Apple Silicon (M1 or newer) on macOS 14 or newer.

1. Open **Terminal**: press ⌘ Space, type `Terminal`, and press Return.
2. Copy this whole line, paste it into Terminal, and press Return:

   ```sh
   /bin/bash -c "$(curl -fsSL https://raw.githubusercontent.com/juliangodfreybird-rgb/Paddock/main/install.sh)"
   ```

3. If it asks for a password, type your Mac login password and press Return. Nothing shows on screen while you type, and that's normal.

The script installs everything Paddock needs (Homebrew and Rosetta 2), puts Paddock in Applications, and opens it. Wine, the graphics layer and Steam download inside the app when you click **Set up for Steam**.

To **update** Paddock, run the same line again.

If you already use Homebrew, you can run `brew install --cask juliangodfreybird-rgb/paddock/paddock` instead. To uninstall, run `brew uninstall --cask paddock`. Adding `--zap` also deletes all your bottles and games.

### Building from source instead

You need Xcode or the Command Line Tools (`xcode-select --install`), then run:

```sh
git clone https://github.com/juliangodfreybird-rgb/Paddock.git
cd Paddock
./scripts/make-app.sh
open build/Paddock.app
```

## Playing Steam games

1. Open Paddock and click **Set up for Steam**. It downloads Wine and the DXMT graphics layer, creates a bottle called "Steam", and installs Steam into it. The first time takes a few minutes.
2. Log in to Steam and install your games as usual.
3. Your installed games appear in the bottle's **Games** list. Each one has:
   - a **Play** button
   - a note on whether its graphics (DirectX 9/11/12, Vulkan, OpenGL) should work with the bottle's current graphics setting
   - an **Add to Dock** option, which makes a little Mac app that launches the game

If a game doesn't run, try these:

- **Graphics setting:** DXMT is the default and handles most DirectX 10/11 games. DirectX 12 games need **D3DMetal**. You have to copy `D3DMetal.framework` from Apple's Game Porting Toolkit yourself (Apple's licence doesn't allow bundling it), and Paddock tells you where to put it.
- **DLL overrides:** some games need a different version of a Windows file (a DLL) than the one Wine provides. You can add overrides in the bottle's settings, for example `d3dcompiler_47` = `n,b`.
- **Logs:** each launch opens a log window. Check it for errors.

## Other Windows programs

Select a bottle and click **Run Program…** to pick any `.exe`. Programs you run can be pinned to the bottle so they're one click next time.
There are also buttons for Wine Config, Registry Editor, Task Manager, opening the bottle's C: drive, and **Stop All**.

## Command line

The app also builds a `paddock` command:

```sh
swift run paddock --help
swift run paddock bottle --help
swift run paddock steam --help
```

## Where things live

Everything Paddock creates (Wine engines, bottles, downloads, logs) is in `~/Library/Application Support/Paddock`. Delete that folder to start fresh.

## What's in the repo

- `Sources/BottleKit` handles engines, bottles, graphics layers, Steam, and launching programs
- `Sources/PaddockApp` is the Mac app (SwiftUI)
- `Sources/paddock` is the command-line tool
- `shims/` holds the source for two small patches bundled with the app: a Steam browser-helper shim, and a Wine display-driver patch that lets DXMT show its picture. Rebuilding them is optional (see `scripts/` and `shims/winemac-dxmt/README.md`)
- Run `swift test` to run the tests

## Releasing a new version

Keep the Homebrew tap (https://github.com/juliangodfreybird-rgb/homebrew-paddock) cloned next to this folder, then run `scripts/release.sh 1.1`. It builds the app, uploads it as a GitHub release, and updates the tap so that `brew upgrade` picks up the new version.
