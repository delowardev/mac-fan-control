import CSMC
import Foundation

let usage = """
Usage: fan [command]

  fan                             Open the live screen
  fan status [--watch]            Fan speeds and key temperatures
  fan sensors [--all] [--watch]   Temperatures by group, or every sensor

  sudo fan smart [--for 1h]       Speed up sooner as your Mac heats up
  sudo fan max [--for 30m]        Full speed
  sudo fan set <speed> [--for 30m] [--fan 1]
  sudo fan auto                   Give control back to macOS

  fan --version

Speeds are a percentage of each fan's range (0% is its minimum, not off) or an RPM.
Durations look like 90s, 30m or 1h30m. When time is up, the fans go back to auto.
Smart runs for 1h and max for 30m unless you say otherwise. --for none means no timer.
"""

// MARK: Status and sensors

func statusText(_ hardware: Hardware) throws -> String {
    statusLines(try hardware.fans(), hardware.temperatures()).joined(separator: "\n")
}

func statusLines(_ fans: [Fan], _ readings: [Reading], running: String? = nil) -> [String] {
    let manual = fans.filter(\.isManual)
    var mode = paint("Auto", .green)
    if manual.count == fans.count { mode = paint("Manual", .yellow) }
    else if !manual.isEmpty { mode = paint("Manual (\(manual.map(\.name).joined(separator: ", ")) only)", .yellow) }
    if let running { mode += " · \(paint(running, .bold))" }

    var lines = ["\(paint("Mode", .dim))   \(mode)", ""]
    for fan in fans {
        let percent = fan.limits.percent(rpm: fan.actual), filled = percent / 5
        // Blocks slightly shorter than the line keep the bars apart, but only color tells full from empty.
        let (full, empty) = style.enabled ? ("▇", "▇") : ("█", "░")
        let bar = paint(String(repeating: full, count: filled), .cyan) + paint(String(repeating: empty, count: 20 - filled), .track)
        let numbers = String(format: "%3d%%  %5.0f", percent, fan.actual)
        let range = String(format: "(%.0f–%.0f)", fan.limits.min, fan.limits.max)
        lines.append("\(fan.name)  \(bar) \(numbers) \(paint("RPM  \(range)", .dim))")
    }
    let temperatures = grouped(readings).map {
        "\(paint($0.group.rawValue, .dim)) \(style.temperature($0.hottest, $0.group))"
    }
    if !temperatures.isEmpty { lines += ["", temperatures.joined(separator: "   ")] }
    return lines
}

func sensorsText(_ readings: [Reading], all: Bool) throws -> String {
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

// MARK: Control

func requireRoot(_ arguments: [String]) throws {
    guard geteuid() == 0 else {
        throw Failure("Changing the fans needs admin rights. Run: sudo fan \(arguments.joined(separator: " "))")
    }
}

/// A warning if another app may be setting the fans too.
func otherAppWarning() -> String? {
    let search = Process()
    search.executableURL = URL(fileURLWithPath: "/usr/bin/pgrep")
    // Matches the app itself, not its helper, which keeps running after the app quits.
    search.arguments = ["-x", "Macs Fan Control"]
    search.standardOutput = FileHandle.nullDevice
    search.standardError = FileHandle.nullDevice
    guard (try? search.run()) != nil else { return nil }
    search.waitUntilExit()
    return search.terminationStatus == 0 ? "Macs Fan Control is open and may override this. Quit it if the fans don't follow." : nil
}

func warnAboutOtherApp() {
    if let warning = otherAppWarning() { printError(warning, symbol: "!", color: .yellow) }
}

func restoreAll(_ hardware: Hardware) throws {
    warnAboutOtherApp()
    try hardware.restoreAuto(hardware.fans().map(\.index))
    print("\(paint("✓", .green)) macOS is controlling the fans again")
}

/// Runs a mode, or a fixed speed when there's no mode. Smart always waits here; the others wait only with a timer.
func control(_ hardware: Hardware, _ arguments: [String], mode: Mode?, speed: Speed, fanNumber: Int?, seconds: Int?,
             live: Bool, staysStill: Bool) throws {
    let fans = try hardware.fans(), isSmart = mode == .smart, label = mode?.title ?? speed.label
    if let fanNumber, !fans.contains(where: { $0.index == fanNumber - 1 }) {
        throw Failure("There's no fan \(fanNumber). This Mac has \(fans.count).")
    }
    let chosen = fans.filter { fanNumber == nil || $0.index == fanNumber! - 1 }
    let rpms = try targets(for: speed, limits: chosen.map(\.limits))
    let wanted = isSmart ? [:] : Dictionary(uniqueKeysWithValues: zip(chosen.map(\.index), rpms))
    try requireRoot(arguments)

    // Must come before the first write, so nothing can end the process with the fans in manual.
    term_catch_signals()
    var screen: LiveScreen?, status = LiveScreen.Run(mode: mode, label: label, secondsLeft: seconds)
    if live, isSmart || seconds != nil {
        status.warning = otherAppWarning().map { "! \($0)" }
        let ready = try LiveScreen(hardware, showing: status, staysStill: staysStill)
        // Also before the first write, because this waits for the terminal.
        if term_raw_on() { screen = ready }
    } else {
        warnAboutOtherApp()
    }
    defer { term_raw_off() }

    if isSmart {
        // Smart starts from auto, so take back any fixed speed set earlier.
        try hardware.restoreAuto(chosen.filter(\.isManual).map(\.index))
    } else {
        try hardware.apply(wanted)
        guard seconds != nil else {
            let summary = chosen.map { "\($0.name) \(Int(wanted[$0.index]!)) RPM" }.joined(separator: ", ")
            print("\(paint("✓", .green)) \(paint(label, .bold)): \(summary)")
            print(paint("  Stays until you run \"sudo fan auto\". There's no overheating check without --for.", .dim))
            return
        }
    }
    try hold(hardware, chosen, wanted, smart: isSmart ? SmartSpeed() : nil, label: label, seconds: seconds, screen: screen, status: status)
}

/// Waits for the end of a run, then gives back every fan that is still ours.
/// Smart changes the speed as it goes. A fixed speed changes only if the CPU overheats: then the fans go to full
/// speed for the rest of the run, because auto could be slower.
func hold(_ hardware: Hardware, _ chosen: [Fan], _ wanted: [Int: Double], smart: SmartSpeed?, label: String, seconds: Int?,
          screen: LiveScreen?, status: LiveScreen.Run) throws {
    let full = Dictionary(uniqueKeysWithValues: chosen.map { ($0.index, $0.limits.max) })
    var wanted = wanted, smart = smart, label = label, spedUp = false, status = status, cancelled = false
    let isTerminal = isatty(STDOUT_FILENO) == 1
    screen?.startDrawing()
    // ContinuousClock keeps counting while the Mac sleeps.
    let timer = ContinuousClock(), end = seconds.map { timer.now + .seconds($0) }
    var hotChecks = 0, missingChecks = 0, reason: Outcome?
    if !isTerminal { print("\(label): \(seconds.map { "back to auto in \(clock($0))" } ?? "no timer")"); fflush(stdout) }

    /// If a change fails partway, no fan may stay at a speed nobody is watching.
    func change(to speeds: [Int: Double]) throws {
        do {
            if speeds.isEmpty { try hardware.restoreAuto(Array(wanted.keys)) } else { try hardware.apply(speeds) }
            wanted = speeds
        } catch {
            defer { screen?.stopDrawing(); if screen != nil { emit("\u{1B}[H\u{1B}[J") } }
            try hardware.restoreAuto(chosen.map(\.index))
            throw error
        }
    }

    while true {
        let left = end.map { Int((timer.now.duration(to: $0) / .seconds(1)).rounded(.up)) }
        let cpu = hardware.hottest([.cpu])
        missingChecks = cpu == nil ? missingChecks + 1 : 0
        hotChecks = (cpu ?? 0) >= overheatLimit ? hotChecks + 1 : 0
        let fans = chosen.map { fan in wanted[fan.index].map { hardware.ownership(fan.index, rpm: $0) } ?? hardware.autoOwnership(fan.index) }
        reason = outcome(stopRequested: cancelled || term_stop_requested(), secondsLeft: left, fans: fans,
                         missingChecks: missingChecks)
        if reason != nil { break }

        if smart != nil {
            // Without a CPU reading, keep the current speed until it's back or the run gives up.
            if cpu != nil, let hottest = hardware.hottest([.cpu, .gpu]) {
                let percent = smart!.next(hottest)
                let speeds = percent.map { percent in Dictionary(uniqueKeysWithValues: chosen.map { ($0.index, $0.limits.rpm(percent: percent)) }) } ?? [:]
                // On auto a fan's target is what macOS is aiming for, so don't take over just to slow it down.
                let macOSIsFaster = wanted.isEmpty && !speeds.isEmpty
                    && ((try? hardware.fans())?.allSatisfy { $0.target >= speeds[$0.index] ?? 0 } ?? false)
                if speeds != wanted, !macOSIsFaster { try change(to: speeds) }
                status.detail = !wanted.isEmpty ? "\(smart!.isHolding ? "holding" : "now at") \(percent!)%" : macOSIsFaster ? "macOS is already faster"
                    : hottest >= SmartSpeed.start ? "checking the temperature" : "cool, so macOS controls the fans"
            }
        } else if hotChecks >= patience, wanted != full {
            try change(to: full)
            spedUp = true
            label += " → 100%, CPU hot"
            status.label += " → 100%, CPU hot"
            status.spedUp = true
            if !isTerminal { print("The CPU stayed at \(Int(overheatLimit))° or more, so the fans are at full speed."); fflush(stdout) }
        }

        if let screen {
            status.secondsLeft = left
            screen.update(status)
            cancelled = screen.waitForCancel()
            continue
        }

        // Skipping frames while output is paused keeps a blocked terminal from freezing the timer.
        if isTerminal, term_can_write() {
            let temperature = cpu.map { style.temperature($0, .cpu) } ?? "–"
            let time = left.map { "back to auto in \(paint(clock($0), spedUp ? .hot : $0 <= 60 ? .late : .timer))" } ?? "no timer"
            let line = "  \(paint(label, .bold))\(smart == nil ? "" : " · \(status.detail)") · CPU \(temperature) · \(time)"
            let hint = "   " + shortcuts([("Ctrl-C", "stop")])
            var columns: Int32 = 0, rows: Int32 = 0
            term_size(&columns, &rows)
            emit("\r\u{1B}[K" + clip(visibleWidth(line + hint) < Int(columns) ? line + hint : line, Int(columns) - 1))
        }
        for _ in 0..<10 where !term_stop_requested() { usleep(100_000) }
    }

    // Another command may be partway through changing the fans one by one, so let it finish.
    if reason == .changedElsewhere { usleep(500_000) }
    // Restore before printing: the terminal may already be gone.
    let ours = wanted.filter { hardware.ownership($0.key, rpm: $0.value) != .changed }.map(\.key)
    let restored = Result { try hardware.restoreAuto(ours) }
    if let screen {
        screen.stopDrawing()
        term_raw_off()
        // The screen that started this run draws over a normal ending, but waits for a failure to be read.
        if case .success = restored, reason == .stopped || (reason == .timeUp && !spedUp) { return }
        emit("\u{1B}[H\u{1B}[J\u{1B}[?25h")
        try restored.get()
        if reason == .timeUp { throw Failure("Time's up and the fans are back on auto. The CPU stayed at \(Int(overheatLimit))° or more, so they ran at full speed.") }
        if reason == .changedElsewhere { throw Failure("Something else changed the fans, so this stopped and left that change alone.") }
    }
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
    case .changedElsewhere: printError("Something else changed the fans, so this stopped and left that change alone.", symbol: "!", color: .yellow)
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
        if interactive { try LiveScreen(hardware).run() } else { print(try statusText(hardware)) }
    case "help", "--help", "-h":
        print((header + ["", usage]).joined(separator: "\n"))
    case "status":
        let parsed = try Arguments(rest, flags: ["--watch"])
        try parsed.expect(0, "fan status [--watch]")
        let hardware = try Hardware()
        try show(watch: parsed.flags.contains("--watch")) { try statusText(hardware) }
    case "sensors":
        let parsed = try Arguments(rest, flags: ["--all", "--watch"])
        try parsed.expect(0, "fan sensors [--all] [--watch]")
        let hardware = try Hardware()
        try show(watch: parsed.flags.contains("--watch")) { try sensorsText(hardware.temperatures(), all: parsed.flags.contains("--all")) }
    case "use", "preset":
        throw Failure("Presets were replaced by modes. Use: sudo fan smart, sudo fan max or sudo fan set 60%")
    case "--version", "version":
        print("fan \(version)")
    case "smart", "max", "set":
        try requireTestedChip(currentChip())
        let mode = Mode(rawValue: arguments[0])
        // The live screen adds these flags to keep itself on screen during a run.
        let parsed = try Arguments(rest, flags: ["--live", "--still", "--plain"], values: mode == nil ? ["--for", "--fan"] : ["--for"])
        try parsed.expect(mode == nil ? 1 : 0, mode.map { "sudo fan \($0.rawValue) [--for \($0.defaultTimer!)]" } ?? "sudo fan set <speed> [--for 30m] [--fan 1]")
        if parsed.flags.contains("--plain") { setenv("NO_COLOR", "1", 1) }
        let seconds = try parseTimer(parsed.values["--for"] ?? mode?.defaultTimer ?? "none")
        let fanNumber = try parsed.values["--fan"].map { text -> Int in
            guard let number = Int(text), number > 0 else { throw Failure("--fan needs a number, such as 1.") }
            return number
        }
        try control(Hardware(), arguments, mode: mode, speed: mode == nil ? Speed(parsed.words[0]) : .percent(100), fanNumber: fanNumber,
                    seconds: seconds, live: parsed.flags.contains("--live"), staysStill: parsed.flags.contains("--still"))
    case "auto":
        try Arguments(rest).expect(0, "sudo fan auto")
        try requireRoot(arguments)
        try restoreAll(Hardware())
    default:
        throw Failure("Unknown command \"\(arguments[0])\". See: fan help")
    }
}
