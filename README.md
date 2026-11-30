# Paddock

Paddock runs Windows programs and Steam games on a Mac, a bit like CrossOver.
It keeps each setup in its own **bottle** (a separate pretend-Windows install), and it can install Steam into a bottle with one click.

## What you need

- A Mac with macOS 14 or newer (Apple Silicon is what it's been tested on)
- Rosetta 2. If you don't have it, run `softwareupdate --install-rosetta --agree-to-license`
- Xcode or the Xcode Command Line Tools (`xcode-select --install`)

## Build it

```sh
git clone <this repo>
cd Paddock
./scripts/make-app.sh
open build/Paddock.app
```

Drag `build/Paddock.app` into Applications if you want to keep it.
The first time you open it, macOS may block it. If so, right-click it, choose **Open**, then **Open** again.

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
