# logic-midi-mcp

An MCP server that drives **Logic Pro over MIDI only** — no Accessibility, no AppleScript,
no screenshots, no network. It never touches a window, so an AI agent can work in Logic
in the background while you keep using your Mac.

**Zero setup:** the server shows up as a Mackie Control surface on a virtual MIDI port called
`Claude Logic`, and Logic installs it automatically. Logic's display, LEDs and faders come back
as readback, so every change can be verified without a screenshot.

Zero dependencies: Swift + CoreMIDI from macOS.

→ **[SETUP.md](SETUP.md)** — install guide and optional extras.

## Tools

| tool | what it does |
|---|---|
| `tune` | sets Pitch Correction key on a track, e.g. `{"key":"F#m"}`, verified from Logic's display |
| `plugin_open` | opens insert slot 1-8 of the selected track in Mackie Control plug-in mode |
| `plugin_param` | finds a plug-in parameter by name and turns it / turns it to a target value |
| `status` | everything Logic reports back: LCD, position, LEDs, faders |
| `locate` | playhead to the start of a bar, each step confirmed from Logic's position display |
| `button` | Mackie Control buttons: play, stop, record, save, undo, cycle, click, banks, … |
| `strip` | select / mute / solo / arm on strip 1-8 |
| `fader` | fader 1-8, 9 = master, value 0-1 |
| `vpot` | low-level V-Pot turn / press |
| `transport` | MMC play / stop / record / locate `{seconds}` (locate needs *Listen to MMC Input*) |
| `command` | triggers a menu key command learned on a MIDI note (optional) |
| `cc` | raw control change for learned assignments (optional) |

## Quick start

```bash
swift build -c release && cp .build/release/LogicMidiMCP ~/.local/bin/
```

```json
{ "mcpServers": { "logic-midi": { "type": "stdio", "command": "/Users/<you>/.local/bin/LogicMidiMCP" } } }
```

Open Logic, call `status` — you should see your track names.

## License

MIT
