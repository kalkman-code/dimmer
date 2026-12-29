import XCTest
@testable import Dimmer

final class FeatureLogicTests: XCTestCase {
    func testKeepAwakeDeadlineUsesSelectedDuration() throws {
        let start = try XCTUnwrap(ISO8601DateFormatter().date(from: "2026-10-08T14:00:00Z"))
        XCTAssertEqual(
            AwakeSchedule.deadline(for: .fifteenMinutes, startedAt: start, untilTime: start),
            start.addingTimeInterval(15 * 60)
        )
        XCTAssertNil(AwakeSchedule.deadline(for: .off, startedAt: start, untilTime: start))
        XCTAssertNil(AwakeSchedule.deadline(for: .indefinitely, startedAt: start, untilTime: start))
    }

    func testPanelOffersEveryPresetAndUntilTimeOnlyWhenSelected() {
        let presets: [AwakeDuration] = [.off, .fifteenMinutes, .oneHour, .twoHours, .fiveHours, .indefinitely]
        for selected in presets {
            XCTAssertEqual(DimmerMenu.panelDurations(selected: selected), presets)
        }
        XCTAssertEqual(DimmerMenu.panelDurations(selected: .untilTime), presets + [.untilTime])
    }

    func testKeepAwakeUntilTimeRollsToTomorrowWhenThatTimeHasPassed() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try XCTUnwrap(TimeZone(secondsFromGMT: 0))
        let start = try XCTUnwrap(ISO8601DateFormatter().date(from: "2026-10-08T18:00:00Z"))
        let untilTime = try XCTUnwrap(ISO8601DateFormatter().date(from: "2026-10-08T17:00:00Z"))

        XCTAssertEqual(
            AwakeSchedule.deadline(for: .untilTime, startedAt: start, untilTime: untilTime, calendar: calendar),
            try XCTUnwrap(ISO8601DateFormatter().date(from: "2026-10-09T17:00:00Z"))
        )
    }

    // Feeds 10 Hz samples, the app's poll rate, and returns the detector's verdict for each.
    private func run(_ angles: [Double], settings: SnapSettings = SnapSettings(), from start: Double = 0,
                     detector: inout SnapDetector) -> [SnapDetector.Veil] {
        angles.enumerated().map { detector.observe(LidSample(angle: $1, time: start + Double($0) / 10), settings: settings) }
    }

    func testSnapFromAboveZoneLocksUntilReset() {
        var detector = SnapDetector()
        XCTAssertEqual(run([110, 110, 95, 80], detector: &detector).last, .snapped)
        XCTAssertEqual(detector.observe(LidSample(angle: 110, time: 1), settings: SnapSettings()), .snapped)
        detector.reset()
        XCTAssertEqual(detector.observe(LidSample(angle: 110, time: 2), settings: SnapSettings()), SnapDetector.Veil.none)
    }

    func testPushBackClearsFromLowestPostSnapAngle() {
        var detector = SnapDetector()
        XCTAssertEqual(run([110, 110, 100, 90], detector: &detector).last, .snapped)
        XCTAssertEqual(detector.lowestAngle, 90)
        XCTAssertFalse(detector.pushedBack(78, settings: SnapSettings()))
        XCTAssertEqual(detector.lowestAngle, 78)
        XCTAssertFalse(detector.pushedBack(79, settings: SnapSettings()))
        XCTAssertFalse(detector.pushedBack(80, settings: SnapSettings()))
        XCTAssertTrue(detector.pushedBack(81, settings: SnapSettings()))
    }

    // Flicks that began inside the zone (94°→87° at 69°/s, 78°→67° at
    // 55°/s with the zone at 50–101°) never fired, because a snap had to start above the zone.
    func testFlickStartingInsideTheZoneSnaps() {
        var zone = SnapSettings()
        zone.zoneLow = 50
        zone.zoneHigh = 101
        var detector = SnapDetector()
        XCTAssertEqual(run([94, 94, 87], settings: zone, detector: &detector).last, .snapped)
    }

    func testSlowerFlickFadesInPartlyThenOut() {
        var zone = SnapSettings()
        zone.zoneLow = 50
        zone.zoneHigh = 101
        var detector = SnapDetector()
        // 104°→91° over 0.6 s is about 21°/s: short of a snap at 60°/s, but a flick.
        let verdicts = run([104, 102, 100, 97, 95, 93, 91, 91, 91, 91, 91, 91], settings: zone, detector: &detector)
        XCTAssertTrue(verdicts.contains { if case .partial = $0 { return true } else { return false } })
        XCTAssertFalse(verdicts.contains(.snapped))
        XCTAssertEqual(verdicts.last, SnapDetector.Veil.none, "once the lid stops, the partial veil is released")
    }

    func testTypingWobbleNeverShowsTheVeil() {
        var detector = SnapDetector()
        let wobble = (0..<60).map { $0 % 2 == 0 ? 88.0 : 87.0 }
        XCTAssertEqual(Set(run(wobble, detector: &detector)), [.none])
    }

    func testSlowCloseNeverSnaps() {
        var detector = SnapDetector()
        let close = stride(from: 110.0, through: 70, by: -1.5).map { $0 }   // 15°/s at 10 Hz
        XCTAssertFalse(run(close, detector: &detector).contains(.snapped))
    }

    func testFastPassThatLandsBelowTheZoneDoesNotSnap() {
        var detector = SnapDetector()
        XCTAssertFalse(run([110, 60, 60], detector: &detector).contains(.snapped))
    }

    func testCustomZoneAndSnapSize() {
        var custom = SnapSettings()
        custom.zoneLow = 60
        custom.zoneHigh = 70
        custom.snapDegrees = 8
        var detector = SnapDetector()
        XCTAssertEqual(run([100, 100, 68], settings: custom, detector: &detector).last, .snapped)
        var small = SnapDetector()
        XCTAssertNotEqual(run([72, 72, 66], settings: custom, detector: &small).last, .snapped, "6° is under the 8° snap")
    }

    // Whatever the lid does, the veil level the overlay draws from stays a finite fraction.
    func testVeilLevelsStayFiniteUnderRandomLidMovement() {
        var generator = SystemRandomNumberGenerator()
        for _ in 0..<200 {
            var settings = SnapSettings(zoneLow: Double.random(in: 0...120, using: &generator), zoneHigh: 0,
                                        snapDegrees: Double.random(in: 1...40, using: &generator),
                                        minimumSpeed: Double.random(in: 10...300, using: &generator))
            settings.zoneHigh = settings.zoneLow + Double.random(in: 2...30, using: &generator)
            settings = settings.clamped(maximum: LidAxis.maximum)
            var detector = SnapDetector()
            var angle = Double.random(in: 0...130, using: &generator)
            for tick in 0..<80 {
                angle = min(130, max(0, angle + Double.random(in: -25...25, using: &generator)))
                switch detector.observe(LidSample(angle: angle, time: Double(tick) / 10), settings: settings) {
                case .partial(let level):
                    XCTAssertTrue(level.isFinite && level >= 0 && level <= 1, "level \(level)")
                case .snapped:
                    detector.reset()
                case .none:
                    break
                }
            }
        }
    }

    func testLiftHysteresis() {
        let detector = SnapDetector()
        XCTAssertFalse(detector.liftedAbove(100, settings: SnapSettings()))
        XCTAssertTrue(detector.liftedAbove(101, settings: SnapSettings()))
    }

    func testInputGraceRequiresPostSnapEvent() {
        XCTAssertFalse(SnapDetector.inputArrived(idleSeconds: 1, now: 10.3, blurredAt: 10))
        XCTAssertTrue(SnapDetector.inputArrived(idleSeconds: 0.2, now: 10.7, blurredAt: 10))
    }

    @MainActor
    func testInputClearsPartialVeilWithoutFurtherLidSamplesOrGrace() async throws {
        for kind in ["key", "pointer move", "scroll", "click"] {
            let suiteName = UUID().uuidString
            let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
            defer { defaults.removePersistentDomain(forName: suiteName) }
            let overlay = RecordingPrivacyBlurOverlay()
            let inputChecked = expectation(description: "Checks \(kind) while lid polling is stopped")
            let cleared = expectation(description: "Clears partial veil on \(kind)")
            var eventTime = 99.0
            var checkedOldInput = false
            var reportedClear = false
            let features = DimmerFeatures(defaults: defaults, overlay: overlay, lastInput: {
                if !checkedOldInput {
                    checkedOldInput = true
                    inputChecked.fulfill()
                }
                return (seconds: 100.31 - eventTime, kind: kind)
            }, uptime: { 100.31 })
            defer { features.stop() }
            features.privacyEnabled = true
            features.snap = SnapSettings(zoneLow: 50, zoneHigh: 101)
            overlay.onUpdate = { [weak overlay] visible in
                if !visible && overlay?.hasShownVeil == true && !reportedClear {
                    reportedClear = true
                    cleared.fulfill()
                }
            }
            for (index, angle) in [104.0, 102, 99, 96].enumerated() {
                features.update(sample: LidSample(angle: angle, time: 100 + Double(index) / 10))
            }

            await fulfillment(of: [inputChecked], timeout: 2)
            XCTAssertTrue(overlay.visible, "Input before the partial veil must not clear it")
            XCTAssertFalse(features.privacyBlurActive, "The flick must remain a partial veil")
            eventTime = 100.21
            await fulfillment(of: [cleared], timeout: 2)
            XCTAssertFalse(overlay.visible)
            XCTAssertEqual(overlay.strength, 0, "Input completes the clear without further lid samples")
        }
    }

    // A partial veil, as in the input-clearing test above: a locked one would hide the real pointer.
    @MainActor
    func testSnapVeilClearingOnInputLeavesTheAngleBlurUp() async throws {
        let overlay = AngleBlurRecorder()
        let defaults = try XCTUnwrap(UserDefaults(suiteName: UUID().uuidString))
        let clock = InputClock()
        let features = DimmerFeatures(defaults: defaults, overlay: overlay,
                                      lastInput: { (seconds: 100.31 - clock.eventTime, kind: "key") }, uptime: { 100.31 })
        features.angleBlurEnabled = true
        features.angleBlurRange = DimRange(lowAngle: 60, lowLevel: 0.2, highAngle: 110, highLevel: 0.2)
        features.privacyEnabled = true
        features.snap = SnapSettings(zoneLow: 50, zoneHigh: 101)
        features.setLidAngle(98)
        XCTAssertEqual(overlay.strength, 0.2, accuracy: 0.0001)
        let rose = expectation(description: "the stronger snap veil wins while it fades in")
        let cleared = expectation(description: "input clears the snap veil, not the angle blur")
        overlay.onUpdate = { strength, visible in
            if strength > 0.2 && !clock.rose {
                clock.rose = true
                rose.fulfill()
                clock.eventTime = 100.21
            } else if clock.rose && strength == 0.2 && visible && !clock.cleared {
                clock.cleared = true
                cleared.fulfill()
            }
        }
        for (index, angle) in [104.0, 102, 99, 96].enumerated() {
            features.update(sample: LidSample(angle: angle, time: 100 + Double(index) / 10))
        }
        await fulfillment(of: [rose, cleared], timeout: 3, enforceOrder: true)
        features.stop()
    }

    func testSnapSettingsClampingKeepsZoneInsideAxisAndTwoDegreesWide() {
        var settings = SnapSettings(zoneLow: 200, zoneHigh: -10, snapDegrees: 100, minimumSpeed: 1, blurStrength: 2)
        settings = settings.clamped(maximum: LidAxis.maximum)
        XCTAssertEqual(settings.zoneLow, 128)
        XCTAssertEqual(settings.zoneHigh, 130)
        XCTAssertGreaterThanOrEqual(settings.zoneHigh - settings.zoneLow, 2)
        XCTAssertEqual(settings.snapDegrees, 40)
        XCTAssertEqual(settings.minimumSpeed, 10)
        XCTAssertEqual(settings.blurStrength, 1)
        XCTAssertEqual(SnapSettings(smoke: 3).clamped(maximum: LidAxis.maximum).smoke, 1)
        XCTAssertEqual(SnapSettings(smoke: -1).clamped(maximum: LidAxis.maximum).smoke, 0)
        XCTAssertEqual(SnapSettings(clearSeconds: -1).clamped(maximum: LidAxis.maximum).clearSeconds, 0)
        XCTAssertEqual(SnapSettings(clearSeconds: 1).clamped(maximum: LidAxis.maximum).clearSeconds, 0.6)
    }

    func testSnapSettingsSavedBeforeTintKeepTheirValues() throws {
        // Legacy settings stored before the tint existed.
        let saved = #"{"blurStrength":0.44,"zoneLow":70,"zoneHigh":91,"snapDegrees":8,"minimumSpeed":90}"#
        let settings = try JSONDecoder().decode(SnapSettings.self, from: Data(saved.utf8))
        XCTAssertEqual(settings, SnapSettings(zoneLow: 70, zoneHigh: 91, snapDegrees: 8, minimumSpeed: 90, blurStrength: 0.44, smoke: 0, clearSeconds: 0.08))
        let roundTrip = try JSONDecoder().decode(SnapSettings.self, from: JSONEncoder().encode(SnapSettings(smoke: 0.6)))
        XCTAssertEqual(roundTrip.smoke, 0.6)
    }

    func testGoDarkScalesLevelsToOff() {
        XCTAssertEqual(GoDark.level(0.8, darkness: 0), 0.8)
        XCTAssertEqual(GoDark.level(0.8, darkness: 0.5), 0.4, accuracy: 0.0001)
        XCTAssertEqual(GoDark.level(0.8, darkness: 1), 0)
        XCTAssertEqual(GoDark.level(0.8, darkness: 3), 0)
    }

    func testGoDarkIgnoresTheChoosingClickThenWakesOnInputOrLidMove() {
        // Input 0.5 s after going dark (inside the grace) does not wake it; input after 1.5 s does.
        XCTAssertFalse(GoDark.shouldWake(idleSeconds: 0, now: 100.5, darkAt: 100, angle: 110, startAngle: 110))
        XCTAssertTrue(GoDark.shouldWake(idleSeconds: 0, now: 101.5, darkAt: 100, angle: 110, startAngle: 110))
        XCTAssertFalse(GoDark.shouldWake(idleSeconds: 30, now: 105, darkAt: 100, angle: 112, startAngle: 110))
        XCTAssertTrue(GoDark.shouldWake(idleSeconds: 30, now: 105, darkAt: 100, angle: 107, startAngle: 110))
    }

    func testGoDarkGammaReachesBlackOnlyAtFullDarkness() {
        let range = DimRange.keyboardDefault
        XCTAssertEqual(DisplayGammaFade.factor(angle: 110, range: range, darkness: 0), 1)
        XCTAssertEqual(DisplayGammaFade.factor(angle: 110, range: range, darkness: 0.5), 1)
        XCTAssertEqual(DisplayGammaFade.factor(angle: 110, range: range, darkness: 1), 0)
        let midway = DisplayGammaFade.factor(angle: 110, range: range, darkness: 0.8)
        XCTAssertGreaterThan(midway, 0)
        XCTAssertLessThan(midway, 1)
    }

    func testGoDarkWithTheLidOpenCapturesAndDimsTheScreen() {
        var logic = DisplayDimmingLogic()
        guard case .dim(let half, _) = logic.update(angle: 110, current: 0.6, range: .screenDefault, darkness: 0.5) else {
            return XCTFail("Go dark should dim even above the screen range")
        }
        XCTAssertEqual(logic.baseline, 0.6)
        XCTAssertEqual(half, 0.3, accuracy: 0.0001)
        guard case .dim(let off, _) = logic.update(angle: 110, current: 0.3, range: .screenDefault, darkness: 1) else {
            return XCTFail("Expected full darkness to dim")
        }
        XCTAssertEqual(off, 0)
        XCTAssertEqual(logic.update(angle: 110, current: 0, range: .screenDefault, darkness: 0), .idle)
        XCTAssertEqual(logic.prepareRestore(), 0.6)
    }

    func testLegacyMigrationKeepsASingleMovedSlider() {
        XCTAssertNil(DimRange.migrated(offAt: nil, fullAt: nil))
        XCTAssertEqual(DimRange.migrated(offAt: 50, fullAt: nil), DimRange(lowAngle: 50, lowLevel: 0, highAngle: 85, highLevel: 1))
        XCTAssertEqual(DimRange.migrated(offAt: nil, fullAt: 100), DimRange(lowAngle: 30, lowLevel: 0, highAngle: 100, highLevel: 1))
    }
}

@MainActor
private final class RecordingPrivacyBlurOverlay: PrivacyBlurOverlay {
    private(set) var visible = false
    private(set) var strength = 0.0
    private(set) var hasShownVeil = false
    var onUpdate: ((Bool) -> Void)?

    func update(privacyBlur: Bool, strength: Double, smoke: Double, reduceTransparency: Bool) {
        visible = privacyBlur
        self.strength = strength
        hasShownVeil = hasShownVeil || privacyBlur
        onUpdate?(privacyBlur)
    }

    func describe() -> String { "recording overlay" }
    func stop() {}
}

@MainActor
final class AngleBlurTests: XCTestCase {
    private func makeFeatures(_ overlay: AngleBlurRecorder, suite: String) throws -> (DimmerFeatures, UserDefaults) {
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        return (DimmerFeatures(defaults: defaults, overlay: overlay), defaults)
    }

    func testStrengthFollowsTheRangeAndIsOffUnlessEnabled() {
        let range = DimRange.blurDefault
        func strength(_ angle: Double?, enabled: Bool = true, held: Bool = false, reduce: Bool = false) -> Double {
            AngleLane.level(enabled: enabled, held: held, reduceTransparency: reduce, angle: angle, range: range)
        }
        XCTAssertEqual(strength(40), 1)
        XCTAssertEqual(strength(68), 1)
        XCTAssertEqual(strength(84), 0.5)
        XCTAssertEqual(strength(100), 0)
        XCTAssertEqual(strength(120), 0)
        XCTAssertEqual(strength(40, enabled: false), 0, "off by default and when switched off")
        XCTAssertEqual(strength(40, held: true), 0, "pause, sleep and Go dark hold it off")
        XCTAssertEqual(strength(40, reduce: true), 0, "Reduce Transparency removes it instead of covering the screen")
        XCTAssertEqual(strength(nil), 0, "no sensor, no blur")
    }

    func testBlurRangeAcceptsAnyLevelsAndRisingRanges() {
        let rising = DimRange(lowAngle: 30, lowLevel: 0.2, highAngle: 90, highLevel: 0.8)
        XCTAssertEqual(AngleLane.level(enabled: true, held: false, reduceTransparency: false, angle: 60, range: rising), 0.5)
        let wild = DimRange(lowAngle: -5, lowLevel: 4, highAngle: 400, highLevel: -2).clamped(maximum: LidAxis.maximum)
        XCTAssertEqual(wild.lowLevel, 1)
        XCTAssertEqual(wild.highLevel, 0)
        XCTAssertEqual(wild.highAngle, LidAxis.maximum)
        XCTAssertEqual(wild.lowAngle, 0)
    }

    func testCombinedVeilTakesTheStrongerBlurAndDarkness() {
        let alone = VeilAppearance.combined(snap: 0, smoke: 0.6, angle: 0.4, angleSmoke: 0.8)
        XCTAssertEqual(alone.strength, 0.4)
        XCTAssertEqual(alone.smoke, 0.8, accuracy: 1e-9)
        let snap = VeilAppearance.combined(snap: 0.7, smoke: 0.6, angle: 0.5, angleSmoke: 0.2)
        XCTAssertEqual(snap.strength, 0.7)
        XCTAssertEqual(snap.smoke, 0.6)
        let angle = VeilAppearance.combined(snap: 0.5, smoke: 0.6, angle: 1, angleSmoke: 0.8)
        XCTAssertEqual(angle.strength, 1)
        XCTAssertEqual(angle.smoke, 0.8)
        let empty = VeilAppearance.combined(snap: 0, smoke: 1, angle: 0, angleSmoke: 1)
        XCTAssertEqual(empty.strength, 0)
        XCTAssertEqual(empty.smoke, 0)
    }

    func testEnabledLaneShowsTheSharedVeilByAngleAndHidesAtTheOpenEnd() throws {
        let overlay = AngleBlurRecorder()
        let (features, defaults) = try makeFeatures(overlay, suite: UUID().uuidString)
        defer { features.stop() }
        features.setLidAngle(80)
        XCTAssertFalse(overlay.visible, "disabled by default")
        XCTAssertFalse(features.angleBlurEnabled)
        features.angleBlurEnabled = true
        XCTAssertTrue(overlay.visible)
        XCTAssertEqual(overlay.strength, 0.63, accuracy: 0.0001)
        features.setLidAngle(100)
        XCTAssertFalse(overlay.visible, "no blur at the top end leaves no window up")
        features.setLidAngle(50)
        XCTAssertEqual(overlay.strength, 1)
        features.angleBlurEnabled = false
        XCTAssertFalse(overlay.visible)
        XCTAssertEqual(defaults.object(forKey: "angleBlurEnabled") as? Bool, false)
    }

    func testPauseSleepAndGoDarkEachHoldItOffUntilTheNextSampleAfterRelease() throws {
        for reason in ["pause", "sleep", "dark"] {
            let overlay = AngleBlurRecorder()
            let (features, _) = try makeFeatures(overlay, suite: UUID().uuidString)
            features.angleBlurEnabled = true
            features.setLidAngle(60)
            XCTAssertTrue(overlay.visible, reason)
            features.holdAngleLanes(reason, true)
            XCTAssertFalse(overlay.visible, "\(reason) clears it at once")
            features.setLidAngle(60)
            XCTAssertFalse(overlay.visible, "\(reason): samples arriving during the hold stay hidden")
            features.holdAngleLanes(reason, false)
            XCTAssertFalse(overlay.visible, "\(reason): a sample from before or during the hold is not redrawn on release")
            features.setLidAngle(60)
            XCTAssertTrue(overlay.visible, "\(reason): back with the next sample")
            features.stop()
        }
    }

    func testTwoHoldsNeedBothReleased() throws {
        let overlay = AngleBlurRecorder()
        let (features, _) = try makeFeatures(overlay, suite: UUID().uuidString)
        defer { features.stop() }
        features.angleBlurEnabled = true
        features.holdAngleLanes("pause", true)
        features.holdAngleLanes("dark", true)
        features.holdAngleLanes("pause", false)
        features.setLidAngle(60)
        XCTAssertFalse(overlay.visible)
        features.holdAngleLanes("dark", false)
        XCTAssertFalse(overlay.visible, "nothing is drawn from a sample taken during a hold")
        features.setLidAngle(60)
        XCTAssertTrue(overlay.visible)
    }

    func testQuitClearsItAndNothingBringsItBack() throws {
        let overlay = AngleBlurRecorder()
        let (features, _) = try makeFeatures(overlay, suite: UUID().uuidString)
        features.angleBlurEnabled = true
        features.setLidAngle(60)
        features.stop()
        XCTAssertFalse(overlay.visible)
        features.setLidAngle(60)
        XCTAssertFalse(overlay.visible)
    }

    func testSettingsPersistAndReloadThroughAClampedRange() throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let first = DimmerFeatures(defaults: defaults, overlay: AngleBlurRecorder())
        first.angleBlurEnabled = true
        first.angleBlurRange = DimRange(lowAngle: 40, lowLevel: 0.9, highAngle: 90, highLevel: 0.1)
        first.stop()
        let second = DimmerFeatures(defaults: defaults, overlay: AngleBlurRecorder())
        defer { second.stop() }
        XCTAssertTrue(second.angleBlurEnabled)
        XCTAssertEqual(second.angleBlurRange, DimRange(lowAngle: 40, lowLevel: 0.9, highAngle: 90, highLevel: 0.1))
        let fresh = DimmerFeatures(defaults: try XCTUnwrap(UserDefaults(suiteName: UUID().uuidString)), overlay: AngleBlurRecorder())
        defer { fresh.stop() }
        XCTAssertEqual(fresh.angleBlurRange, .blurDefault)
        XCTAssertFalse(fresh.angleBlurEnabled)
    }

    private func makeFeaturesWithWindows() throws -> (DimmerFeatures, FakeOverlayWindowFactory, UserDefaults, String) {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let screen = PrivacyOverlayScreen(displayID: 1, frame: NSRect(x: 0, y: 0, width: 1440, height: 900))
        let factory = FakeOverlayWindowFactory(screens: [screen])
        let manager = DimmerBlurOverlayManager(factory: factory, notificationCenter: NotificationCenter())
        let features = DimmerFeatures(defaults: defaults, overlay: manager,
                                      lastInput: { (100, "none") }, uptime: { 101 })
        return (features, factory, defaults, suite)
    }

    func testPollWithAStillLidRestoresAHiddenAngleBlur() throws {
        let (features, factory, defaults, suite) = try makeFeaturesWithWindows()
        defer { features.stop(); defaults.removePersistentDomain(forName: suite) }
        features.angleBlurEnabled = true
        features.setLidAngle(80)
        let window = try XCTUnwrap(factory.windows[1])
        XCTAssertTrue(window.isVisible)

        window.isVisible = false
        features.setLidAngle(80)

        XCTAssertTrue(window.isVisible)
        XCTAssertEqual(window.applyCount, 1)
        XCTAssertEqual(window.frameSetCount, 0)
    }

    func testPollWithAStillLidRestoresAHiddenLockedVeil() throws {
        let (features, factory, defaults, suite) = try makeFeaturesWithWindows()
        defer { features.stop(); defaults.removePersistentDomain(forName: suite) }
        features.setLidAngle(110)
        features.activatePrivacyBlurFromShortcut(at: 101, angle: 110)
        let window = try XCTUnwrap(factory.windows[1])
        XCTAssertTrue(features.privacyBlurActive)
        XCTAssertTrue(window.isVisible)

        window.isVisible = false
        features.setLidAngle(110)

        XCTAssertTrue(window.isVisible)
    }

    func testPollsWithAStillLidRepeatNoWindowChanges() throws {
        let (features, factory, defaults, suite) = try makeFeaturesWithWindows()
        defer { features.stop(); defaults.removePersistentDomain(forName: suite) }
        for _ in 0..<100 { features.setLidAngle(110) }
        XCTAssertTrue(factory.windows.isEmpty)

        features.angleBlurEnabled = true
        for _ in 0..<100 { features.setLidAngle(84) }
        let window = try XCTUnwrap(factory.windows[1])
        XCTAssertEqual([window.frameSetCount, window.applyCount, window.orderFrontCount, window.dismissCount], [0, 1, 1, 0])

        for _ in 0..<100 { features.setLidAngle(76) }
        XCTAssertEqual([window.frameSetCount, window.applyCount, window.orderFrontCount, window.dismissCount], [0, 2, 1, 0])

        for _ in 0..<100 { features.setLidAngle(110) }
        XCTAssertEqual([window.frameSetCount, window.applyCount, window.orderFrontCount, window.dismissCount], [0, 2, 1, 1])
    }

    func testBlurOverlayManagerSkipsUnchangedWindowsAndReconcilesScreenOrVisibilityChanges() async throws {
        let first = PrivacyOverlayScreen(displayID: 1, frame: NSRect(x: 0, y: 0, width: 1440, height: 900))
        let second = PrivacyOverlayScreen(displayID: 2, frame: NSRect(x: 1440, y: 0, width: 1920, height: 1080))
        let factory = FakeOverlayWindowFactory(screens: [first])
        let notifications = NotificationCenter()
        let manager = DimmerBlurOverlayManager(factory: factory, notificationCenter: notifications)
        defer { manager.stop() }

        manager.update(privacyBlur: false, strength: 0, smoke: 0, reduceTransparency: false)
        manager.update(privacyBlur: false, strength: 0, smoke: 0, reduceTransparency: false)
        XCTAssertTrue(factory.windows.isEmpty)

        manager.update(privacyBlur: true, strength: 0.7, smoke: 0.2, reduceTransparency: false)
        let firstWindow = try XCTUnwrap(factory.windows[1])
        XCTAssertEqual(firstWindow.frameSetCount, 0)
        XCTAssertEqual(firstWindow.applyCount, 1)
        XCTAssertEqual(firstWindow.orderFrontCount, 1)
        XCTAssertTrue(firstWindow.isVisible)

        for _ in 0..<5 {
            manager.update(privacyBlur: true, strength: 0.7, smoke: 0.2, reduceTransparency: false)
        }
        XCTAssertEqual(firstWindow.frameSetCount, 0)
        XCTAssertEqual(firstWindow.applyCount, 1)
        XCTAssertEqual(firstWindow.orderFrontCount, 1)

        firstWindow.isVisible = false
        manager.update(privacyBlur: true, strength: 0.7, smoke: 0.2, reduceTransparency: false)
        XCTAssertEqual(firstWindow.frameSetCount, 0)
        XCTAssertEqual(firstWindow.applyCount, 1)
        XCTAssertEqual(firstWindow.orderFrontCount, 2)
        XCTAssertTrue(firstWindow.isVisible)

        let resizedFirst = PrivacyOverlayScreen(displayID: 1, frame: NSRect(x: 0, y: 0, width: 1512, height: 982))
        factory.currentScreens = [resizedFirst, second]
        notifications.post(name: NSApplication.didChangeScreenParametersNotification, object: nil)
        try await Task.sleep(nanoseconds: 50_000_000)

        XCTAssertEqual(firstWindow.frame, resizedFirst.frame)
        XCTAssertEqual(firstWindow.frameSetCount, 1)
        XCTAssertEqual(firstWindow.applyCount, 1)
        let secondWindow = try XCTUnwrap(factory.windows[2])
        XCTAssertEqual(secondWindow.frame, second.frame)
        XCTAssertEqual(secondWindow.applyCount, 1)
        XCTAssertEqual(secondWindow.orderFrontCount, 1)
        XCTAssertTrue(secondWindow.isVisible)

        factory.currentScreens = [resizedFirst]
        notifications.post(name: NSApplication.didChangeScreenParametersNotification, object: nil)
        try await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertTrue(secondWindow.closed)

        manager.update(privacyBlur: false, strength: 0, smoke: 0, reduceTransparency: false)
        XCTAssertEqual(firstWindow.dismissCount, 1)
        XCTAssertFalse(firstWindow.isVisible)

        manager.update(privacyBlur: false, strength: 0, smoke: 0, reduceTransparency: false)
        XCTAssertEqual(firstWindow.dismissCount, 1)

        manager.update(privacyBlur: true, strength: 0.7, smoke: 0.2, reduceTransparency: false)
        XCTAssertEqual(firstWindow.applyCount, 2)
        XCTAssertEqual(firstWindow.orderFrontCount, 3)
        XCTAssertTrue(firstWindow.isVisible)
    }
}

@MainActor
private final class FakeOverlayWindow: PrivacyBlurWindowHandle {
    var frame: NSRect
    var isVisible = false
    private(set) var frameSetCount = 0
    private(set) var applyCount = 0
    private(set) var orderFrontCount = 0
    private(set) var dismissCount = 0
    private(set) var closed = false

    init(frame: NSRect) {
        self.frame = frame
    }

    func setFrame(_ frame: NSRect) {
        self.frame = frame
        frameSetCount += 1
    }

    func apply(alpha: CGFloat, smoke: Double, reduceTransparency: Bool) {
        applyCount += 1
    }

    func orderFront() {
        isVisible = true
        orderFrontCount += 1
    }

    func dismiss() {
        isVisible = false
        dismissCount += 1
    }

    func close() {
        isVisible = false
        closed = true
    }

    func describe() -> String { "fake" }
}

@MainActor
private final class FakeOverlayWindowFactory: PrivacyBlurWindowFactory {
    var currentScreens: [PrivacyOverlayScreen]
    private(set) var windows: [CGDirectDisplayID: FakeOverlayWindow] = [:]

    init(screens: [PrivacyOverlayScreen]) {
        self.currentScreens = screens
    }

    func screens() -> [PrivacyOverlayScreen] { currentScreens }

    func makeWindow(for screen: PrivacyOverlayScreen) -> any PrivacyBlurWindowHandle {
        let window = FakeOverlayWindow(frame: screen.frame)
        windows[screen.displayID] = window
        return window
    }
}

@MainActor
private final class AngleBlurRecorder: PrivacyBlurOverlay {
    private(set) var visible = false
    private(set) var strength = 0.0
    private(set) var smoke = 0.0
    private(set) var updateCount = 0
    var onUpdate: ((Double, Bool) -> Void)?

    func update(privacyBlur: Bool, strength: Double, smoke: Double, reduceTransparency: Bool) {
        defer { onUpdate?(strength, privacyBlur) }
        updateCount += 1
        visible = privacyBlur
        self.strength = strength
        self.smoke = smoke
    }

    #if DEBUG
    func describe() -> String { "angle blur recorder" }
    #endif
    func stop() {}
}

private final class InputClock: @unchecked Sendable {
    var eventTime = 99.0
    var rose = false
    var cleared = false
}
