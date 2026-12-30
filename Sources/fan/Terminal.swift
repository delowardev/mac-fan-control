import CSMC
import Foundation

enum Color: String {
    case green = "32", yellow = "33", orange = "38;5;208", red = "31", cyan = "36"
    case dim = "2", bold = "1", accent = "1;38;5;141"
}

struct Style {
    let enabled: Bool
    let trueColor: Bool

    static let current: Style = {
        let env = ProcessInfo.processInfo.environment
        let enabled = isatty(STDOUT_FILENO) == 1 && (env["NO_COLOR"] ?? "").isEmpty && env["TERM"] != "dumb"
        return Style(enabled: enabled, trueColor: enabled && ["truecolor", "24bit"].contains(env["COLORTERM"] ?? ""))
    }()

    func paint(_ text: String, _ color: Color?) -> String {
        guard enabled, let color else { return text }
        return "\u{1B}[\(color.rawValue)m\(text)\u{1B}[0m"
    }

    /// Blue to purple, one 24-bit color per character. Plain blue where 24-bit color isn't reported.
    func gradient(_ text: String) -> String {
        guard enabled else { return text }
        guard trueColor else { return "\u{1B}[1;34m\(text)\u{1B}[0m" }
        let start = (88.0, 146.0, 255.0), end = (187.0, 116.0, 247.0)
        let last = Double(max(text.count - 1, 1))
        return "\u{1B}[1m" + text.enumerated().map { index, character in
            let t = pow(Double(index) / last, 1.35)
            let mix = { (a: Double, b: Double) in Int((a + (b - a) * t).rounded()) }
            return "\u{1B}[38;2;\(mix(start.0, end.0));\(mix(start.1, end.1));\(mix(start.2, end.2))m\(character)"
        }.joined() + "\u{1B}[0m"
    }

    func temperature(_ celsius: Double, _ group: SensorGroup, decimals: Int = 0) -> String {
        paint(String(format: "%.\(decimals)f°", celsius), color(celsius, group))
    }

    func color(_ celsius: Double, _ group: SensorGroup) -> Color {
        let limits = group.thresholds
        if celsius >= limits.critical { return .red }
        if celsius >= limits.hot { return .orange }
        return celsius >= limits.warm ? .yellow : .green
    }
}

let style = Style.current

func paint(_ text: String, _ color: Color?) -> String { style.paint(text, color) }

func pad(_ text: String, _ width: Int) -> String {
    text + String(repeating: " ", count: max(width - text.count, 0))
}

func printError(_ text: String, symbol: String = "✗", color: Color = .red) {
    let colored = style.enabled && isatty(STDERR_FILENO) == 1
    let mark = colored ? paint(symbol, color) : symbol
    FileHandle.standardError.write(Data("\(mark) \(text)\n".utf8))
}

func emit(_ text: String) {
    print(text, terminator: "")
    fflush(stdout)
}

func restoreDefaultSignals() {
    for number in [SIGINT, SIGTERM, SIGHUP, SIGQUIT, SIGTSTP, SIGPIPE] { signal(number, SIG_DFL) }
}

// MARK: Picker

struct Choice {
    let name: String
    var detail = ""
}

enum Key: Equatable {
    case up, down, enter, escape, backspace, quit, other
    case character(Character)
}

func readKey() -> Key {
    var byte = -1
    while byte == -1 {
        if term_stop_requested() { return .quit }
        byte = Int(term_read_byte(100))
    }
    switch byte {
    case -2, 3, 4: return .quit
    case 10, 13: return .enter
    case 8, 127: return .backspace
    case 32...126: return .character(Character(UnicodeScalar(UInt8(byte))))
    case 27:
        let next = term_read_byte(50)
        guard next == 91 || next == 79 else { return .escape }
        // Read the whole sequence, so keys we don't use leave nothing behind.
        var final = term_read_byte(50)
        while (48...59).contains(final) { final = term_read_byte(50) }
        return final == 65 ? .up : final == 66 ? .down : .other
    default: return .other
    }
}

/// Thrown on Ctrl-C, to leave the menu from any screen.
struct Quit: Error {}

/// Arrow-key list with search. Returns nil when the user goes back.
func pick(_ prompt: String, _ choices: [Choice]) throws -> Choice? {
    try pickOrAct(prompt, choices)?.choice
}

struct Shortcut {
    let key: Character
    let label: String
    var needsChoice = true
}

/// Arrow-key list. With shortcuts, letters run them instead of searching, and `key` says which one was pressed.
func pickOrAct(_ prompt: String, _ choices: [Choice], enter: String = "select", shortcuts: [Shortcut] = [],
               startAt: String? = nil) throws -> (choice: Choice?, key: Character?)? {
    guard term_raw_on() else { return nil }
    emit("\u{1B}[?25l")
    var query = "", drawn = 0
    var selected = choices.firstIndex { $0.name == startAt } ?? 0
    let showsDetails = !shortcuts.isEmpty, nameWidth = choices.map(\.name.count).max() ?? 0

    func erase() { emit(drawn > 0 ? "\u{1B}[\(drawn)A\r\u{1B}[J" : "") }
    defer {
        erase()
        emit("\u{1B}[?25h")
        term_raw_off()
    }

    while true {
        let matches = choices.filter { query.isEmpty || $0.name.lowercased().contains(query.lowercased()) }
        selected = min(selected, max(matches.count - 1, 0))

        var columns: Int32 = 0, rows: Int32 = 0
        term_size(&columns, &rows)
        // Lines that wrap would break redrawing, so everything is cut to fit.
        let width = max(Int(columns) - 1, 10), height = max(Int(rows) - 8, 3)
        let first = max(0, min(selected - height / 2, matches.count - height))

        let heading = shortcuts.isEmpty ? "\(prompt) (↑/↓, Enter to \(enter), type to search): \(query)" : prompt
        var lines = [String(heading.prefix(width)), ""]
        for (index, choice) in matches.enumerated().dropFirst(first).prefix(height) {
            let isSelected = index == selected
            let label = showsDetails ? pad(choice.name, nameWidth) : "\(choice.name)\(isSelected && !choice.detail.isEmpty ? ":" : "")"
            let name = String(label.prefix(max(width - 4, 1)))
            let detail = isSelected || showsDetails ? String(choice.detail.prefix(max(width - 5 - name.count, 0))) : ""
            lines.append("  \(isSelected ? paint("›", .dim) : " ") \(paint(name, isSelected ? .accent : nil)) \(paint(detail, .dim))")
        }
        if matches.isEmpty { lines.append(paint(choices.isEmpty ? "    Nothing here yet" : "    No matches", .dim)) }
        if !shortcuts.isEmpty {
            let usable = shortcuts.filter { !$0.needsChoice || !matches.isEmpty }.map { "\($0.key) \($0.label)" }
            let hints = (matches.isEmpty ? [] : ["Enter \(enter)"]) + usable + ["Esc back"]
            lines += ["", paint(String("  \(hints.joined(separator: " · "))".prefix(width)), .dim)]
        }

        erase()
        emit(lines.joined(separator: "\n") + "\n")
        drawn = lines.count

        switch readKey() {
        case .up: selected = matches.isEmpty ? 0 : (selected + matches.count - 1) % matches.count
        case .down: selected = matches.isEmpty ? 0 : (selected + 1) % matches.count
        case .enter: if !matches.isEmpty { return (matches[selected], nil) }
        case .backspace: query = String(query.dropLast()); selected = 0
        case .character(let character) where !shortcuts.isEmpty:
            guard let shortcut = shortcuts.first(where: { $0.key == Character(character.lowercased()) }) else { break }
            if matches.isEmpty, shortcut.needsChoice { break }
            return (matches.isEmpty ? nil : matches[selected], shortcut.key)
        case .character(let character): query.append(character); selected = 0
        case .escape:
            if query.isEmpty { return nil }
            query = ""
        case .quit: throw Quit()
        case .other: break
        }
    }
}

/// Asks a yes or no question. Anything but y means no.
func confirm(_ question: String) throws -> Bool {
    guard term_raw_on() else { return false }
    emit("\(question) (y/N) ")
    defer {
        emit("\r\u{1B}[K")
        term_raw_off()
    }
    let key = readKey()
    if key == .quit { throw Quit() }
    return key == .character("y") || key == .character("Y")
}

/// Asks for a line of text until `parse` accepts it. An empty answer backs out.
func ask<T>(_ prompt: String, parse: (String) throws -> T) -> T? {
    // Typing happens in normal terminal mode, so Ctrl-C can simply end the program here.
    restoreDefaultSignals()
    defer { term_catch_signals() }
    while true {
        emit("\(prompt): ")
        guard let line = readLine()?.trimmingCharacters(in: .whitespaces), !line.isEmpty else { return nil }
        do { return try parse(line) } catch let failure as Failure { printError(failure.message) } catch { return nil }
    }
}
