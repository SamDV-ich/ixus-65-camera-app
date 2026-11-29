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

- `status` reads the app's current state without opening a separate camera session. The `camera` object is present when connected. It reports mode, battery voltage and estimated charge when available, confirmed shooting settings, supported modes and values, and Live View and sensor format capabilities.
- `connect` attaches the camera through the app. `disconnect` releases the session and pauses automatic camera search until you connect again.
- `profile list` returns names and IDs. `profile apply` accepts an exact name or an ID. If the camera is offline, `pendingCamera: true` means the shooting settings are queued for the next connection. Manage profile creation, updates, and deletion in the app's Settings.
- `set` accepts `mode` (name or ID), `iso`, `wb`, `ev`, `metering`, `zoom`, `flash`, `focusrange`, and `focus` (100–10000 mm, approximate). Check `camera.modeOptions` and `camera.controlOptions` before sending values. For `focus`, the capability list reports availability rather than every valid distance. Refresh status after a mode change because available controls can change.
- `preview` reads one fresh Live View frame over the app's current USB session and writes a JPEG with no shutter release. Open the app, connect the camera, and start Live View first. Close the camera menu before requesting a frame. Supply an absolute output path in an existing directory. On success the command atomically replaces any previous file at that path.
- `capture` takes one photo and waits for the app's save operation. It uses the existing format, location, and card retention settings. The result contains `files` with absolute paths saved on the Mac, or an empty list for camera-only saving. If a retention check is incomplete, the result includes a `warning` and `cardRetentionConfirmed: false`. Keep this result and inspect the camera card before any retry.
- `-h` and `--help` print help without contacting the app. Commands already return JSON, so `--json` is optional.

## Contract for AI tools and scripts

Call the executable directly with an argument list. Read stdout and the exit code. No model is needed to execute or parse a prepared script. Use one modifying command at a time and keep status reads limited to the decisions that need them.

- Responses are single-line JSON with `protocolVersion: 1` and `ok`. Successful commands include `result`. Failures include an `error` with a stable `code` and a human-readable `message`. Branch on code and fields since messages may be localized.
- Exit code **0** indicates success, **1** a rejected or failed app operation, **2** invalid command usage, and **3** an unavailable app, transport failure, or incompatible response.
- Check `connection`, `busy`, `cameraMenuOpen`, and the requested capabilities before modifying the camera. `status` and `profile list` can be read during another operation. For `busy`, let the current operation finish before sending another one.
- Use `profile list` to resolve an ID when a name is unknown. After `profile apply`, check `pendingCamera` before relying on shooting settings. `profile_incomplete` means only some settings were accepted. Read status for the actual values.
- Only send `capture` when a shot is requested. A transport error or `capture_uncertain` can mean the shutter already fired. Inspect the app and output folder or camera card before requesting another shot. Never retry automatically.
- For framing and focus checks, use `preview`. Read or display `result.path` only after `ok: true`. `preview_unavailable` means Live View is inactive or the app could not get a fresh, valid frame. `preview_output_failed` means encoding or writing failed. An older file at the requested path may still exist after a failure.

## Preview quality and result

`--quality full` (default) keeps every decoded column for detail checks. `--quality light` keeps every other column to produce a smaller JPEG for repeated framing checks. Both use the same camera viewport transfer and JPEG compression (0.9). `light` can reduce file size and processing work on the Mac. The app's saved preview settings, shooting settings, and photo saving preferences are unaffected.

Both modes export a square-pixel JPEG at the same 4:3 aspect ratio used in the app. The exporter preserves the decoded width and derives the height from that width, rounded to the nearest pixel. Vertical interpolation restores the display proportions without adding captured detail. For example, a 720×240 viewport exports as 720×540 in `full` and 360×270 in `light`. The response reports the exported JPEG dimensions. `receivedAt` is the Mac's UTC time when the frame arrived, with fractional seconds. Each successful request reads the camera again. A stationary view can still look identical.

Example response (dimensions are illustrative):

```json
{"ok":true,"protocolVersion":1,"result":{"path":"/tmp/film-preview.jpg","width":720,"height":540,"receivedAt":"2026-11-29T12:30:15.123Z"}}
```

Example success response from `status` with the camera offline:

```json
{"ok":true,"protocolVersion":1,"result":{"busy":false,"cameraMenuOpen":false,"cardFormats":["jpeg"],"connection":"absent","liveView":false,"macFormats":["jpeg"],"profilePending":false,"saveDestination":"camera_and_mac"}}
```

The socket is local to macOS and restricted to the current user. There is no HTTP server or additional camera connection. Local programs running as your user can send these commands while the application is open.
