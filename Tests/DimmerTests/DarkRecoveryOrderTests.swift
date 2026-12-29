import XCTest
@testable import Dimmer

@MainActor
final class DarkRecoveryOrderTests: XCTestCase {
    private final class RemovableSensor: LidSensing {
        var isRemoved = false

        func open() throws {
            if isRemoved { throw SensorError.unavailable }
        }

        func close() {}

        func readAngleDegrees() throws -> Double {
            if isRemoved { throw SensorError.unavailable }
            return 110
        }
    }

    private enum Step: String, CaseIterable {
        case loss, resume, pause, sleep, wake
    }

    @MainActor
    private final class Rig {
        let devices = TestHardware()
        let sensor = RemovableSensor()
        let controller: DimmerController
        private let defaults: UserDefaults
        private let suite = "DarkRecoveryOrder-\(UUID().uuidString)"
        private var clockOffset: TimeInterval = 0

        init() throws {
            defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
            let devices = devices
            let sensor = sensor
            try FileManager.default.createDirectory(at: devices.directory, withIntermediateDirectories: true)
            let worker = HardwareWorker(makeSensor: { sensor }, makeBacklight: { devices.keyboard },
                                        makeDisplay: { devices.display },
                                        keyboardJournalURL: devices.directory.appendingPathComponent("keyboard.json"),
                                        displayJournalURL: devices.directory.appendingPathComponent("display.json"))
            var offset: () -> TimeInterval = { 0 }
            controller = DimmerController(defaults: defaults, hardware: worker,
                                          now: { Date().addingTimeInterval(offset()) },
                                          lastInput: { (100, "none") })
            offset = { [unowned self] in self.clockOffset }
        }

        func skipRestoreDeadline() { clockOffset += 11 }

        func wait(_ seconds: TimeInterval, until done: () -> Bool) async throws {
            let deadline = Date().addingTimeInterval(seconds)
            while !done(), Date() < deadline { try await Task.sleep(nanoseconds: 20_000_000) }
        }

        func startWithYieldedKeyboard() async throws {
            controller.start()
            try await wait(15) { controller.hasLidAngle && devices.keyboard.brightness > 0.99 }
            devices.keyboard.brightness = 0.3
            try await wait(15) { controller.keyboardYielded }
            XCTAssertTrue(controller.keyboardYielded)
        }

        func goDarkThenBlockRestoration() async throws {
            controller.goDark()
            try await wait(15) { isBlack }
            XCTAssertTrue(isBlack)
            blockRestoration()
        }

        func blockRestoration() {
            devices.keyboard.isIdleDimmed = true
            devices.display.writeError = NSError(domain: "TestDisplay", code: 1)
        }

        func allowRestoration() {
            devices.keyboard.isIdleDimmed = false
            devices.display.writeError = nil
        }

        func loseSensor() async throws {
            sensor.isRemoved = true
            guard controller.sensorPollTimerScheduled else { return }
            try await wait(15) { controller.lidSensorState == .unavailable }
        }

        func perform(_ step: Step) async throws {
            switch step {
            case .loss: try await loseSensor()
            case .resume: controller.resumeKeyboard()
            case .pause: controller.togglePaused()
            case .sleep:
                controller.prepareForSleep()
                controller.resumeAfterWake()
            case .wake: controller.simulateWake()
            }
            try await Task.sleep(nanoseconds: 60_000_000)
        }

        var isBlack: Bool { devices.keyboard.brightness < 0.01 && devices.display.brightness < 0.01 }
        var isRestored: Bool { devices.keyboard.brightness > 0.29 && abs(devices.display.brightness - 0.6) < 0.001 }
        var levels: String { "keyboard \(devices.keyboard.brightness), display \(devices.display.brightness)" }

        func finish() {
            allowRestoration()
            controller.stop()
            devices.cleanUp()
            defaults.removePersistentDomain(forName: suite)
        }
    }

    private static func permutations(_ steps: [Step], length: Int) -> [[Step]] {
        guard length > 0 else { return [[]] }
        return steps.indices.flatMap { index -> [[Step]] in
            var rest = steps
            let first = rest.remove(at: index)
            return permutations(rest, length: length - 1).map { [first] + $0 }
        }
    }

    private func runOrders(length: Int, endingPaused: Bool,
                           _ check: @escaping @MainActor (Rig, String) async throws -> Void) async throws {
        let afterDark = Self.permutations(Step.allCases, length: length).map { (before: [Step](), after: $0) }
        let lostFirst = Self.permutations([.resume, .pause, .sleep, .wake], length: length - 1)
            .map { (before: [Step.loss], after: $0) }
        let orders = afterDark + lostFirst
        for start in stride(from: 0, to: orders.count, by: 36) {
            try await withThrowingTaskGroup(of: Void.self) { group in
                for order in orders[start..<min(start + 36, orders.count)] {
                    group.addTask { @MainActor in
                        let rig = try Rig()
                        defer { rig.finish() }
                        try await rig.startWithYieldedKeyboard()
                        for step in order.before { try await rig.perform(step) }
                        try await rig.goDarkThenBlockRestoration()
                        for step in order.after { try await rig.perform(step) }
                        var names = order.before.map(\.rawValue) + ["dark"] + order.after.map(\.rawValue)
                        if rig.controller.paused != endingPaused {
                            try await rig.perform(.pause)
                            names.append("unpause")
                        }
                        XCTAssertEqual(rig.controller.paused, endingPaused)
                        let name = names.joined(separator: " > ")
                        try await check(rig, name)
                    }
                }
                try await group.waitForAll()
            }
        }
    }

    func testNoOrderOfEventsLeavesTheScreenOrKeyboardDark() async throws {
        try await checkRestoration(endingPaused: false)
    }

    func testNoOrderOfEventsEndingPausedLeavesTheScreenOrKeyboardDark() async throws {
        try await checkRestoration(endingPaused: true)
    }

    func testQuitAfterAnyOrderOfEventsRestoresTheScreenAndKeyboard() async throws {
        try await checkQuit(endingPaused: false)
    }

    func testQuitAfterAnyOrderOfEventsEndingPausedRestoresTheScreenAndKeyboard() async throws {
        try await checkQuit(endingPaused: true)
    }

    private func checkRestoration(endingPaused: Bool) async throws {
        try await runOrders(length: 5, endingPaused: endingPaused) { rig, name in
            rig.allowRestoration()
            rig.controller.simulateWake()
            try await rig.wait(8) { rig.isRestored }
            XCTAssertTrue(rig.isRestored, "\(name): \(rig.levels)")
        }
    }

    private func checkQuit(endingPaused: Bool) async throws {
        try await runOrders(length: 3, endingPaused: endingPaused) { rig, name in
            rig.devices.display.writeError = nil
            rig.controller.stop()
            XCTAssertTrue(rig.isRestored, "\(name) > quit: \(rig.levels)")
        }
    }

    func testResumeKeyboardAfterSensorLossKeepsTheDarkRecoveryRunning() async throws {
        let rig = try Rig()
        defer { rig.finish() }
        try await rig.startWithYieldedKeyboard()
        try await rig.goDarkThenBlockRestoration()
        try await rig.loseSensor()
        XCTAssertEqual(rig.controller.lidSensorState, .unavailable)
        rig.controller.simulateWake()
        try await rig.wait(15) { rig.controller.darknessForTesting == 0 }
        try await Task.sleep(nanoseconds: 200_000_000)
        rig.skipRestoreDeadline()
        try await rig.wait(15) { rig.controller.darkRecoveryTimerScheduledForTesting }
        XCTAssertTrue(rig.controller.darkRecoveryTimerScheduledForTesting)
        XCTAssertTrue(rig.controller.canResumeKeyboard)

        rig.controller.resumeKeyboard()
        try await Task.sleep(nanoseconds: 500_000_000)
        rig.allowRestoration()
        try await rig.wait(8) { rig.isRestored }

        XCTAssertTrue(rig.isRestored, rig.levels)
        XCTAssertEqual(rig.devices.keyboard.brightness, 0.3, accuracy: 0.001)
    }
}
