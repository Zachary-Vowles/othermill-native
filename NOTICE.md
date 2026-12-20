# NOTICE

This project is an **independent, clean-room** controller for Bantam Tools
desktop milling machines (Othermill / Othermill Pro). It is **not** affiliated
with, endorsed by, or connected to Bantam Tools or OMC2 LLC.
"Bantam Tools" and "Othermill" are trademarks of OMC2 LLC.

## Protocol derivation

The wire protocol implemented here was derived by:

1. **Functional analysis** of the machine's public serial behavior (JSON-lines
   TinyG-style protocol, 115200 8N1) and of the open-source firmware forks
   published by Bantam Tools themselves
   ([g2_legacy](https://github.com/bantamtools/g2_legacy),
   [TinyG](https://github.com/bantamtools/TinyG),
   [qextserialport](https://github.com/bantamtools/qextserialport) — GPL/LGPL
   sources, used only as *reference documentation* for protocol semantics; no
   code is copied).
2. **Documentation** of command templates and USB identifiers observed in a
   copy of the vendor application the author legally owns. No vendor code is
   linked, copied, or distributed by this project.

## Extracted resource files

`Sources/OthermillCore/Resources/NC/*.nc` (command templates) and
`Sources/OthermillCore/Resources/Settings/*.json` (default feeds/speeds and
laminate data) are small data files extracted from the vendor application and
included **solely for interoperability** with hardware the user owns.

If you are a copyright holder and object to their inclusion, open an issue and
they will be removed; the templates are short functional protocol strings and
can be re-entered by any user from their own installed copy of the vendor
software.

## Safety

This software controls a machine with moving axes and a spinning cutter.
You are responsible for its safe operation. Firmware flashing (SAM-BA/ESC) is
intentionally **not implemented** — use the vendor application to update
firmware.
