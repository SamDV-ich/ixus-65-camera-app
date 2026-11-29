# IXUS Camera

A native macOS application for Canon Digital IXUS 65 / PowerShot SD630 with CHDK. Version 0.6.1 provides configurable capture destinations and JPEG/RAW/DNG saving, local PNG/TIFF conversion, adjustable Live View, shooting controls, battery information and camera backlight management.

## Repository layout

This directory is the standalone application repository:

```text
ixus-capture/
  Sources/        # SwiftUI application and camera service
  Resources/      # Lua adapter, USB patch and third-party licenses
  Tests/          # simulated and hardware integration tests
  scripts/        # build and verification scripts
  docs/           # application documentation
  LICENSE
  README.md
  .gitignore
```

Generated applications, installed dependencies, film workflow research, photographs and archives live outside this repository.

## Build

Run from this directory:

```bash
./scripts/test.sh
./scripts/build.sh
./scripts/verify.sh
```

Default output: `../builds/ixus-capture/IXUS Camera.app`. The application bundles CHDKPTP, Lua and USB libraries; end users do not install these separately. Developer dependencies live in the workspace's external `tools` directory or can be specified through environment variables. See [Build instructions](docs/BUILD.md).

[Requirements](docs/REQUIREMENTS.md) · [User guide](docs/APP-GUIDE.md) · [Validation and limitations](docs/STATUS.md)

The connection button releases the camera session when connected. After a manual disconnect, automatic search stays paused until Connect is pressed; unexpected connection losses still trigger automatic recovery. The application menu opens the event journal in a separate window. The saved-photos button is always visible at the right edge below the preview, on the same row as the Live View status and opens the configured save folder, including before the first shot. Save destinations are selected in Settings.

The bundled `cameractl` command can read status, apply profiles, set supported shooting values, and capture through the running app. See [cameractl for Terminal, scripts, and AI](docs/CAMERACTL.md).

The Profiles tab in Settings saves, applies, updates, and deletes named sets of shooting, saving, and preview settings. The main window names a profile when the confirmed settings match it. The two startup switches are independent. When both are on, the last settings take priority, with the last applied profile used if no recent settings exist. Recent shooting settings can also be restored after a reconnect. Reset clears the startup switches and recent settings, restores the app defaults and supported Auto mode settings, and leaves saved profiles and photographs in place. If the camera is offline, requested shooting changes wait for a connection. Canon menu items without a supported readback and control are outside profile restoration.

Saving settings independently select JPEG, CHDK RAW or DNG, and local PNG/TIFF outputs for Mac, with separate camera retention rules. Destinations, naming and date folders are described in [Saving photographs](docs/SAVING.md). Selective download and retention are simulator-tested; no new physical camera or deletion test was performed for these routes.

## License

Original IXUS Camera code is licensed under the GNU General Public License, version 2 or, at your option, any later version (`GPL-2.0-or-later`). See [LICENSE](LICENSE). The software is provided without warranty.

CHDKPTP and its modifications retain GPL-2.0-or-later. Lua and the USB libraries retain their respective licenses and notices. USB license files are in Resources; the build copies CHDKPTP and Lua notices from their dependency sources.
