# logic-midi-mcp

An MCP server that drives **Logic Pro over MIDI only** — no Accessibility, no AppleScript,
no screenshots, no network. It never touches a window, so an AI agent can work in Logic
in the background while you keep using your Mac.

It creates two virtual CoreMIDI ports (`Claude Logic MIDI` → Logic, `Claude Logic Feedback` ← Logic) and talks to Logic through:

- **Mackie Control (MCU)** — transport, strip select/mute/solo/arm, faders, save/undo, bank;
  Logic's LCD, position display, LEDs and fader positions come back as readback (`status`).
- **MMC** — play/stop/record and sample-accurate locate.
- **Learned Controller Assignments** — any plug-in parameter (CC) or any menu key command (note).

Zero dependencies: Swift + CoreMIDI from macOS.

## Tools

| tool | what it does |
|---|---|
| `transport` | play / stop / record / pause / rewind / ffwd / locate `{seconds}` (MMC) |
| `tune` | sets a Pitch Correction key, e.g. `"F#m"` (CC20 root / CC21 scale on ch 16) |
| `strip` | MCU strip button: select / mute / solo / arm on strip 1-8 |
| `fader` | MCU fader 1-8, 9 = master, value 0-1 |
| `button` | MCU global buttons: save, undo, cycle, click, marker, bank_left, … |
| `command` | triggers a learned key command by name (`~/.config/logic-midi-mcp/commands.json`) |
| `cc` | raw control change for any other learned assignment |
| `status` | everything Logic reports back over Mackie Control |

Logic does not acknowledge MIDI; check results with `status`.

## Build

```bash
swift build -c release
cp .build/release/LogicMidiMCP ~/.local/bin/
```

## MCP config

```json
{ "mcpServers": { "logic-midi": { "type": "stdio", "command": "/Users/<you>/.local/bin/LogicMidiMCP" } } }
```

## One-time Logic setup

1. **Mackie Control**: Logic Pro → Control Surfaces → Setup → New → Install → Mackie Control.
   Set the surface's **Input** to `Claude Logic MIDI` and its **Output** to `Claude Logic Feedback`.
2. **MMC**: File → Project Settings → Synchronization → MIDI → *Listen to MMC Input*.
   `locate` assumes the project starts at SMPTE 01:00:00:00 and 25 fps (override with `start_hours`, `fps`).
3. **Tune** (optional): open Pitch Correction, Logic Pro → Control Surfaces → Learn Assignment for
   *Root Note*, send CC20 on ch 16 (`cc` tool), same for *Scale/Chord Type* with CC21. Pin the assignment
   to the vocal track. Values: root = round(n·127/12) for C=1 … B=12; scale major = 6, natural minor = 18.
4. **Key commands** (optional): Learn Assignment while a key command is selected in the Key Commands
   window, send a note on ch 15, then add `"name": note` to `~/.config/logic-midi-mcp/commands.json`.

## Environment

- `LOGIC_MIDI_OUT_NAME`, `LOGIC_MIDI_IN_NAME` — port names
- `LOGIC_MIDI_COMMANDS` — path to the commands JSON

## License

MIT
