# othermill-native

Clean-room native macOS (arm64) controller for the **Bantam Tools / Othermill Pro**
desktop CNC mill — Swift + SwiftUI + SceneKit. Independent implementation of the
machine's JSON-lines serial protocol; not affiliated with Bantam Tools / OMC2 LLC
(see [NOTICE.md](NOTICE.md)).

**Firmware flashing is intentionally not implemented** (hardware safety) — use the
vendor application for firmware updates.

This was a quick rewrite, as the current latest version of Bantam Tools for Apple Silicon does not work with my old mill. When I emailed, I was advised to use the legacy software which only works via Rosetta 2 (for which support will be ended after Golden Gate 27.0.1).

THIS IS AS OF YET UNTESTED, SO USE AT YOUR OWN RISK!
(I just let Qwen35b take free reign)

## Download

Grab a prebuilt binary from
[Releases](../../releases): `Othermill-<ver>-arm64-macos.zip`
(contains `Othermill.app` + `othermill-cli`).

Unsigned/ad-hoc build — on first launch, right-click → **Open**, or allow it in
*System Settings → Privacy & Security*.

## Build from source

Requirements: macOS 13+ and Swift 5.9+. The app needs full Xcode: recent Command
Line Tools lack the SwiftUI macro plugin, and the build stops with "plugin for
module 'SwiftUIMacros' not found". If Xcode is installed but not selected, run
`export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer` first.

```bash
git clone https://github.com/Zachary-Vowles/othermill-native.git
cd othermill-native
swift build                     # library + CLI + app
swift run OthermillCoreTests    # protocol tests, some against a simulated mill (no hardware needed)
./make-app.sh release           # → Othermill.app
open Othermill.app
```

Targets:

| Target | What |
|---|---|
| `OthermillCore` | protocol library: IOKit USB discovery, serial, mustache command templates, flow control, safety state machine |
| `othermill-cli` | hardware smoke-test CLI |
| `OthermillApp`  | SwiftUI + SceneKit GUI |
| `OthermillCoreTests` | standalone protocol test runner |

## Hardware verification

```bash
swift run othermill-cli list                 # discover (VID 1D50:606D / 0403:+FT230X / 03EB:6124)
swift run othermill-cli status --wait 15     # connect + MachineInit + live sr + interlock state
swift run othermill-cli jog --axis z --delta 1   # single-step jog (homed + cover closed only)
swift run othermill-cli probe                # guided G38.2 Z probe
swift run othermill-cli spindle 8000         # M3 S8000 → M5
```

Protocol details (discovery, handshake, `sr` fields, flow control, e-stop/interlock
semantics) are documented in [`docs/othermill-protocol.md`](docs/othermill-protocol.md)
and summarized in [NOTICE.md](NOTICE.md).

## Safety model

- Motion admitted only when: connected · homed · idle · interlock closed ·
  no e-stop · ESC nominal.
- ARM machines: line-mode streaming (pending-bytes window, 28 planner credits,
  `f:[1,status,len+1]` footer accounting). AVR (original Othermill): 255-byte
  character-counting window with 52-char reserve.
- Cancel = queue flush + `M5` + `G53 G0 Z0` (`PostCancel.nc`); cover-open aborts
  the stream and requires re-init.
- An `OWakeLock`-style keep-awake prevents sleep during jobs.

## Layout

```
Sources/OthermillCore/        protocol library
  Discovery/MachineDiscovery.swift
  Serial/PosixSerialPort.swift
  Protocol/{Mustache,NCTemplates,FlowController,MachineController,MachineState}.swift
  GCode/GCodeParser.swift
  Resources/NC/*.nc           command templates (see NOTICE.md)
  Resources/Settings/*.json   default tools & laminates (see NOTICE.md)
Sources/othermill-cli/        CLI
Sources/OthermillApp/         SwiftUI app + SceneKit toolpath preview + pcb2gcode panel
Tests/OthermillCoreTests/     test runner; add simulated-mill tests in MillScenarios.swift
make-app.sh                   app bundle builder (Info.plist + ad-hoc codesign)
```

Optional: the PCB tab drives a local `pcb2gcode` install (`brew install pcb2gcode`)
to turn Gerber/Excellon files into isolation-routed G-code.

## License

MIT — see [LICENSE](LICENSE). Extracted vendor data files are covered by the
interoperability notice in [NOTICE.md](NOTICE.md).
