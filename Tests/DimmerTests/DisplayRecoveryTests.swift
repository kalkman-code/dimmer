import XCTest
@testable import Dimmer

final class DisplayRecoveryTests: XCTestCase {
    func testBrightnessKeyDuringCloseRampIsAdoptedWithoutRetryPause() throws {
        for step in [1, 4, 8] {
            for keyStep in [-0.0625, 0.0625] {
                let devices = TestHardware()
                defer { devices.cleanUp() }
                let worker = devices.worker()
                let gate = PollGeneration()
                var detector = SnapDetector()
                _ = try devices.poll(worker, gate: gate, detector: &detector, dimsKeyboard: false)
                devices.sensor.angle = 84
                var writes = 0
                var chosen: Double?
                devices.display.readbackAfterWrite = { target in
                    writes += 1
                    guard writes == step else { return target }
                    let changed = target + keyStep
                    chosen = changed
                    return changed
                }

                let changed = try devices.poll(worker, gate: gate, detector: &detector, dimsKeyboard: false)
                let level = try XCTUnwrap(chosen)
                XCTAssertEqual(ScreenStatus.from(changed.displayStatus), .active)
                XCTAssertEqual(try XCTUnwrap(changed.displayBrightness), level, accuracy: 0.0001)
                XCTAssertEqual(devices.display.brightness, level, accuracy: 0.0001)
                XCTAssertEqual(writes, step, "The old ramp must stop at the key press")
                let url = devices.directory.appendingPathComponent("display.json")
                let journal = try XCTUnwrap(DisplayRecoveryJournal.load(from: url))
                XCTAssertEqual(journal.originalBrightness, 0.6, accuracy: 0.0001)

                devices.display.readbackAfterWrite = nil
                let stationary = try devices.poll(worker, gate: gate, detector: &detector, dimsKeyboard: false)
                XCTAssertEqual(ScreenStatus.from(stationary.displayStatus), .active)
                XCTAssertEqual(devices.display.brightness, level, accuracy: 0.0001)
                devices.sensor.angle = 76
                let closing = try devices.poll(worker, gate: gate, detector: &detector, dimsKeyboard: false)
                XCTAssertEqual(ScreenStatus.from(closing.displayStatus), .active)
                XCTAssertLessThan(devices.display.brightness, level)
                devices.sensor.angle = 110
                _ = try devices.poll(worker, gate: gate, detector: &detector, dimsKeyboard: false)
                XCTAssertEqual(devices.display.brightness, 0.6, accuracy: 0.0001)
                XCTAssertNil(DisplayRecoveryJournal.load(from: url))
            }
        }
    }

    func testFailedDisplayWritesStillPauseDimming() throws {
        for failure in ["ignored", "partial", "api"] {
            let devices = TestHardware()
            defer { devices.cleanUp() }
            let worker = devices.worker()
            let gate = PollGeneration()
            var detector = SnapDetector()
            _ = try devices.poll(worker, gate: gate, detector: &detector, dimsKeyboard: false)
            devices.sensor.angle = 84
            if failure == "api" {
                devices.display.writeError = DisplayBrightnessError.brightnessWriteFailed(-1)
            } else {
                devices.display.readbackAfterWrite = { _ in failure == "ignored" ? 0.6 : 0.599 }
            }
            let failed = try devices.poll(worker, gate: gate, detector: &detector, dimsKeyboard: false)
            XCTAssertEqual(ScreenStatus.from(failed.displayStatus), .unavailable)
            XCTAssertNil(failed.displayBrightness)
            devices.display.writeError = nil
            devices.display.readbackAfterWrite = nil
            var writes = 0
            devices.display.onWrite = { _ in writes += 1 }
            let paused = try devices.poll(worker, gate: gate, detector: &detector, dimsKeyboard: false)
            XCTAssertEqual(ScreenStatus.from(paused.displayStatus), .retrying)
            XCTAssertEqual(writes, 0)
            devices.sensor.angle = 110
            _ = try devices.poll(worker, gate: gate, detector: &detector, dimsKeyboard: false)
            XCTAssertEqual(devices.display.brightness, 0.6, accuracy: 0.0001)
        }
    }

    func testReadbackMismatchDuringRestoreKeepsRecoveryPending() throws {
        let devices = TestHardware()
        defer { devices.cleanUp() }
        let worker = devices.worker()
        let gate = PollGeneration()
        var detector = SnapDetector()
        _ = try devices.poll(worker, gate: gate, detector: &detector, dimsKeyboard: false)
        devices.sensor.angle = 84
        _ = try devices.poll(worker, gate: gate, detector: &detector, dimsKeyboard: false)
        devices.display.readbackAfterWrite = { $0 + 0.0625 }
        devices.sensor.angle = 110
        let interrupted = try devices.poll(worker, gate: gate, detector: &detector, dimsKeyboard: false)
        XCTAssertEqual(ScreenStatus.from(interrupted.displayStatus), .restoring)
        let url = devices.directory.appendingPathComponent("display.json")
        XCTAssertEqual(try XCTUnwrap(DisplayRecoveryJournal.load(from: url)).originalBrightness, 0.6)
        devices.display.readbackAfterWrite = nil
        let restored = try devices.poll(worker, gate: gate, detector: &detector, dimsKeyboard: false)
        XCTAssertEqual(ScreenStatus.from(restored.displayStatus), .ready)
        XCTAssertEqual(devices.display.brightness, 0.6, accuracy: 0.0001)
        XCTAssertNil(DisplayRecoveryJournal.load(from: url))
    }

    func testGoDarkDoesNotAdoptMismatchedReadbackAsAnOutsideChange() throws {
        let devices = TestHardware()
        defer { devices.cleanUp() }
        let worker = devices.worker()
        let gate = PollGeneration()
        var detector = SnapDetector()
        _ = try devices.poll(worker, gate: gate, detector: &detector, dimsKeyboard: false)
        devices.display.readbackAfterWrite = { $0 + 0.0625 }
        let failed = try devices.poll(worker, gate: gate, detector: &detector, darkness: 1, dimsKeyboard: false)
        XCTAssertEqual(ScreenStatus.from(failed.displayStatus), .unavailable)
        XCTAssertNil(failed.displayBrightness)
        devices.display.readbackAfterWrite = nil
        let paused = try devices.poll(worker, gate: gate, detector: &detector, darkness: 1, dimsKeyboard: false)
        XCTAssertEqual(ScreenStatus.from(paused.displayStatus), .retrying)
    }

    func testOpenBrightnessChangeAfterRestoreDrivesNextClose() throws {
        let devices = TestHardware()
        defer { devices.cleanUp() }
        let worker = devices.worker()
        let gate = PollGeneration()
        var detector = SnapDetector()
        func poll(_ angle: Double) throws {
            devices.sensor.angle = angle
            _ = try devices.poll(worker, gate: gate, detector: &detector, dimsKeyboard: false)
        }
        devices.display.brightness = 0.5
        try poll(110)
        try poll(84)
        try poll(110)
        XCTAssertEqual(devices.display.brightness, 0.5, accuracy: 0.0001)
        devices.display.brightness = 0.5625
        try poll(110)
        try poll(84)
        XCTAssertEqual(devices.display.brightness, 0.28125, accuracy: 0.0001)
        try poll(110)
        XCTAssertEqual(devices.display.brightness, 0.5625, accuracy: 0.0001)
    }

    func testMidCloseChangeKeepsJournalAndCrashRecoveryOnTheOpenLevel() throws {
        let devices = TestHardware()
        defer { devices.cleanUp() }
        let worker = devices.worker()
        let gate = PollGeneration()
        var detector = SnapDetector()
        devices.display.brightness = 0.5
        _ = try devices.poll(worker, gate: gate, detector: &detector, dimsKeyboard: false)
        devices.sensor.angle = 84
        _ = try devices.poll(worker, gate: gate, detector: &detector, dimsKeyboard: false)
        devices.display.brightness = 0.4
        _ = try devices.poll(worker, gate: gate, detector: &detector, dimsKeyboard: false)
        let url = devices.directory.appendingPathComponent("display.json")
        XCTAssertEqual(try XCTUnwrap(DisplayRecoveryJournal.load(from: url)).originalBrightness, 0.5, accuracy: 0.0001)
        devices.sensor.angle = 110
        let relaunched = devices.worker()
        _ = try devices.poll(relaunched, gate: gate, detector: &detector, dimsKeyboard: false)
        XCTAssertEqual(devices.display.brightness, 0.5, accuracy: 0.0001)
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
    }

    func testLidHeldStillInsideTheRangeDoesNotRewriteTheJournal() throws {
        let devices = TestHardware()
        defer { devices.cleanUp() }
        let worker = devices.worker()
        let gate = PollGeneration()
        var detector = SnapDetector()
        _ = try devices.poll(worker, gate: gate, detector: &detector, dimsKeyboard: false)
        devices.sensor.angle = 84
        _ = try devices.poll(worker, gate: gate, detector: &detector, dimsKeyboard: false)
        let url = devices.directory.appendingPathComponent("display.json")
        // An atomic save replaces the file, so the file number changes with every write.
        func fileNumber() throws -> Int {
            try XCTUnwrap(FileManager.default.attributesOfItem(atPath: url.path)[.systemFileNumber] as? Int)
        }
        let settled = try XCTUnwrap(DisplayRecoveryJournal.load(from: url))
        XCTAssertEqual(settled.originalBrightness, 0.6, accuracy: 0.0001)
        let written = try fileNumber()
        var writes = 0
        devices.display.onWrite = { _ in writes += 1 }
        for _ in 0..<5 {
            let still = try devices.poll(worker, gate: gate, detector: &detector, dimsKeyboard: false)
            XCTAssertEqual(ScreenStatus.from(still.displayStatus), .active)
        }
        XCTAssertEqual(writes, 0)
        XCTAssertEqual(try fileNumber(), written, "A still lid must not rewrite the recovery journal")
        XCTAssertEqual(DisplayRecoveryJournal.load(from: url), settled)

        devices.sensor.angle = 76
        _ = try devices.poll(worker, gate: gate, detector: &detector, dimsKeyboard: false)
        XCTAssertEqual(try fileNumber(), written, "A move with the same original level must not rewrite the recovery journal")
        XCTAssertEqual(try XCTUnwrap(DisplayRecoveryJournal.load(from: url)).originalBrightness, 0.6, accuracy: 0.0001)
        let relaunched = devices.worker()
        devices.sensor.angle = 110
        _ = try devices.poll(relaunched, gate: gate, detector: &detector, dimsKeyboard: false)
        XCTAssertEqual(devices.display.brightness, 0.6, accuracy: 0.0001)
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
    }

    func testReopeningWithoutABlackFadeLeavesColourSettingsAlone() throws {
        let devices = TestHardware()
        defer { devices.cleanUp() }
        let worker = devices.worker()
        let gate = PollGeneration()
        var detector = SnapDetector()
        _ = try devices.poll(worker, gate: gate, detector: &detector, dimsKeyboard: false)
        devices.sensor.angle = 90
        _ = try devices.poll(worker, gate: gate, detector: &detector, dimsKeyboard: false)
        XCTAssertLessThan(devices.display.brightness, 0.6)
        devices.sensor.angle = 110
        _ = try devices.poll(worker, gate: gate, detector: &detector, dimsKeyboard: false)
        XCTAssertEqual(devices.display.brightness, 0.6, accuracy: 0.0001)
        XCTAssertEqual(devices.display.gammaRestores, 0, "Restoring ColorSync settings resets every display")

        devices.sensor.angle = 60
        _ = try devices.poll(worker, gate: gate, detector: &detector, dimsKeyboard: false)
        devices.sensor.angle = 110
        _ = try devices.poll(worker, gate: gate, detector: &detector, dimsKeyboard: false)
        XCTAssertEqual(devices.display.brightness, 0.6, accuracy: 0.0001)
        XCTAssertGreaterThan(devices.display.gammaRestores, 0, "A black fade must still be undone")
    }

    func testPollCancelledDuringARampStillCarriesItsLidSample() throws {
        let devices = TestHardware()
        defer { devices.cleanUp() }
        let worker = devices.worker()
        let gate = PollGeneration()
        var detector = SnapDetector()
        _ = try devices.poll(worker, gate: gate, detector: &detector, dimsKeyboard: false)
        devices.sensor.angle = 76
        devices.display.onWrite = { _ in gate.cancel() }
        XCTAssertThrowsError(try devices.poll(worker, gate: gate, detector: &detector, dimsKeyboard: false)) { error in
            let cancelled = error as? PollCancelled
            XCTAssertEqual(cancelled?.sample?.angle, 76)
            XCTAssertNotNil(cancelled?.angle)
        }
    }

    func testPauseOrSleepForgetsTheScreenLevelCapturedBefore() throws {
        let devices = TestHardware()
        defer { devices.cleanUp() }
        let worker = devices.worker()
        let gate = PollGeneration()
        var detector = SnapDetector()
        _ = try devices.poll(worker, gate: gate, detector: &detector, dimsKeyboard: false)
        devices.sensor.angle = 84
        _ = try devices.poll(worker, gate: gate, detector: &detector, dimsKeyboard: false)
        worker.restoreAndClose(resetKeyboardYield: false, forgetScreenBaseline: true)
        XCTAssertEqual(devices.display.brightness, 0.6, accuracy: 0.0001)

        // Automatic brightness moved the screen while the Mac slept with the lid part closed.
        devices.display.brightness = 0.3
        let woken = try devices.poll(worker, gate: gate, detector: &detector, dimsKeyboard: false)
        XCTAssertEqual(ScreenStatus.from(woken.displayStatus), .waitingForLid)
        XCTAssertEqual(devices.display.brightness, 0.3, accuracy: 0.0001)
        devices.sensor.angle = 110
        _ = try devices.poll(worker, gate: gate, detector: &detector, dimsKeyboard: false)
        XCTAssertEqual(devices.display.brightness, 0.3, accuracy: 0.0001, "The old level must not come back")
        devices.sensor.angle = 84
        _ = try devices.poll(worker, gate: gate, detector: &detector, dimsKeyboard: false)
        XCTAssertEqual(devices.display.brightness, 0.15, accuracy: 0.0001)
    }

    func testJournalSaveClampsOutOfRangeOriginalBrightness() throws {
        let devices = TestHardware()
        defer { devices.cleanUp() }
        let url = devices.directory.appendingPathComponent("display.json")
        for (original, expected) in [(2.25, 1.0), (-0.5, 0.0)] {
            try DisplayRecoveryJournal(originalBrightness: original).save(to: url)
            let json = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
            XCTAssertEqual(try XCTUnwrap(json["originalBrightness"] as? Double), expected)
        }
    }

    func testReleasedVersionsCanDecodeTheRecoveryFileOfAnInterruptedDim() throws {
        struct ReleasedJournal: Decodable {
            var originalBrightness: Double
            var lastWritten: Double
            var pendingBrightness: Double?
        }
        let devices = TestHardware()
        defer { devices.cleanUp() }
        let worker = devices.worker()
        let gate = PollGeneration()
        var detector = SnapDetector()
        _ = try devices.poll(worker, gate: gate, detector: &detector, dimsKeyboard: false)
        devices.sensor.angle = 84
        _ = try devices.poll(worker, gate: gate, detector: &detector, dimsKeyboard: false)
        XCTAssertLessThan(devices.display.brightness, 0.6)

        let data = try Data(contentsOf: devices.directory.appendingPathComponent("display.json"))
        let released = try JSONDecoder().decode(ReleasedJournal.self, from: data)

        XCTAssertEqual(released.originalBrightness, 0.6, accuracy: 0.0001)
        XCTAssertNil(released.pendingBrightness)
    }

    func testLegacyOutOfRangeJournalRecoveryCompletesAndDimmingResumes() throws {
        for (original, expected) in [(4.5, 1.0), (-0.5, 0.0)] {
            let devices = TestHardware()
            defer { devices.cleanUp() }
            let worker = devices.worker()
            let url = devices.directory.appendingPathComponent("display.json")
            let json: [String: Double] = ["originalBrightness": original, "lastWritten": 0.5]
            try JSONSerialization.data(withJSONObject: json).write(to: url)
            XCTAssertEqual(try XCTUnwrap(DisplayRecoveryJournal.load(from: url)).originalBrightness, expected)
            let gate = PollGeneration()
            var detector = SnapDetector()
            _ = try devices.poll(worker, gate: gate, detector: &detector, dimsKeyboard: false)
            XCTAssertEqual(devices.display.brightness, expected, accuracy: 0.0001)
            XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
            devices.sensor.angle = 84
            _ = try devices.poll(worker, gate: gate, detector: &detector, dimsKeyboard: false)
            XCTAssertEqual(devices.display.brightness, expected / 2, accuracy: 0.0001)
        }
    }

    func testMidCloseChangeGlidesBackToTheOpenLevelNearOpen() throws {
        let devices = TestHardware()
        defer { devices.cleanUp() }
        let worker = devices.worker()
        let gate = PollGeneration()
        var detector = SnapDetector()
        _ = try devices.poll(worker, gate: gate, detector: &detector, dimsKeyboard: false)
        let open = devices.display.brightness
        devices.sensor.angle = 84
        _ = try devices.poll(worker, gate: gate, detector: &detector, dimsKeyboard: false)
        devices.display.brightness = 0.9
        _ = try devices.poll(worker, gate: gate, detector: &detector, dimsKeyboard: false)
        let url = devices.directory.appendingPathComponent("display.json")
        XCTAssertEqual(try XCTUnwrap(DisplayRecoveryJournal.load(from: url)).originalBrightness, open, accuracy: 0.0001)
        devices.sensor.angle = 99
        // Let the angle filter reach its stationary value before counting writes.
        for _ in 0..<100 {
            _ = try devices.poll(worker, gate: gate, detector: &detector, dimsKeyboard: false)
        }
        var writes = 0
        devices.display.onWrite = { _ in writes += 1 }
        for _ in 0..<10 {
            _ = try devices.poll(worker, gate: gate, detector: &detector, dimsKeyboard: false)
        }
        XCTAssertEqual(writes, 0)
        XCTAssertLessThan(abs(devices.display.brightness - open), abs(0.9 - open))
        devices.sensor.angle = 110
        _ = try devices.poll(worker, gate: gate, detector: &detector, dimsKeyboard: false)
        XCTAssertEqual(devices.display.brightness, open, accuracy: 0.0001)
    }

    func testScreenRangeChangeDropsMidCloseAnchorAndKeepsDimming() throws {
        let range = DimRange(lowAngle: 68, lowLevel: 0, highAngle: 100, highLevel: 0.9)
        let cases: [(range: DimRange, targets: [Double])] = [
            (DimRange(lowAngle: 68, lowLevel: 0, highAngle: 100, highLevel: 0), [0, 0]),
            (DimRange(lowAngle: 88, lowLevel: 0, highAngle: 100, highLevel: 1), [0, 0]),
            (DimRange(lowAngle: 68, lowLevel: 0, highAngle: 100, highLevel: 0.5), [0.140625, 0.09375]),
        ]
        for item in cases {
            var logic = DisplayDimmingLogic()
            _ = logic.update(angle: 110, current: 0.75, range: range)
            _ = logic.update(angle: 84, current: 0.75, range: range)
            logic.markWritten(0.3375)
            XCTAssertEqual(logic.update(angle: 84, current: 0.4, range: range), .dim(target: 0.4, override: true))
            logic.markWritten(0.4)
            var current = 0.4
            for (angle, expected) in zip([80.0, 76.0], item.targets) {
                guard case .dim(let target, _) = logic.update(angle: angle, current: current, range: item.range) else {
                    XCTFail("Expected dimming after a screen-range change")
                    continue
                }
                XCTAssertTrue(target.isFinite)
                XCTAssertTrue((0...1).contains(target))
                XCTAssertEqual(target, expected, accuracy: 0.0001)
                logic.markWritten(target)
                current = target
            }
            XCTAssertTrue(logic.isDimming)
            XCTAssertEqual(try XCTUnwrap(logic.prepareRestore()), 0.75)
        }
    }

    func testDisplayRampWritesJournalOnlyWhenOriginalLevelIsCapturedOrChanges() throws {
        let devices = TestHardware()
        defer { devices.cleanUp() }
        let worker = devices.worker()
        let gate = PollGeneration()
        var detector = SnapDetector()
        let url = devices.directory.appendingPathComponent("display.json")
        func fileNumber() throws -> Int {
            try XCTUnwrap(FileManager.default.attributesOfItem(atPath: url.path)[.systemFileNumber] as? Int)
        }

        _ = try devices.poll(worker, gate: gate, detector: &detector, dimsKeyboard: false)
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))

        var seenFileNumbers: Set<Int> = []
        var writeSteps = 0
        devices.display.onWrite = { _ in
            writeSteps += 1
            if let inode = try? fileNumber() {
                seenFileNumbers.insert(inode)
            }
        }
        devices.sensor.angle = 84
        _ = try devices.poll(worker, gate: gate, detector: &detector, dimsKeyboard: false)

        XCTAssertGreaterThan(writeSteps, 1)
        let capturedInode = try fileNumber()
        seenFileNumbers.insert(capturedInode)
        XCTAssertEqual(seenFileNumbers.count, 1, "Ramp steps must not rewrite the display journal")
        XCTAssertEqual(try XCTUnwrap(DisplayRecoveryJournal.load(from: url)).originalBrightness, 0.6, accuracy: 0.0001)

        devices.sensor.angle = 72
        _ = try devices.poll(worker, gate: gate, detector: &detector, dimsKeyboard: false)
        seenFileNumbers.insert(try fileNumber())
        XCTAssertEqual(seenFileNumbers.count, 1, "Further moves with the same baseline must not rewrite the display journal")

        devices.display.onWrite = nil
        let relaunched = devices.worker()
        devices.sensor.angle = 110
        _ = try devices.poll(relaunched, gate: gate, detector: &detector, dimsKeyboard: false)
        XCTAssertEqual(devices.display.brightness, 0.6, accuracy: 0.0001)
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))

        let legacyWithPending = #"{"originalBrightness":0.7,"lastWritten":0.4,"pendingBrightness":0.35}"#
        try Data(legacyWithPending.utf8).write(to: url)
        let loaded = try XCTUnwrap(DisplayRecoveryJournal.load(from: url))
        XCTAssertEqual(loaded.originalBrightness, 0.7, accuracy: 0.0001)
    }
}
