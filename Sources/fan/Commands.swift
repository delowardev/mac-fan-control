import CSMC
import Foundation

let usage = """
Usage: fan [command]

  fan                             Open the menu
  fan status [--watch]            Fan speeds and key temperatures
  fan sensors [--all] [--watch]   Temperatures by group, or every sensor
  fan preset list
  fan preset add <name> <speed%>  Create or change a preset
  fan preset delete <name>

  sudo fan use <preset> [--for 30m]
  sudo fan set <speed> [--for 30m] [--fan 1]
  sudo fan auto                   Give control back to macOS

  fan --version

Speeds are a percentage of each fan's range (0% is its minimum, not off) or an RPM.
Durations look like 90s, 30m or 1h30m. When time is up, the fans go back to auto.
"""

// MARK: Status and sensors

func statusText(_ hardware: Hardware) throws -> String {
    let fans = try hardware.fans()
    let manual = fans.filter(\.isManual)
    var mode = paint("Auto", .green)
    if manual.count == fans.count { mode = paint("Manual", .yellow) }
    else if !manual.isEmpty { mode = paint("Manual (\(manual.map(\.name).joined(separator: ", ")) only)", .yellow) }

    var lines = ["\(paint("Mode", .dim))   \(mode)", ""]
    for fan in fans {
        let percent = fan.limits.percent(rpm: fan.actual), filled = percent / 5
        let bar = paint(String(repeating: "█", count: filled), .cyan) + paint(String(repeating: "░", count: 20 - filled), .dim)
        let numbers = String(format: "%3d%%  %5.0f", percent, fan.actual)
        let range = String(format: "(%.0f–%.0f)", fan.limits.min, fan.limits.max)
        lines.append("\(fan.name)  \(bar) \(numbers) \(paint("RPM  \(range)", .dim))")
    }
    let temperatures = grouped(hardware.temperatures()).map {
        "\(paint($0.group.rawValue, .dim)) \(style.temperature($0.hottest, $0.group))"
    }
    if !temperatures.isEmpty { lines += ["", temperatures.joined(separator: "   ")] }
    return lines.joined(separator: "\n")
}

func sensorsText(_ hardware: Hardware, all: Bool) throws -> String {
    let readings = hardware.temperatures()
    guard !readings.isEmpty else { throw Failure("No temperature sensors could be read.") }
    if all {
        return readings.sorted { ($1.celsius, $0.key) < ($0.celsius, $1.key) }.map { reading in
            let group = SensorGroup(key: reading.key)
            let value = String(format: "%5.1f°", reading.celsius)
            return "\(reading.key)  \(paint(value, group.map { style.color(reading.celsius, $0) }))  \(paint(group?.rawValue ?? "", .dim))"
        }.joined(separator: "\n")
    }
    return ([paint("           HOTTEST   AVERAGE", .dim)] + grouped(readings).map {
        let hottest = String(format: "%6.1f°", $0.hottest), average = String(format: "%6.1f°", $0.average)
        return "\(pad($0.group.rawValue, 11))\(paint(hottest, style.color($0.hottest, $0.group)))   \(paint(average, style.color($0.average, $0.group)))"
    }).joined(separator: "\n")
}

func show(watch: Bool, _ text: () throws -> String) throws {
    guard watch else { return print(try text()) }
    guard isatty(STDOUT_FILENO) == 1 else { throw Failure("--watch only works in a terminal.") }
    term_catch_signals()
    while !term_stop_requested() {
        emit("\u{1B}[H\u{1B}[2J\(try text())\n\n\(paint("Updates every 2 seconds. Ctrl-C to stop.", .dim))\n")
        for _ in 0..<20 where !term_stop_requested() { usleep(100_000) }
    }
}

// MARK: Presets

func slowestFirst(_ a: (key: String, value: Int), _ b: (key: String, value: Int)) -> Bool {
    (a.value, a.key) < (b.value, b.key)
}

func listPresets(_ hardware: Hardware) throws {
    let presets = try PresetStore.forCurrentUser().load()
    if presets.isEmpty { return print("No presets. Create one with: fan preset add quiet 25%") }
    let limits = try hardware.fans().map(\.limits), width = presets.keys.map(\.count).max() ?? 0
    for (name, percent) in presets.sorted(by: slowestFirst) {
        let rpm = limits.map { String(format: "%.0f", $0.rpm(percent: percent)) }.joined(separator: " / ")
        print("  \(paint(pad(name, width), .bold))  \(String(format: "%3d%%", percent))   \(paint("≈ \(rpm) RPM", .dim))")
    }
}

func addPreset(_ name: String, _ speed: String) throws {
    let store = PresetStore.forCurrentUser()
    try validatePresetName(name)
    guard case .percent(let percent) = try Speed(speed) else { throw Failure("Presets use a percentage, such as 60%.") }
    var presets = try store.load()
    let old = presets.updateValue(percent, forKey: name)
    try store.save(presets)
    print("\(paint("✓", .green)) \(old.map { "Changed \(name) from \($0)% to \(percent)%" } ?? "Created \(name) at \(percent)%")")
}

func deletePreset(_ name: String) throws {
    let store = PresetStore.forCurrentUser()
    var presets = try store.load()
    guard let old = presets.removeValue(forKey: name) else { throw Failure("There's no preset called \"\(name)\".") }
    try store.save(presets)
    print("\(paint("✓", .green)) Deleted \(name) (\(old)%)")
}

func presetPercent(_ name: String) throws -> Int {
    let presets = try PresetStore.forCurrentUser().load()
    guard let percent = presets[name] else {
        let names = presets.keys.sorted().joined(separator: ", ")
        throw Failure("There's no preset called \"\(name)\". \(names.isEmpty ? "Create one with: fan preset add \(name) 50%" : "You have: \(names)")")
    }
    return percent
}

// MARK: Control

func requireRoot(_ arguments: [String]) throws {
    guard geteuid() == 0 else {
        throw Failure("Changing the fans needs admin rights. Run: sudo fan \(arguments.joined(separator: " "))")
    }
}

func warnAboutOtherApp() {
    let search = Process()
    search.executableURL = URL(fileURLWithPath: "/usr/bin/pgrep")
    // Matches the app itself, not its helper, which keeps running after the app quits.
    search.arguments = ["-x", "Macs Fan Control"]
    search.standardOutput = FileHandle.nullDevice
    search.standardError = FileHandle.nullDevice
    guard (try? search.run()) != nil else { return }
    search.waitUntilExit()
    if search.terminationStatus == 0 {
        printError("Macs Fan Control is open and may override this. Quit it if the fans don't follow.", symbol: "!", color: .yellow)
    }
}

func restoreAll(_ hardware: Hardware) throws {
    warnAboutOtherApp()
    try hardware.restoreAuto(hardware.fans().map(\.index))
    print("\(paint("✓", .green)) macOS is controlling the fans again")
}

func control(_ hardware: Hardware, _ arguments: [String], label: String, speed: Speed, fanNumber: Int?, seconds: Int?) throws {
    let fans = try hardware.fans()
    if let fanNumber, !fans.contains(where: { $0.index == fanNumber - 1 }) {
        throw Failure("There's no fan \(fanNumber). This Mac has \(fans.count).")
    }
    let chosen = fans.filter { fanNumber == nil || $0.index == fanNumber! - 1 }
    let rpms = try targets(for: speed, limits: chosen.map(\.limits))
    let wanted = Dictionary(uniqueKeysWithValues: zip(chosen.map(\.index), rpms))
    try requireRoot(arguments)

    warnAboutOtherApp()
    // Must come before the first write, so nothing can end the process with the fans in manual.
    term_catch_signals()
    try hardware.apply(wanted)

    let summary = chosen.map { "\($0.name) \(Int(wanted[$0.index]!)) RPM" }.joined(separator: ", ")
    guard let seconds else {
        print("\(paint("✓", .green)) \(paint(label, .bold)): \(summary)")
        print(paint("  Stays until you run \"sudo fan auto\". There's no overheating check without --for.", .dim))
        return
    }
    let full = Dictionary(uniqueKeysWithValues: chosen.map { ($0.index, $0.limits.max) })
    try hold(hardware, wanted, full: full, label: label, summary: summary, seconds: seconds)
}

/// Waits for the end of a timed run, then gives back every fan that is still ours.
/// If the CPU overheats, the fans go to `full` speed for the rest of the run. Auto could be slower than the preset.
func hold(_ hardware: Hardware, _ wanted: [Int: Double], full: [Int: Double], label: String, summary: String, seconds: Int) throws {
    var wanted = wanted, label = label, spedUp = false
    let isTerminal = isatty(STDOUT_FILENO) == 1
    // ContinuousClock keeps counting while the Mac sleeps.
    let timer = ContinuousClock(), end = timer.now + .seconds(seconds)
    var hotChecks = 0, missingChecks = 0, reason: Outcome?
    if !isTerminal { print("\(label): \(summary), back to auto in \(clock(seconds))"); fflush(stdout) }

    while true {
        let left = Int((timer.now.duration(to: end) / .seconds(1)).rounded(.up))
        let cpu = hardware.hottestCPU()
        missingChecks = cpu == nil ? missingChecks + 1 : 0
        hotChecks = (cpu ?? 0) >= overheatLimit ? hotChecks + 1 : 0
        let fans = wanted.map { hardware.ownership($0.key, rpm: $0.value) }
        reason = outcome(stopRequested: term_stop_requested(), secondsLeft: left, fans: fans,
                         missingChecks: missingChecks)
        if reason != nil { break }

        if hotChecks >= patience, wanted != full {
            do { try hardware.apply(full) } catch {
                // apply only gives back the fans it reached, so make sure none stays at the old speed.
                try hardware.restoreAuto(Array(full.keys))
                throw error
            }
            wanted = full
            spedUp = true
            label += " → 100%, CPU hot"
            if !isTerminal { print("The CPU stayed at \(Int(overheatLimit))° or more, so the fans are at full speed."); fflush(stdout) }
        }

        // Skipping frames while output is paused keeps a blocked terminal from freezing the timer.
        if isTerminal, term_can_write() {
            let time = "back to auto in \(clock(left))", hint = "   (Ctrl-C to stop now)"
            let temperature = cpu.map { String(format: "%.0f°", $0) } ?? "–"
            var columns: Int32 = 0, rows: Int32 = 0
            term_size(&columns, &rows)
            let length = "  \(label) · CPU \(temperature) · \(time)".count
            let fits = length + hint.count < Int(columns)
            emit("\r\u{1B}[K  \(paint(label, .bold)) · CPU \(cpu.map { style.temperature($0, .cpu) } ?? temperature) · "
                + paint(time, left <= 60 ? .yellow : nil) + (fits ? paint(hint, .dim) : ""))
        }
        for _ in 0..<10 where !term_stop_requested() { usleep(100_000) }
    }

    // Another command may be partway through changing the fans one by one, so let it finish.
    if reason == .changedElsewhere { usleep(500_000) }
    // Restore before printing: the terminal may already be gone.
    let ours = wanted.filter { hardware.ownership($0.key, rpm: $0.value) != .changed }.map(\.key)
    let restored = Result { try hardware.restoreAuto(ours) }
    if isTerminal { emit("\r\u{1B}[K") }
    try restored.get()
    if spedUp, isTerminal {
        printError("The CPU stayed at \(Int(overheatLimit))° or more, so the fans ran at full speed.", symbol: "!", color: .yellow)
    }

    switch reason! {
    case .timeUp: print("\(paint("✓", .green)) Time's up. The fans are back on auto.")
    case .stopped: print("\(paint("✓", .green)) Stopped. The fans are back on auto.")
    case .sensorLost: throw Failure("The CPU temperature couldn't be read, so the fans went back to auto.")
    case .fanUnreadable: throw Failure("A fan couldn't be read, so the fans went back to auto.")
    case .changedElsewhere: printError("Something else changed the fans, so the timer stopped and left that change alone.", symbol: "!", color: .yellow)
    }
}

// MARK: Menu

func pickDuration() throws -> [String]? {
    let forever = "until I change it", custom = "custom"
    let choices = ["15m", "30m", "1h", "2h"].map { Choice(name: $0, detail: "Then back to auto") }
        + [Choice(name: custom, detail: "Type a duration"), Choice(name: forever, detail: "No timer and no overheating check")]
    while let choice = try pick("For how long?", choices) {
        if choice.name == forever { return [] }
        if choice.name != custom { return ["--for", choice.name] }
        if let typed = ask("Duration, such as 45m", parse: { _ = try parseDuration($0); return $0 }) { return ["--for", typed] }
    }
    return nil
}

/// Replaces this process with the same program running as root.
func runAsRoot(_ arguments: [String]) throws -> Never {
    guard let path = Bundle.main.executableURL?.resolvingSymlinksInPath().path else { throw Failure("Couldn't find the fan program.") }
    // A second sudo would lose track of whose presets to use, so skip it when already root.
    let command = geteuid() == 0 ? [path] : ["/usr/bin/sudo", "--", path]
    print(paint("$ sudo fan \(arguments.joined(separator: " "))", .dim))
    fflush(stdout)
    // Ignored signals carry over to the new program, so put the defaults back.
    restoreDefaultSignals()
    var argv: [UnsafeMutablePointer<CChar>?] = (command + arguments).map { strdup($0) }
    argv.append(nil)
    execv(command[0], argv)
    throw Failure("Couldn't start \(command[0]).")
}

func menu(_ hardware: Hardware) throws {
    term_catch_signals()
    print("\n\(style.gradient("FAN - Fan control for your Mac"))\n")
    let fans = try hardware.fans()
    let average = fans.map { $0.limits.percent(rpm: $0.actual) }.reduce(0, +) / fans.count
    let mode = fans.contains(where: \.isManual) ? paint("Manual", .yellow) : paint("Auto", .green)
    let cpu = hardware.hottestCPU().map { "    CPU \(style.temperature($0, .cpu))" } ?? ""
    print("Fans \(average)% · \(mode)\(cpu)\n")

    var last: String?
    while let command = try pickOrAct("Select a command", [
        Choice(name: "status", detail: "Fan speeds and key temperatures"),
        Choice(name: "sensors", detail: "Temperatures by group"),
        Choice(name: "presets", detail: "Apply, add, edit or delete presets"),
        Choice(name: "set", detail: "Set a speed once"),
        Choice(name: "auto", detail: "Give control back to macOS"),
        Choice(name: "help", detail: "View all commands and details"),
    ], startAt: last)?.choice?.name {
        last = command
        // The presets and set screens come back here when the user goes back.
        switch command {
        case "status": return print(try statusText(hardware))
        case "sensors": return print(try sensorsText(hardware, all: false))
        case "auto": try runAsRoot(["auto"])
        case "presets": try presetsScreen()
        case "set": try setScreen(fans.map(\.limits))
        default: return print(usage)
        }
    }
}

func setScreen(_ limits: [Limits]) throws {
    try requireTestedChip(currentChip())
    let speeds = ["25%", "40%", "60%", "80%", "100%"].map { Choice(name: $0) } + [Choice(name: "custom", detail: "Type a speed")]
    while var speed = try pick("How fast?", speeds)?.name {
        if speed == "custom" {
            guard let typed = ask("Speed, such as 55% or 3500", parse: { _ = try targets(for: Speed($0), limits: limits); return $0 }) else { continue }
            speed = typed
        }
        if let duration = try pickDuration() { try runAsRoot(["set", speed] + duration) }
    }
}

func presetsScreen() throws {
    let shortcuts = [Shortcut(key: "a", label: "add", needsChoice: false), Shortcut(key: "e", label: "edit"), Shortcut(key: "d", label: "delete")]
    func askSpeed(_ prompt: String) -> String? {
        ask(prompt) { text in
            guard case .percent = try Speed(text) else { throw Failure("Presets use a percentage, such as 60%.") }
            return text
        }
    }
    var last: String?
    while true {
        let choices = try PresetStore.forCurrentUser().load().sorted(by: slowestFirst)
            .map { Choice(name: $0.key, detail: String(format: "%3d%%", $0.value)) }
        guard let picked = try pickOrAct("Presets", choices, enter: "apply", shortcuts: shortcuts, startAt: last) else { return }
        let name = picked.choice?.name
        last = name
        do {
            switch (picked.key, name) {
            case ("a", _):
                guard let new = ask("Name", parse: { try validatePresetName($0); return $0 }), let speed = askSpeed("Speed, such as 60%") else { break }
                try addPreset(new, speed)
                last = new
            case ("e", let name?):
                if let speed = askSpeed("New speed for \(name)") { try addPreset(name, speed) }
            case ("d", let name?):
                if try confirm("Delete \(name)?") { try deletePreset(name) }
            case (_, let name?):
                try requireTestedChip(currentChip())
                if let duration = try pickDuration() { try runAsRoot(["use", name] + duration) }
            default: break
            }
        } catch let failure as Failure {
            printError(failure.message)
        }
    }
}

// MARK: Command line

struct Arguments {
    var words: [String] = []
    var flags: Set<String> = []
    var values: [String: String] = [:]

    init(_ arguments: [String], flags allowedFlags: Set<String> = [], values allowedValues: Set<String> = []) throws {
        var rest = arguments[...]
        while let item = rest.popFirst() {
            if allowedFlags.contains(item) { flags.insert(item) }
            else if allowedValues.contains(item) {
                guard let value = rest.popFirst() else { throw Failure("\(item) needs a value.") }
                values[item] = value
            }
            else if item.hasPrefix("-") { throw Failure("Unknown option \(item). See: fan help") }
            else { words.append(item) }
        }
    }

    func expect(_ count: Int, _ form: String) throws {
        guard words.count == count else { throw Failure("Usage: \(form)") }
    }
}

func run(_ arguments: [String]) throws {
    let rest = Array(arguments.dropFirst())
    switch arguments.first {
    case nil:
        let hardware = try Hardware()
        let interactive = isatty(STDIN_FILENO) == 1 && isatty(STDOUT_FILENO) == 1 && ProcessInfo.processInfo.environment["TERM"] != "dumb"
        if interactive { try menu(hardware) } else { print(try statusText(hardware)) }
    case "help", "--help", "-h":
        print(usage)
    case "status":
        let parsed = try Arguments(rest, flags: ["--watch"])
        try parsed.expect(0, "fan status [--watch]")
        let hardware = try Hardware()
        try show(watch: parsed.flags.contains("--watch")) { try statusText(hardware) }
    case "sensors":
        let parsed = try Arguments(rest, flags: ["--all", "--watch"])
        try parsed.expect(0, "fan sensors [--all] [--watch]")
        let hardware = try Hardware()
        try show(watch: parsed.flags.contains("--watch")) { try sensorsText(hardware, all: parsed.flags.contains("--all")) }
    case "preset":
        let parsed = try Arguments(rest)
        switch parsed.words.first {
        case nil, "list": try listPresets(Hardware())
        case "add":
            try parsed.expect(3, "fan preset add <name> <speed%>")
            try addPreset(parsed.words[1], parsed.words[2])
        case "delete":
            try parsed.expect(2, "fan preset delete <name>")
            try deletePreset(parsed.words[1])
        default: throw Failure("Usage: fan preset list | add <name> <speed%> | delete <name>")
        }
    case "--version", "version":
        print("fan \(version)")
    case "use", "set":
        try requireTestedChip(currentChip())
        let isPreset = arguments[0] == "use"
        let parsed = try Arguments(rest, values: isPreset ? ["--for"] : ["--for", "--fan"])
        try parsed.expect(1, isPreset ? "sudo fan use <preset> [--for 30m]" : "sudo fan set <speed> [--for 30m] [--fan 1]")
        let seconds = try parsed.values["--for"].map(parseDuration)
        let fanNumber = try parsed.values["--fan"].map { text -> Int in
            guard let number = Int(text), number > 0 else { throw Failure("--fan needs a number, such as 1.") }
            return number
        }
        let word = parsed.words[0]
        let speed = isPreset ? Speed.percent(try presetPercent(word)) : try Speed(word)
        try control(Hardware(), arguments, label: isPreset ? "\(word) · \(speed.label)" : speed.label,
                    speed: speed, fanNumber: fanNumber, seconds: seconds)
    case "auto":
        try Arguments(rest).expect(0, "sudo fan auto")
        try requireRoot(arguments)
        try restoreAll(Hardware())
    default:
        throw Failure("Unknown command \"\(arguments[0])\". See: fan help")
    }
}
