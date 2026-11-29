# Control the camera from Terminal with cameractl

`cameractl` comes with the macOS application. Open IXUS Camera before using camera commands. Help works with the app closed.

```sh
camera_cli="$HOME/chdk-work/IXUS Camera.app/Contents/MacOS/cameractl"
"$camera_cli" -h
"$camera_cli" status
```

If the app is somewhere else, change the path to the app above. To use the short command from any directory, put a link in a directory on your `PATH`. For example, if you use `~/.local/bin`:

```sh
mkdir -p "$HOME/.local/bin"
ln -s "$camera_cli" "$HOME/.local/bin/cameractl"
export PATH="$HOME/.local/bin:$PATH"
cameractl --help
```

The export affects the current Terminal session. Add it to your shell startup file if you want it in new sessions. If you move or rename the app, update the link to its new location. The command names and response protocol are independent of the app's display name.

## Common tasks

```sh
cameractl status --json
cameractl connect
cameractl profile list
cameractl profile apply "Film negatives"
cameractl set mode P
cameractl set iso 80
cameractl preview --output /tmp/film-preview.jpg --quality full
cameractl capture
cameractl disconnect
```

- `status` reads the app's current state over its local socket. The `camera` object is present when connected. It reports mode, whether the camera is in shooting mode (`record`), battery, confirmed shooting settings and available values, focus distance and lock, JPEG readback, Live View capabilities and the enforced backlight policy. The top-level `settings` contain app preferences.
- `connect` attaches the camera through the app. `disconnect` releases the session and pauses automatic camera search until you connect again.
- `record` enters shooting mode, including when Live View is disabled.
- `preview` reads one fresh Live View frame over the app's current USB session and writes a JPEG with no shutter release. Enable Live View with `settings set live-view on` or open the Canon controls. Supply an absolute output path in an existing directory. On success the command atomically replaces any previous file at that path.
- `capture` takes one photo and waits for the app's save operation. It uses the existing format, location, and card retention settings. The result contains `files` with absolute paths saved on the Mac, or an empty list for camera-only saving. If a retention check is incomplete, the result includes a `warning` and `cardRetentionConfirmed: false`. Keep this result and inspect the camera card before any retry.
- `-h` and `--help` print help without contacting the app. Commands already return JSON, so `--json` is optional.

## Shooting and focus

Use `camera.modeOptions` and `camera.controlOptions` in `status` to discover which values are available. Refresh status after changing mode.

| Command | Values |
| --- | --- |
| `set mode` | Canon/CHDK mode name or ID from `modeOptions` |
| `set iso` | `0` Auto, `1` High Auto, or ISO number |
| `set wb` | `0` Auto, `1` daylight, `2` cloudy, `3` tungsten, `4` fluorescent, `5` fluorescent H, `7` custom |
| `set ev` | 96 units per EV, so `-32` is −⅓ EV and `96` is +1 EV |
| `set metering` | `0` evaluative, `1` spot, `2` center-weighted |
| `set zoom` | Camera step starting at `0` |
| `set flash` | `0` Auto, `1` on, `2` off |
| `set focusrange` | `0` normal, `1` macro, `3` infinity |
| `set focuslock` | `on` or `off` (`1` or `0`) when supported. Turning it on focuses first if needed |
| `set focus` | Requested manual distance in mm, 100–10000. Read the approximate camera distance in `status.camera.focusMillimeters` |
| `autofocus` | Focuses without taking a photo. Success reports `focused`, `locked`, and `distanceMm`. An unsuccessful autofocus returns `focus_not_confirmed` |

## Canon menu

Use the Canon screen for camera-dependent options such as self-timer, drive mode, color effects, and custom white balance. Just as in the app, the available items depend on the current mode. For example:

```sh
cameractl menu open
cameractl menu key func
cameractl preview --output /tmp/canon-menu.jpg --quality full
cameractl menu key down
cameractl preview --output /tmp/canon-menu.jpg --quality full
cameractl menu close
```

`menu open` enables the Canon screen and opens the same controls in the app. It does not change the saved Live View preference. Buttons are `menu`, `func`, `up`, `down`, `left`, `right`, `disp`, `zoom-in`, `zoom-out`, and `set`. Add `--half` for the app's half-press button combination. No full shutter press is sent by menu commands. Read the resulting menu with `preview`. When `cameraMenuIncluded` is true, the JPEG contains the freshly read Canon overlay. Close the controls before sending direct shooting settings or `capture`.

## App settings and profiles

`settings show` reads the values below. Use `settings set <key> <value>` to change them. They persist in the app. Live View and backlight preferences can also be saved while disconnected. Check `status.liveView` and `status.camera.backlightOffEnforced` for the actual stream and backlight policy.

| Key | Values |
| --- | --- |
| `live-view`, `backlight-off` | `on`, `off` |
| `preview-quality`, `preview-fps`, `preview-size` | `light\|full`, `0\|5\|10\|15` (0 is uncapped), `fit\|native` |
| `destination` | `camera_and_mac`, `camera`, `mac` |
| `folder` | Absolute directory path. Quote paths containing spaces |
| `sensor` | `none`, `raw`, `dng` |
| `mac-formats` | Comma-separated: `jpeg`, `png`, `tiff`, and the selected sensor format |
| `card-retention` | `all`, `selected`. Destination `mac` overrides retention and keeps no files on the card after verified saving |
| `card-formats` | Comma-separated: `jpeg` and the selected sensor format. Used with `card-retention selected` |
| `jpeg-quality` | `camera`, `superfine`, `fine`, `normal`. Applied on the next shot. `set quality` is a shortcut |
| `jpeg-size` | `camera`, `l`, `m1`, `m2`, `s`, `w`. Applied on the next shot. `set resolution` is a shortcut |
| `naming` | `datetime`, `original`, `custom` |
| `template` | Custom filename template. Tokens: `{date}`, `{time}`, `{counter}`, `{original}` |
| `counter` | Next positive file number, below 1,000,000,000 |
| `grouping` | `none`, `day`, `month` |
| `use-last-profile`, `restore-latest` | `on`, `off` |

For example, configure DNG on the Mac with `settings set sensor dng` and then `settings set mac-formats dng`. Review `status.saveDestination`, `status.macFormats` and `status.cardFormats` for the effective outputs before capture. The app can delete files from the current shot according to those settings. Capture rejects a saving configuration with no required output.

- `profile list` returns names and IDs. `profile show <name|id>` returns the saved settings and shooting values.
- `profile save <name>` creates a profile from current settings. `profile update <name|id>` replaces a profile's settings and keeps its name. Both require a connected camera in shooting mode.
- `profile apply <name|id>` restores the settings. If it returns `pendingCamera: true`, the shooting settings still need to be applied when the camera connects. `profile delete <name|id>` removes the saved profile.
- `settings reset` uses the app's Restore Defaults action. It keeps saved profiles and the filename counter. If the camera is disconnected, the camera defaults are queued.

## Contract for AI tools and scripts

Call the executable directly with an argument list. Read stdout and the exit code. No model is needed to execute or parse a prepared script. Use one modifying command at a time and keep status reads limited to the decisions that need them.

- Responses are single-line JSON with `protocolVersion: 1` and `ok`. Successful commands include `result`. Failures include an `error` with a stable `code` and a human-readable `message`. Branch on code and fields since messages may be localized.
- Exit code **0** indicates success, **1** a rejected or failed app operation, **2** invalid command usage, and **3** an unavailable app, transport failure, or incompatible response.
- Check `connection`, `busy`, `cameraMenuOpen`, and the requested capabilities before modifying the camera. `status`, `settings show`, `profile list`, and `profile show` can be read during another operation. For `busy`, let the current operation finish before sending another one. For `menu_open`, finish using the Canon controls and close them.
- Use `profile list` to resolve an ID when a name is unknown. After `profile apply`, check `pendingCamera` before relying on shooting settings. `profile_incomplete` means only some settings were accepted. Read status for the actual values.
- Only send `capture` when a shot is requested. A transport error or `capture_uncertain` can mean the shutter already fired. Inspect the app and output folder or camera card before requesting another shot. Never retry automatically.
- For framing and focus checks, use `preview`. Read or display `result.path` only after `ok: true`. `preview_unavailable` means Live View is inactive or the app could not get a fresh, valid frame. `preview_output_failed` means encoding or writing failed. An older file at the requested path may still exist after a failure.

## Preview quality and result

`--quality full` (default) keeps every decoded column for detail checks. `--quality light` keeps every other column to produce a smaller JPEG for repeated framing checks. Both use the same camera viewport transfer and JPEG compression (0.9). `light` can reduce file size and processing work on the Mac. The app's saved preview settings, shooting settings, and photo saving preferences are unaffected.

Both modes export a square-pixel JPEG at the same 4:3 aspect ratio used in the app. The exporter preserves the decoded width and derives the height from that width, rounded to the nearest pixel. Vertical interpolation restores the display proportions without adding captured detail. For example, a 720×240 viewport exports as 720×540 in `full` and 360×270 in `light`. The response reports the exported JPEG dimensions. `receivedAt` is the Mac's UTC time when the frame arrived, with fractional seconds. Each successful request reads the camera again. A stationary view can still look identical.

Example response (dimensions are illustrative):

```json
{"ok":true,"protocolVersion":1,"result":{"path":"/tmp/film-preview.jpg","width":720,"height":540,"receivedAt":"2026-11-29T12:30:15.123Z","cameraMenuIncluded":false}}
```

Example excerpt from `status` with the camera offline (the `settings` field is omitted here):

```json
{"ok":true,"protocolVersion":1,"result":{"busy":false,"cameraMenuOpen":false,"cardFormats":["jpeg"],"connection":"absent","liveView":false,"macFormats":["jpeg"],"profilePending":false,"saveDestination":"camera_and_mac"}}
```

The socket is local to macOS and restricted to the current user. There is no HTTP server or additional camera connection. Local programs running as your user can send these commands while the application is open.
