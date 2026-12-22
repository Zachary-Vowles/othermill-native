# Othermill Pro — Machine Communication Protocol Specification

**Target:** Clean-room native macOS (arm64) controller for the Bantam Tools / Othermill Pro desktop CNC mill.
**Derived from:** `BantamTools.app` 1.2.3 (`BantamTools-1.2.3`, x86_64 Mach-O, SHA-256 `b598117cb179f38663dba772dc3f6ddde3d046dd7b79c05043d1b47c76fec11c`), cross-referenced with `g2_legacy` (g2core ARM firmware) and `TinyG` (TinyG classic AVR firmware, Bantam forks) and `qextserialport` (Bantam fork) sources.
**Extraction artifacts:** `./extracted/` (app bundle), `./extracted-resources/` (embedded Qt resources incl. all protocol templates).

Evidence classes used below:
- **[BIN]** — observed in the decompiled application binary (Ghidra/REA).
- **[FW]** — observed in firmware source (`g2_legacy` = g2core/ARM, `TinyG` = TinyG classic/AVR).
- **[RES]** — observed in embedded app resources (`:/nc/*.nc` mustache templates, QML, settings JSON).
- **[INFER]** — engineering inference, marked explicitly.

---

## 1. Machine families and firmware types

The app recognizes three machine/firmware combinations (`OMachineInfo::tinyGType`, `___cxx_global_var_init.1` in `OMachineInfo.cpp` [BIN]):

| tinyGType | Machine | MCU / firmware | USB device | Host log label |
|---|---|---|---|---|
| 1 | Original Othermill (V1) | AVR, TinyG classic fork (the app has no firmware image for it) | FTDI FT230X USB-UART | "AVR" |
| 2 | Othermill V2, Othermill Pro, Bantam PCB mill | ARM (ATSAM3X8C [FW `Makefile`]), g2 fork (`v2.bin`, `pro.bin` or `Bantam_esc.bin`) | Composite USB CDC, OpenMoko VID | "ARM" |
| 3 | **Not a running mill**: any type-2 board waiting for a firmware update | SAM-BA bootloader | Atmel native USB CDC | "ARM" |

The mustache templates embedded in the app branch on a `g2` boolean that is set to `type == 2` **only** (`OTinyG::machineInit` [BIN]). Type 1 and type 3 take the `{{^g2}}` (TinyG-classic-style) branch.

The app never connects to type 3: `OOthermill::onMachineDiscovered` returns early, and only the firmware flasher uses it [BIN].

**Telling the ARM mills apart** [BIN `OOthermill`]: they share one USB ID, so the app reads switch inputs 6 and 7 from the `{"ss":null}` reply.

| `ss` 6 | `ss` 7 | Version |
|---|---|---|
| not 1 | 0 | V2 |
| not 1 | not 0 | Pro |
| 1 | not 0 | Bantam |
| 1 | 0 | Bantam (`Bantam_esc`) |

### 1.1 USB VID/PID match table (exact)

From the static initializer `___cxx_global_var_init.1` [BIN] and `OSupportedMachine::matches` [BIN]:

| # | VID | PID | type | Notes |
|---|-----|-----|------|-------|
| 0 | `0x1D50` (OpenMoko, Inc.) | `0x606D` | 2 | "TinyG v2" composite CDC device (control + data interfaces) |
| 1 | `0x0403` (FTDI) | **any (0 = wildcard)** | 1 | FT230X USB-UART; port must also contain the string `/FT230X` in its IORegistry path |
| 2 | `0x03EB` (Atmel) | `0x6124` | 3 | SAM-BA bootloader of the SAM3X; an Arduino Due in the same state looks identical |

Matching rule (`OSupportedMachine::matches` [BIN]):
```
match = (machine.pid == 0 ? machine.vid == port.vid
                          : machine.vid == port.vid && machine.pid == port.pid)
```
A port that matches no entry is ignored entirely (`tinyGType() == 0`).

### 1.2 Port discovery and naming (macOS)

Enumeration is performed by a statically linked **qextserialport** fork (`QextSerialEnumerator`, `QextSerialEnumeratorPrivate::onDeviceDiscoveredOSX` [BIN]; source in `reference-repos/qextserialport`) [FW]:

- Matching dictionary: `IOServiceMatching(kIOSerialBSDServiceValue)` with `kIOSerialBSDTypeKey = kIOSerialBSDAllTypes` (all `IOSerialBSDClient`s), **plus** a second pass for `IOServiceNameMatching("AppleUSBCDC")`.
- Per port:
  - `portName` ← **`kIOCalloutDeviceKey`** → always the **`/dev/cu.*`** device (`/dev/cu.usbmodemXXXX` for CDC, `/dev/cu.usbserial-XXXXXXXX` for FT230X). The `tty.*` device is never used.
  - `physName` ← full IORegistry path (e.g. `IOService:/.../TinyG v2@14100000/IOUSBHostInterface@0/IOSerialBSDClient`).
  - `friendName` ← USB Product Name (e.g. `TinyG v2`).
  - `serialNumber` ← `kUSBSerialNumberString` of the ancestor USB device.
  - `vendorID`/`productID` ← `idVendor`/`idProduct` (`kUSBVendorID`/`kUSBProductID`) walked up the registry.
- Hot-plug: IOKit termination/arm notifications; app-side `OMachineWatcher::onDeviceDiscovered/onDeviceRemoved` [BIN].

**Grouping into machines** (`OMachineInfo::deviceKey/addPort/isComplete` [BIN]):

| type | deviceKey | ports collected | complete when |
|---|---|---|---|
| 1 (FTDI) | text after `/FT230X/` in the IORegistry path | single port → `controlPort` | `controlPort != ""` |
| 2 (OpenMoko composite) | section 0 of `/TinyG v2@…/`-style interface path (the USB device node, e.g. `TinyG v2@14100000`) | **interface 0 → controlPort, interface 1 → dataPort**, `serialNumber` from the port | both `controlPort != ""` **and** `dataPort != ""` |
| 3 (Atmel CDC) | section 0 of `interfaceKey` (`/IOUSBHostDevice@…` form) | single port → `controlPort`; `dataPort` unused | `controlPort != ""` |

`machineDiscovered` is emitted only when `isComplete()`; the control port drives the machine, the data port is reserved for secondary traffic (ESC/firmware operations) [INFER — see §7.4].

---

## 2. Serial connection parameters

From `QSerialChannel::QSerialChannel(QString, QString, QObject*)` and `QSerialChannel::open` [BIN]:

| Parameter | Value |
|---|---|
| Baud rate | **115200** (`setBaudRate(0x1C200)`) |
| Data bits | 8 |
| Parity | None |
| Stop bits | 1 |
| Flow control | **none** (no `setFlowControl` call — Qt default `NoFlowControl`; the control lines are managed manually) |
| Open mode | ReadWrite (`QIODevice::ReadWrite = 3`) |
| DTR/RTS | Both **asserted** after successful open (`setDataTerminalReady`, `setRequestToSend`) |
| Open retries | up to 3 attempts, 50 ms (`msleep(0x32)`) sleep between attempts |
| Line handling | `QSerialPort::readyRead` → app-side buffering; both sides treat lines as `\n` (or `\r` for init requests, see §4.2) terminated ASCII |

Bootloader kick (`QSerialChannel::rebootToBootloader` [BIN]):
```
setBaudRate(1200); close(fd);       // "1200 baud touch" — SAM-BA reboot of the SAM3X
QTimer::singleShot(1000, ...)       // reopen/flash begins ~1 s later
```
`drain()` = `QSerialPort::flush()` + `tcdrain(fd)` (the latter only on macOS ≥ 10.12).

---

## 3. Wire protocol overview

The machines speak **JSON-lines** over the serial stream (TinyG2/g2core JSON mode; the Bantam TinyG-classic fork also runs JSON):

- Every app-originated line is one JSON object followed by `\n` (templates) or `\r` (writer init requests, §4.2).
- Every machine response to a command line is a response object `{"r":{...},"f":[...]}`; status reports are `{"sr":{...}}` objects.
- The firmware RX line buffer is **255 bytes** (`USB_LINE_BUFFER_SIZE 255` [FW `g2_legacy/TinyG2/xio.h`]) — this drives the character-counting flow window in §5.3.

### 3.1 Machine-side states (sr `stat` field)

`stat` is the **combined state** (`cm_get_combined_state`); the firmware's text table [FW `canonical_machine.cpp msg_stat[]`] defines the observed values:

| value | state | notes |
|---|---|---|
| 0 | Initializing | |
| 1 | Ready | |
| 2 | Alarm | soft alarm |
| 3 | Stop | program stop |
| 4 | End | program end |
| 5 | Run | cycle running |
| 6 | Hold | feedhold |
| 7 | Probe | probing cycle |
| 8 | Cycle | generic cycle |
| 9 | Homing | homing cycle |
| 10 | Jog | jogging cycle |
| 11 | Shutdown | hard alarm |

(Underlying `macs` values: 0=INITIALIZING, 1=READY, 2=ALARM, 3=PROGRAM_STOP, 4=PROGRAM_END, 5=CYCLE, 6=SHUTDOWN [FW `canonical_machine.h`], qualified by `cycs`+`mots`.)

### 3.2 Error / exception reporting

- Response footer: `"f":[protocol, status, linelen]` [FW `g2_legacy/TinyG2/json_parser.cpp`]:
  - `f[0]` = `1` (streaming/line-mode protocol revision; a `2` would denote windowing mode — the app **warns "mismatched protocol version error"** if `f[0] != 1` [BIN `OTinyGWriter::processResponseFlags`]).
  - `f[1]` = status code (`STAT_*` table below).
  - `f[2]` = `cs.linelen` = length of the line just processed **+ 1** [FW `controller.c`: `cs.linelen = strlen(cs.in_buf)+1`]. The TinyG-classic fork emits a 4th field `0` [FW `TinyG/firmware/tinyg/json_parser.c`].
- Error object form (from embedded firmware help strings and `json_parser.cpp` [FW]):
  ```
  {"er":{"fb":<build>,"st":<code>,"msg":"<text>"}}
  {"er":{"fb":<build>,"st":<code>,"msg":"<text>","<cmd>":...}}
  ```
- App handling [BIN `OTinyG::handleReceivedJson/processResponse`]: non-zero status → logged to the command log as `<TinyG error code: N>`. **Exception:** if the response contains a `msg` field **and** status == 3 (`STAT_NOOP`), it is treated as success (suppressed).
- `STAT_*` codes (subset most relevant to a controller) [FW `tinyg2.h`]:
  - 0 OK, 1 generic error (EPERM), 2 EAGAIN (would block), 3 NOOP, 4 COMPLETE, 5 TERMINATE, 6 RESET, 9 FILE_NOT_OPEN, 12 BUFFER_EMPTY, 13 BUFFER_FULL, 14 BUFFER_FULL_FATAL, 15 INITIALIZING, 16 ENTERING_BOOT_LOADER, 20 INTERNAL_ERROR, 24 INVALID_ADDRESS, 25 READ_ONLY_ADDRESS, 27 ALARMED, 28 FAILED_TO_GET_PLANNER_BUFFER, then G-code specific codes 30+ (e.g. 146 REQUESTED_VELOCITY_EXCEEDS_LIMITS), 160–164 P-word errors, etc. Full table: `TinyG2/tinyg2.h`.
- Soft-alarm clearing: `{"clear":null}` / `cm_clear` — TinyG-classic exposes `{"clear":""}` ("GET a clear to clear soft alarm") [FW `TinyG/firmware/tinyg/config_app.c`].

---

## 4. Startup handshake and machine configuration

### 4.1 Connection lifecycle (`OTinyG::connectionOpened` [BIN])

1. `OMachineState::reset()` + `OTinyGState::reset()`; `tinygState.state = 0`.
2. Command log entries; label `Opening connection to %1 device` with `AVR` (type 1) or `ARM` (types 2/3).
3. `flushJobQueue()`, `OTinyGWriter::start()`, `setConnected(true)`.
4. If a "restore defaults" flag is set: `restoreDefaultSettings()` (queues `{"defa":null}`-style setup [INFER]).
5. `machineInit()` (§4.3).

### 4.2 Writer startup (`OTinyGWriter::start` [BIN])

- `lineCredits (this+0x38) = 28`
- **type 1 (AVR):** `charWindow (this+0x30) = 0`, then `sendInit("rx")` → transmits `{"rx":""}\r`
- **type 2/3 (ARM):** `charWindow (this+0x30) = 255`
- start the pump timer, `cancelMotion(false)`, `readyWrite()`.

`sendInit(name)` [BIN] transmits `{"<name>":""}\r` as a raw init command (line type 4, no `\n`):

| type | init line | meaning |
|---|---|---|
| 1 (AVR) | `{"rx":""}\r` | "space in RX buffer" — Bantam TinyG fork: response reports free RX bytes for the character-counting window [FW `TinyG/firmware/tinyg/config_app.c`: `{ "", "rx", …, get_rx, …} // space in RX buffer`] |
| 2/3 | (none at start) | char window preset to 255 (matches `USB_LINE_BUFFER_SIZE 255`) |

The background status-refresh macro (`RefreshStatus.nc` [RES]) sends, in order:
```json
{"rx":""}
{"sr":""}
{"qr":""}
{"hom":""}
```
- `{"sr":""}` — one-shot status report using the currently configured `sr` profile.
- `{"qr":""}` — queue report. Response `{"qr":<planner-buffers-available>}` (or `{"qr":n,"qi":i,"qo":o}` in triple mode) [FW `report.cpp`].
- `{"hom":""}` — homing-flag readout.

### 4.3 `machineInit()` — the initialization job [BIN + RES]

1. Build mustache vars: `{"g2": (type == 2)}`.
2. `setInitializing(true)`.
3. Queue `OTemplatedRunnable::fromResource("MachineInit", vars)` — renders **`:/nc/MachineInit.nc`** (extracted to `extracted-resources/embedded/nc/MachineInit.nc`) with queue priority 0x17 (23).
4. **El Capitan (10.11) workaround** [BIN]: if `isElCapitan()`, additionally queue a raw line `"M30\n"` (first write on El Capitan's USB-serial stack is swallowed; M30 is harmless on a just-reset machine).

The rendered `MachineInit.nc` (verbatim from `:/nc/MachineInit.nc` [RES]):

```
{{#g2}}
({"sr":{"mpox":t,"mpoy":t,"mpoz":t,"ofsx":t,"ofsy":t,"ofsz":t,"g55x":t,"g55y":t,"g55z":t,"unit":t,"stat":t,"coor":t,"momo":t,"dist":t,"home":t,"mots":t,"plan":t,"line":t,"path":t,"frmo":t,"prbe":t,"ilck":t,"estp":t,"spc":t}})
("mpox","mpoy","mpoz","ofsx","ofsy","ofsz","g55x","g55y","g55z","unit","stat","coor","momo","dist","home","mots","plan","line","path","frmo","prbe","safe","estp","spc","hold","macs","cycs","sps")
{"sr":{"mpox":t,"mpoy":t,"mpoz":t,"posx":t,"posy":t,"posz":t,"unit":t,"stat":t,"coor":t,"momo":t,"dist":t,"home":t,"mots":t,"plan":t,"line":t,"path":t,"frmo":t,"prbe":t,"safe":t,"estp":t,"spc":t,"hold":t,"macs":t,"cycs":t,"sps":t,"feed":t}}
(junction acceleration can be much higher than default of 100,000)
{"sys":{"ja":1000000}}
{"ss":null}
{{/g2}}
{{^g2}}
{"sr":{"mpox":t,"mpoy":t,"mpoz":t,"ofsx":t,"ofsy":t,"ofsz":t,"g55x":t,"g55y":t,"g55z":t,"unit":t,"stat":t,"coor":t,"momo":t,"dist":t,"home":t,"hold":t,"macs":t,"cycs":t,"mots":t,"plan":t,"line":t,"path":t,"frmo":t,"prbe":t}}
{{/g2}}
{"mt":600}
{"sys":null}
{"x":null}
{"y":null}
{"z":null}
{"a":null}
{"4":null}
{"3":null}
{"2":null}
{"1":null}
{"p1":null}
{"g55":null}
{"g56":null}
{"g57":null}
{"g58":null}
{"g59":null}
{"udd":null}
{"uda":null}
{"udb":null}
{"udc":null}
{"hom":null}
{"sr":null}
{{#g2}}
{"fxa":null}
{{/g2}}
```

Interpretation:
- The first g2 `(...)` line is a legacy-format status profile request; the `("mpox",…)` tuple is the canonical field ordering; the third line sets the **extended status profile** actually used for periodic reports (fields: `mpox mpoy mpoz posx posy posz unit stat coor momo dist home mots plan line path frmo prbe safe estp spc hold macs cycs sps feed`).
- `{"sys":{"ja":1000000}}` — junction acceleration raised to 1,000,000 mm/min².
- `{"ss":null}` — read of the (Bantam-fork) `ss` setting.
- `{"mt":600}` — motor power timeout... **[INFER]** observed as a write of 600 (see `{"mt":600}` [RES]; on stock g2core `mt` is the motor timeout — here it is set unconditionally).
- `{"x":null}` … `{"p1":null}` — one full read of per-axis, motor (1–4), PWM (`p1`), coordinate system, user-data (`uda…udd`), homing (`hom`) and status-report configuration objects (each `null` GET returns the full object).
- `{"sr":null}` — returns the entire current status-report definition.
- `{"fxa":null}` — Bantam-fork setting read (g2 branch only).
- Non-g2 machines get the shorter single-line `sr` profile (no `safe/estp/spc/hold/macs/cycs/sps/feed` fields).

### 4.4 Settings / identity readout (`RequestSettings.nc`, `RequestCoordinates.nc` [RES])

```json
{"x":null} {"y":null} {"z":null} {"a":null} {"b":null} {"c":null}
{"1":null} {"2":null} {"3":null} {"4":null}
{"sys":null}
{"g54":null} {"g55":null} {"g56":null} {"g57":null} {"g58":null} {"g59":null}
{"g92":null} {"g28":null} {"g30":null}
{"uda":null} {"udb":null} {"udc":null} {"udd":null}
{"jid":null} {"p1":null}
```
(`{"jid":null}` — job-ID readback, Bantam fork.)

Firmware version comes from `{"sys":{"fb":<double>}}` → `firmwareVersion`. App 1.2.3 installs build `72.73` on every ARM mill; app 2.x installs `101.06` [BIN `OTinyG::processSysResponse`].

### 4.5 Job pipeline (`OTinyG::getNextLine` [BIN])

Per queued runnable (job), before the first line is sent:
1. If `runnable.toolUuid != machine.cachedToolUuid` → `requestToolChange` → sends `SetCachedTool.nc` (`{"uda":{"0":"0x{{uuid0}}","1":"0x{{uuid1}}","2":"0x{{uuid2}}","3":"0x{{uuid3}}"}}`) followed by the tool-change/probe flow (`OToolChangeStateMachine`; `SetCachedToolOffset.nc` = `{"g55":{"c":{{toolOffset}} }}` writes the tool-length offset into G55-C).
2. If `runnable.workOrigin != activeCoordSystem origin` → `requestSetWorkOrigin` → `SetWorkOrigin.nc` = `G10 L2 P{{coord}} X{{x}} Y{{y}} Z{{z}}`.
3. If `runnable.jobUuid` pending → `requestUserVerification` (write/read-back of job UUID via `uda` [INFER]).
4. `jobStarted` signal; lines are pulled via `runnable.nextLineAndType()` and handed to `OTinyGWriter::setNextLine`.
5. While a job is queued an `OWakeLock` keeps the Mac awake (App Nap is also disabled via Info.plist `LSAppNapIsDisabled`).

Cancelling (`OTinyG::cancel` → `PostCancel.nc` [RES]) sends:
```
M5
{{#retractZ}}
G53 G0 Z0
{{/retractZ}}
```
i.e. spindle off, then rapid Z to machine top (only if homed), after flushing the queue and feeding hold.

The flush itself is `!%~`, and one second later `finishFlush` sends `M30` and `{"sr":""}` [BIN]. The `M30` matters: after `%` the ARM firmware ignores G-code until it reads `M2` or `M30` [FW `_wait_for_gcode_resume`].

---

## 5. Status reports and flow control

### 5.1 Periodic status reports

- Periodic `sr` reporting is enabled by `{"sr":null}`-family writes and refreshed via `{"sr":""}` (RefreshStatus.nc). The configured profile is the extended field list from §4.3.
- Firmware-side defaults (for reference) [FW `settings.h`]: `"line","posx","posy","posz","posa","feed","vel","unit","coor","dist","frmo","momo","stat"`.
- Status interval: `{"si":<ms>}` (firmware setting; help string `[si] status interval %14.0f ms`) [FW].

### 5.2 App-side state mapping (`OTinyG::processStatusResponse` [BIN])

For each `{"sr":{...}}` object:
1. `OTinyGState::updateFromStatusJSON(obj)` — updates all TinyG modal state (`mpox..mpoz`, `posx..`, `ofsx..`, `g55x..`, `unit`, `stat`, `coor`, `momo`, `dist`, `home`, `mots`, `plan`, `line`, `path`, `frmo`, `prbe`, `hold`, `macs`, `cycs`, `sps`, `feed`).
2. `ilck` (int) → `OMachineState::setInterlock(ilck != 0)` — cover/interlock circuit closed.
3. `safe` (int, Bantam-fork field, absent on stock machines): bitmask →
   - bit 0 (`& 1`) → interlock closed
   - bit 1 (`& 2`) → **ESC rebooting** (spindle motor controller restarting)
4. `estp` (int) / `estpc` → `processEstop` (§7).
5. `{"prb":{...}}` in any line → probe result. **`prb.e != 0` = probe SUCCEEDED (contact made); `e == 0` = no contact** (boolean polarity, per firmware `cycle_probing.cpp`). Coordinates: g2core nests them under `prb.c`; TinyG classic reports them flat. On V1 a successful probe is followed by a slow second one (§6.4).

### 5.3 Buffer flow control (`OTinyGWriter` [BIN])

The writer maintains:
- `charWindow` (free chars in machine RX buffer; type 1 starts 0, types 2/3 start 255),
- `lineCredits` (starts 28),
- `pendingBytes` — bytes of every sent line (all types except feedhold/type-5 and `%` lines) **not yet processed**: `sendLine` adds `line.length()`, each `f[]` footer subtracts `f[2]` (floor 0) [BIN `sendLine`/`processResponseFlags`],
- `state` (0 idle; set to the sent line's type after each send; 3/4 = waiting for an init response),
- `motionState` (from `OTinyGState`, 0 = stopped, 2 = feedhold),
- a kill-flag armed by `%`-containing lines: `sendLine` detects `%` in a line → `flushData()` + `clearFlowControlState()` + flag + `finishFlush()` after 1 s (`%` = program/flush boundary marker).

**Per line-type admission (`canSend(line, type)`)** — line types observed: 1 = any G-code line, moves included, 2 = comment-only line (send immediately, no admission control, `didWriteLine` then drop), 3 = message line, `(MSG@…)` or `(MSG,…)`, 4 = init/status request (`{"sr":""}` etc.), 5 = feedhold/resume raw (`!\n`, `~\n` — always admitted):

| condition | result |
|---|---|
| empty line | don't send (-5) |
| type 2 | write immediately, pop (bypasses flow control) |
| type 3 (message) and (`motionState != 0` ∨ `pendingBytes > 0` ∨ `lineCredits < 28`) | wait (-7) |
| type 1 and `lineCredits < 5` | wait (-3) |
| type 1/2 while `motionState == 2` (feedhold) | wait (-4) |
| `state ∈ {3,4}` (awaiting init response) and `pendingBytes > 0` | wait (-1) |
| type 1 (AVR) **and** `charWindow < 255` **and** `charWindow − len(line) < 52` | wait (-2) — keep ≥52 chars of the 255-char RX buffer free |
| (AVR ∨ `pendingBytes < 1001`) ∧ kill-flag clear | **send** |
| otherwise | wait (-1) |

**End of a job** [BIN `OTinyG::onMark`]: a job's last line is `(MSG@mark:<token>)`. Being type 3, it is sent only once motion has stopped and everything before it was answered. The firmware repeats the text in its response, `{"r":{"msg":"@mark:<token>"},"f":[…]}` [FW `cm_message`], and the app then marks that job finished. This needs JSON verbosity 2 or above; the firmware default is 3. `(MSG,<text>)` lines are shown to the operator.

**Response accounting (`processResponseFlags(f[])`)**:
- `f[0] != 1` → warning (protocol mismatch).
- `f[1]` → returned status (propagated as the response's error code).
- `f[2]` = processed line length+1:
  - AVR (`type == 1`): `charWindow = min(255, charWindow + f[2])` — the 255-byte `USB_LINE_BUFFER_SIZE` window refills.
  - all types: `pendingBytes = max(0, pendingBytes − f[2])`.
- `state` → returned `f[1]` value; `clearFlowControlState()` resets `lineCredits = 28`, `pendingBytes = 0`, `state = 0`.

**Practical controller rule (clean-room)** [INFER distilled from BIN+FW]:
- G-code lines: stream while the machine has processed previous lines (AVR: keep ≥52 bytes of the 255-byte buffer free, counting each processed line as `len+1` freed; ARM: ≤1000 bytes outstanding, ≥5 planner credits).
- Requests (`{"sr":""}`, `{"qr":""}`, …) wait for `qr`/footer completion of prior init traffic.
- Never send motion while a feedhold is active; `!\n` enters hold, `~\n` resumes, and motion-state (`mots`) gates admission.

### 5.4 Queue reports (`qr`/`qi`/`qo`) [FW]

`{"qr":""}` → `{"qr":<buffers available>}` (single) or `{"qr":n,"qi":i,"qo":o}` (triple, `{"qr":%d}`/`{"qr":%d,"qi":%d,"qo":%d}` formats exist in firmware). Verbosity is the `qv` setting (`[0=off,1=single,2=triple]`). The app requests `{"qr":""}` on demand; the writer's lambda additionally sends `{"qr":""}` when `motionState` transitions to 0 (machine stopped) [BIN `OTinyGWriter` ctor lambda].

### 5.5 Queue flush

`{"qf":""}` — "queue flush" (`cm_run_qf`) [FW `TinyG/firmware/tinyg/config_app.c`]. The app flushes via `flushJobQueue()` (host-side) plus `OUSBConnection::flushData()` (serial RX/TX drain) on estop.

---

## 6. Motion, spindle, homing, offsets, probing

### 6.1 Spindle control

- Job G-code: `M3 S<rpm>` generated by the geometry layer — exact format `M3 S%.0f\n` (`omc::GCodeFormatter::m3` [BIN]).
- Spindle stop / cancel: `M5` (PostCancel.nc) and job endings; homing leaves the spindle at `S1200` (safety speed, see §6.2).
- No continuous spindle-speed override command was observed; speed changes are emitted as new `S` words on `M3` lines. `spc` in the extended `sr` profile reports spindle state/speed (Bantam fork) [INFER — field present in the sr profile; exact firmware semantics are fork-private].
- RPM limits per machine generation are in the embedded tool/material libraries (`millVersion`: V1 → `spindle_speed` ≤ 12000; V2 → ≤ 16500; Pro → ≤ 27500) — see `extracted-resources/embedded/settings/default-tools.json`.

### 6.2 Homing (`ORapidStateMachine` [RES])

Sent as a G-code program (mustache-rendered):
```
(homing)
M30
G28.3 X{{xmax}} Y{{ymax}} Z{{zmin}}
G28.2 Z0X0Y0
S1200
M00
```
with `xmax = posLimits.max.x + 1`, `ymax = posLimits.max.y + 1`, `zmin = posLimits.min.z − 1`.

`posLimits` are fixed in the app, not read from the mill [BIN `defaultPosLimits`]: V1 is X 0…138, Y 0…115, Z −65.5…0; every other version is X 0…146, Y 0…119.5, Z −60.5…0. The V1 firmware source allows Z down to −70 [FW].

- `M30` — program end/reset of modal state.
- `G28.3 X… Y… Z…` — "set absolute origin": forces the current position to the given (out-of-range) coordinates so the subsequent switch-seek runs from beyond the soft limits [FW: `cm_set_absolute_origin`].
- `G28.2 Z0 X0 Y0` — homing/switch-seek cycle for Z, X, then Y [FW: `cm_homing_cycle_start`; switches configured as `st` 0=NO/1=NC, homing mode `hm`].
- `S1200` — spindle to 1200 rpm during homing.
- `M00` — program stop (pause; app waits for homing flags via `{"hom":""}` and `sr.home`).
- After completion: `Mill.syncHome()` → `OMachineState::setHomed(true)`; homing progress read from `sr.home` bits and `hom` object.

### 6.3 Work-origin / coordinate offsets (`SetWorkOrigin.nc` [RES])

```
G10 L2 P{{coord}} X{{x}} Y{{y}} Z{{z}}
```
- `P1..P6` → G54..G59 [FW: `cm_set_coord_offsets`]. The app tracks cached origins per coordinate system and re-sends `G10 L2` when a job's origin differs from the machine's (`getNextLine` step 2).
- PCB bracket geometry is cached in **G57/G58** (`SetCachedBracket.nc` [RES]):
  ```
  {"g57": {"x": {{bottomLeftX}}, "y": {{bottomLeftY}}, "z": {{topLeftX}}, "a": {{topLeftY}}}}
  {"g58": {"x": {{bottomRightX}}, "y": {{bottomRightY}}, "z": {{topRightX}}, "a": {{topRightY}}}}
  ```
  (note the axis-punning: G57.z/G57.a carry the *top-left* X/Y — an app convention).
- Tool-length offset lives in **G55 C** (`SetCachedToolOffset.nc`): `{"g55":{"c":{{toolOffset}} }}`.

### 6.4 Probing / tool-length measurement

- **Material/bed probe** (`ProbeCycleStart.nc` [RES]):
  ```
  G91
  G38.2 {{axis}}{{pos}} F{{speed}}
  ```
  relative-distance straight probe; typical parameters from QML: `probeSpeed = 100` (mm/min), `probeDistance = -100` or `-moveClearance` [RES QML]; preceded by setup G-code like `G53 G0 Z{{probeHeight}}` [RES].
- **V1 re-probe** (`ProbeCycleFinish.nc` [RES]):
  ```
  {{#v1ReprobeRetract}}
  G91 G0 {{axis}}{{v1ReprobeRetract}}
  G38.2 {{axis}}{{pos}} F20
  {{/v1ReprobeRetract}}
  {{#retract}}
  G91 G0 {{axis}}{{retract}}
  {{/retract}}
  ```
  i.e. on a V1, when the first probe made contact: retract 0.8 mm, then re-probe at F20, and report the second result [BIN `OProbeCycle::finishProbe`]. The probe result is read from `{"prb":{"e":<err>,"c":{...coordinates...}}}` and `sr.prbe` (probe error state).
- **Tool-settling probe** (Z-axis tool height, `OToolChangeStateMachine` [RES/QML]) uses the same `G38.2` template path (`Mill.setTool(_newTool, probeCycle.coordinates.z)` — the probed Z becomes the tool offset written to G55-C). On a V1 the app adds 0.13 mm to it first [BIN `OOthermill::setTool`].
- Firmware probe semantics [FW]: `G38.2` → `cm_straight_probe`; probing state in `sr` via `prbe`; error 141-class restrictions (no inverse-time mode, no rotary axes).

### 6.5 Jogging — RESOLVED (was §10.5)

`Jog.nc` = `{"jog{{axis}}":{{pos}}}` — e.g. `{"jogx":12.5}`. Semantics now fully resolved from the fork firmware [FW `cycle_jogging.cpp` / `canonical_machine.cpp`] and app [BIN `OOthermill::startJog` / `startJogIncremental`]:

- `{"jogx":<dest>}` **sets `cm.jogging_dest` and starts the jogging cycle for axis X** (`cm_run_jogx` = `set_flt` + `cm_jogging_cycle_start`). The `stat` combined state goes to **10 (Jog)**.
- The jog runs in **machine coordinates** (`cm_set_coord_system(ABSOLUTE_COORDS)`, absolute distance mode, millimetres), moving from the current position **toward `dest`** with a velocity ramp: starts at `JOGGING_START_VELOCITY` (10 mm/min), ramps toward `cm.a[axis].velocity_max`. The firmware self-limits queue flooding (`mp_get_planner_buffers_available() < PLANNER_BUFFER_HEADROOM` → wait).
- **Step jog** (`startJogIncremental(axis, delta)` [BIN]): `dest = clamp(mpos[axis] + delta, posLimits.min[axis], posLimits.max[axis])`.
- **Continuous jog** (`startJog(axis, direction)` [BIN]): `dest = posLimits.max[axis]` for `direction > 0`, `posLimits.min[axis]` for `direction < 0` — the axis jogs toward the soft limit; stop early with feedhold (`!`) which ends the jog cycle.
- `sr.stat == 10` + `momo`/`cycs` indicate the jog cycle; completion is observed via `sr` position reaching `dest`.

### 6.6 Fork-specific configuration keys — RESOLVED (was §10.1)

All from the Bantam `g2_legacy` fork config table [FW `config_app.cpp`]:

| Key | Meaning |
|---|---|
| `{"ss":null}` → `{"ss":{"0":b,…,"7":b}}` | **raw switch states** (`read_switch(n/2, n&1)`): 0/1 = X min/max, 2/3 = Y, 4/5 = Z, 6/7 = A. Inputs 6 and 7 identify the board (§1) |
| `{"fxa":null}` → `{"fxast":…,"fxa1x":…,"fxa1y":…,"fxa2x":…,…}` | **fixture A cache**: `fxast` = fixture state (u8), `fxa1..4 x/y` = four fixture corner coordinates (the PCB bracket corners) |
| `{"estp":<int>}` (SET) / `{"estpc":""}` (GET) | both invoke `cm_ack_estop` (clears `ESTOP_UNACKED`) |
| `{"safe":…}` | 2-bit interlock/ESC summary (§7.3) |
| `{"jida":…,"jidb":…,"jidc":…,"jidd":…}` / `{"jid":null}` | 128-bit job UUID (4 words) committed with job state |
| `{"estp":…}` | e-stop state, `estop_state & 0x3` |

---

## 7. Safety interlock / cover-open / e-stop behavior

### 7.1 State model (`OMachineState` [BIN])

Flags: `connected`, `initializing`, `homed`, `idle`, `interlock`, `estop`, `escRebooting`. UI gating observed in QML [RES]: the machining button is enabled only when `idle && !interlock && …`; the connection overlay covers `disconnected || estop || escRebooting || initializing || stateError`.

### 7.2 `estp` / `estpc` (e-stop circuit) — exact state machine [BIN `OTinyG::processEstop` + FW bits]

Firmware bit definitions [FW `canonical_machine.h`]: `ESTOP_PRESSED = 0x1` (circuit broken/pressed), `ESTOP_UNACKED = 0x2`, `ESTOP_ACTIVE = 0x4`; `sr.estp` reports `estop_state & 0x3` (pressed + unacked). **Acknowledge** = clearing `ESTOP_UNACKED` (`cm_ack_estop`), performed by *either* `{"estpc":""}` (GET) *or* writing `{"estp":...}` (SET — both handlers are `cm_ack_estop` in the config table).

App behavior on `sr.estp` / `{"estpc":…}` [BIN `processEstop`]:

| event | action |
|---|---|
| `estp == 0` (released) **and** previously estopped | send raw `M30` (resets the machine's program state) |
| `estp != 0` (pressed) **and** previously OK | `flushJobQueue()` (host) + `OUSBConnection::flushData()` (dump serial buffers) + clear writer's next line + `clearFlowControlState()`; if this happened during initialization → re-run `machineInit()` |
| `estp != 0` **and** bit 1 set (`estp & 2` = UNACKED) | send `{"estpc":""}\n` (ack request) then `requestSR()` |
| always | `setEstop(estp != 0)` |

Firmware side of a trip (`cm_start_estop` [FW]): flush the data device, `mp_flush_planner()`, feedhold off, program-finalize to `MACHINE_PROGRAM_END`, reset switches, re-init planner. Homed flags are cleared.

Reported states (from the embedded Bantam firmware's message strings [FW-embedded in `v2.bin`/`pro.bin` payloads]): "E-Stop Circuit Closed", "E-Stop Circuit Closed but unacked", "E-Stop Circuit Broken and acked", "E-Stop Circuit Broken and unacked".

### 7.3 `ilck` / `safe` (cover interlock + ESC)

Firmware `cm_safety_state` bits [FW `canonical_machine.h cmSafetyState`]:
`SAFETY_INTERLOCK_OPEN = 0x1`, `SAFETY_ESC_OFFLINE = 0x2`, `SAFETY_ESC_LOCKOUT = 0x4`, `SAFETY_ESC_REBOOTING = 0x8`; masks: interlock `0x1`, ESC `0xE`.

`{"safe":…}` (Bantam fork, `cm_get_safe`) reports a 2-bit summary:
- **bit 0 (0x1) = interlock OPEN/broken** (not "closed") — the app's `interlock` flag is therefore a *warning* flag (`setInterlock(safe&1 == 1)`), and QML disables machining when it is true.
- **bit 1 (0x2) = ESC offline** — the app maps this to its `escRebooting` flag (`setEscRebooting((safe&2) == 2)`).
- (bit 2 = ESC lockout, bit 3 = ESC rebooting — reported by firmware, ignored by the app.)

Legacy `ilck` field: `setInterlock(ilck != 0)` — same *warning* polarity (nonzero = broken).

Firmware-reported combos [FW-embedded strings]: "Interlock Circuit Closed/ESC nominal", "Interlock Circuit Broken/ESC nominal", "Interlock Circuit Closed/ESC rebooting", "Interlock Circuit Broken/ESC rebooting".

Opening the cover while the spindle is on makes the **firmware** request a feedhold [FW `_interlock_estop_handler`]. The app then shows the job as paused, and it can be resumed with `~` once the cover is shut and the ESC is ready [RES]. It does not flush the job, and the e-stop path is not involved. **This project is deliberately stricter: it aborts the job and requires homing again before any further motion.**

### 7.4 Secondary channel / ESC firmware

- Type-2 machines expose a **data port** (USB interface 1) in addition to the control port; `OMachineInfo` tracks both and discovery completes only when both are present [BIN].
- The app embeds three firmware images: `:/firmware/v2.bin` (ARM g2core, 163,408 B), `:/firmware/pro.bin` (ARM g2core Pro build, 163,408 B), `:/firmware/Bantam_esc.bin` (main-board firmware for the `Bantam_esc` version, 164,788 B; not firmware for the ESC itself) — all SAM3X images (vector table: initial SP `0x20088000`, reset thumb vectors in flash) [BIN/RES].
- Flashing (`OFirmwareFlasherEngine::startFlash`) [BIN]: validates `bestVersionGuess()` against `OFirmwareInfo::isSupported`, constructs `OFirmwareFlasher(machineInfo, file)`, page-based flashing with `currentPage/totalPages` progress, `pageWritten/success/failed/finished(result)` signals. Entry: `rebootToBootloader()` = **1200-baud touch** (§2), then SAM-BA monitor exchange (SAM-BA strings "chipId=%#08x", "Connected at 115200 baud", ATSAM3 family names embedded [BIN]). The flasher picks the image by reading two identification pins (PA14, PA15) through SAM-BA.
- Boot-loader status: `STAT_ENTERING_BOOT_LOADER (16)` is emitted by the boot loader itself, not TinyG [FW].

---

## 8. Quick-reference: complete command surface

### 8.1 Host → machine (JSON)
| Command | Purpose | Source |
|---|---|---|
| `{"rx":""}` | free RX-buffer bytes (AVR flow control) | BIN+FW |
| `{"sr":""}` / `{"sr":{field:t,…}}` / `{"sr":null}` | status report request / profile set / full read | RES |
| `{"qr":""}` (+ `qi`,`qo`) | planner-queue report | RES+FW |
| `{"hom":""}` / `{"hom":null}` | homing flags read | RES |
| `{"sys":null}` / `{"sys":{"ja":1000000}}` | system config read / junction accel | RES |
| `{"x":null}`…`{"c":null}`, `{"1":null}`…`{"4":null}`, `{"p1":null}` | axis/motor/PWM config read | RES |
| `{"g54":null}`…`{"g59":null}`, `{"g92":null}`, `{"g28":null}`, `{"g30":null}` | coordinate-system config read | RES |
| `{"g55":{"c":<offset>}}` | tool-length offset write | RES |
| `{"g57":{…}}`, `{"g58":{…}}` | bracket geometry cache write | RES |
| `{"uda":null}`…`{"udd":null}`, `{"uda":{"0":"0x…",…}}` | user-data read / tool-UUID write | RES |
| `{"jid":null}` | job-id read (fork) | RES |
| `{"estpc":""}` | e-stop clear (fork) | BIN |
| `{"ss":null}`, `{"fxa":null}` | fork settings read | RES |
| `{"mt":600}` | motor timeout write | RES |
| `{"clear":null}` | soft-alarm clear (classic fork) | FW |
| `{"qf":""}` | queue flush | FW |

### 8.2 Host → machine (G-code)
| Command | Purpose |
|---|---|
| `M30` | program end/reset (also estop-recovery and El Capitan quirk line) |
| `M00` | program stop (end of homing) |
| `M3 S<rpm>` (`M3 S%.0f`) | spindle on at RPM |
| `M5` | spindle off |
| `S1200` | safety spindle speed during homing |
| `G28.3 X.. Y.. Z..` | force current position (pre-homing staging) |
| `G28.2 Z0 X0 Y0` | homing switch-seek (Z, X, Y) |
| `G10 L2 P<n> X.. Y.. Z..` | set work origin (G54–G59 via P1–P6) |
| `G91` + `G38.2 <axis><dist> F<rate>` | relative straight probe (material thickness / tool length) |
| `G53 G0 Z0` / `G53 G0 …` | machine-coordinate rapids (retracts, park) |
| `G0/G1/G2/G3 …` | job motion |
| `!` / `~` | feedhold / cycle resume (raw, type-5 lines) |

### 8.3 Machine → host
| Object | Meaning |
|---|---|
| `{"r":{…},"f":[1,<status>,<linelen>]}` | response + footer (f[2] = processed line length+1) |
| `{"sr":{…}}` | periodic/on-demand status report (profile §4.3) |
| `{"qr":n[,"qi":i,"qo":o]}` | queue report |
| `{"er":{"fb":…,"st":…,"msg":"…"}}` | exception report |
| `{"prb":{"e":<err>,"c":{…}}}` | probe result (Bantam fork) |
| `{"hom":{…}}` | homing flags |
| `{"estp":<int>}`, `{"estpc":…}` | e-stop state (fork) |
| `{"ilck":<int>}`, `{"safe":<int>}` | interlock / ESC state bits (fork) |
| `{"sys":{"fb":<ver>}}` | firmware build |

---

## 9. Extracted reference material

All under `./extracted-resources/`:
- `embedded/nc/*.nc` — the 12 exact command templates (verbatim, mustache).
- `embedded/settings/default-tools.json` — 12-tool library with per-machine (V1/V2/Pro) feeds & speeds.
- `embedded/settings/default-laminates.json` — FR-1 PCB laminate stackups (2 entries).
- `embedded/firmware/{v2,pro,Bantam_esc}.bin` — embedded firmware images.
- `embedded/qml/*.qml` — UI state machines (homing, probing, tool change, jog, run/cancel flows).
- `embedded/shaders/*`, `embedded/Materials/*`, `embedded/fonts/*`, `embedded/docs/about.html`.
- `machine-stl/` — machine model STLs (frame, carriages, spoilboard, e-stop).
- `embedded-manifest.json` — offset/size/provenance of every embedded payload.

## 9a. Vendor app behaviour not to copy [BIN]

- A G-code error in a response is logged and the job carries on.
- `{"er":…}` exception reports are never read, although a hard alarm sends nothing else.
- When a write gets no answer for 1.5 s, `pendingBytes` is reset to 0 and sending continues.
- With no job running, any `stat` below 5 counts as idle, including 2 (alarm).
- A probe result of exactly Z = 0 counts as a failed probe.
- On an e-stop the app sends no `M5`; it relies on the firmware.

## 10. Known unknowns / follow-ups for the native controller

*(Resolved 2026-12-21 — jog keys, `ss`/`fxa`/`jid`, `estp`/`safe` bits, line endings; see §6.5, §6.6, §7.2, §7.3.)*

1. **Data-port traffic on type-2 machines** — the app collects it and the flasher engine binds to machine info. *(Out of scope for v1 — flashing excluded for hardware safety.)*
2. **`lineCredits`** — resolved: only `qr` reports set them. The 28-credit rule applies to message lines (§5.3), not to moves.
3. **`{"mt":600}`** — written unconditionally at init; on stock g2core `mt` is the motor power timeout (seconds). Value 600 is unusually long; verify against a live machine before relying on it.
4. **`restoreDefaultSettings()`** — invoked on an explicit "restore defaults" user action only; not needed for v1.
