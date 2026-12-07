# Setup guide

Short version: **build, add to your MCP client, open Logic. That's it.**
Logic finds the server by itself as a Mackie Control surface — no Control Surfaces setup,
no Learn, no config files.

## 1. Build and install

Requires macOS 13+ and Xcode command line tools (`xcode-select --install`).

```bash
git clone https://github.com/Levap391/logic-midi-mcp.git
cd logic-midi-mcp
swift build -c release
mkdir -p ~/.local/bin && cp .build/release/LogicMidiMCP ~/.local/bin/
```

## 2. Add it to your MCP client

Claude Code (`.mcp.json` in your project, or `claude mcp add`):

```json
{
  "mcpServers": {
    "logic-midi": { "type": "stdio", "command": "/Users/<you>/.local/bin/LogicMidiMCP" }
  }
}
```

Any other MCP client: run the same binary as a stdio server.

## 3. Open Logic Pro

When the MCP client starts the server, it creates a virtual MIDI port named **`Claude Logic`**
(same name for input and output, like a hardware controller). Logic scans new MIDI ports, recognises
a Mackie Control and installs it automatically — also when Logic is already running.

Check: call the `status` tool. `feedback_seen: true` and track names in `lcd` mean Logic is talking
to the server.

If nothing comes back after ~10 s: Logic Pro → Control Surfaces → **Rebuild Defaults** (rescans ports).

## What works with zero setup

Tested on Logic Pro 13 (Creator Studio):

| | tool |
|---|---|
| Pitch Correction key on any track, verified from Logic's display | `tune {"key": "F#m"}` |
| Open any insert plug-in and read/turn any parameter | `plugin_open`, `plugin_param` |
| Track names, LEDs (rec/solo/mute/select), faders, position display | `status` |
| Playhead to any bar, verified from the display | `locate {"bar": 26}` |
| Transport, save, undo, cycle, click, banks | `button` |
| Track select / mute / solo / record-arm | `strip` |
| Volume | `fader` |

## Optional extras

These need one action in Logic each; skip them if you don't need them.

### Precise locate (MMC)

`transport {"action":"locate","seconds":12.5}` uses MIDI Machine Control.
Turn on File → Project Settings → Synchronization → MIDI → **Listen to MMC Input**
(once per project — put it in your project template).
It assumes the project starts at SMPTE 01:00:00:00 (Logic's default) and 25 fps; pass
`start_hours` / `fps` if yours differ. `transport` play/stop/record also go over MMC; the `button`
tool does the same over Mackie Control without this setting.

### Menu commands over MIDI

Anything in Logic's Key Commands (e.g. *Move Region to Playhead*) can be triggered by a MIDI note:

1. Logic Pro → Key Commands → Edit Assignments, select the command.
2. Logic Pro → Control Surfaces → Learn Assignment, then call `cc`/`command` once so Logic
   receives a note on channel 15 (`command` sends notes from `~/.config/logic-midi-mcp/commands.json`).
3. Add it to `~/.config/logic-midi-mcp/commands.json`:

```json
{ "move_region_to_playhead": 0, "new_audio_track": 1 }
```

Then: `command {"name": "move_region_to_playhead"}`.

### Learned CC for tuning (legacy)

`tune {"key":"F#m","via":"cc"}` sends CC20 (root) / CC21 (scale) on channel 16 if you learned
those as Controller Assignments. The default `via: "plugin"` needs nothing.

## Notes

- Logic gives no acknowledgement for MIDI messages. Always check with `status` or the value a tool
  reads back from Logic's display.
- Mackie Control works in banks of 8 tracks; `tune` pages through banks to find the track by name.
- The server never touches windows, Accessibility, AppleScript or the network.
- Environment: `LOGIC_MIDI_OUT_NAME` / `LOGIC_MIDI_IN_NAME` (port names, default `Claude Logic`),
  `LOGIC_MIDI_COMMANDS` (commands JSON path), `LOGIC_MIDI_DEBUG=1` (log all MIDI from Logic to stderr).
