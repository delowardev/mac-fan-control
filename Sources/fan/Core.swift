import Foundation

struct Failure: Error, Equatable {
    let message: String
    init(_ message: String) { self.message = message }
}

let version = "0.4.1"

// MARK: Supported Macs

/// Other chips can use different fan controls and sensor names, so changing fans is limited to tested chips.
let testedChips: Set = ["Apple M1 Pro"]

func requireTestedChip(_ chip: String) throws {
    guard testedChips.contains(chip) else {
        throw Failure("Changing the fans isn't supported on \(chip) yet, only on \(testedChips.sorted().joined(separator: ", ")). \"fan status\" and \"fan sensors\" may still work.")
    }
}

// MARK: Speeds

enum Speed: Equatable {
    case percent(Int)
    case rpm(Int)

    init(_ text: String) throws {
        let isPercent = text.hasSuffix("%")
        let digits = isPercent ? String(text.dropLast()) : text
        guard !digits.isEmpty, digits.allSatisfy({ $0.isASCII && $0.isNumber }), let value = Int(digits) else {
            throw Failure("\"\(text)\" isn't a speed. Use a percentage like 60% or an RPM like 3500.")
        }
        if isPercent {
            guard value <= 100 else { throw Failure("A percentage must be from 0% to 100%.") }
            self = .percent(value)
        } else {
            self = .rpm(value)
        }
    }

    var label: String {
        switch self {
        case .percent(let value): return "\(value)%"
        case .rpm(let value): return "\(value) RPM"
        }
    }
}

struct Limits: Equatable {
    let min: Double
    let max: Double

    func rpm(percent: Int) -> Double {
        (min + (max - min) * Double(Swift.min(Swift.max(percent, 0), 100)) / 100).rounded()
    }

    /// 0% is the minimum speed. Clamped, because real fans run slightly past their limits.
    func percent(rpm: Double) -> Int {
        guard max > min else { return 0 }
        return Int((Swift.min(Swift.max((rpm - min) / (max - min), 0), 1) * 100).rounded())
    }
}

/// Target RPM for each fan. Fans differ in top speed, so an RPM above one fan's limit is capped to it.
func targets(for speed: Speed, limits: [Limits]) throws -> [Double] {
    switch speed {
    case .percent(let value):
        return limits.map { $0.rpm(percent: value) }
    case .rpm(let value):
        let low = Int(limits.map(\.min).min() ?? 0), high = Int(limits.map(\.max).max() ?? 0)
        guard value >= low, value <= high else {
            let hint = value <= 100 ? " Did you mean \(value)%?" : ""
            throw Failure("\(value) RPM is outside the \(low)–\(high) RPM range.\(hint)")
        }
        return limits.map { min(max(Double(value), $0.min), $0.max) }
    }
}

// MARK: Durations

/// Like `parseDuration`, but "none" means no timer.
func parseTimer(_ text: String) throws -> Int? { text == "none" ? nil : try parseDuration(text) }

/// Seconds in a duration such as 90s, 30m or 1h30m. The limit is 24 hours.
func parseDuration(_ text: String) throws -> Int {
    let invalid = Failure("\"\(text)\" isn't a duration. Use something like 90s, 30m or 1h30m.")
    var total = 0, digits = "", lastUnit = Int.max
    for character in text.lowercased() {
        if character.isASCII, character.isNumber {
            digits.append(character)
            continue
        }
        guard let unit = ["h": 3600, "m": 60, "s": 1][character], unit < lastUnit,
              let value = Int(digits), value <= 86_400 else { throw invalid }
        total += value * unit
        digits = ""
        lastUnit = unit
    }
    guard digits.isEmpty, total > 0 else { throw invalid }
    guard total <= 86_400 else { throw Failure("The longest duration is 24h.") }
    return total
}

func clock(_ seconds: Int) -> String {
    let (h, m, s) = (seconds / 3600, seconds / 60 % 60, seconds % 60)
    return h > 0 ? String(format: "%d:%02d:%02d", h, m, s) : String(format: "%d:%02d", m, s)
}

// MARK: Sensors

/// Apple doesn't document sensor names, so these prefixes are a best guess for the M1 Pro.
enum SensorGroup: String, CaseIterable {
    case cpu = "CPU", gpu = "GPU", ssd = "SSD", battery = "Battery"

    init?(key: String) {
        if key.hasPrefix("Tp") || key.hasPrefix("Te") { self = .cpu }
        else if key.hasPrefix("Tg") { self = .gpu }
        else if key.hasPrefix("TH0") { self = .ssd }
        else if key.hasPrefix("TB") { self = .battery }
        else { return nil }
    }

    /// Temperatures at which the display turns yellow, orange and red.
    var thresholds: (warm: Double, hot: Double, critical: Double) {
        switch self {
        case .cpu, .gpu: return (60, 80, 95)
        case .ssd: return (60, 70, 70)
        case .battery: return (40, 45, 45)
        }
    }
}

struct Reading: Equatable {
    let key: String
    let celsius: Double
}

struct GroupReading: Equatable {
    let group: SensorGroup
    let hottest: Double
    let average: Double
}

func grouped(_ readings: [Reading]) -> [GroupReading] {
    SensorGroup.allCases.compactMap { group in
        let values = readings.filter { SensorGroup(key: $0.key) == group }.map(\.celsius)
        guard let hottest = values.max() else { return nil }
        return GroupReading(group: group, hottest: hottest, average: values.reduce(0, +) / Double(values.count))
    }
}

// MARK: Modes

enum Mode: String, CaseIterable {
    case auto, smart, max

    var title: String { rawValue.capitalized }

    var detail: String {
        switch self {
        case .auto: return "macOS controls the fans"
        case .smart: return "speeds up sooner as your Mac heats up"
        case .max: return "full speed"
        }
    }

    /// Auto needs no timer.
    var defaultTimer: String? { [.smart: "1h", .max: "30m"][self] }
}

/// Smart's speed for the hottest CPU or GPU reading, asked for once a second.
struct SmartSpeed {
    static let start = 60.0, full = 85.0
    /// Seconds to keep a speed after the heat last needed it.
    static let hold = 120
    /// Zero while macOS has the fans.
    private var speed = 0.0
    /// Starts cool, so one hot reading at the start of a run isn't held for minutes.
    private var recent = Array(repeating: 50.0, count: 8)
    private var calmChecks = 0
    /// Whether it's cool enough to slow down, but too soon.
    private(set) var isHolding = false

    /// Percent for a temperature, in straight lines between these points. Zero means auto.
    static func curve(_ celsius: Double) -> Double {
        let points = [(start, 30.0), (70, 60), (80, 85), (full, 100)]
        guard celsius >= start else { return 0 }
        for (low, high) in zip(points, points.dropFirst()) where celsius < high.0 {
            return low.1 + (high.1 - low.1) * (celsius - low.0) / (high.0 - low.0)
        }
        return 100
    }

    /// The speed to use now in steps of 5%, or nil to leave the fans to macOS.
    mutating func next(_ celsius: Double) -> Int? {
        // Averaged, because the CPU can jump more than 10° for a second while it's nearly idle.
        recent = recent.dropFirst() + [celsius]
        let average = recent.reduce(0, +) / Double(recent.count)

        // Slowing down waits for the hold and a 5° drop, then takes about a minute from full speed.
        let wanted = Self.curve(average), slower = Self.curve(average + 5)
        calmChecks = wanted >= speed ? 0 : calmChecks + 1
        isHolding = slower < speed && calmChecks <= Self.hold
        if wanted > speed { speed = wanted }
        else if slower < speed, !isHolding {
            speed = Swift.max(speed - 1.25, slower, 30)
            if slower == 0, speed == 30 { speed = 0 }
        }
        return speed == 0 ? nil : Int((speed / 5).rounded()) * 5
    }
}

// MARK: Timed runs

enum Ownership { case ours, changed, unreadable }

enum Outcome: Equatable {
    case stopped, timeUp, sensorLost, fanUnreadable, changedElsewhere
}

let overheatLimit = 95.0
/// Consecutive one-second checks needed before acting on heat or missing readings.
let patience = 10

/// Why a run should end now, or nil to keep going. Without a timer, `secondsLeft` is nil.
func outcome(stopRequested: Bool, secondsLeft: Int?, fans: [Ownership], missingChecks: Int) -> Outcome? {
    if stopRequested { return .stopped }
    if fans.contains(.changed) { return .changedElsewhere }
    if fans.contains(.unreadable) { return .fanUnreadable }
    if let secondsLeft, secondsLeft <= 0 { return .timeUp }
    if missingChecks >= patience { return .sensorLost }
    return nil
}

// MARK: Settings

struct Settings {
    /// `~/.config/fan`, unless a test uses another folder.
    let folder: URL

    /// Under sudo this still points at the settings of the person who ran it.
    static func forCurrentUser() -> Settings {
        var home = FileManager.default.homeDirectoryForCurrentUser
        if geteuid() == 0, let text = ProcessInfo.processInfo.environment["SUDO_UID"],
           let uid = uid_t(text), let user = getpwuid(uid) {
            home = URL(fileURLWithPath: String(cString: user.pointee.pw_dir))
        }
        return Settings(folder: home.appendingPathComponent(".config/fan"))
    }

    /// An empty file remembers that the spinning fan is off.
    private var animationOff: URL { folder.appendingPathComponent("no-animation") }

    var showsAnimation: Bool { !FileManager.default.fileExists(atPath: animationOff.path) }

    func setShowsAnimation(_ shows: Bool) throws {
        try asUser {
            if !shows { try Data().write(to: animationOff) } else if !showsAnimation { try FileManager.default.removeItem(at: animationOff) }
        }
    }

    private func asUser(_ change: () throws -> Void) throws {
        // Under sudo, write as the person who ran it, so the file stays theirs.
        if geteuid() == 0, let text = ProcessInfo.processInfo.environment["SUDO_UID"], let uid = uid_t(text), uid != 0 {
            guard let user = getpwuid(uid), setegid(user.pointee.pw_gid) == 0, seteuid(uid) == 0 else {
                throw Failure("Couldn't save that as your user.")
            }
        }
        defer {
            // Does nothing unless this process started as root.
            if getuid() == 0 { seteuid(0); setegid(0) }
        }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try change()
    }
}
