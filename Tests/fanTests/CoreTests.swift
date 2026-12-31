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

    /// Feeds Smart one reading a second and returns its last answer.
    private func run(_ smart: inout SmartSpeed, _ celsius: Double, seconds: Int) -> Int? {
        (0..<seconds).map { _ in smart.next(celsius) }.last!
    }

    func testSmartFollowsTheTemperature() {
        for (celsius, percent) in [(40.0, nil), (59, nil), (60, 30), (70, 60), (80, 85), (85, 100), (100, 100)] as [(Double, Int?)] {
            var smart = SmartSpeed()
            XCTAssertEqual(run(&smart, celsius, seconds: 10), percent, "\(celsius)°")
        }
    }

    func testSmartIgnoresShortSpikesButReactsToHeat() {
        var smart = SmartSpeed()
        XCTAssertNil(smart.next(95), "one hot reading at the start")
        XCTAssertNil(run(&smart, 50, seconds: 8))
        XCTAssertNil(smart.next(90))
        XCTAssertNil(run(&smart, 50, seconds: 8))
        XCTAssertNotNil(run(&smart, 75, seconds: 4))
        XCTAssertEqual(run(&smart, 88, seconds: 8), 100)
    }

    func testSmartHoldsThenSlowsDownGently() {
        var smart = SmartSpeed()
        XCTAssertEqual(run(&smart, 90, seconds: 10), 100)
        XCTAssertEqual(run(&smart, 81, seconds: 600), 100, "a small drop must not slow the fans")
        XCTAssertFalse(smart.isHolding)

        XCTAssertEqual(run(&smart, 90, seconds: 10), 100)
        XCTAssertEqual(run(&smart, 45, seconds: 100), 100)
        XCTAssertTrue(smart.isHolding)
        XCTAssertEqual(run(&smart, 90, seconds: 10), 100, "heat restarts the hold")
        XCTAssertEqual(run(&smart, 45, seconds: 115), 100)

        var speeds: [Int] = [], seconds = 0
        while let speed = smart.next(45), seconds < 200 { speeds.append(speed); seconds += 1 }
        XCTAssertEqual(speeds, speeds.sorted(by: >))
        XCTAssertTrue((50...75).contains(seconds), "took \(seconds)s")
        XCTAssertFalse(smart.isHolding)
        XCTAssertNil(run(&smart, 45, seconds: 5), "stays on auto once cool")
    }

    func testTimers() throws {
        XCTAssertEqual(Mode.smart.defaultTimer, "1h")
        XCTAssertEqual(Mode.max.defaultTimer, "30m")
        XCTAssertNil(Mode.auto.defaultTimer)
        XCTAssertNil(try parseTimer("none"))
        XCTAssertEqual(try parseTimer("1h"), 3600)
        XCTAssertThrowsError(try parseTimer("never"))
        XCTAssertNil(outcome(stopRequested: false, secondsLeft: nil, fans: [.ours], missingChecks: 0))
    }

    func testClipIgnoresColorCodes() {
        XCTAssertEqual(clip("\u{1B}[31mhello\u{1B}[0m world", 3), "\u{1B}[31mhel\u{1B}[0m")
        XCTAssertEqual(clip("hello", 10), "hello")
    }

    func testAnimationSetting() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let settings = Settings(folder: folder)
        XCTAssertTrue(settings.showsAnimation)
        try settings.setShowsAnimation(false)
        XCTAssertFalse(settings.showsAnimation)
        try settings.setShowsAnimation(true)
        XCTAssertTrue(settings.showsAnimation)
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
