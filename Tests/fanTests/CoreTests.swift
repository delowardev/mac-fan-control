import XCTest
@testable import fan

final class CoreTests: XCTestCase {
    let limits = [Limits(min: 1499, max: 4296), Limits(min: 1499, max: 4744)]

    func testSpeeds() throws {
        XCTAssertEqual(try Speed("60%"), .percent(60))
        XCTAssertEqual(try Speed("3500"), .rpm(3500))
        for bad in ["", "%", "-5%", "101%", "fast", "3.5", "٣%", "99999999999999999999"] { XCTAssertThrowsError(try Speed(bad), bad) }

        XCTAssertEqual(try targets(for: .percent(0), limits: limits), [1499, 1499])
        XCTAssertEqual(try targets(for: .percent(25), limits: limits), [2198, 2310])
        XCTAssertEqual(try targets(for: .percent(100), limits: limits), [4296, 4744])
        XCTAssertEqual(try targets(for: .rpm(4700), limits: limits), [4296, 4700])
        for bad in [0, 40, 1498, 4745] { XCTAssertThrowsError(try targets(for: .rpm(bad), limits: limits)) }
        XCTAssertEqual(limits[0].percent(rpm: 4322), 100)
        XCTAssertEqual(limits[0].percent(rpm: 0), 0)
    }

    func testOnlyTestedChipsCanChangeFans() {
        XCTAssertNoThrow(try requireTestedChip("Apple M1 Pro"))
        for chip in ["Apple M1", "Apple M1 Max", "Apple M4 Pro", "Intel(R) Core(TM) i9", ""] { XCTAssertThrowsError(try requireTestedChip(chip), chip) }
    }

    func testDurations() throws {
        XCTAssertEqual(try parseDuration("90s"), 90)
        XCTAssertEqual(try parseDuration("30m"), 1800)
        XCTAssertEqual(try parseDuration("1h30m"), 5400)
        XCTAssertEqual(try parseDuration("24h"), 86_400)
        for bad in ["", "0s", "-5m", "30", "5m1h", "5m5m", "h", "25h", "24h1s", "99999999999999999999h", "1d"] {
            XCTAssertThrowsError(try parseDuration(bad), bad)
        }
        XCTAssertEqual(clock(59), "0:59")
        XCTAssertEqual(clock(3725), "1:02:05")
    }

    func testSensorGroups() {
        let result = grouped([Reading(key: "Tp01", celsius: 70), Reading(key: "Te00", celsius: 50),
                              Reading(key: "TB0T", celsius: 34), Reading(key: "TXYZ", celsius: 99)])
        XCTAssertEqual(result, [GroupReading(group: .cpu, hottest: 70, average: 60),
                                GroupReading(group: .battery, hottest: 34, average: 34)])
    }

    func testOutcome() {
        func check(stop: Bool = false, left: Int = 60, fans: [Ownership] = [.ours, .ours], missing: Int = 0) -> Outcome? {
            outcome(stopRequested: stop, secondsLeft: left, fans: fans, missingChecks: missing)
        }
        XCTAssertNil(check())
        XCTAssertNil(check(missing: patience - 1))
        XCTAssertEqual(check(stop: true), .stopped)
        XCTAssertEqual(check(left: 0), .timeUp)
        XCTAssertEqual(check(missing: patience), .sensorLost)
        XCTAssertEqual(check(fans: [.ours, .unreadable]), .fanUnreadable)
        XCTAssertEqual(check(left: 0, fans: [.changed, .ours]), .changedElsewhere)
    }

    func testActivePreset() {
        func fans(_ a: Double, _ b: Double, manual: Bool = true) -> [Fan] {
            zip(limits, [a, b]).enumerated().map { Fan(index: $0.offset, actual: 0, limits: $0.element.0, isManual: manual, target: $0.element.1) }
        }
        let presets = ["quiet": 25, "max": 100]
        XCTAssertEqual(activePresets(fans(2198, 2310), presets), ["quiet"])
        XCTAssertEqual(activePresets(fans(2198, 4744), presets), [])
        XCTAssertEqual(activePresets(fans(2198, 2310, manual: false), presets), [])
    }

    func testClipIgnoresColorCodes() {
        XCTAssertEqual(clip("\u{1B}[31mhello\u{1B}[0m world", 3), "\u{1B}[31mhel\u{1B}[0m")
        XCTAssertEqual(clip("hello", 10), "hello")
    }

    func testPresets() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = PresetStore(file: folder.appendingPathComponent("fan/presets.json"))
        XCTAssertEqual(try store.load(), PresetStore.defaults)
        try store.save([:])
        XCTAssertEqual(try store.load(), [:], "deleted defaults must not come back")
        try store.save(["quiet": 25])
        XCTAssertEqual(try store.load(), ["quiet": 25])
        for bad in [#"{"quiet": 400}"#, #"{"bad name": 5}"#, "junk"] {
            try Data(bad.utf8).write(to: store.file)
            XCTAssertThrowsError(try store.load(), bad)
        }
        for bad in ["", "a b", "--for", "é", String(repeating: "a", count: 33)] { XCTAssertThrowsError(try validatePresetName(bad), bad) }
    }

    func testFanArtTurnsAndKeepsItsShape() {
        let plain = Style(enabled: false, trueColor: false)
        let first = fanArt(radius: 6, angle: 0, style: plain), turned = fanArt(radius: 6, angle: 0.3, style: plain)
        XCTAssertEqual(first.count, 13)
        XCTAssertTrue(first.allSatisfy { $0.count == 25 })
        XCTAssertNotEqual(first, turned)
        XCTAssertEqual(visibleWidth(Style(enabled: true, trueColor: true).gradient("Fan ●")), 5)
    }
}
