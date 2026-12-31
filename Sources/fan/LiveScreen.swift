import CSMC
import Foundation

/// What plain `fan` opens: live readings, the preset list and a shortcut for everything else.
final class LiveScreen {
    private enum Page { case home, sensors, help }

    /// A timed run to show in place of the timer choices.
    struct Run {
        /// Nil for a speed that isn't a preset.
        let preset: String?
        var label: String
        var secondsLeft: Int
        var spedUp = false
        var warning: String?
    }

    private let hardware: Hardware
    private var fans: [Fan] = []
    private var readings: [Reading] = []
    private var presets: [(key: String, value: Int)] = []

    private var page = Page.home
    /// The highlighted preset, or nil for Auto.
    private var selected: String?
    private var lastApplied: String?
    /// Used by Enter. An empty string means no timer.
    private var timers = ["15m", "30m", "1h", "2h", ""]
    private var timer = "30m"
    private var message = ""

    private var showsFan = style.enabled && PresetStore.forCurrentUser().showsAnimation
    /// macOS's Reduce Motion setting keeps the fan still.
    private let staysStill: Bool
    private static let reducesMotion = CFPreferencesCopyAppValue("reduceMotion" as CFString, "com.apple.universalaccess" as CFString) as? Bool ?? false
    private var angle = 0.4
    private var lastTurn = Date()
    private var isTurning = false

    private var timedRun: Run?
    /// The row the last footer was drawn on.
    private var footerRow = 1
    private let lock = NSLock()
    private var isDrawing = false, isFinished = false
    private let drawingEnded = DispatchSemaphore(value: 0)

    init(_ hardware: Hardware) {
        self.hardware = hardware
        staysStill = Self.reducesMotion
    }

    /// Shows a timed run. `staysStill` is passed in because root has its own Reduce Motion setting.
    init(_ hardware: Hardware, showing timedRun: Run, staysStill: Bool) throws {
        self.hardware = hardware
        self.staysStill = staysStill
        self.timedRun = timedRun
        selected = timedRun.preset
        try refresh()
    }

    func run() throws {
        try refresh()
        selected = active
        term_catch_signals()
        guard open() else { return print(statusLines(fans, readings).joined(separator: "\n")) }
        defer { close() }

        var refreshed = Date()
        while true {
            draw()
            guard let key = readKey(timeout: isTurning ? 100 : 2000) else {
                if Date().timeIntervalSince(refreshed) >= 1.9 {
                    try refresh()
                    refreshed = Date()
                }
                continue
            }
            message = ""
            if key == .quit { return }
            if page != .home {
                page = .home
                continue
            }
            if key == .escape || key == .character("q") { return }
            do { try handle(key) } catch let failure as Failure { message = paint("✗ \(failure.message)", .red) }
            if term_stop_requested() { return }
            try refresh()
            refreshed = Date()
        }
    }

    // MARK: Timed runs

    /// Draws on its own thread, so a terminal that stops accepting output can't hold up the run's checks.
    func startDrawing() {
        isDrawing = true
        emit("\u{1B}[?25l")
        Thread.detachNewThread { [self] in
            while true {
                lock.lock()
                let text = isFinished ? nil : frame(), pause: UInt32 = isTurning || (style.trueColor && !staysStill) ? 100_000 : 250_000
                lock.unlock()
                guard let text else { break }
                emit(text)
                usleep(pause)
            }
            drawingEnded.signal()
        }
    }

    func update(_ timedRun: Run) {
        let fans = try? hardware.fans(), readings = hardware.temperatures()
        lock.lock()
        defer { lock.unlock() }
        self.timedRun = timedRun
        if let fans { self.fans = fans }
        self.readings = readings
    }

    func stopDrawing() {
        guard isDrawing else { return }
        isDrawing = false
        lock.lock()
        isFinished = true
        lock.unlock()
        _ = drawingEnded.wait(timeout: .now() + 1)
    }

    /// Waits a second, or until the run is cancelled.
    func waitForCancel() -> Bool {
        let end = Date().addingTimeInterval(1)
        while Date() < end {
            if let key = readKey(timeout: 100), key == .quit || key == .character("q") { return true }
        }
        return false
    }

    // MARK: State

    private var active: String? {
        if let preset = timedRun?.preset { return preset }
        let matches = activePresets(fans, Dictionary(uniqueKeysWithValues: presets.map { ($0.key, $0.value) }))
        return matches.first { $0 == lastApplied } ?? matches.first
    }

    private func refresh() throws {
        fans = try hardware.fans()
        readings = hardware.temperatures()
        presets = try PresetStore.forCurrentUser().load().sorted(by: slowestFirst)
        if let name = selected, !presets.contains(where: { $0.key == name }) { selected = nil }
    }

    private func handle(_ key: Key) throws {
        let names: [String?] = [nil] + presets.map(\.key)
        let row = names.firstIndex(of: selected) ?? 0, step = timers.firstIndex(of: timer) ?? 0
        switch key {
        case .up: selected = names[(row + names.count - 1) % names.count]
        case .down: selected = names[(row + 1) % names.count]
        case .left: timer = timers[(step + timers.count - 1) % timers.count]
        case .right: timer = timers[(step + 1) % timers.count]
        case .enter:
            if let selected { try change(["use", selected]); lastApplied = selected } else { try change(["auto"]) }
        case .character("t"):
            if let typed = ask("Timer, such as 45m", check: { _ = try parseDuration($0) }) {
                if !timers.contains(typed) { timers.insert(typed, at: 0) }
                timer = typed
            }
        case .character("c"):
            let limits = fans.map(\.limits)
            if let speed = ask("Speed, such as 55% or 3500", check: { _ = try targets(for: Speed($0), limits: limits) }) { try change(["set", speed]) }
        case .character("a"):
            guard let name = ask("Name", check: validatePresetName), let speed = askPercent("Speed for \(name), such as 60%") else { return }
            message = try addPreset(name, speed)
            selected = name
        case .character("e"):
            guard let selected else { throw Failure("Choose a preset to edit. Auto is built in.") }
            if let speed = askPercent("New speed for \(selected)") { message = try addPreset(selected, speed) }
        case .character("d"):
            guard let selected else { throw Failure("Choose a preset to delete. Auto is built in.") }
            if confirm("Delete \(selected)? (y/N)") { message = try deletePreset(selected) }
        case .character("f"):
            guard style.enabled else { return }
            try PresetStore.forCurrentUser().setShowsAnimation(!showsFan)
            showsFan.toggle()
        case .character("s"): page = .sensors
        case .character("?"), .character("h"): page = .help
        default: break
        }
    }

    /// Runs a fan command as root. A timed run draws this same screen until it ends.
    private func change(_ command: [String]) throws {
        let isAuto = command == ["auto"]
        if !isAuto { try requireTestedChip(currentChip()) }
        guard let path = Bundle.main.executableURL?.resolvingSymlinksInPath().path else { throw Failure("Couldn't find the fan program.") }
        let isTimed = !isAuto && !timer.isEmpty
        let arguments = command + (isTimed ? ["--for", timer] : [])
        let hidden = isTimed ? ["--live"] + (staysStill ? ["--still"] : []) + (style.enabled ? [] : ["--plain"]) : []
        // A second sudo would lose track of whose presets to use, so skip it when already root.
        let program = (geteuid() == 0 ? [path] : ["/usr/bin/sudo", "--", path]) + arguments + hidden

        // The password is asked for where the shortcuts were.
        draw(footer: "")
        emit("\u{1B}[\(footerRow);1H\u{1B}[J\(paint("$ sudo fan \(arguments.joined(separator: " "))", .dim))\n\u{1B}[?25h")
        term_raw_off()
        var argv: [UnsafeMutablePointer<CChar>?] = program.map { strdup($0) } + [nil]
        let status = term_run(&argv)
        argv.forEach { free($0) }

        _ = term_raw_on()
        emit("\u{1B}[?25l")
        if status != 0, !term_stop_requested() {
            // The reason is on screen, so leave it there until it's been read.
            emit(paint("Press any key to go back.", .dim))
            while readKey(timeout: 60_000) == nil {}
        } else if isTimed {
            try refresh()
            if !fans.contains(where: \.isManual) { message = "\(paint("✓", .green)) The fans are back on auto." }
        }
    }

    // MARK: Questions

    private func ask(_ question: String, check: (String) throws -> Void) -> String? {
        var text = ""
        while true {
            draw(footer: "\(paint(question, .bold)): \(text)▏  \(paint("Enter to save · Esc to cancel", .dim))")
            guard let key = readKey(timeout: 2000) else { continue }
            switch key {
            case .escape, .quit: return nil
            case .backspace: text = String(text.dropLast())
            case .character(let character): text.append(character)
            case .enter:
                let answer = text.trimmingCharacters(in: .whitespaces)
                if answer.isEmpty { return nil }
                do {
                    try check(answer)
                    message = ""
                    return answer
                } catch { message = paint("✗ \((error as? Failure)?.message ?? "That can't be used.")", .red) }
            default: break
            }
        }
    }

    private func askPercent(_ question: String) -> String? {
        ask(question) {
            guard case .percent = try Speed($0) else { throw Failure("Presets use a percentage, such as 60%.") }
        }
    }

    private func confirm(_ question: String) -> Bool {
        draw(footer: paint(question, .yellow))
        var key: Key?
        while key == nil { key = readKey(timeout: 60_000) }
        return key == .character("y") || key == .character("Y")
    }

    // MARK: Drawing

    /// Uses the terminal's second screen, so whatever was there before comes back on exit.
    private func open() -> Bool {
        guard term_raw_on() else { return false }
        emit("\u{1B}[?1049h\u{1B}[?25l")
        return true
    }

    private func close() {
        emit("\u{1B}[?25h\u{1B}[?1049l")
        term_raw_off()
    }

    private func draw(footer: String? = nil) { emit(frame(footer: footer)) }

    private func frame(footer: String? = nil) -> String {
        var columns: Int32 = 0, rows: Int32 = 0
        term_size(&columns, &rows)
        var lines = [style.gradient("FAN - Fan control for your Mac"), ""]
        switch page {
        case .home: lines += homeLines(rows: Int(rows), footer: footer)
        case .sensors:
            let table = (try? sensorsText(readings, all: false)) ?? "No temperature sensors could be read."
            lines += table.components(separatedBy: "\n") + ["", paint("Every sensor: fan sensors --all", .dim), paint("Any key to go back", .dim)]
        case .help: lines += helpLines
        }
        if footer != nil { footerRow = min(lines.count - 1, Int(rows)) }
        // One write per frame avoids flicker, and fitting the window avoids scrolling.
        var fitted = lines.prefix(max(Int(rows), 1)).map { clip($0, Int(columns)) + "\u{1B}[K" }
        isTurning = false
        if page == .home, showsFan { drawFan(over: &fitted, columns: Int(columns)) }
        return "\u{1B}[H" + fitted.joined(separator: "\r\n") + "\u{1B}[J"
    }

    /// Puts the spinning fan to the right of the text, or leaves it out when there isn't room.
    private func drawFan(over lines: inout [String], columns: Int) {
        let now = Date(), speed = fans.map { $0.actual / $0.limits.max }.max() ?? 0
        // Capped so a late frame can't jump a whole blade and look like it's turning backwards.
        if !staysStill { angle += min(now.timeIntervalSince(lastTurn), 0.12) * 4 * speed }
        lastTurn = now

        let height = min(lines.count, 17)
        let left = (lines.prefix(height).map(visibleWidth).max() ?? 0) + 2
        let radius = min(Double(columns - left) / 4, Double(height) / 2) - 0.5
        guard radius >= 4.5 else { return }
        isTurning = speed > 0 && !staysStill
        for (index, row) in fanArt(radius: radius, angle: angle).enumerated() where index < lines.count {
            lines[index] += "\u{1B}[\(left + 1)G\(row)"
        }
    }

    private func homeLines(rows: Int, footer: String?) -> [String] {
        let running = active, anyManual = fans.contains(where: \.isManual)
        var lines = statusLines(fans, readings, running: timedRun?.label ?? (fans.allSatisfy(\.isManual) ? running ?? "custom speed" : nil)) + [""]

        let entries: [(name: String?, label: String, detail: String, isActive: Bool)] =
            [(nil, "Auto", "macOS controls the fans", !anyManual)]
            + presets.map { ($0.key, $0.key, String(format: "%3d%%", $0.value), $0.key == running) }
        let width = entries.map(\.label.count).max() ?? 0
        // Long lists scroll, so the shortcuts below stay visible.
        let height = max(rows - lines.count - 8, 1), row = entries.firstIndex { $0.name == selected } ?? 0
        let first = max(0, min(row - height / 2, entries.count - height))
        for entry in entries.dropFirst(first).prefix(height) {
            // The arrow keys do nothing during a run, so the marker fades with the shortcuts.
            let isSelected = entry.name == selected && timedRun == nil
            let marker = isSelected ? paint("›", .accent) : entry.name != nil && entry.name == selected ? paint("›", .dim) : " "
            if timedRun != nil, entry.isActive {
                let phase = staysStill ? 0 : Date().timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 1000) * 0.5
                lines.append("\(marker) \(paint("●", .green)) \(style.flowing("\(pad(entry.label, width))  \(entry.detail)", phase: phase))")
                continue
            }
            lines.append("\(marker) \(entry.isActive ? paint("●", .green) : " ") "
                + "\(paint(pad(entry.label, width), isSelected ? .accent : nil))  \(paint(entry.detail, .dim))")
        }

        if let timedRun {
            let color: Color = timedRun.spedUp ? .hot : timedRun.secondsLeft <= 60 ? .late : .timer
            let hot = "! The CPU stayed at \(Int(overheatLimit))° or more, so the fans are at full speed."
            // Without color nothing can look faded, so only the key that works is listed.
            let faded = style.enabled ? [
                shortcuts([("Enter", "apply"), ("←/→", "timer"), ("a", "add"), ("e", "edit"), ("d", "delete")], faded: true),
                shortcuts([("c", "custom speed"), ("s", "sensors"), ("?", "help")], faded: true) + paint(" · ", .dim),
            ] : ["", ""]
            return lines + [
                "", "\(paint("Timer", .dim))  \(paint(clock(max(timedRun.secondsLeft, 0)), color))  \(paint("then back to auto", .dim))", "",
                faded[0], faded[1] + shortcuts([("q", "cancel")]),
                paint(timedRun.spedUp ? hot : timedRun.warning ?? "", .yellow),
            ]
        }

        let note = timer.isEmpty ? paint("stays until you change it, no overheating check", .yellow) : paint("then back to auto", .dim)
        lines += ["", "\(paint("Timer", .dim))  \(paint("‹", .accent)) \(paint(timer.isEmpty ? "none" : timer, timer.isEmpty ? .late : .timer)) \(paint("›", .accent))  \(note)", ""]
        if let footer { return lines + [footer, message] }
        return lines + [
            shortcuts([("Enter", "apply"), ("←/→", "timer"), ("a", "add"), ("e", "edit"), ("d", "delete")]),
            shortcuts([("c", "custom speed"), ("s", "sensors"), ("?", "help"), ("q", "quit")]),
            message,
        ]
    }

    private var helpLines: [String] {
        let keys = [
            ("↑/↓", "Choose Auto or a preset"), ("Enter", "Apply it, using the timer shown"),
            ("←/→", "Change the timer"), ("t", "Type a timer, such as 45m"),
            ("a", "Add a preset"), ("e", "Edit the chosen preset"), ("d", "Delete the chosen preset"),
            ("c", "Set a speed without saving it"), ("s", "Show temperatures by group"),
            ("f", "Show or hide the spinning fan"), ("q", "Quit"),
        ]
        return keys.map { "\(paint(pad($0.0, 7), .accent))\($0.1)" } + [
            "", "● marks what the fans are doing now.",
            "Changing the fans asks for your password.",
            "Commands for scripts: fan help",
            "", paint("Any key to go back", .dim),
        ]
    }
}
