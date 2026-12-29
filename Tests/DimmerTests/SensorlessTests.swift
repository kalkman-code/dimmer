import XCTest
@testable import Dimmer

@MainActor
private final class SensorlessOverlay: PrivacyBlurOverlay {
    private(set) var isVisible = false
    private(set) var strength = 0.0

    func update(privacyBlur: Bool, strength: Double, smoke: Double, reduceTransparency: Bool) {
        isVisible = privacyBlur
        self.strength = strength
    }

    #if DEBUG
    func describe() -> String { isVisible ? "visible" : "hidden" }
    #endif

    func stop() { isVisible = false; strength = 0 }
}

@MainActor
final class SensorlessTests: XCTestCase {
    private final class ScriptedSensor: LidSensing {
        var openError: Error?
        var readErrors: [Error] = []
        var angle = 110.0
        private(set) var closeCount = 0

        func open() throws {
            if let openError { throw openError }
        }

        func close() {
            closeCount += 1
        }

        func readAngleDegrees() throws -> Double {
            if !readErrors.isEmpty { throw readErrors.removeFirst() }
            return angle
        }
    }

    private func hardware(sensor: ScriptedSensor, devices: TestHardware) -> HardwareWorker {
        try! FileManager.default.createDirectory(at: devices.directory, withIntermediateDirectories: true)
        return HardwareWorker(makeSensor: { sensor }, makeBacklight: { devices.keyboard },
                              makeDisplay: { devices.display },
                              keyboardJournalURL: devices.directory.appendingPathComponent("keyboard.json"),
                              displayJournalURL: devices.directory.appendingPathComponent("display.json"))
    }

    func testForcedSensorlessStartSchedulesNoLidPollAndAllowsGoDark() throws {
        let suite = "SensorlessController-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let devices = TestHardware()
        defer { devices.cleanUp() }
        let controller = DimmerController(defaults: defaults, hardware: devices.worker(), forceSensorless: true)
        defer { controller.stop(); defaults.removePersistentDomain(forName: suite) }

        controller.start()

        XCTAssertEqual(controller.lidSensorState, .unavailable)
        XCTAssertFalse(controller.sensorPollTimerScheduled)
        XCTAssertTrue(controller.canGoDark)
    }

    func testProbeReadFailureRetriesThenStartsPolling() async throws {
        let suite = "SensorProbeRetry-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let sensor = ScriptedSensor()
        let devices = TestHardware()
        defer { devices.cleanUp() }
        sensor.readErrors = [SensorError.readFailed(-1)]
        let controller = DimmerController(defaults: defaults,
                                           hardware: hardware(sensor: sensor, devices: devices))
        defer { controller.stop() }

        controller.start()
        try await Task.sleep(nanoseconds: 2_500_000_000)

        XCTAssertEqual(controller.lidSensorState, .available)
        XCTAssertTrue(controller.sensorPollTimerScheduled)
        XCTAssertNotEqual(controller.errorMessage,
                          L10n.string("No readable lid sensor. Privacy veil, Go dark and Keep awake are available."))
    }

    func testProbeFailingPastFiveTriesNeverReportsSensorless() async throws {
        let suite = "SensorProbeSlowWake-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let sensor = ScriptedSensor()
        let devices = TestHardware()
        defer { devices.cleanUp() }
        sensor.readErrors = Array(repeating: SensorError.readFailed(-1), count: 5)
        let controller = DimmerController(defaults: defaults,
                                           hardware: hardware(sensor: sensor, devices: devices))
        defer { controller.stop() }

        controller.start()
        try await Task.sleep(nanoseconds: 9_500_000_000)

        XCTAssertTrue(sensor.readErrors.isEmpty)
        XCTAssertNotEqual(controller.lidSensorState, .unavailable)
        XCTAssertFalse(controller.sensorPollTimerScheduled)
        XCTAssertNotEqual(controller.errorMessage,
                          L10n.string("No readable lid sensor. Privacy veil, Go dark and Keep awake are available."))
    }

    func testProbeUnavailableUsesSensorlessModeWithoutPolling() async throws {
        let suite = "SensorProbeAbsent-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let sensor = ScriptedSensor()
        sensor.openError = SensorError.unavailable
        let devices = TestHardware()
        defer { devices.cleanUp() }
        let controller = DimmerController(defaults: defaults,
                                           hardware: hardware(sensor: sensor, devices: devices))
        defer { controller.stop() }

        controller.start()
        try await Task.sleep(nanoseconds: 100_000_000)

        XCTAssertEqual(controller.lidSensorState, .unavailable)
        XCTAssertFalse(controller.sensorPollTimerScheduled)
    }

    func testMidRunReadFailureKeepsPollTimerAndRecovers() async throws {
        let suite = "SensorPollRetry-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let sensor = ScriptedSensor()
        let devices = TestHardware()
        defer { devices.cleanUp() }
        let controller = DimmerController(defaults: defaults,
                                           hardware: hardware(sensor: sensor, devices: devices))
        defer { controller.stop() }

        controller.start()
        try await Task.sleep(nanoseconds: 150_000_000)
        sensor.readErrors = [SensorError.readFailed(-1)]
        controller.pollForTesting()
        try await Task.sleep(nanoseconds: 150_000_000)

        XCTAssertEqual(controller.lidSensorState, .available)
        XCTAssertTrue(controller.sensorPollTimerScheduled)

        try await Task.sleep(nanoseconds: 2_100_000_000)
        XCTAssertEqual(controller.lidSensorState, .available)
        XCTAssertTrue(controller.sensorPollTimerScheduled)
        XCTAssertTrue(controller.hasLidAngle)
    }

    func testSensorlessDarkTimerWaitsForRestorationThenStops() async throws {
        let suite = "SensorlessDarkRestore-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let devices = TestHardware()
        defer { devices.cleanUp() }
        let controller = DimmerController(defaults: defaults, hardware: devices.worker())
        defer { controller.stop() }
        controller.simulateSensorAvailability(.unavailable)
        controller.goDark()
        try await Task.sleep(nanoseconds: 700_000_000)
        devices.keyboard.isIdleDimmed = true
        controller.simulateWake()
        try await Task.sleep(nanoseconds: 800_000_000)

        XCTAssertEqual(controller.darknessForTesting, 0)
        XCTAssertTrue(controller.darkTimerScheduledForTesting)

        devices.keyboard.isIdleDimmed = false
        // Restoration takes a 0.5 s settle window plus a few 30 Hz ticks; a busy Mac stretches both.
        for _ in 0..<200 where controller.darkTimerScheduledForTesting {
            try await Task.sleep(nanoseconds: 50_000_000)
        }

        XCTAssertFalse(controller.darkTimerScheduledForTesting)
    }

    func testPrivacyShortcutShowsVeilWithoutALidAngle() throws {
        let suite = "SensorlessPrivacy-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let overlay = SensorlessOverlay()
        let features = DimmerFeatures(defaults: defaults, overlay: overlay,
                                      lastInput: { (100, "keyboard") }, uptime: { 101 })
        defer { features.stop(); defaults.removePersistentDomain(forName: suite) }

        features.activatePrivacyBlurFromShortcut(at: 101, angle: nil)

        XCTAssertTrue(features.privacyBlurActive)
        XCTAssertTrue(overlay.isVisible)
        XCTAssertEqual(overlay.strength, features.privacyVeilBlurStrength, accuracy: 1e-9)
    }

    func testTransientReadFailuresHoldStateThroughTwoReadsThenRestoreOnThird() async throws {
        let sensor = ScriptedSensor()
        let devices = TestHardware()
        defer { devices.cleanUp() }
        let worker = hardware(sensor: sensor, devices: devices)
        let gate = PollGeneration()

        sensor.angle = 110
        _ = try worker.poll(keyboardRange: .keyboardDefault, screenRange: .screenDefault,
                            dimsKeyboard: true, dimsScreen: true, darkness: 0,
                            generation: gate.current, gate: gate)
        sensor.angle = 80
        _ = try worker.poll(keyboardRange: .keyboardDefault, screenRange: .screenDefault,
                            dimsKeyboard: true, dimsScreen: true, darkness: 0,
                            generation: gate.current, gate: gate)
        let dimmedKeyboard = devices.keyboard.brightness
        let dimmedDisplay = devices.display.brightness
        XCTAssertLessThan(dimmedKeyboard, 0.8)
        XCTAssertLessThan(dimmedDisplay, 0.6)

        sensor.readErrors = [SensorError.readFailed(-1), SensorError.readFailed(-1)]
        for _ in 0..<2 {
            XCTAssertThrowsError(try worker.poll(keyboardRange: .keyboardDefault, screenRange: .screenDefault,
                                                 dimsKeyboard: true, dimsScreen: true, darkness: 0,
                                                 generation: gate.current, gate: gate))
            XCTAssertEqual(devices.keyboard.brightness, dimmedKeyboard, accuracy: 0.001)
            XCTAssertEqual(devices.display.brightness, dimmedDisplay, accuracy: 0.001)
            XCTAssertEqual(sensor.closeCount, 0)
        }

        _ = try worker.poll(keyboardRange: .keyboardDefault, screenRange: .screenDefault,
                            dimsKeyboard: true, dimsScreen: true, darkness: 0,
                            generation: gate.current, gate: gate)
        let afterRecoveryKeyboard = devices.keyboard.brightness
        let afterRecoveryDisplay = devices.display.brightness

        sensor.readErrors = [SensorError.readFailed(-1), SensorError.readFailed(-1), SensorError.readFailed(-1)]
        for _ in 0..<2 {
            XCTAssertThrowsError(try worker.poll(keyboardRange: .keyboardDefault, screenRange: .screenDefault,
                                                 dimsKeyboard: true, dimsScreen: true, darkness: 0,
                                                 generation: gate.current, gate: gate))
            XCTAssertEqual(devices.keyboard.brightness, afterRecoveryKeyboard, accuracy: 0.001)
            XCTAssertEqual(devices.display.brightness, afterRecoveryDisplay, accuracy: 0.001)
            XCTAssertEqual(sensor.closeCount, 0)
        }

        XCTAssertThrowsError(try worker.poll(keyboardRange: .keyboardDefault, screenRange: .screenDefault,
                                             dimsKeyboard: true, dimsScreen: true, darkness: 0,
                                             generation: gate.current, gate: gate))
        XCTAssertEqual(devices.keyboard.brightness, 0.8, accuracy: 0.001)
        XCTAssertEqual(devices.display.brightness, 0.6, accuracy: 0.001)
        XCTAssertEqual(sensor.closeCount, 1)

        let suite = "SensorTransientController-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let controllerSensor = ScriptedSensor()
        let controllerDevices = TestHardware()
        defer { controllerDevices.cleanUp() }
        let controller = DimmerController(defaults: defaults,
                                          hardware: hardware(sensor: controllerSensor, devices: controllerDevices))
        defer { controller.stop() }

        controllerSensor.angle = 110
        controller.start()
        for _ in 0..<40 where controller.angle == nil {
            try await Task.sleep(nanoseconds: 25_000_000)
        }
        controllerSensor.angle = 80
        for _ in 0..<80 where controllerDevices.display.brightness >= 0.35 || controllerDevices.keyboard.brightness >= 0.5 {
            try await Task.sleep(nanoseconds: 25_000_000)
        }
        let heldDisplay = controllerDevices.display.brightness
        let heldKeyboard = controllerDevices.keyboard.brightness
        XCTAssertLessThan(heldDisplay, 0.35)
        XCTAssertLessThan(heldKeyboard, 0.5)

        var sawDisplayRestore = false
        controllerDevices.display.onWrite = { value in
            if value >= 0.55 { sawDisplayRestore = true }
        }
        controllerSensor.readErrors = [SensorError.readFailed(-1), SensorError.readFailed(-1)]
        for _ in 0..<2 {
            controller.pollForTesting()
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        controllerDevices.display.onWrite = nil
        XCTAssertFalse(sawDisplayRestore)
        XCTAssertNotNil(controller.angle)
        XCTAssertTrue(controller.hasLidAngle)
        XCTAssertLessThan(controllerDevices.display.brightness, 0.55)
        XCTAssertLessThan(controllerDevices.keyboard.brightness, 0.75)

        controllerSensor.readErrors = [SensorError.readFailed(-1), SensorError.readFailed(-1), SensorError.readFailed(-1)]
        for _ in 0..<60 where controllerDevices.display.brightness < 0.59 {
            try await Task.sleep(nanoseconds: 25_000_000)
        }
        XCTAssertEqual(controllerDevices.display.brightness, 0.6, accuracy: 0.001)
        XCTAssertEqual(controllerDevices.keyboard.brightness, 0.8, accuracy: 0.001)
        XCTAssertNil(controller.angle)
        XCTAssertTrue(controller.sensorPollTimerScheduled)
    }

    func testUnavailableSleepPauseAndQuitActAtOnceAfterTransientReadFailure() async throws {
        enum Action { case unavailable, pause, sleep, quit }
        for action in [Action.unavailable, .pause, .sleep, .quit] {
            let suite = "SensorImmediate-\(UUID().uuidString)"
            let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
            defer { defaults.removePersistentDomain(forName: suite) }
            let sensor = ScriptedSensor()
            let devices = TestHardware()
            defer { devices.cleanUp() }
            let controller = DimmerController(defaults: defaults,
                                              hardware: hardware(sensor: sensor, devices: devices))
            defer { controller.stop() }

            sensor.angle = 110
            controller.start()
            for _ in 0..<40 where controller.angle == nil {
                try await Task.sleep(nanoseconds: 25_000_000)
            }
            sensor.angle = 80
            for _ in 0..<40 where devices.display.brightness >= 0.59 {
                try await Task.sleep(nanoseconds: 25_000_000)
            }
            XCTAssertLessThan(devices.display.brightness, 0.6)
            XCTAssertLessThan(devices.keyboard.brightness, 0.8)

            sensor.readErrors = [SensorError.readFailed(-1)]
            controller.pollForTesting()
            try await Task.sleep(nanoseconds: 50_000_000)

            switch action {
            case .unavailable:
                sensor.readErrors = [SensorError.unavailable]
                controller.pollForTesting()
                for _ in 0..<40 where controller.lidSensorState != .unavailable || devices.display.brightness < 0.59 || devices.keyboard.brightness < 0.79 {
                    try await Task.sleep(nanoseconds: 25_000_000)
                }
                XCTAssertEqual(controller.lidSensorState, .unavailable)
                XCTAssertFalse(controller.sensorPollTimerScheduled)
            case .pause:
                controller.togglePaused()
                for _ in 0..<40 where devices.display.brightness < 0.59 || devices.keyboard.brightness < 0.79 {
                    try await Task.sleep(nanoseconds: 25_000_000)
                }
                XCTAssertTrue(controller.paused)
            case .sleep:
                controller.prepareForSleep()
            case .quit:
                controller.stop()
            }

            XCTAssertEqual(devices.display.brightness, 0.6, accuracy: 0.001)
            XCTAssertEqual(devices.keyboard.brightness, 0.8, accuracy: 0.001)
        }
    }

    func testSensorlessDarkRestorationContinuesEverySecondPastTenSeconds() async throws {
        let suite = "SensorlessDarkRecoveryPastTenSeconds-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        var clock = Date(timeIntervalSince1970: 1_000)
        let devices = TestHardware()
        defer { devices.cleanUp() }
        let controller = DimmerController(defaults: defaults,
                                          hardware: devices.worker(now: { clock }),
                                          now: { clock })
        defer { controller.stop() }

        controller.simulateSensorAvailability(.unavailable)
        controller.goDark()
        for _ in 0..<80 where devices.keyboard.brightness >= 0.79 {
            try await Task.sleep(nanoseconds: 25_000_000)
        }
        XCTAssertLessThan(devices.keyboard.brightness, 0.8)

        devices.keyboard.isIdleDimmed = true
        controller.simulateWake()
        for _ in 0..<120 where controller.darknessForTesting > 0 {
            try await Task.sleep(nanoseconds: 25_000_000)
        }
        XCTAssertEqual(controller.darknessForTesting, 0)

        for _ in 0..<80 where controller.darkTimerScheduledForTesting {
            clock.addTimeInterval(1)
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        XCTAssertFalse(controller.darkTimerScheduledForTesting)
        XCTAssertTrue(controller.darkRecoveryTimerScheduledForTesting)
        XCTAssertLessThan(devices.keyboard.brightness, 0.8)

        devices.keyboard.isIdleDimmed = false
        for _ in 0..<100 where controller.darkRecoveryTimerScheduledForTesting {
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        XCTAssertFalse(controller.darkRecoveryTimerScheduledForTesting)
        XCTAssertEqual(devices.keyboard.brightness, 0.8, accuracy: 0.001)
        let journalURL = devices.directory.appendingPathComponent("keyboard.json")
        XCTAssertNil(RecoveryJournal.load(from: journalURL))
    }

    func testSensorlessDarkRecoveryStopsOnGoDarkPauseSleepAndQuit() async throws {
        enum Action { case goDark, pause, sleep, quit }
        for action in [Action.goDark, .pause, .sleep, .quit] {
            let suite = "SensorlessDarkRecoveryStop-\(UUID().uuidString)"
            let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
            defer { defaults.removePersistentDomain(forName: suite) }
            var clock = Date(timeIntervalSince1970: 1_000)
            let devices = TestHardware()
            defer { devices.cleanUp() }
            let controller = DimmerController(defaults: defaults,
                                              hardware: devices.worker(now: { clock }),
                                              now: { clock })
            defer { controller.stop() }

            controller.simulateSensorAvailability(.unavailable)
            controller.goDark()
            for _ in 0..<120 where devices.keyboard.brightness >= 0.79 {
                try await Task.sleep(nanoseconds: 25_000_000)
            }
            devices.keyboard.isIdleDimmed = true
            controller.simulateWake()
            for _ in 0..<120 where controller.darknessForTesting > 0 {
                try await Task.sleep(nanoseconds: 25_000_000)
            }
            for _ in 0..<80 where !controller.darkRecoveryTimerScheduledForTesting {
                clock.addTimeInterval(1)
                try await Task.sleep(nanoseconds: 50_000_000)
            }
            XCTAssertTrue(controller.darkRecoveryTimerScheduledForTesting)

            switch action {
            case .goDark:
                controller.goDark()
                XCTAssertTrue(controller.isDark)
            case .pause:
                controller.togglePaused()
                XCTAssertTrue(controller.paused)
            case .sleep:
                controller.prepareForSleep()
            case .quit:
                controller.stop()
            }

            XCTAssertFalse(controller.darkRecoveryTimerScheduledForTesting)
        }
    }

    func testDarkTimerDropsToFourHzWhenFullyDarkAndWakesPromptlyWithSmoothFade() async throws {
        let suite = "DarkTimerRate-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let devices = TestHardware()
        defer { devices.cleanUp() }
        var inputChecks = 0
        let simulatedInput: (seconds: Double, kind: String) = (100, "none")
        let controller = DimmerController(defaults: defaults, hardware: devices.worker(),
                                          lastInput: {
                                              inputChecks += 1
                                              return simulatedInput
                                          })
        defer { controller.stop() }

        controller.simulateSensorAvailability(.available)
        controller.simulateLid(angle: 110)
        controller.goDark()
        XCTAssertEqual(try XCTUnwrap(controller.darkTimerIntervalForTesting), 1.0 / 30, accuracy: 0.001)
        for _ in 0..<120 where controller.darknessForTesting < 1 {
            try await Task.sleep(nanoseconds: 25_000_000)
        }
        XCTAssertEqual(controller.darknessForTesting, 1)
        XCTAssertEqual(try XCTUnwrap(controller.darkTimerIntervalForTesting), 0.25, accuracy: 0.001)

        try await Task.sleep(nanoseconds: 100_000_000)
        inputChecks = 0
        try await Task.sleep(nanoseconds: 1_000_000_000)
        let holdingTicks = inputChecks
        XCTAssertGreaterThanOrEqual(holdingTicks, 2)
        XCTAssertLessThanOrEqual(holdingTicks, 6,
                                 "Fully dark timer should drop near 4 Hz, got \(holdingTicks) ticks/s")

        for wakeKind in ["key", "pointer move", "lid"] {
            let wakeSuite = "DarkTimerWake-\(wakeKind)-\(UUID().uuidString)"
            let wakeDefaults = try XCTUnwrap(UserDefaults(suiteName: wakeSuite))
            defer { wakeDefaults.removePersistentDomain(forName: wakeSuite) }
            var currentInput: (seconds: Double, kind: String) = (100, "none")
            let wakeController = DimmerController(defaults: wakeDefaults, hardware: devices.worker(),
                                                  lastInput: { currentInput })
            defer { wakeController.stop() }

            wakeController.simulateSensorAvailability(.available)
            wakeController.simulateLid(angle: 110)
            wakeController.goDark()
            for _ in 0..<120 where wakeController.darknessForTesting < 1 {
                try await Task.sleep(nanoseconds: 25_000_000)
            }
            XCTAssertEqual(wakeController.darknessForTesting, 1)
            XCTAssertEqual(try XCTUnwrap(wakeController.darkTimerIntervalForTesting), 0.25, accuracy: 0.001)
            try await Task.sleep(nanoseconds: 500_000_000)

            let triggeredAt = ProcessInfo.processInfo.systemUptime
            if wakeKind == "lid" {
                wakeController.simulateLid(angle: 105)
            } else {
                currentInput = (0, wakeKind)
            }
            for _ in 0..<60 where wakeController.isDark {
                try await Task.sleep(nanoseconds: 10_000_000)
            }
            let latency = ProcessInfo.processInfo.systemUptime - triggeredAt
            XCTAssertFalse(wakeController.isDark, "\(wakeKind) did not wake from Go dark")
            XCTAssertLessThanOrEqual(latency, 0.3, "\(wakeKind) wake took \(latency)s")
            XCTAssertEqual(try XCTUnwrap(wakeController.darkTimerIntervalForTesting), 1.0 / 30, accuracy: 0.001)

            for _ in 0..<120 where wakeController.darkTimerScheduledForTesting {
                try await Task.sleep(nanoseconds: 25_000_000)
            }
            XCTAssertEqual(wakeController.darknessForTesting, 0)
            XCTAssertNil(wakeController.darkTimerIntervalForTesting)
        }
    }
}
