import CSMC
import Foundation

func currentChip() -> String {
    var size = 0
    guard sysctlbyname("machdep.cpu.brand_string", nil, &size, nil, 0) == 0, size > 0 else { return "this Mac" }
    var name = [CChar](repeating: 0, count: size)
    guard sysctlbyname("machdep.cpu.brand_string", &name, &size, nil, 0) == 0 else { return "this Mac" }
    return String(cString: name)
}

struct Fan {
    let index: Int
    let actual: Double
    let limits: Limits
    let isManual: Bool
    let target: Double
    var name: String { "Fan \(index + 1)" }
}

final class Hardware {
    private(set) lazy var temperatureKeys: [String] = findTemperatureKeys()

    init() throws {
        guard smc_open() else { throw Failure("Couldn't connect to this Mac's fan and sensor controller.") }
    }

    private func read(_ key: String) -> (type: String, bytes: [UInt8])? {
        var bytes = [UInt8](repeating: 0, count: 32), size: UInt32 = 0
        var type = [CChar](repeating: 0, count: 5)
        guard smc_read(key, &bytes, &size, &type) else { return nil }
        return (String(cString: type), Array(bytes.prefix(Int(size))))
    }

    private func float(_ key: String) -> Double? {
        guard let (type, bytes) = read(key), type == "flt ", bytes.count == 4 else { return nil }
        let value = Double(bytes.withUnsafeBytes { $0.loadUnaligned(as: Float.self) })
        return value.isFinite ? value : nil
    }

    private func byte(_ key: String) -> UInt8? {
        guard let (_, bytes) = read(key), bytes.count == 1 else { return nil }
        return bytes[0]
    }

    // MARK: Reading

    func fans() throws -> [Fan] {
        // A Mac without fans may report zero or leave the count out.
        guard let count = byte("FNum"), count > 0 else {
            throw Failure("No fans found on this Mac. You can still see temperatures with: fan sensors")
        }
        return try (0..<Int(count)).map { i in
            guard let actual = float("F\(i)Ac"), let low = float("F\(i)Mn"), let high = float("F\(i)Mx"),
                  let mode = byte("F\(i)Md"), let target = float("F\(i)Tg"), low > 0, high > low else {
                throw Failure("Fan \(i + 1) reports data this version doesn't understand.")
            }
            return Fan(index: i, actual: actual, limits: Limits(min: low, max: high), isManual: mode == 1, target: target)
        }
    }

    private func findTemperatureKeys() -> [String] {
        guard let (_, bytes) = read("#KEY"), bytes.count == 4 else { return [] }
        let count = bytes.reduce(UInt32(0)) { $0 << 8 | UInt32($1) }
        var name = [CChar](repeating: 0, count: 5)
        return (0..<count).compactMap { index in
            guard smc_key_at(index, &name) else { return nil }
            let key = String(cString: name)
            return key.hasPrefix("T") && read(key)?.type == "flt " ? key : nil
        }
    }

    /// Unused sensors report values like 0 or -100, so implausible readings are dropped.
    func temperatures() -> [Reading] {
        temperatureKeys.compactMap { key in
            guard let value = float(key), value > 10, value < 130 else { return nil }
            return Reading(key: key, celsius: value)
        }
    }

    func hottest(_ groups: Set<SensorGroup>) -> Double? {
        temperatureKeys.filter { SensorGroup(key: $0).map(groups.contains) ?? false }.compactMap(float).filter { $0 > 10 && $0 < 130 }.max()
    }

    // MARK: Writing

    private func setMode(_ index: Int, manual: Bool) -> Bool {
        let wanted: UInt8 = manual ? 1 : 0
        for _ in 0..<10 {
            if smc_write_fan("F\(index)Md", [wanted], 1), let mode = byte("F\(index)Md"), (mode == 1) == manual { return true }
            usleep(100_000)
        }
        return false
    }

    private func setTarget(_ index: Int, rpm: Double) -> Bool {
        let bytes = withUnsafeBytes(of: Float(rpm)) { Array($0) }
        for _ in 0..<10 {
            if smc_write_fan("F\(index)Tg", bytes, 4), ownership(index, rpm: rpm) == .ours { return true }
            usleep(100_000)
        }
        return false
    }

    /// Sets each fan to its target. If any step fails, every fan touched goes back to auto.
    func apply(_ targets: [Int: Double]) throws {
        var touched: [Int] = []
        for (index, rpm) in targets.sorted(by: { $0.key < $1.key }) {
            touched.append(index)
            guard setMode(index, manual: true), setTarget(index, rpm: rpm) else {
                try restoreAuto(touched)
                throw Failure("Fan \(index + 1) didn't accept the new speed. The fans are back on auto.")
            }
        }
    }

    func restoreAuto(_ indexes: [Int]) throws {
        let failed = indexes.filter { !setMode($0, manual: false) }
        guard failed.isEmpty else {
            let names = failed.map { "Fan \($0 + 1)" }.joined(separator: " and ")
            throw Failure("\(names) could NOT be returned to auto. Run \"sudo fan auto\", or restart your Mac.")
        }
    }

    /// Whether a fan that macOS should be controlling still is.
    func autoOwnership(_ index: Int) -> Ownership {
        guard let mode = byte("F\(index)Md") else { return .unreadable }
        return mode == 1 ? .changed : .ours
    }

    func ownership(_ index: Int, rpm: Double) -> Ownership {
        guard let mode = byte("F\(index)Md"), let target = float("F\(index)Tg") else { return .unreadable }
        return mode == 1 && abs(target - rpm) <= 1.5 ? .ours : .changed
    }
}
