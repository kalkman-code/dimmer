import AppKit
import SwiftUI
import XCTest
@testable import Dimmer

final class AccessibilityTests: XCTestCase {
    func testReducedTransparencySkipsNearMissVeilButKeepsLockedCover() {
        XCTAssertFalse(VeilAppearance.shouldShow(level: 0.4, locked: false, reduceTransparency: true))
        XCTAssertTrue(VeilAppearance.shouldShow(level: 0.4, locked: false, reduceTransparency: false))
        XCTAssertTrue(VeilAppearance.shouldShow(level: 1, locked: true, reduceTransparency: true))
        XCTAssertFalse(VeilAppearance.shouldShow(level: 0, locked: true, reduceTransparency: true))
    }
    func testReadoutsSpeakUnitsRatherThanAmbiguousSymbols() {
        XCTAssertEqual(AccessibilityReadout.value(74.6, unit: "°"), "75 degrees")
        XCTAssertEqual(AccessibilityReadout.value(1, unit: "°"), "1 degree")
        XCTAssertEqual(AccessibilityReadout.value(1, unit: "°/s"), "1 degree per second")
        XCTAssertEqual(AccessibilityReadout.value(1, unit: "ms"), "1 millisecond")
        XCTAssertEqual(AccessibilityReadout.value(74.5, unit: "°"), "74 degrees")
        XCTAssertEqual(AccessibilityReadout.value(-74.5, unit: "°"), "-74 degrees")
        XCTAssertEqual(AccessibilityReadout.value(60, unit: "°/s"), "60 degrees per second")
        XCTAssertEqual(AccessibilityReadout.value(350, unit: "ms"), "350 milliseconds")
        XCTAssertEqual(AccessibilityReadout.value(71, unit: "%"), "71 percent")
        XCTAssertEqual(AccessibilityReadout.range(0...130, unit: "°"), "Range 0 degrees to 130 degrees.")
        XCTAssertEqual(AccessibilityReadout.value(.nan, unit: "%"), "Invalid value")
        XCTAssertEqual(AccessibilityReadout.value(.infinity, unit: "°"), "Invalid value")
        XCTAssertEqual(AccessibilityReadout.value(1e20, unit: "%"), "100000000000000000000 percent")
    }

    func testReduceMotionAppliesVeilTargetsWithoutIntermediateFrames() {
        XCTAssertEqual(VeilTransition.level(from: 0, to: 0.6, elapsed: 0.01, fallingDuration: 0.35, reduceMotion: true), 0.6)
        XCTAssertEqual(VeilTransition.level(from: 1, to: 0, elapsed: 0.01, fallingDuration: 0.35, reduceMotion: true), 0)
        XCTAssertEqual(VeilTransition.level(from: 0, to: 1, elapsed: 0.09, fallingDuration: 0.35, reduceMotion: false), 0.5, accuracy: 0.001)
        XCTAssertEqual(VeilTransition.level(from: 1, to: 0, elapsed: 0.175, fallingDuration: 0.35, reduceMotion: false), 0.5, accuracy: 0.001)
        XCTAssertEqual(VeilTransition.level(from: 1, to: 0, elapsed: 0, fallingDuration: 0, reduceMotion: false), 0)
    }

    func testReduceMotionMakesGoDarkAndWakeImmediate() {
        XCTAssertEqual(GoDark.nextDarkness(0.2, isDark: true, elapsed: 0.01, reduceMotion: true), 1)
        XCTAssertEqual(GoDark.nextDarkness(0.8, isDark: false, elapsed: 0.01, reduceMotion: true), 0)
        XCTAssertEqual(GoDark.nextDarkness(0, isDark: true, elapsed: 0.4, reduceMotion: false), 0.5, accuracy: 0.001)
        XCTAssertEqual(GoDark.nextDarkness(1, isDark: false, elapsed: 0.3, reduceMotion: false), 0.5, accuracy: 0.001)
    }

    func testReducedTransparencyCoversContentEvenAtLowLockedStrength() {
        for strength in [0.01, 0.4, 1.0] {
            XCTAssertEqual(VeilAppearance.opacity(strength: strength, reduceTransparency: true), 1)
        }
        XCTAssertEqual(VeilAppearance.opacity(strength: 0, reduceTransparency: true), 0)
        XCTAssertEqual(VeilAppearance.opacity(strength: 0.4, reduceTransparency: false), 0.4)
        XCTAssertEqual(VeilAppearance.opacity(strength: 2, reduceTransparency: false), 1)
        XCTAssertEqual(VeilAppearance.opacity(strength: -1, reduceTransparency: true), 0)
    }

    @MainActor
    func testIncreasedContrastStrengthensBothTemplateGlyphStates() throws {
        func alphaMass(_ image: NSImage) throws -> Double {
            let bitmap = try XCTUnwrap(NSBitmapImageRep(data: try XCTUnwrap(image.tiffRepresentation)))
            var total = 0.0
            for y in 0..<bitmap.pixelsHigh {
                for x in 0..<bitmap.pixelsWide {
                    total += Double(try XCTUnwrap(bitmap.colorAt(x: x, y: y)).alphaComponent)
                }
            }
            return total
        }
        for paused in [false, true] {
            let normal = StatusGlyph.image(paused: paused)
            let contrast = StatusGlyph.image(paused: paused, increaseContrast: true)
            XCTAssertTrue(contrast.isTemplate)
            XCTAssertGreaterThan(try alphaMass(contrast), try alphaMass(normal))
        }
    }

    @MainActor
    func testLeavingExactAxisEditingDoesNotRecaptureFocus() {
        let field = NSTextField(string: "73")
        var finishes: [(Double?, Bool)] = []
        let coordinator = TagNumberField.Coordinator { finishes.append(($0, $1)) }
        coordinator.controlTextDidEndEditing(Notification(name: NSControl.textDidEndEditingNotification, object: field))
        XCTAssertEqual(finishes.count, 1)
        XCTAssertEqual(finishes.first?.0, 73)
        XCTAssertEqual(finishes.first?.1, false)
    }

    @MainActor
    func testEscapeCancelsOnceAndReturnCommitsOnceWithFocusRestored() {
        for cancel in [true, false] {
            let field = NSTextField(string: "37")
            var finishes: [(Double?, Bool)] = []
            let coordinator = TagNumberField.Coordinator { finishes.append(($0, $1)) }
            let selector = cancel ? #selector(NSResponder.cancelOperation(_:)) : #selector(NSResponder.insertNewline(_:))
            XCTAssertTrue(coordinator.control(field, textView: NSTextView(), doCommandBy: selector))
            coordinator.controlTextDidEndEditing(Notification(name: NSControl.textDidEndEditingNotification, object: field))
            XCTAssertEqual(finishes.count, 1)
            XCTAssertEqual(finishes.first?.0, cancel ? nil : 37)
            XCTAssertEqual(finishes.first?.1, true)
        }
    }

    @MainActor
    func testNonFiniteAxisEntryDoesNotReachTheRangeSetter() {
        let field = NSTextField(string: "nan")
        var finished = false
        let coordinator = TagNumberField.Coordinator { value, _ in
            XCTAssertNil(value)
            finished = true
        }
        coordinator.controlTextDidEndEditing(Notification(name: NSControl.textDidEndEditingNotification, object: field))
        XCTAssertTrue(finished)
    }

    @MainActor
    func testFeaturesLoadTheProvidedPreferencesRatherThanSharedTestState() throws {
        let name = "FeaturePreferencesTests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        defaults.set(true, forKey: "privacyBlurEnabled")
        defaults.set(try JSONEncoder().encode(SnapSettings(zoneLow: 20, zoneHigh: 60)), forKey: "snapSettings")
        let features = DimmerFeatures(defaults: defaults)
        XCTAssertTrue(features.privacyEnabled)
        XCTAssertEqual(features.snap.zoneLow, 20)
        XCTAssertEqual(features.snap.zoneHigh, 60)
        features.privacyEnabled = false
        features.snap = SnapSettings(zoneLow: 30, zoneHigh: 70)
        let reloaded = DimmerFeatures(defaults: defaults)
        XCTAssertFalse(reloaded.privacyEnabled)
        XCTAssertEqual(reloaded.snap.zoneLow, 30)
        XCTAssertEqual(reloaded.snap.zoneHigh, 70)
    }

    @MainActor
    func testLaneSwitchesExposeLiveReadingsToVoiceOverWithoutRedrawingLaneBox() throws {
        let previousLanguage = L10n.testLanguage
        L10n.testLanguage = "en-GB"
        defer { L10n.testLanguage = previousLanguage }

        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        app.finishLaunching()
        let pid = getpid()
        let answered = expectation(description: "AX server answered")
        nonisolated(unsafe) var axError = AXError.success
        DispatchQueue.global().async {
            var windows: CFTypeRef?
            axError = AXUIElementCopyAttributeValue(AXUIElementCreateApplication(pid), kAXWindowsAttribute as CFString, &windows)
            answered.fulfill()
        }
        wait(for: [answered], timeout: 5)
        XCTAssertEqual(axError, .success, "AX server query failed with \(axError.rawValue)")

        let suite = "LaneVoiceOverTests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let controller = DimmerController(defaults: defaults)
        controller.simulateSensorAvailability(.available)
        controller.dimsKeyboard = true
        controller.dimsScreen = true
        let features = DimmerFeatures(defaults: defaults, overlay: SilentAccessibilityOverlay())
        defer { features.stop() }
        features.privacyEnabled = true
        features.angleBlurEnabled = true
        let history = SettingsHistory(controller: controller, features: features)

        let view = VStack(alignment: .leading) {
            ForEach(AxisLane.allCases, id: \.self) { lane in
                LaneBox(lane: lane, controller: controller, features: features, history: history) {
                    EmptyView()
                }
            }
        }
        .frame(width: 640)

        let host = NSHostingView(rootView: view)
        let window = NSWindow(contentRect: NSRect(x: -10000, y: -10000, width: 640, height: 600),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.orderFront(nil)
        defer { window.close() }

        func drainAndDisplay() {
            for _ in 0..<4 { RunLoop.main.run(mode: .default, before: Date(timeIntervalSinceNow: 0.005)) }
            host.layoutSubtreeIfNeeded()
            host.displayIfNeeded()
        }

        func poll(_ angle: Double) {
            controller.simulatePoll((sample: LidSample(angle: angle, time: ProcessInfo.processInfo.systemUptime),
                                     angle: angle, brightness: 0.5, written: nil, displayBrightness: 0.8,
                                     displayStatus: L10n.string("Dimmer leaves automatic brightness unchanged."),
                                     keyboardStatus: nil))
            features.setLidAngle(angle)
            drainAndDisplay()
        }

        func switchValues() -> [String: String] {
            var values: [String: String] = [:]
            var visited = Set<ObjectIdentifier>()
            func visit(_ element: Any) {
                guard let object = element as? NSObject else { return }
                guard visited.insert(ObjectIdentifier(object)).inserted else { return }
                func read(_ name: String) -> Any? {
                    let selector = NSSelectorFromString(name)
                    return object.responds(to: selector) ? object.perform(selector)?.takeUnretainedValue() : nil
                }
                func text(_ value: Any?) -> String? {
                    (value as? NSAttributedString)?.string ?? value as? String
                }
                let role = read("accessibilityRole") as? String
                let subrole = read("accessibilitySubrole") as? String
                if object is NSSwitch || role == NSAccessibility.Role.checkBox.rawValue || subrole == NSAccessibility.Subrole.switch.rawValue {
                    let name = text(read("accessibilityLabel")) ?? text(read("accessibilityTitle")) ?? "<\(type(of: object))>"
                    let description = text(read("accessibilityValueDescription"))
                    let valueText = text(read("accessibilityValue")) ?? (read("accessibilityValue").map { "\($0)" })
                    let combined = [description, valueText].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " ")
                    values[name] = combined
                }
                for child in read("accessibilityChildren") as? [Any] ?? [] { visit(child) }
                if let view = object as? NSView {
                    for subview in view.subviews { visit(subview) }
                }
            }
            visit(host)
            return values
        }

        poll(84)
        let expectedAt84: [(String, String)] = [
            ("Dim the keyboard", AxisLane.keyboard.live(controller: controller, features: features, reading: controller.reading, lanes: features.laneReading)),
            ("Dim the screen too", AxisLane.screen.live(controller: controller, features: features, reading: controller.reading, lanes: features.laneReading)),
            ("Blur when the lid is snapped into the zone", AxisLane.privacy.live(controller: controller, features: features, reading: controller.reading, lanes: features.laneReading)),
            ("Blur the screen as the lid closes", AxisLane.blur.live(controller: controller, features: features, reading: controller.reading, lanes: features.laneReading)),
        ]
        let at84 = switchValues()
        for (label, expected) in expectedAt84 {
            let actual = try XCTUnwrap(at84[label], "Missing switch \(label); found: \(at84)")
            XCTAssertTrue(actual.hasPrefix("on, "), "Switch \(label) value '\(actual)' must say it is on")
            XCTAssertTrue(actual.contains(expected), "Switch \(label) value '\(actual)' must contain '\(expected)'")
        }

        BodyCount.reset()
        poll(110)
        for lane in AxisLane.allCases {
            XCTAssertEqual(BodyCount.counts["LaneBox.\(lane)", default: 0], 0)
            XCTAssertEqual(BodyCount.counts["LaneHeader.\(lane)", default: 0], 0)
        }
        let expectedAt110: [(String, String)] = [
            ("Dim the keyboard", AxisLane.keyboard.live(controller: controller, features: features, reading: controller.reading, lanes: features.laneReading)),
            ("Dim the screen too", AxisLane.screen.live(controller: controller, features: features, reading: controller.reading, lanes: features.laneReading)),
            ("Blur when the lid is snapped into the zone", AxisLane.privacy.live(controller: controller, features: features, reading: controller.reading, lanes: features.laneReading)),
            ("Blur the screen as the lid closes", AxisLane.blur.live(controller: controller, features: features, reading: controller.reading, lanes: features.laneReading)),
        ]
        let at110 = switchValues()
        for (label, expected) in expectedAt110 {
            let actual = try XCTUnwrap(at110[label], "Missing switch \(label); found: \(at110)")
            XCTAssertTrue(actual.hasPrefix("on, "), "Switch \(label) value '\(actual)' must say it is on")
            XCTAssertTrue(actual.contains(expected), "Switch \(label) value '\(actual)' must contain '\(expected)'")
        }

        controller.dimsKeyboard = false
        drainAndDisplay()
        let keyboardOff = try XCTUnwrap(switchValues()["Dim the keyboard"])
        XCTAssertTrue(keyboardOff.hasPrefix("off"), "Switch value '\(keyboardOff)' must say it is off")
    }
}

@MainActor
private final class SilentAccessibilityOverlay: PrivacyBlurOverlay {
    func update(privacyBlur: Bool, strength: Double, smoke: Double, reduceTransparency: Bool) {}
    func describe() -> String { "" }
    func stop() {}
}
