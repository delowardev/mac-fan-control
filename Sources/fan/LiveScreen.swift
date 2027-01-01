import CSMC
import Foundation

/// What plain `fan` opens: live readings, the three modes and a shortcut for everything else.
final class LiveScreen {
    private enum Page { case home, sensors, help }

    /// A run to show in place of the timer choices.
    struct Run {
        /// Nil for a custom speed.
        let mode: Mode?
        var label: String
        /// What the mode is doing right now.
        var detail = ""
        /// Nil without a timer.
        var secondsLeft: Int?
        var spedUp = false
        var warning: String?
    }

    private let hardware: Hardware
    private var fans: [Fan] = []
    private var readings: [Reading] = []

    private var page = Page.home
    private var selected = Mode.auto
    private var timers = ["15m", "30m", "1h", "2h", "none"]
    /// Each mode remembers its own timer. Auto has none.
    private var timer = Dictionary(uniqueKeysWithValues: Mode.allCases.compactMap { mode in mode.defaultTimer.map { (mode, $0) } })
    private var message = ""

    private var showsFan = style.enabled && Settings.forCurrentUser().showsAnimation
    /// macOS's Reduce Motion setting keeps the fan still.
    private let staysStill: Bool
    private static let reducesMotion = CFPreferencesCopyAppValue("reduceMotion" as CFString, "com.apple.universalaccess" as CFString) as? Bool ?? false
    private var angle = 0.4
    private var lastTurn = Date()
    private var isTurning = false

    private var current: Run?
    /// The row the last footer was drawn on.
    private var footerRow = 1
    private let lock = NSLock()
    private var isDrawing = false, isFinished = false
    private let drawingEnded = DispatchSemaphore(value: 0)

    init(_ hardware: Hardware) {
        self.hardware = hardware
        staysStill = Self.reducesMotion
    }

    /// Shows a run. `staysStill` is passed in because root has its own Reduce Motion setting.
    init(_ hardware: Hardware, showing run: Run, staysStill: Bool) throws {
        self.hardware = hardware
        self.staysStill = staysStill
        current = run
        selected = run.mode ?? .auto
        try refresh()
    }

    func run() throws {
        try refresh()
        selected = active ?? .auto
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

    // MARK: Runs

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

    func update(_ run: Run) {
        let fans = try? hardware.fans(), readings = hardware.temperatures()
        lock.lock()
        defer { lock.unlock() }
        current = run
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

    /// What the fans are doing now, or nil for a custom speed.
    private var active: Mode? {
        if let current { return current.mode }
        if !fans.contains(where: \.isManual) { return .auto }
        return fans.allSatisfy { $0.isManual && $0.target >= $0.limits.max - 1.5 } ? .max : nil
    }

    private func refresh() throws {
        fans = try hardware.fans()
        readings = hardware.temperatures()
    }

    private func handle(_ key: Key) throws {
        let modes = Mode.allCases, row = modes.firstIndex(of: selected)!
        switch key {
        case .up: selected = modes[(row + modes.count - 1) % modes.count]
        case .down: selected = modes[(row + 1) % modes.count]
        case .left, .right:
            guard let step = timer[selected].flatMap(timers.firstIndex) else { return }
            timer[selected] = timers[(step + (key == .left ? timers.count - 1 : 1)) % timers.count]
        case .enter: try change([selected.rawValue])
        case .character("t"):
            guard timer[selected] != nil else { return }
            if let typed = ask("Timer, such as 45m", check: { _ = try parseTimer($0) }) {
                if !timers.contains(typed) { timers.insert(typed, at: 0) }
                timer[selected] = typed
            }
        case .character("c"):
            let limits = fans.map(\.limits)
            if let speed = ask("Speed \(customTimer == "none" ? "with no timer" : "for \(customTimer)"), such as 55% or 3500", check: { _ = try targets(for: Speed($0), limits: limits) }) {
                try change(["set", speed])
            }
        case .character("f"):
            guard style.enabled else { return }
            try Settings.forCurrentUser().setShowsAnimation(!showsFan)
            showsFan.toggle()
        case .character("s"): page = .sensors
        case .character("?"), .character("h"): page = .help
        default: break
        }
    }

    /// A custom speed uses the timer on screen, or Max's when Auto is chosen.
    private var customTimer: String { timer[selected] ?? timer[.max]! }

    /// Runs a fan command as root. A run draws this same screen until it ends.
    private func change(_ command: [String]) throws {
        let isAuto = command == ["auto"]
        if !isAuto { try requireTestedChip(currentChip()) }
        guard let path = Bundle.main.executableURL?.resolvingSymlinksInPath().path else { throw Failure("Couldn't find the fan program.") }
        let staysOpen = !isAuto && (command == ["smart"] || customTimer != "none")
        let arguments = command + (isAuto ? [] : ["--for", customTimer])
        let hidden = staysOpen ? ["--live"] + (staysStill ? ["--still"] : []) + (style.enabled ? [] : ["--plain"]) : []
        // A second sudo would lose track of whose settings to use, so skip it when already root.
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
        } else if staysOpen {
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
        // A short window needs the logo's second line for the controls.
        var lines = (rows < 20 ? [style.gradient("FAN - Fan control for your Mac")] : header) + [""]
        switch page {
        case .home: lines += homeLines(footer: footer)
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
        // Makes the address clickable. Added last, because measuring a line doesn't know about links.
        return "\u{1B}[H" + fitted.joined(separator: "\r\n")
            .replacingOccurrences(of: repository, with: "\u{1B}]8;;https://\(repository)\u{1B}\\\(repository)\u{1B}]8;;\u{1B}\\") + "\u{1B}[J"
    }

    /// Puts the spinning fan to the right of the text, or leaves it out when there isn't room.
    private func drawFan(over lines: inout [String], columns: Int) {
        let now = Date(), speed = fans.map { $0.actual / $0.limits.max }.max() ?? 0
        // Capped so a late frame can't jump a whole blade and look like it's turning backwards.
        if !staysStill { angle += min(now.timeIntervalSince(lastTurn), 0.12) * 4 * speed }
        lastTurn = now

        let height = min(lines.count, 17)
        let left = (lines.prefix(height).map(visibleWidth).max() ?? 0) + 2
        // Rounded down to a half, because the drawing rounds its width up.
        let radius = min((Double(columns - left - 1) / 2).rounded(.down), Double(height - 1)) / 2
        guard radius >= 4.5 else { return }
        isTurning = speed > 0 && !staysStill
        for (index, row) in fanArt(radius: radius, angle: angle).enumerated() where index < lines.count {
            lines[index] += "\u{1B}[\(left + 1)G\(row)"
        }
    }

    private func homeLines(footer: String?) -> [String] {
        let running = active
        var lines = statusLines(fans, readings, running: current?.label ?? (running == nil ? "custom speed" : running == .max ? "Max" : nil)) + [""]

        for mode in Mode.allCases {
            let title = pad(mode.title, 5), isSelected = mode == selected
            if let current, mode == current.mode {
                let phase = staysStill ? 0 : Date().timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 1000) * 0.5
                let detail = current.detail.isEmpty ? mode.detail : current.detail
                lines.append("\(paint("›", .dim)) \(paint("●", .green)) \(style.flowing("\(title)  \(detail)", phase: phase))")
                continue
            }
            // The arrow keys do nothing during a run, so there's no marker to move.
            lines.append("\(isSelected && current == nil ? paint("›", .accent) : " ") \(mode == running ? paint("●", .green) : " ") "
                + "\(paint(title, isSelected && current == nil ? .accent : nil))  \(paint(mode.detail, .dim))")
        }
        lines.append("")

        if let current {
            let left = current.secondsLeft
            let time = left.map { paint(clock(max($0, 0)), current.spedUp ? .hot : $0 <= 60 ? .late : .timer) } ?? paint("none", .timer)
            let hot = "! The CPU stayed at \(Int(overheatLimit))° or more, so the fans are at full speed."
            // Without color nothing can look faded, so only the key that works is listed.
            let faded = style.enabled ? [
                shortcuts([("Enter", "apply"), ("←/→", "timer"), ("c", "custom speed")], faded: true),
                shortcuts([("s", "sensors"), ("?", "help")], faded: true) + paint(" · ", .dim),
            ] : ["", ""]
            return lines + [
                "\(paint("Timer", .dim))  \(time)  \(paint(left == nil ? "runs until you cancel" : "then back to auto", .dim))", "",
                faded[0], faded[1] + shortcuts([("q", "cancel")]),
                paint(current.spedUp ? hot : current.warning ?? "", .yellow),
            ]
        }

        if let timer = timer[selected] {
            let untimed = selected == .smart ? paint("runs until you cancel", .dim) : paint("stays until you change it", .yellow)
            lines.append("\(paint("Timer", .dim))  \(paint("‹", .accent)) \(paint(timer, timer == "none" && selected != .smart ? .late : .timer)) \(paint("›", .accent))  "
                + (timer == "none" ? untimed : paint("then back to auto", .dim)))
        } else {
            lines.append(paint("Timer  ‹ – ›  not needed on Auto", .dim))
        }
        lines.append("")
        if let footer { return lines + [footer, message] }
        let separator = paint(" · ", .dim)
        return lines + [
            shortcuts([("Enter", "apply")]) + separator + shortcuts([("←/→", "timer")], faded: timer[selected] == nil) + separator
                + shortcuts([("c", "custom speed")]),
            shortcuts([("s", "sensors"), ("?", "help"), ("q", "quit")]),
            message,
        ]
    }

    private var helpLines: [String] {
        let keys = [
            ("↑/↓", "Choose Auto, Smart or Max"), ("Enter", "Apply it, using the timer shown"),
            ("←/→", "Change the timer"), ("t", "Type a timer, such as 45m"),
            ("c", "Set your own speed"), ("s", "Show temperatures by group"),
            ("f", "Show or hide the spinning fan"), ("q", "Quit"),
        ]
        return keys.map { "\(paint(pad($0.0, 7), .accent))\($0.1)" } + [
            "", "Smart starts at \(Int(SmartSpeed.start))° and reaches full speed at \(Int(SmartSpeed.full))°, whichever of the CPU or GPU is hotter.",
            "● marks what the fans are doing now.",
            "Changing the fans asks for your password.",
            "Commands for scripts: fan help",
            "", paint("Any key to go back", .dim),
        ]
    }
}
