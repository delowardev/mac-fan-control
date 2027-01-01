import CSMC
import Foundation

enum Color: String {
    case green = "32", yellow = "33", orange = "38;5;208", red = "31", cyan = "36"
    case dim = "2", bold = "1", accent = "1;38;5;141", timer = "1;36", late = "1;33", hot = "1;31"
    case track = "38;5;240"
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

    /// Aqua to blue, one 24-bit color per character. Plain cyan where 24-bit color isn't reported.
    func gradient(_ text: String) -> String {
        guard enabled else { return text }
        guard trueColor else { return "\u{1B}[1;36m\(text)\u{1B}[0m" }
        let start = (86.0, 214.0, 224.0), end = (88.0, 146.0, 255.0)
        let last = Double(max(text.count - 1, 1))
        return "\u{1B}[1m" + text.enumerated().map { index, character in
            let t = Double(index) / last
            let mix = { (a: Double, b: Double) in Int((a + (b - a) * t).rounded()) }
            return "\u{1B}[38;2;\(mix(start.0, end.0));\(mix(start.1, end.1));\(mix(start.2, end.2))m\(character)"
        }.joined() + "\u{1B}[0m"
    }

    /// Blue and pink flowing through the text. `phase` moves them along, one full cycle per 1.0.
    func flowing(_ text: String, phase: Double) -> String {
        guard trueColor else { return paint(text, .accent) }
        let start = (88.0, 146.0, 255.0), end = (232.0, 150.0, 255.0)
        return "\u{1B}[1m" + text.enumerated().map { index, character in
            let t = (1 + cos(2 * .pi * (Double(index) / 16 - phase))) / 2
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

let repository = "github.com/delowardev/mac-fan-control"

/// The logo with the repository beside it.
var header: [String] {
    [
        "\(style.gradient("█▀▀ ▄▀█ █▄ █"))   \(paint("Fan control for your Mac", .dim))",
        "\(style.gradient("█▀  █▀█ █ ▀█"))   \(paint(repository, .accent))",
    ]
}

/// Shortcuts with the keys in color and what they do in gray. Faded ones are all gray.
func shortcuts(_ items: [(key: String, action: String)], faded: Bool = false) -> String {
    items.map { "\(paint($0.key, faded ? .dim : .accent)) \(paint($0.action, .dim))" }.joined(separator: paint(" · ", .dim))
}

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

/// Cuts text to a visible width, leaving color codes intact.
func clip(_ text: String, _ width: Int) -> String {
    var out = "", visible = 0, inCode = false
    for character in text {
        if character == "\u{1B}" { inCode = true }
        if inCode {
            out.append(character)
            if character.isLetter { inCode = false }
        } else if visible < width {
            out.append(character)
            visible += 1
        }
    }
    return out
}

/// How many columns a line takes up, leaving out color codes.
func visibleWidth(_ text: String) -> Int {
    var visible = 0, inCode = false
    for character in text {
        if character == "\u{1B}" { inCode = true }
        if !inCode { visible += 1 } else if character.isLetter { inCode = false }
    }
    return visible
}

enum Key: Equatable {
    case up, down, left, right, enter, escape, backspace, quit, other
    case character(Character)
}

/// The next key, or nil if none is pressed within the time given.
func readKey(timeout milliseconds: Int) -> Key? {
    var byte = -1, waited = 0
    while byte == -1 {
        if term_stop_requested() { return .quit }
        if waited >= milliseconds { return nil }
        byte = Int(term_read_byte(100))
        waited += 100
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
        return [65: .up, 66: .down, 67: .right, 68: .left][final] ?? .other
    default: return .other
    }
}
