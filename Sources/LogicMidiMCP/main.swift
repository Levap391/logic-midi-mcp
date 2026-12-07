// LogicMidiMCP — an MCP server that drives Logic Pro over MIDI only.
//
// No Accessibility, no AppleScript, no screen, no network: it creates two virtual
// CoreMIDI ports and talks to Logic through
//   * Mackie Control (MCU) — transport, strip buttons, faders, save/undo; Logic's
//     LCD / timecode / LED feedback comes back on the second port as readback
//   * MMC — transport and sample-accurate locate
//   * plain CC / notes — for Controller Assignments learned once in Logic
//     (plug-in parameters such as the Pitch Correction key, menu key commands)
//
// Protocol: MCP over stdio, newline-delimited JSON-RPC 2.0.

import CoreMIDI
import Foundation

// MARK: - Logging (stderr only; stdout is the MCP channel)

func log(_ s: String) {
    FileHandle.standardError.write(("[logic-midi] " + s + "\n").data(using: .utf8)!)
}

// MARK: - Config

struct Config {
    static let outPortName = ProcessInfo.processInfo.environment["LOGIC_MIDI_OUT_NAME"] ?? "Claude Logic"
    static let inPortName = ProcessInfo.processInfo.environment["LOGIC_MIDI_IN_NAME"] ?? "Claude Logic"
    /// name -> note number (sent on channel 15) for Logic Controller Assignments of class "Key Command"
    static var commandsFile: URL {
        if let p = ProcessInfo.processInfo.environment["LOGIC_MIDI_COMMANDS"] { return URL(fileURLWithPath: p) }
        return FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".config/logic-midi-mcp/commands.json")
    }
    static let tuneChannel: UInt8 = 15   // 0-based -> MIDI channel 16
    static let commandChannel: UInt8 = 14 // 0-based -> MIDI channel 15
    static let tuneRootCC: UInt8 = 20
    static let tuneScaleCC: UInt8 = 21
}

// MARK: - MCU state (filled from Logic's feedback)

final class MCUState {
    let lock = NSLock()
    var lcd = [UInt8](repeating: 0x20, count: 112)
    var timecode = [UInt8](repeating: 0x20, count: 10) // index 0 = rightmost digit
    var leds = [UInt8: Bool]()
    var faders = [Int: Int]() // 0..8 -> 14-bit
    var lastFeedback: Date?
    var handshakeDone = false

    func snapshot() -> [String: Any] {
        lock.lock(); defer { lock.unlock() }
        let row1 = String(decoding: lcd[0..<56], as: UTF8.self)
        let row2 = String(decoding: lcd[56..<112], as: UTF8.self)
        let tc = String(timecode.reversed().map { Character(UnicodeScalar($0)) })
        var strips = [[String: Any]]()
        for i in 0..<8 {
            strips.append([
                "strip": i + 1,
                "name": String(decoding: lcd[(i * 7)..<(i * 7 + 6)], as: UTF8.self).trimmingCharacters(in: .whitespaces),
                "value": String(decoding: lcd[(56 + i * 7)..<(56 + i * 7 + 6)], as: UTF8.self).trimmingCharacters(in: .whitespaces),
                "rec": leds[UInt8(0x00 + i)] ?? false,
                "solo": leds[UInt8(0x08 + i)] ?? false,
                "mute": leds[UInt8(0x10 + i)] ?? false,
                "selected": leds[UInt8(0x18 + i)] ?? false,
                "fader": faders[i].map { Double($0) / 16383.0 } as Any,
            ])
        }
        var transport = [String: Bool]()
        for (name, note) in MCU.transportButtons { transport[name] = leds[note] ?? false }
        return [
            "feedback_seen": lastFeedback != nil,
            "seconds_since_feedback": lastFeedback.map { Date().timeIntervalSince($0) } as Any,
            "lcd": [row1, row2],
            "position_display": tc,
            "strips": strips,
            "master_fader": faders[8].map { Double($0) / 16383.0 } as Any,
            "transport_leds": transport,
        ]
    }
}

enum MCU {
    static let header: [UInt8] = [0xF0, 0x00, 0x00, 0x66, 0x14]
    static let serial: [UInt8] = Array("CLAUDE1".utf8)
    static let transportButtons: [String: UInt8] = [
        "rewind": 0x5B, "ffwd": 0x5C, "stop": 0x5D, "play": 0x5E, "record": 0x5F, "cycle": 0x56,
    ]
    static let buttons: [String: UInt8] = transportButtons.merging([
        "save": 0x50, "undo": 0x51, "cancel": 0x52, "enter": 0x53,
        "marker": 0x54, "nudge": 0x55, "drop": 0x57, "replace": 0x58, "click": 0x59, "solo_clear": 0x5A,
        "bank_left": 0x2E, "bank_right": 0x2F, "channel_left": 0x30, "channel_right": 0x31,
        "assign_track": 0x28, "assign_send": 0x29, "assign_pan": 0x2A, "assign_plugin": 0x2B,
        "assign_eq": 0x2C, "assign_instrument": 0x2D, "flip": 0x32, "global_view": 0x33,
        "up": 0x60, "down": 0x61, "left": 0x62, "right": 0x63, "zoom": 0x64, "scrub": 0x65,
    ]) { a, _ in a }
    static let stripButtonBase: [String: UInt8] = ["arm": 0x00, "solo": 0x08, "mute": 0x10, "select": 0x18]
}

// MARK: - MIDI

final class Midi {
    var client = MIDIClientRef()
    var source = MIDIEndpointRef()
    var dest = MIDIEndpointRef()
    let state = MCUState()
    private var sysexBuf = [UInt8]()
    private var inSysex = false
    private var runningStatus: UInt8 = 0
    private var pending = [UInt8]()

    init() throws {
        var st = MIDIClientCreateWithBlock("LogicMidiMCP" as CFString, &client, nil)
        guard st == noErr else { throw NSError(domain: "midi", code: Int(st), userInfo: [NSLocalizedDescriptionKey: "MIDIClientCreate \(st)"]) }
        st = MIDISourceCreate(client, Config.outPortName as CFString, &source)
        guard st == noErr else { throw NSError(domain: "midi", code: Int(st), userInfo: [NSLocalizedDescriptionKey: "MIDISourceCreate \(st)"]) }
        st = MIDIDestinationCreateWithBlock(client, Config.inPortName as CFString, &dest) { [weak self] list, _ in
            self?.receive(list)
        }
        guard st == noErr else { throw NSError(domain: "midi", code: Int(st), userInfo: [NSLocalizedDescriptionKey: "MIDIDestinationCreate \(st)"]) }
    }

    func send(_ bytes: [UInt8]) {
        let size = 1024 + bytes.count
        let buf = UnsafeMutableRawPointer.allocate(byteCount: size, alignment: 8)
        defer { buf.deallocate() }
        let pl = buf.assumingMemoryBound(to: MIDIPacketList.self)
        var pkt = MIDIPacketListInit(pl)
        pkt = MIDIPacketListAdd(pl, size, pkt, 0, bytes.count, bytes)
        MIDIReceived(source, pl)
    }

    func press(_ note: UInt8, channel: UInt8 = 0) {
        send([0x90 | channel, note, 0x7F])
        usleep(30_000)
        send([0x90 | channel, note, 0x00])
    }

    // MARK: feedback parsing

    private func receive(_ list: UnsafePointer<MIDIPacketList>) {
        let dataOffset = MemoryLayout<MIDIPacket>.offset(of: \MIDIPacket.data)!
        for packet in list.unsafeSequence() {
            let len = Int(packet.pointee.length)
            let base = UnsafeRawPointer(packet).advanced(by: dataOffset).assumingMemoryBound(to: UInt8.self)
            for i in 0..<len { feed(base[i]) }
        }
    }

    static let debug = ProcessInfo.processInfo.environment["LOGIC_MIDI_DEBUG"] == "1"

    /// Unsolicited "host connection query", the way a hardware MCU announces itself on power-up,
    /// so Logic's automatic control-surface detection can pick this server up without any setup.
    func announce() {
        send(MCU.header + [0x01] + MCU.serial + [0x00, 0x00, 0x00, 0x00, 0xF7])
    }

    private func feed(_ b: UInt8) {
        if b == 0xF0 { inSysex = true; sysexBuf = [b]; return }
        if inSysex {
            sysexBuf.append(b)
            if b == 0xF7 {
                inSysex = false
                if Midi.debug { log("in sysex " + sysexBuf.map { String(format: "%02X", $0) }.joined(separator: " ")) }
                handleSysex(sysexBuf)
            }
            return
        }
        if b >= 0xF8 { return } // realtime
        if b & 0x80 != 0 { runningStatus = b; pending = [b]; return }
        if pending.isEmpty { pending = [runningStatus] }
        pending.append(b)
        let kind = pending[0] & 0xF0
        let need = (kind == 0xC0 || kind == 0xD0) ? 2 : 3
        if pending.count == need { handleShort(pending); pending = [] }
    }

    private func touched() { state.lastFeedback = Date() }

    private func handleShort(_ m: [UInt8]) {
        if Midi.debug { log("in " + m.map { String(format: "%02X", $0) }.joined(separator: " ")) }
        state.lock.lock(); defer { state.lock.unlock() }
        touched()
        let kind = m[0] & 0xF0, ch = Int(m[0] & 0x0F)
        switch kind {
        case 0x90: state.leds[m[1]] = m[2] > 0
        case 0x80: state.leds[m[1]] = false
        case 0xE0: state.faders[ch] = Int(m[1]) | (Int(m[2]) << 7)
        case 0xB0:
            if (0x40...0x49).contains(m[1]) {
                var c = m[2] & 0x3F
                if c < 0x20 { c += 0x40 }
                state.timecode[Int(m[1] - 0x40)] = c
            }
        default: break
        }
    }

    private func handleSysex(_ s: [UInt8]) {
        guard s.count >= 7, Array(s[0..<5]) == MCU.header else { return }
        let cmd = s[5]
        switch cmd {
        case 0x00: // host device query -> host connection query
            send(MCU.header + [0x01] + MCU.serial + [0x00, 0x00, 0x00, 0x00, 0xF7])
        case 0x02: // host connection reply -> confirmation
            send(MCU.header + [0x03] + MCU.serial + [0xF7])
            state.lock.lock(); state.handshakeDone = true; state.lock.unlock()
        case 0x13: // version request
            send(MCU.header + [0x14] + Array("V1.00".utf8) + [0xF7])
        case 0x12: // LCD text
            state.lock.lock(); defer { state.lock.unlock() }
            touched()
            let off = Int(s[6])
            let text = s[7..<(s.count - 1)]
            for (i, ch) in text.enumerated() where off + i < 112 { state.lcd[off + i] = ch }
        default: break
        }
    }
}

// MARK: - Helpers

func parseKey(_ raw: String) -> (root: Int, minor: Bool)? {
    var s = raw.trimmingCharacters(in: .whitespaces).lowercased()
    s = s.replacingOccurrences(of: "♯", with: "#").replacingOccurrences(of: "♭", with: "b")
    let names: [(String, Int)] = [
        ("c#", 1), ("db", 1), ("d#", 3), ("eb", 3), ("f#", 6), ("gb", 6), ("g#", 8), ("ab", 8), ("a#", 10), ("bb", 10),
        ("c", 0), ("d", 2), ("e", 4), ("f", 5), ("g", 7), ("a", 9), ("b", 11),
    ]
    for (n, idx) in names where s.hasPrefix(n) {
        let rest = s.dropFirst(n.count).trimmingCharacters(in: .whitespaces)
        let minor = rest.hasPrefix("m") && !rest.hasPrefix("maj")
        return (idx, minor)
    }
    return nil
}

func loadCommands() -> [String: Int] {
    guard let data = try? Data(contentsOf: Config.commandsFile),
          let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return [:] }
    var out = [String: Int]()
    for (k, v) in obj { if let n = v as? Int, (0...127).contains(n) { out[k] = n } }
    return out
}

struct ToolError: Error { let message: String }

func int(_ args: [String: Any], _ key: String) -> Int? {
    if let v = args[key] as? Int { return v }
    if let v = args[key] as? Double { return Int(v) }
    if let v = args[key] as? String { return Int(v) }
    return nil
}

func double(_ args: [String: Any], _ key: String) -> Double? {
    if let v = args[key] as? Double { return v }
    if let v = args[key] as? Int { return Double(v) }
    if let v = args[key] as? String { return Double(v) }
    return nil
}

// MARK: - Mackie Control plug-in editing helpers

func lcdRows(_ midi: Midi) -> [String] {
    midi.state.lock.lock(); defer { midi.state.lock.unlock() }
    return [String(decoding: midi.state.lcd[0..<56], as: UTF8.self), String(decoding: midi.state.lcd[56..<112], as: UTF8.self)]
}

func lcdCell(_ midi: Midi, row: Int, strip: Int) -> String {
    midi.state.lock.lock(); defer { midi.state.lock.unlock() }
    let start = row * 56 + (strip - 1) * 7
    return String(decoding: midi.state.lcd[start..<(start + 7)], as: UTF8.self).trimmingCharacters(in: .whitespaces)
}

func norm(_ s: String) -> String {
    s.lowercased().filter { !$0.isWhitespace && $0 != "|" && $0 != "." }
}

/// Logic abbreviates parameter names on the 6-char LCD ("Root Note" -> "RooNot", "Scale/Chord Type" -> "Sc/Chr"),
/// so a label matches when its letters appear in order in the full name and the first letters agree.
func labelMatches(_ label: String, _ name: String) -> Bool {
    let l = Array(label.lowercased().filter { $0.isLetter || $0.isNumber })
    let n = Array(name.lowercased().filter { $0.isLetter || $0.isNumber })
    guard l.count >= 2, let f = l.first, f == n.first else { return false }
    var i = 0
    for c in n where i < l.count && c == l[i] { i += 1 }
    return i == l.count
}

/// relative V-Pot turn: positive = clockwise
func turnVPot(_ midi: Midi, strip: Int, by steps: Int) {
    var left = abs(steps)
    while left > 0 {
        let n = min(left, 15)
        let v: UInt8 = steps > 0 ? UInt8(n) : (0x40 | UInt8(n))
        midi.send([0xB0, 0x10 + UInt8(strip - 1), v])
        left -= n
        usleep(60_000)
    }
    usleep(150_000)
}

/// Pages through the open plug-in's parameters (channel left/right) looking for `name` in LCD row 1.
func findParam(_ midi: Midi, name: String, maxPages: Int) -> Int? {
    func scan() -> Int? {
        for s in 1...8 where labelMatches(lcdCell(midi, row: 0, strip: s), name) { return s }
        return nil
    }
    for _ in 0..<maxPages { midi.press(MCU.buttons["channel_left"]!); usleep(120_000) } // back to page 1
    usleep(200_000)
    if let s = scan() { return s }
    for _ in 0..<maxPages {
        midi.press(MCU.buttons["channel_right"]!)
        usleep(300_000)
        if let s = scan() { return s }
    }
    return nil
}

/// Turns one step at a time until LCD row 2 of the strip shows `target`; tries clockwise, then back.
func turnUntil(_ midi: Midi, strip: Int, target: String) throws -> [String: Any] {
    let want = norm(target)
    func hit() -> Bool { norm(lcdCell(midi, row: 1, strip: strip)) == want }
    if hit() { return ["strip": strip, "value": lcdCell(midi, row: 1, strip: strip), "steps": 0] }
    var seen = [String]()
    for i in 1...64 {
        turnVPot(midi, strip: strip, by: 1)
        seen.append(lcdCell(midi, row: 1, strip: strip))
        if hit() { return ["strip": strip, "value": lcdCell(midi, row: 1, strip: strip), "steps": i] }
    }
    for i in 1...128 {
        turnVPot(midi, strip: strip, by: -1)
        if hit() { return ["strip": strip, "value": lcdCell(midi, row: 1, strip: strip), "steps": 64 - i] }
    }
    throw ToolError(message: "value '\(target)' not reached; values seen: \(Array(Set(seen)).sorted())")
}

/// Pitch Correction value lists as Logic shows them on the MCU LCD. Neither parameter wraps around,
/// so we turn hard to the minimum first and then exactly `index` steps up.
let pcRoots = ["None", "C", "C|D", "D", "D|E", "E", "F", "F|G", "G", "G|A", "A", "A|B", "B"]
let pcScaleMajor = 2, pcScaleNaturalMinor = 6 // User, Chromatic, Major, MajPent, MinPent, Maj+b7, NatMinor, …

func selectTrack(_ midi: Midi, named track: String) throws {
    midi.press(MCU.buttons["assign_pan"]!) // mixer view: LCD row 1 = track names
    usleep(400_000)
    for bank in 0..<8 {
        for s in 1...8 {
            let cell = lcdCell(midi, row: 0, strip: s)
            if norm(cell) == norm(track) || labelMatches(cell, track) {
                midi.press(MCU.stripButtonBase["select"]! + UInt8(s - 1))
                usleep(300_000)
                for _ in 0..<bank { midi.press(MCU.buttons["bank_left"]!); usleep(200_000) }
                return
            }
        }
        midi.press(MCU.buttons["bank_right"]!)
        usleep(400_000)
    }
    throw ToolError(message: "track '\(track)' not found on the Mackie Control banks")
}

func setIndexed(_ midi: Midi, param: String, index: Int, span: Int) throws -> String {
    guard let strip = findParam(midi, name: param, maxPages: 4) else {
        throw ToolError(message: "'\(param)' not on the plug-in pages; LCD: \(lcdRows(midi))")
    }
    // Logic drops part of a big relative jump, so go one detent at a time.
    for _ in 0..<(span + 2) { midi.send([0xB0, 0x10 + UInt8(strip - 1), 0x41]); usleep(40_000) }
    for _ in 0..<index { midi.send([0xB0, 0x10 + UInt8(strip - 1), 0x01]); usleep(40_000) }
    usleep(300_000)
    return lcdCell(midi, row: 1, strip: strip)
}

func tuneViaPlugin(_ midi: Midi, root: Int, minor: Bool, track: String, slot: Int) throws -> [String: Any] {
    try selectTrack(midi, named: track)
    midi.press(MCU.buttons["assign_plugin"]!)
    usleep(400_000)
    let inserts = lcdRows(midi)
    midi.press(0x20 + UInt8(slot - 1))
    usleep(500_000)
    var rootShown = try setIndexed(midi, param: "Root Note", index: root + 1, span: pcRoots.count)
    if norm(rootShown) != norm(pcRoots[root + 1]), let s = findParam(midi, name: "Root Note", maxPages: 4) {
        rootShown = (try turnUntil(midi, strip: s, target: pcRoots[root + 1]))["value"] as? String ?? rootShown
    }
    _ = try setIndexed(midi, param: "Scale/Chord Type", index: minor ? pcScaleNaturalMinor : pcScaleMajor, span: 48)
    // re-read through the parameter page: right after a turn Logic shows the long name/value across two cells
    usleep(800_000)
    let scaleShown = findParam(midi, name: "Scale/Chord Type", maxPages: 4).map { lcdCell(midi, row: 1, strip: $0) } ?? ""
    let rootOK = norm(rootShown) == norm(pcRoots[root + 1])
    let scaleOK = norm(scaleShown).hasPrefix(minor ? "na" : "maj")
    if !rootOK || !scaleOK {
        throw ToolError(message: "Logic shows root '\(rootShown)' / scale '\(scaleShown)', expected '\(pcRoots[root + 1])' / \(minor ? "Natural minor" : "Major"); inserts: \(inserts)")
    }
    return ["track": track, "slot": slot, "root": rootShown, "scale": scaleShown, "verified": true]
}

/// Current bar from Logic's position display (works when the display is in Bars/Beats mode).
func currentBar(_ midi: Midi) -> Int? {
    midi.state.lock.lock(); defer { midi.state.lock.unlock() }
    let tc = String(midi.state.timecode.reversed().map { Character(UnicodeScalar($0)) })
    return tc.split(separator: " ").first.flatMap { Int($0) }
}

/// Jog wheel one detent at a time (Logic moves the playhead one bar per detent and drops
/// fast bursts), waiting for the position display to confirm each step.
func locateBar(_ midi: Midi, bar target: Int) throws -> [String: Any] {
    guard target >= 1 else { throw ToolError(message: "bar must be >= 1") }
    var steps = 0
    for _ in 0..<2000 {
        guard let now = currentBar(midi) else {
            throw ToolError(message: "position display not readable (Bars/Beats mode needed); got '\(midi.state.snapshot()["position_display"] ?? "")'")
        }
        if now == target { return ["bar": now, "steps": steps, "verified": true] }
        midi.send([0xB0, 0x3C, now < target ? 0x01 : 0x41])
        steps += 1
        let deadline = Date().addingTimeInterval(1.0)
        while Date() < deadline, currentBar(midi) == now { usleep(20_000) }
        usleep(120_000)
    }
    throw ToolError(message: "gave up after \(steps) steps at bar \(currentBar(midi) ?? -1)")
}

// MARK: - Tools

let tools: [[String: Any]] = [
    [
        "name": "locate",
        "description": "Move the playhead to the start of `bar` (Mackie Control jog wheel, one bar per detent, each step confirmed from Logic's position display). Needs the display in Bars/Beats.",
        "inputSchema": ["type": "object", "properties": ["bar": ["type": "integer", "minimum": 1]], "required": ["bar"]],
    ],
    [
        "name": "plugin_open",
        "description": "Mackie Control plug-in mode: opens insert `slot` (1-8) of the SELECTED track for editing (select the track first with strip select). No Controller Assignments needed; works for any plug-in. Returns the LCD.",
        "inputSchema": ["type": "object", "properties": ["slot": ["type": "integer", "minimum": 1, "maximum": 8]], "required": ["slot"]],
    ],
    [
        "name": "plugin_param",
        "description": "In an open plug-in (plugin_open), find parameter `name` on the LCD pages and either turn it by `turn` steps or turn it until the LCD shows `target` (e.g. name \"Root Note\", target \"D#\"; name \"Response\", target \"0 ms\"). Returns the reached value.",
        "inputSchema": ["type": "object", "properties": [
            "name": ["type": "string"], "target": ["type": "string"], "turn": ["type": "integer"], "max_pages": ["type": "integer"],
        ], "required": ["name"]],
    ],
    [
        "name": "vpot",
        "description": "Low-level Mackie Control V-Pot on strip 1-8: `turn` (+/- steps) and/or `press`. Returns the LCD.",
        "inputSchema": ["type": "object", "properties": [
            "strip": ["type": "integer", "minimum": 1, "maximum": 8], "turn": ["type": "integer"], "press": ["type": "boolean"],
        ], "required": ["strip"]],
    ],
    [
        "name": "transport",
        "description": "Logic transport over MMC (no window, no focus). action: play | stop | record | pause | rewind | ffwd | locate. locate needs `seconds` (project time from bar 1; Logic's project start must be at SMPTE `start_hours`:00:00:00, default 1) and uses `fps` (24|25|30, default 25). Requires Logic: Project Settings > Synchronization > MIDI > Listen to MMC Input.",
        "inputSchema": ["type": "object", "properties": [
            "action": ["type": "string", "enum": ["play", "stop", "record", "pause", "rewind", "ffwd", "locate"]],
            "seconds": ["type": "number"], "start_hours": ["type": "integer"], "fps": ["type": "integer"],
        ], "required": ["action"]],
    ],
    [
        "name": "tune",
        "description": "Set the key of Logic's Pitch Correction. key like \"F#m\", \"Eb\", \"D# minor\", \"C major\" (minor = natural minor). Default `via: \"plugin\"` needs no setup: over Mackie Control it selects `track` (default \"Vox\", matched against the LCD track names), opens insert `slot` (default 1) and sets Root Note / Scale, reading the values back from Logic's LCD. `via: \"cc\"` instead sends CC20 (root) / CC21 (scale) on channel 16 for users who learned those Controller Assignments.",
        "inputSchema": ["type": "object", "properties": [
            "key": ["type": "string"], "track": ["type": "string"], "slot": ["type": "integer", "minimum": 1, "maximum": 8],
            "via": ["type": "string", "enum": ["plugin", "cc"]],
        ], "required": ["key"]],
    ],
    [
        "name": "strip",
        "description": "Press a Mackie Control strip button. strip 1-8 is the position in the current MCU bank. button: select | mute | solo | arm. Buttons toggle; check `status` for the LED state afterwards.",
        "inputSchema": ["type": "object", "properties": [
            "strip": ["type": "integer", "minimum": 1, "maximum": 8],
            "button": ["type": "string", "enum": ["select", "mute", "solo", "arm"]],
        ], "required": ["strip", "button"]],
    ],
    [
        "name": "fader",
        "description": "Move a Mackie Control fader. strip 1-8 (current bank) or 9 for master. value 0.0-1.0 of fader travel (Logic's MCU curve; ~0.77 is about 0 dB). Readback in `status`.",
        "inputSchema": ["type": "object", "properties": [
            "strip": ["type": "integer", "minimum": 1, "maximum": 9],
            "value": ["type": "number", "minimum": 0, "maximum": 1],
        ], "required": ["strip", "value"]],
    ],
    [
        "name": "button",
        "description": "Press a Mackie Control global button: " + MCU.buttons.keys.sorted().joined(separator: ", ") + ".",
        "inputSchema": ["type": "object", "properties": ["name": ["type": "string", "enum": MCU.buttons.keys.sorted()]], "required": ["name"]],
    ],
    [
        "name": "command",
        "description": "Trigger a Logic menu/key command that was learned once as a Controller Assignment on a note (MIDI channel 15). Mapping file: ~/.config/logic-midi-mcp/commands.json {\"name\": note}. Call with no name to list.",
        "inputSchema": ["type": "object", "properties": ["name": ["type": "string"]]],
    ],
    [
        "name": "cc",
        "description": "Send a raw control change (for other learned assignments). channel 1-16.",
        "inputSchema": ["type": "object", "properties": [
            "controller": ["type": "integer", "minimum": 0, "maximum": 127],
            "value": ["type": "integer", "minimum": 0, "maximum": 127],
            "channel": ["type": "integer", "minimum": 1, "maximum": 16],
        ], "required": ["controller", "value", "channel"]],
    ],
    [
        "name": "status",
        "description": "What Logic reports back over Mackie Control: LCD rows (track names / values), position display, strip LEDs (rec/solo/mute/select), fader positions, transport LEDs. Empty until Logic's Mackie Control surface is set up on this server's ports.",
        "inputSchema": ["type": "object", "properties": [:]],
    ],
]

func callTool(_ name: String, _ args: [String: Any], midi: Midi) throws -> Any {
    switch name {
    case "transport":
        let action = args["action"] as? String ?? ""
        let mmc: [String: UInt8] = ["stop": 0x01, "play": 0x02, "ffwd": 0x04, "rewind": 0x05, "record": 0x06, "pause": 0x09]
        if action == "locate" {
            guard let secs = double(args, "seconds"), secs >= 0 else { throw ToolError(message: "locate needs seconds >= 0") }
            let fps = int(args, "fps") ?? 25
            let rate: UInt8 = ["24": 0, "25": 1, "30": 3][String(fps)] ?? 1
            let total = secs + Double((int(args, "start_hours") ?? 1) * 3600)
            let h = Int(total / 3600), m = Int(total.truncatingRemainder(dividingBy: 3600) / 60)
            let sec = Int(total.truncatingRemainder(dividingBy: 60))
            let fracFrames = (total - floor(total)) * Double(fps)
            let fr = Int(fracFrames), sf = Int(((fracFrames - floor(fracFrames)) * 100).rounded())
            midi.send([0xF0, 0x7F, 0x7F, 0x06, 0x44, 0x06, 0x01,
                       (rate << 5) | UInt8(h & 0x1F), UInt8(m), UInt8(sec), UInt8(fr), UInt8(min(sf, 99)), 0xF7])
            return "located to \(secs)s (\(h):\(m):\(sec):\(fr).\(sf) @\(fps)fps)"
        }
        guard let c = mmc[action] else { throw ToolError(message: "unknown action \(action)") }
        midi.send([0xF0, 0x7F, 0x7F, 0x06, c, 0xF7])
        return "sent MMC \(action)"
    case "tune":
        guard let key = args["key"] as? String, let k = parseKey(key) else { throw ToolError(message: "can't parse key") }
        if (args["via"] as? String ?? "plugin") == "plugin" {
            return try tuneViaPlugin(midi, root: k.root, minor: k.minor,
                                     track: args["track"] as? String ?? "Vox", slot: int(args, "slot") ?? 1)
        }
        let rootValue = UInt8(((Double(k.root + 1) * 127.0) / 12.0).rounded())
        let scaleValue: UInt8 = k.minor ? 18 : 6
        midi.send([0xB0 | Config.tuneChannel, Config.tuneRootCC, rootValue])
        usleep(20_000)
        midi.send([0xB0 | Config.tuneChannel, Config.tuneScaleCC, scaleValue])
        return "tune -> \(key): CC\(Config.tuneRootCC)=\(rootValue), CC\(Config.tuneScaleCC)=\(scaleValue) (\(k.minor ? "natural minor" : "major"))"
    case "strip":
        guard let s = int(args, "strip"), (1...8).contains(s),
              let b = args["button"] as? String, let base = MCU.stripButtonBase[b] else { throw ToolError(message: "bad strip/button") }
        midi.press(base + UInt8(s - 1))
        usleep(150_000)
        return midi.state.snapshot()["strips"].map { ($0 as! [[String: Any]])[s - 1] } as Any
    case "fader":
        guard let s = int(args, "strip"), (1...9).contains(s), let v = double(args, "value") else { throw ToolError(message: "bad fader args") }
        let ch = UInt8(s - 1), val = Int((min(max(v, 0), 1) * 16383).rounded())
        midi.send([0x90, 0x68 + ch, 0x7F]) // touch
        midi.send([0xE0 | ch, UInt8(val & 0x7F), UInt8(val >> 7)])
        usleep(50_000)
        midi.send([0x90, 0x68 + ch, 0x00]) // release
        usleep(150_000)
        return "fader \(s) -> \(v)"
    case "button":
        guard let n = args["name"] as? String, let note = MCU.buttons[n] else { throw ToolError(message: "unknown button") }
        midi.press(note)
        return "pressed \(n)"
    case "command":
        let cmds = loadCommands()
        guard let n = args["name"] as? String, !n.isEmpty else { return ["commands": cmds, "file": Config.commandsFile.path] }
        guard let note = cmds[n] else { throw ToolError(message: "no command \(n) in \(Config.commandsFile.path)") }
        midi.press(UInt8(note), channel: Config.commandChannel)
        return "triggered \(n) (note \(note), ch 15)"
    case "cc":
        guard let c = int(args, "controller"), let v = int(args, "value"), let ch = int(args, "channel"),
              (0...127).contains(c), (0...127).contains(v), (1...16).contains(ch) else { throw ToolError(message: "bad cc args") }
        midi.send([0xB0 | UInt8(ch - 1), UInt8(c), UInt8(v)])
        return "CC\(c)=\(v) ch\(ch)"
    case "status":
        return midi.state.snapshot()
    case "locate":
        guard let b = int(args, "bar") else { throw ToolError(message: "bar required") }
        return try locateBar(midi, bar: b)
    case "vpot":
        guard let s = int(args, "strip"), (1...8).contains(s) else { throw ToolError(message: "strip 1-8") }
        if let t = int(args, "turn"), t != 0 { turnVPot(midi, strip: s, by: t) }
        if args["press"] as? Bool == true { midi.press(0x20 + UInt8(s - 1)); usleep(250_000) }
        return lcdRows(midi)
    case "plugin_open":
        guard let slot = int(args, "slot"), (1...8).contains(slot) else { throw ToolError(message: "slot 1-8") }
        midi.press(MCU.buttons["assign_plugin"]!)
        usleep(300_000)
        let list = lcdRows(midi)
        midi.press(0x20 + UInt8(slot - 1))
        usleep(400_000)
        return ["insert_list": list, "now": lcdRows(midi)]
    case "plugin_param":
        guard let name = args["name"] as? String, !name.isEmpty else { throw ToolError(message: "name required") }
        guard let strip = findParam(midi, name: name, maxPages: int(args, "max_pages") ?? 8) else {
            throw ToolError(message: "parameter '\(name)' not found on the plug-in pages; LCD: \(lcdRows(midi))")
        }
        if let t = int(args, "turn"), t != 0 { turnVPot(midi, strip: strip, by: t) }
        if let target = args["target"] as? String, !target.isEmpty {
            return try turnUntil(midi, strip: strip, target: target)
        }
        return ["strip": strip, "name": lcdCell(midi, row: 0, strip: strip), "value": lcdCell(midi, row: 1, strip: strip)]
    default:
        throw ToolError(message: "unknown tool \(name)")
    }
}

// MARK: - JSON-RPC loop

func write(_ obj: [String: Any]) {
    guard let data = try? JSONSerialization.data(withJSONObject: obj) else { return }
    FileHandle.standardOutput.write(data + Data([0x0A]))
}

func text(_ value: Any) -> String {
    if let s = value as? String { return s }
    if JSONSerialization.isValidJSONObject(value),
       let d = try? JSONSerialization.data(withJSONObject: value, options: [.prettyPrinted, .sortedKeys]) {
        return String(decoding: d, as: UTF8.self)
    }
    return "\(value)"
}

let midi: Midi
do { midi = try Midi() } catch { log("MIDI init failed: \(error)"); exit(1) }
log("ports up: out='\(Config.outPortName)' in='\(Config.inPortName)'")
midi.announce()

while let line = readLine(strippingNewline: true) {
    guard !line.isEmpty, let data = line.data(using: .utf8),
          let msg = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { continue }
    let id = msg["id"]
    let method = msg["method"] as? String ?? ""
    let params = msg["params"] as? [String: Any] ?? [:]
    guard let id else { continue } // notification

    switch method {
    case "initialize":
        write(["jsonrpc": "2.0", "id": id, "result": [
            "protocolVersion": params["protocolVersion"] as? String ?? "2025-06-18",
            "capabilities": ["tools": [:]],
            "serverInfo": ["name": "logic-midi", "version": "0.1.0"],
            "instructions": "Drives Logic Pro over MIDI only (Mackie Control, MMC, learned CC/note assignments). Never touches windows or the screen. Logic gives no acknowledgement for MIDI; use `status` (Mackie Control feedback) to check results.",
        ]])
    case "ping":
        write(["jsonrpc": "2.0", "id": id, "result": [:]])
    case "tools/list":
        write(["jsonrpc": "2.0", "id": id, "result": ["tools": tools]])
    case "tools/call":
        let name = params["name"] as? String ?? ""
        let args = params["arguments"] as? [String: Any] ?? [:]
        do {
            let r = try callTool(name, args, midi: midi)
            write(["jsonrpc": "2.0", "id": id, "result": ["content": [["type": "text", "text": text(r)]]]])
        } catch let e as ToolError {
            write(["jsonrpc": "2.0", "id": id, "result": ["content": [["type": "text", "text": e.message]], "isError": true]])
        } catch {
            write(["jsonrpc": "2.0", "id": id, "result": ["content": [["type": "text", "text": "\(error)"]], "isError": true]])
        }
    default:
        write(["jsonrpc": "2.0", "id": id, "error": ["code": -32601, "message": "method not found: \(method)"]])
    }
}
