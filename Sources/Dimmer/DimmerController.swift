import AppKit
import Combine
import Foundation
import Observation
import os

// A poll cancelled mid-ramp has still read the lid. The sample travels with the cancellation so that snap
// detection and the readouts do not lose it.
struct PollCancelled: Error {
    var sample: LidSample?
    var angle: Double?
}

final class PollGeneration: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0

    var current: Int {
        lock.lock()
        defer { lock.unlock() }
        return value
    }

    func cancel() {
        lock.lock()
        value += 1
        lock.unlock()
    }

    func performIfCurrent(_ generation: Int, action: () throws -> Void) throws -> Bool {
        lock.lock()
        let current = generation == value
        lock.unlock()
        guard current else { return false }
        try action()
        return true
    }

    func isCurrent(_ generation: Int) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return generation == value
    }
}

protocol LidSensing: AnyObject {
    func open() throws
    func close()
    func readAngleDegrees() throws -> Double
}

enum LidSensorState: Equatable {
    case starting
    case available
    case unavailable
}

protocol KeyboardBacklightControlling: AnyObject {
    var isIdleDimmed: Bool { get }
    func read() throws -> (brightness: Double, automatic: Bool)
    func write(_ value: Double) throws -> Double
    func setAutomatic(_ enabled: Bool)
}

protocol DisplayBrightnessControlling: AnyObject {
    var displayID: UInt32 { get }
    func read() throws -> Double
    func write(_ value: Double) throws -> Double
    func setGammaScale(_ factor: Double) throws
    func clearCapturedGamma()
    func restoreGamma()
}

extension LidAngleSensor: LidSensing {}
extension KeyboardBacklight: KeyboardBacklightControlling {}
extension DisplayBrightness: DisplayBrightnessControlling {
    func restoreGamma() { Self.restoreGamma() }
}

typealias HardwarePoll = (sample: LidSample, angle: Double, brightness: Double?, written: Double?,
                          displayBrightness: Double?, displayStatus: String, keyboardStatus: String?)

final class HardwareWorker: @unchecked Sendable {
    private var sensor: (any LidSensing)?
    private var backlight: (any KeyboardBacklightControlling)?
    private var journal: RecoveryJournal?
    private var display: (any DisplayBrightnessControlling)?
    private var displayJournal: DisplayRecoveryJournal?
    private var storedDisplay: DisplayRecoveryJournal??
    private var keyboardRecoveryPending = false
    private var displayLogic = DisplayDimmingLogic()
    private var smoothedAngle: Double?
    private var keyboardAngleFilter = BrightnessAngleFilter()
    private var screenAngleFilter = BrightnessAngleFilter()
    private var yieldedControl = false
    private var keyboardIdle = KeyboardIdleLogic()
    private var lastKeyboardIdleDimmed: Bool?
    private var darkKeyboardBaseline: Double?
    private var darkDisplayBaseline: Double?
    private var darkGammaBaseline: Double?
    private var gammaActive = false
    private var lastGammaFactor: Double?
    private let logger = Logger(subsystem: "uk.co.kalkmancode.Dimmer", category: "display")
    private var displayRetryAfter = Date.distantPast
    private let makeSensor: () -> any LidSensing
    private let makeBacklight: () throws -> any KeyboardBacklightControlling
    private let makeDisplay: () throws -> any DisplayBrightnessControlling
    private let keyboardJournalURL: URL?
    private let displayJournalURL: URL?
    private var keyboardLatency = KeyboardTargetLatency()
    private var lastKeyboardDecision: KeyboardIdleLogic.Decision?
    private var lastPollTraceAt: TimeInterval = 0
    private enum KeyboardGoDarkPhase {
        case inactive
        case active(attempted: Bool)
        case waking
    }

    private var darkKeyboardRetryAfter = Date.distantPast
    private var keyboardControlRetryAfter = Date.distantPast
    private var keyboardControlFailureCount = 0
    private var keyboardControlErrorsLogged = Set<String>()
    private var keyboardGoDarkPhase = KeyboardGoDarkPhase.inactive
    private var lastKeyboardDarkness = 0.0
    private var darkKeyboardYielded = false
    private var consecutiveSensorReadFailures = 0
    private let now: () -> Date

    var isHoldingSensorReadFailure: Bool { consecutiveSensorReadFailures > 0 }

    init(makeSensor: @escaping () -> any LidSensing = { LidAngleSensor() },
         makeBacklight: @escaping () throws -> any KeyboardBacklightControlling = { try KeyboardBacklight() },
         makeDisplay: @escaping () throws -> any DisplayBrightnessControlling = { try DisplayBrightness() },
         keyboardJournalURL: URL? = nil, displayJournalURL: URL? = nil,
         now: @escaping () -> Date = Date.init) {
        self.makeSensor = makeSensor
        self.makeBacklight = makeBacklight
        self.makeDisplay = makeDisplay
        self.keyboardJournalURL = keyboardJournalURL
        self.displayJournalURL = displayJournalURL
        self.now = now
    }

    private static func isTransientSensorReadError(_ error: Error) -> Bool {
        guard let sensorError = error as? SensorError else { return false }
        switch sensorError {
        case .readFailed, .malformedReport: return true
        case .unavailable, .openFailed: return false
        }
    }

    func poll(keyboardRange: DimRange, screenRange: DimRange, dimsKeyboard: Bool, dimsScreen: Bool, darkness: Double, generation: Int, gate: PollGeneration) throws -> HardwarePoll {
        do {
            return try readAndApply(keyboardRange: keyboardRange, screenRange: screenRange, dimsKeyboard: dimsKeyboard, dimsScreen: dimsScreen, darkness: darkness, generation: generation, gate: gate)
        } catch {
            if error is PollCancelled { throw error }
            if Self.isTransientSensorReadError(error) {
                consecutiveSensorReadFailures += 1
                if consecutiveSensorReadFailures < 3 { throw error }
            }
            restoreAndClose(resetKeyboardYield: !yieldedControl)
            throw error
        }
    }

    func probeSensor() throws {
        do {
            if sensor == nil {
                let device = makeSensor()
                try device.open()
                sensor = device
            }
            _ = try sensor?.readAngleDegrees()
        } catch {
            sensor?.close()
            sensor = nil
            throw error
        }
    }

    func retryKeyboardControlNow() {
        keyboardControlRetryAfter = .distantPast
        keyboardControlFailureCount = 0
        darkKeyboardRetryAfter = .distantPast
    }

    private func prepareKeyboardGoDark(darkness: Double) {
        defer { lastKeyboardDarkness = darkness }
        if darkness > 0 {
            switch keyboardGoDarkPhase {
            case .inactive:
                keyboardGoDarkPhase = .active(attempted: false)
                darkKeyboardYielded = false
                retryKeyboardControlNow()
            case .active:
                if darkness < lastKeyboardDarkness {
                    keyboardGoDarkPhase = .waking
                    retryKeyboardControlNow()
                }
            case .waking:
                if darkness > lastKeyboardDarkness {
                    keyboardGoDarkPhase = .active(attempted: false)
                    darkKeyboardYielded = false
                    retryKeyboardControlNow()
                }
            }
        } else if case .inactive = keyboardGoDarkPhase {
            return
        } else {
            keyboardGoDarkPhase = .inactive
            darkKeyboardYielded = false
            retryKeyboardControlNow()
        }
    }

    private func consumeFirstGoDarkAttempt() -> Bool {
        guard case .active(attempted: false) = keyboardGoDarkPhase else { return false }
        keyboardGoDarkPhase = .active(attempted: true)
        return true
    }

    @discardableResult
    func darkTick(darkness: Double, generation: Int, gate: PollGeneration) throws -> Bool {
        guard gate.isCurrent(generation) else { return false }
        prepareKeyboardGoDark(darkness: darkness)
        if now() >= darkKeyboardRetryAfter {
            let firstGoDarkAttempt = consumeFirstGoDarkAttempt()
            do {
                if backlight == nil { backlight = try makeBacklight() }
                _ = try apply(0, range: .keyboardDefault, enabled: false, darkness: darkness,
                              firstGoDarkAttempt: firstGoDarkAttempt)
                darkKeyboardRetryAfter = .distantPast
            } catch {
                darkKeyboardRetryAfter = now().addingTimeInterval(2)
                logger.error("sensorless Go dark keyboard control unavailable: \(error.localizedDescription, privacy: .public)")
            }
        }
        guard gate.isCurrent(generation) else { return false }
        do {
            _ = try updateDisplay(angle: 0, range: .screenDefault, enabled: false, darkness: darkness,
                                  generation: generation, gate: gate)
        } catch {
            restoreAndClose(resetKeyboardYield: false)
            throw error
        }
        let keyboardRestored = journal == nil && RecoveryJournal.load(from: keyboardJournalURL) == nil
            && darkKeyboardBaseline == nil
        let displayRestored = displayLogic.baseline == nil && displayJournal == nil
            && storedDisplayJournal() == nil && !gammaActive
        return keyboardRestored && displayRestored
    }

    private func readAndApply(keyboardRange: DimRange, screenRange: DimRange, dimsKeyboard: Bool, dimsScreen: Bool, darkness: Double, generation: Int, gate: PollGeneration) throws -> HardwarePoll {
        if sensor == nil {
            let device = makeSensor()
            try device.open()
            sensor = device
        }
        let raw = try sensor!.readAngleDegrees()
        consecutiveSensorReadFailures = 0
        let sample = LidSample(angle: raw, time: ProcessInfo.processInfo.systemUptime)
        let angle = smoothedAngle.map { $0 * 0.65 + raw * 0.35 } ?? raw
        smoothedAngle = angle
        let keyboardAngle = keyboardAngleFilter.controlAngle(raw: raw, range: keyboardRange)
        let screenAngle = screenAngleFilter.controlAngle(raw: raw, range: screenRange)
        let rawTarget = keyboardRange.level(at: raw)
        var written: Double?
        var keyboardBrightness: Double?
        var keyboardError: String?
        guard gate.isCurrent(generation) else { throw PollCancelled(sample: sample, angle: angle) }
        prepareKeyboardGoDark(darkness: darkness)
        if now() >= keyboardControlRetryAfter {
            let firstGoDarkAttempt = consumeFirstGoDarkAttempt()
            do {
                if backlight == nil { backlight = try makeBacklight() }
                guard try gate.performIfCurrent(generation, action: {
                    written = try apply(keyboardAngle, range: keyboardRange, enabled: dimsKeyboard,
                                        darkness: darkness, firstGoDarkAttempt: firstGoDarkAttempt,
                                        latencySample: (rawTarget, sample.time))
                }) else {
                    throw PollCancelled(sample: sample, angle: angle)
                }
                keyboardBrightness = try backlight?.read().brightness
                if !keyboardControlErrorsLogged.isEmpty {
                    logger.info("keyboard control recovered")
                }
                keyboardControlErrorsLogged.removeAll()
                keyboardControlFailureCount = 0
                keyboardControlRetryAfter = .distantPast
            } catch is PollCancelled {
                throw PollCancelled(sample: sample, angle: angle)
            } catch {
                let description = error.localizedDescription
                if keyboardControlErrorsLogged.insert(description).inserted {
                    logger.error("keyboard control failed: \(description, privacy: .public)")
                }
                keyboardControlFailureCount = min(keyboardControlFailureCount + 1, 2)
                let delay = keyboardControlFailureCount == 1 ? 2.0 : 30.0
                keyboardControlRetryAfter = now().addingTimeInterval(delay)
                keyboardError = L10n.string("Keyboard dimming failed; retrying automatically. Screen and privacy control continue.")
            }
        } else if !keyboardControlErrorsLogged.isEmpty {
            keyboardError = L10n.string("Keyboard dimming failed; retrying automatically. Screen and privacy control continue.")
        }
        let displaySample: (brightness: Double?, status: String)
        do {
            displaySample = try updateDisplay(angle: screenAngle, range: screenRange, enabled: dimsScreen, darkness: darkness,
                                              generation: generation, gate: gate)
        } catch is PollCancelled {
            throw PollCancelled(sample: sample, angle: angle)
        }
        #if DEBUG
        if sample.time - lastPollTraceAt >= 1 {
            lastPollTraceAt = sample.time
            logger.info("lid state uptime=\(sample.time, privacy: .public) raw=\(raw, privacy: .public) filtered=\(angle, privacy: .public) keyboardTarget=\(rawTarget, privacy: .public) yielded=\(self.yieldedControl, privacy: .public) idle=\(self.backlight?.isIdleDimmed ?? false, privacy: .public) screenStatus=\(displaySample.status, privacy: .public) screenBaseline=\(self.displayLogic.baseline ?? -1, privacy: .public)")
        }
        #endif
        let keyboardStatus = yieldedControl
            ? L10n.string("Keyboard brightness changed outside Dimmer; control paused to respect it.")
            : keyboardError
        return (sample, angle, keyboardBrightness, written, displaySample.brightness,
                displaySample.status, keyboardStatus)
    }

    func restoreAndClose(finalQuit: Bool = false, resetKeyboardYield: Bool = true,
                         forgetScreenBaseline: Bool = false) {
        restoreDisplay()
        if finalQuit, backlight == nil, RecoveryJournal.load(from: keyboardJournalURL) != nil {
            backlight = try? makeBacklight()
        }
        // Brightness can change while Dimmer is paused or the Mac sleeps. The level captured before is then
        // no longer the user's own, so the next session captures a new one at full open.
        if forgetScreenBaseline, displayJournal == nil { displayLogic.reset() }
        if let backlight, let journal {
            var resolved = false
            if let current = try? backlight.read() {
                let settled = keyboardIdle.update(idleDimmed: backlight.isIdleDimmed,
                                                  current: current.brightness, automatic: current.automatic,
                                                  lastWritten: journal.lastWritten,
                                                  pendingBrightness: journal.pendingBrightness,
                                                  now: ProcessInfo.processInfo.systemUptime)
                let restoration = settled == .wait ? .wait : KeyboardIdleLogic.restoration(
                    idleDimmed: backlight.isIdleDimmed, ownsBrightness: journal.owns(current.brightness))

                var effectiveRestoration = restoration
                if effectiveRestoration == .wait, finalQuit, backlight.isIdleDimmed {
                    effectiveRestoration = .apply
                }

                switch effectiveRestoration {
                case .wait:
                    // Keep the journal: idle attenuation is not an ownership change, and writing
                    // here would light the keyboard during the user's chosen inactivity timeout.
                    resolved = false
                case .apply:
                    if let restored = try? backlight.write(journal.originalBrightness) {
                        if !backlight.isIdleDimmed {
                            var updated = journal
                            updated.lastWritten = restored
                            updated.pendingBrightness = nil
                            try? updated.save(to: keyboardJournalURL)
                        }
                        if abs(restored - journal.originalBrightness) <= 0.035 {
                            if finalQuit && backlight.isIdleDimmed {
                                resolved = true
                            } else if !backlight.isIdleDimmed {
                                resolved = true
                            }
                        }
                    }
                case .yield:
                    resolved = true
                }
                if journal.originalAutomatic && !current.automatic {
                    if effectiveRestoration == .yield {
                        do {
                            try enableAutomaticPreservingBrightness(current.brightness, on: backlight)
                        } catch {
                            resolved = false
                        }
                    } else {
                        backlight.setAutomatic(true)
                        if (try? backlight.read().automatic) != true { resolved = false }
                    }
                }
            }
            if resolved { RecoveryJournal.clear(at: keyboardJournalURL) }
            keyboardRecoveryPending = !resolved
        } else if let backlight, !yieldedControl || keyboardRecoveryPending, RecoveryJournal.load(from: keyboardJournalURL) != nil {
            _ = try? recoverStaleState(with: backlight, finalQuit: finalQuit)
        }
        journal = nil
        sensor?.close()
        sensor = nil
        backlight = nil
        smoothedAngle = nil
        keyboardAngleFilter = BrightnessAngleFilter()
        screenAngleFilter = BrightnessAngleFilter()
        keyboardLatency = KeyboardTargetLatency()
        lastKeyboardDecision = nil
        lastPollTraceAt = 0
        if resetKeyboardYield { yieldedControl = false }
        keyboardIdle = KeyboardIdleLogic()
        lastKeyboardIdleDimmed = nil
        darkKeyboardBaseline = nil
        darkDisplayBaseline = nil
        darkGammaBaseline = nil
        keyboardGoDarkPhase = .inactive
        lastKeyboardDarkness = 0
        darkKeyboardYielded = false
        consecutiveSensorReadFailures = 0
        retryKeyboardControlNow()
    }

    func resumeKeyboard() {
        if journal == nil {
            yieldedControl = false
        }
    }

    private func apply(_ angle: Double, range: DimRange, enabled: Bool, darkness: Double,
                       firstGoDarkAttempt: Bool = false,
                       latencySample: (target: Double, time: TimeInterval)? = nil) throws -> Double? {
        var latencyEligible = false
        defer { if !latencyEligible { keyboardLatency.suspend() } }
        if darkness <= 0 {
            darkKeyboardBaseline = nil
            darkKeyboardYielded = false
        }
        guard !darkKeyboardYielded else { return nil }
        guard !yieldedControl || darkness > 0 || darkKeyboardBaseline != nil || journal != nil
            || keyboardRecoveryPending else { return nil }
        guard let backlight else { return nil }
        var current = try backlight.read()
        let ownership = journal ?? RecoveryJournal.load(from: keyboardJournalURL)
        let idleDimmed = backlight.isIdleDimmed
        if lastKeyboardIdleDimmed != idleDimmed {
            logger.info("keyboard idle dimmed=\(idleDimmed, privacy: .public); native idle policy unchanged")
            lastKeyboardIdleDimmed = idleDimmed
        }
        let decision = keyboardIdle.update(idleDimmed: idleDimmed, current: current.brightness,
                                           automatic: current.automatic,
                                           lastWritten: ownership?.lastWritten,
                                           pendingBrightness: ownership?.pendingBrightness,
                                           now: ProcessInfo.processInfo.systemUptime)
        #if DEBUG
        if decision != lastKeyboardDecision {
            lastKeyboardDecision = decision
            let state = decision == .wait ? "wait" : decision == .yield ? "yield" : "apply"
            logger.info("keyboard decision=\(state, privacy: .public) uptime=\(ProcessInfo.processInfo.systemUptime, privacy: .public) idle=\(idleDimmed, privacy: .public) current=\(current.brightness, privacy: .public) automatic=\(current.automatic, privacy: .public) owned=\(ownership?.lastWritten ?? -1, privacy: .public) pending=\(ownership?.pendingBrightness ?? -1, privacy: .public)")
        }
        #endif
        if decision == .wait { return nil }
        if journal == nil {
            guard try recoverStaleState(with: backlight) else { return nil }
            current = try backlight.read()
        }
        if let journal, decision == .yield, enabled || darkness > 0 {
            var automaticResolved = true
            if journal.originalAutomatic && !current.automatic {
                do {
                    try enableAutomaticPreservingBrightness(current.brightness, on: backlight)
                } catch {
                    automaticResolved = false
                }
            }
            if automaticResolved { RecoveryJournal.clear(at: keyboardJournalURL) }
            self.journal = nil
            if enabled {
                yieldedControl = true
                logger.info("keyboard control yielded current=\(current.brightness, privacy: .public) automatic=\(current.automatic, privacy: .public) lastWritten=\(journal.lastWritten, privacy: .public); explicit resume required")
            }
            if darkness <= 0 { return nil }
            if !firstGoDarkAttempt {
                darkKeyboardBaseline = nil
                darkKeyboardYielded = true
                return nil
            }
            current = try backlight.read()
        }
        let capturedDarkBaseline = darkness > 0 && darkKeyboardBaseline == nil
        if capturedDarkBaseline { darkKeyboardBaseline = current.brightness }
        if (!enabled || yieldedControl) && darkness <= 0 {
            if let journal {
                let restoration = KeyboardIdleLogic.restoration(idleDimmed: backlight.isIdleDimmed,
                                                               ownsBrightness: journal.owns(current.brightness))
                guard restoration != .wait else { return nil }
                if restoration == .apply {
                    var pending = journal
                    pending.pendingBrightness = journal.originalBrightness
                    try pending.save(to: keyboardJournalURL)
                    self.journal = pending
                    let restored = try backlight.write(journal.originalBrightness)
                    guard !backlight.isIdleDimmed else { return nil }
                    pending.lastWritten = restored
                    pending.pendingBrightness = nil
                    self.journal = pending
                    try pending.save(to: keyboardJournalURL)
                    guard abs(restored - journal.originalBrightness) <= 0.035 else { throw BacklightError.writeMismatch }
                }
                if journal.originalAutomatic && !current.automatic {
                    if restoration == .yield {
                        try enableAutomaticPreservingBrightness(current.brightness, on: backlight)
                    } else {
                        backlight.setAutomatic(true)
                        guard try backlight.read().automatic else { throw BacklightError.automaticModeMismatch }
                    }
                }
                RecoveryJournal.clear(at: keyboardJournalURL)
                self.journal = nil
            }
            return nil
        }
        let createdJournal = journal == nil
        if createdJournal {
            let captured = RecoveryJournal(originalBrightness: current.brightness,
                                           originalAutomatic: current.automatic,
                                           lastWritten: current.brightness)
            do { try captured.save(to: keyboardJournalURL) } catch {
                if capturedDarkBaseline { darkKeyboardBaseline = nil }
                throw error
            }
            journal = captured
        }
        if current.automatic {
            backlight.setAutomatic(false)
            do {
                guard try !backlight.read().automatic else { throw BacklightError.automaticModeMismatch }
            } catch {
                if createdJournal {
                    RecoveryJournal.clear(at: keyboardJournalURL)
                    journal = nil
                }
                if capturedDarkBaseline {
                    darkKeyboardBaseline = nil
                }
                throw error
            }
        }
        let output = GoDark.level(darkKeyboardBaseline ?? range.level(at: angle), darkness: darkness)
        let skipWrite = abs(output - current.brightness) <= 0.008
            && abs(current.brightness - journal!.lastWritten) <= RecoveryJournal.ownershipTolerance
        if let latencySample, enabled, !yieldedControl, darkness == 0, !backlight.isIdleDimmed {
            latencyEligible = true
            keyboardLatency.observe(target: latencySample.target, readback: current.brightness,
                                    time: latencySample.time, active: !skipWrite)
        }
        if !skipWrite {
            var pending = journal!
            pending.pendingBrightness = output
            try pending.save(to: keyboardJournalURL)
            journal = pending
            let actual = try backlight.write(output)
            // Idle dimming can begin between the ownership check and the write. Leave the pending
            // target journalled; do not record the OS attenuation as our last brightness.
            if backlight.isIdleDimmed {
                latencyEligible = false
                return nil
            }
            pending.lastWritten = actual
            pending.pendingBrightness = nil
            journal = pending
            try pending.save(to: keyboardJournalURL)
            guard abs(actual - output) <= 0.035 else { throw BacklightError.writeMismatch }
            if latencyEligible {
                let elapsed = keyboardLatency.didWrite(target: output, readback: actual,
                                                       time: ProcessInfo.processInfo.systemUptime)
                #if DEBUG
                if let elapsed {
                    logger.info("angle-to-keyboard-brightness ms=\(elapsed, privacy: .public)")
                }
                #endif
            }
            return actual
        }
        return nil
    }

    private func enableAutomaticPreservingBrightness(_ brightness: Double,
                                                       on backlight: any KeyboardBacklightControlling) throws {
        backlight.setAutomatic(true)
        guard try backlight.read().automatic else { throw BacklightError.automaticModeMismatch }
        guard !backlight.isIdleDimmed else { return }
        _ = try? backlight.write(brightness)
    }

    @discardableResult
    private func recoverStaleState(with client: any KeyboardBacklightControlling, finalQuit: Bool = false) throws -> Bool {
        guard let stale = RecoveryJournal.load(from: keyboardJournalURL) else {
            keyboardRecoveryPending = false
            return true
        }
        let current = try client.read()
        let settled = keyboardIdle.update(idleDimmed: client.isIdleDimmed, current: current.brightness,
                                          automatic: current.automatic, lastWritten: stale.lastWritten,
                                          pendingBrightness: stale.pendingBrightness,
                                          now: ProcessInfo.processInfo.systemUptime)
        var restoration = KeyboardIdleLogic.restoration(idleDimmed: client.isIdleDimmed,
                                                       ownsBrightness: stale.owns(current.brightness))
        // Quitting writes the original level even while macOS holds the keyboard dark, as the in-memory
        // journal path does; a paused app that reopened the backlight reaches this one instead.
        let forcedByQuit = finalQuit && client.isIdleDimmed && (settled == .wait || restoration == .wait)
        if forcedByQuit {
            restoration = .apply
        } else {
            guard settled != .wait else { return false }
            guard restoration != .wait else { return false }
        }
        var brightnessResolved = restoration == .yield
        if !brightnessResolved {
            let restored = try? client.write(stale.originalBrightness)
            if let restored, !client.isIdleDimmed {
                var updated = stale
                updated.lastWritten = restored
                updated.pendingBrightness = nil
                try? updated.save(to: keyboardJournalURL)
            }
            guard let restored, abs(restored - stale.originalBrightness) <= 0.035 else {
                brightnessResolved = false
                if stale.originalAutomatic && !current.automatic {
                    client.setAutomatic(true)
                    guard try client.read().automatic else { throw BacklightError.automaticModeMismatch }
                }
                throw BacklightError.writeMismatch
            }
            guard !client.isIdleDimmed || forcedByQuit else { return false }
            brightnessResolved = true
        }
        var automaticResolved = true
        if stale.originalAutomatic && !current.automatic {
            if restoration == .yield {
                do {
                    try enableAutomaticPreservingBrightness(current.brightness, on: client)
                } catch {
                    automaticResolved = false
                }
            } else {
                client.setAutomatic(true)
                automaticResolved = try client.read().automatic
            }
        }
        guard brightnessResolved && automaticResolved else { throw BacklightError.automaticModeMismatch }
        RecoveryJournal.clear(at: keyboardJournalURL)
        keyboardRecoveryPending = false
        return true
    }

    func retryKeyboardRecovery() throws -> Bool {
        guard RecoveryJournal.load(from: keyboardJournalURL) != nil else { return true }
        if backlight == nil { backlight = try makeBacklight() }
        let resolved = try recoverStaleState(with: backlight!)
        if resolved {
            backlight = nil
            keyboardIdle = KeyboardIdleLogic()
        }
        return resolved
    }

    func retryDisplayRecovery() -> Bool {
        guard displayJournal != nil || storedDisplayJournal() != nil || gammaActive else { return true }
        restoreDisplay()
        guard displayJournal == nil, storedDisplayJournal() == nil, !gammaActive else { return false }
        displayLogic.reset()
        return true
    }

    private func updateDisplay(angle: Double, range: DimRange, enabled: Bool, darkness: Double,
                               generation: Int, gate: PollGeneration) throws -> (brightness: Double?, status: String) {
        guard enabled || darkness > 0 else {
            darkDisplayBaseline = nil
            darkGammaBaseline = nil
            let hasRecovery = displayLogic.baseline != nil || displayJournal != nil || storedDisplayJournal() != nil || gammaActive
            if hasRecovery {
                restoreDisplay()
                displayLogic.reset()
            }
            return (nil, L10n.string("Screen dimming is off."))
        }

        if darkness <= 0 {
            darkDisplayBaseline = nil
            darkGammaBaseline = nil
        }

        if display == nil {
            // A Mac with no usable built-in display (lid shut on an external screen) is asked again every 2 s, not every poll.
            guard Date() >= displayRetryAfter else { return (nil, L10n.string("Screen dimming will retry shortly.")) }
            do {
                display = try makeDisplay()
                try recoverStaleDisplayState()
            } catch {
                displayRetryAfter = Date().addingTimeInterval(2)
                logger.error("display dimming unavailable: \(error.localizedDescription, privacy: .public)")
                return (nil, error.localizedDescription)
            }
        }

        if angle >= range.highAngle && darkness <= 0 {
            let journalBaseline = displayJournal?.originalBrightness ?? storedDisplayJournal()?.originalBrightness
            if let baseline = displayLogic.isDimming ? displayLogic.prepareRestore() : journalBaseline {
                guard restoreDisplay(to: baseline) else {
                    return (try? display?.read(), L10n.string("Display brightness restoration is retrying."))
                }
            } else if gammaActive {
                restoreGamma(display: display)
            }
            do {
                let current = try display?.read()
                if let current {
                    let previousBaseline = displayLogic.baseline
                    let decision = displayLogic.update(angle: angle, current: current, range: range)
                    if case .capture(let value) = decision {
                        if previousBaseline == nil || abs(previousBaseline! - value) > 0.035 {
                            logger.info("display captured original=\(value, privacy: .public); automatic brightness unchanged; displayID=\(self.display!.displayID, privacy: .public)")
                        }
                    }
                    return (current, L10n.string("Screen ready."))
                }
                return (nil, L10n.string("Screen dimming is unavailable."))
            } catch {
                return (nil, error.localizedDescription)
            }
        }
        guard Date() >= displayRetryAfter else { return (nil, L10n.string("Screen dimming will retry shortly.")) }

        do {
            guard let display else { throw DisplayBrightnessError.controlsUnavailable }
            let current = try display.read()
            if darkness > 0, darkDisplayBaseline == nil {
                darkDisplayBaseline = current
                darkGammaBaseline = lastGammaFactor ?? 1
            }
            switch displayLogic.update(angle: darkness > 0 ? range.highAngle : angle, current: current, range: range, darkness: darkness) {
            case .capture:
                return (current, L10n.string("Screen ready."))
            case .waitForOpen:
                return (current, L10n.string("Screen dimming waits for the lid to open fully once."))
            case .dim(let lidTarget, let override):
                let target = darkDisplayBaseline.map { GoDark.level($0, darkness: darkness) } ?? lidTarget
                guard let baseline = displayLogic.baseline else { throw DisplayBrightnessError.controlsUnavailable }
                try saveDisplayJournal(DisplayRecoveryJournal(originalBrightness: baseline))
                if override {
                    logger.info("display override; brightness changed mid-close; kept here, gliding back to the open level on reopen")
                }
                let gammaFactor = darkGammaBaseline.map {
                    $0 * DisplayGammaFade.factor(angle: range.highAngle, range: range, darkness: darkness)
                } ?? DisplayGammaFade.factor(angle: angle, range: range)
                let ramp = try rampDisplay(brightness: target, gammaFactor: gammaFactor, display: display,
                                           generation: generation, gate: gate,
                                           adoptOutsideChanges: darkness <= 0 && range.level(at: angle) > 0)
                guard ramp.completed else { throw PollCancelled() }
                let actual: Double
                if let value = ramp.brightness { actual = value }
                else { actual = try display.read() }
                if ramp.outsideChange {
                    _ = displayLogic.update(angle: angle, current: actual, range: range, forceOutsideChange: true)
                    logger.info("display changed outside the ramp; keeping the new mid-close brightness")
                }
                displayLogic.markWritten(actual)
                // One line per real move; a lid held still is polled ten times a second.
                if abs(actual - current) > Double(Float.ulpOfOne) * 4 {
                    logger.info("display angle=\(angle, privacy: .public)° target=\(target, privacy: .public) readback=\(actual, privacy: .public)")
                }
                return (actual, L10n.string("Screen dimming is active."))
            case .idle:
                return (current, L10n.string("Screen ready."))
            }
        } catch {
            if error is PollCancelled { throw error }
            displayRetryAfter = Date().addingTimeInterval(2)
            logger.error("display dimming unavailable: \(error.localizedDescription, privacy: .public)")
            return (nil, error.localizedDescription)
        }
    }

    private func rampDisplay(brightness targetBrightness: Double?, gammaFactor targetGamma: Double?,
                             display: any DisplayBrightnessControlling, generation: Int?, gate: PollGeneration?,
                             restoreColorSyncWhenComplete: Bool = true, adoptOutsideChanges: Bool = false) throws
        -> (brightness: Double?, completed: Bool, outsideChange: Bool) {
        let startingBrightness = try display.read()
        let startingGamma = lastGammaFactor ?? 1
        let brightnessValues = targetBrightness.map {
            DisplayRampPlanner.values(from: startingBrightness, to: $0, maximumStep: 0.04)
        } ?? []
        let gammaValues = targetGamma.map {
            DisplayRampPlanner.values(from: startingGamma, to: $0, maximumStep: 0.08)
        } ?? []
        let started = Date()
        var brightness = startingBrightness
        var gamma = startingGamma
        var brightnessSteps = 0
        var gammaSteps = 0
        var brightnessMaxStep = 0.0
        var gammaMaxStep = 0.0
        let count = max(brightnessValues.count, gammaValues.count)
        for index in 0..<count {
            if let generation, let gate, !gate.isCurrent(generation) {
                logRamp(kind: "brightness", from: startingBrightness, to: brightness, steps: brightnessSteps,
                        maxStep: brightnessMaxStep, started: started, enabled: !brightnessValues.isEmpty)
                logRamp(kind: "gamma", from: startingGamma, to: gamma, steps: gammaSteps,
                        maxStep: gammaMaxStep, started: started, enabled: !gammaValues.isEmpty)
                return (brightness, false, false)
            }
            Thread.sleep(forTimeInterval: 0.016)
            if index < brightnessValues.count {
                let next = brightnessValues[index]
                do {
                    brightness = try display.write(next)
                } catch DisplayBrightnessError.brightnessReadbackMismatch(let actual) {
                    // An ignored or partial write stays between the last readback and this step.
                    // A level beyond that interval is an outside change; stop before overwriting it.
                    let noise = Double(Float.ulpOfOne) * 4
                    guard adoptOutsideChanges,
                          actual < min(brightness, next) - noise || actual > max(brightness, next) + noise else {
                        throw DisplayBrightnessError.brightnessReadbackMismatch(actual: actual)
                    }
                    return (actual, true, true)
                }
                displayLogic.markWritten(brightness)
                brightnessMaxStep = max(brightnessMaxStep, abs(brightness - (index == 0 ? startingBrightness : brightnessValues[index - 1])))
                brightnessSteps += 1
            }
            if index < gammaValues.count {
                let next = gammaValues[index]
                if next < 0.999, !gammaActive {
                    logger.info("display gamma on; black fade active")
                    gammaActive = true
                }
                if gammaActive || next < 0.999 { try display.setGammaScale(next) }
                gammaMaxStep = max(gammaMaxStep, abs(next - gamma))
                gamma = next
                lastGammaFactor = next
                gammaSteps += 1
            }
        }
        logRamp(kind: "brightness", from: startingBrightness, to: brightness, steps: brightnessSteps,
                maxStep: brightnessMaxStep, started: started, enabled: !brightnessValues.isEmpty)
        logRamp(kind: "gamma", from: startingGamma, to: gamma, steps: gammaSteps,
                maxStep: gammaMaxStep, started: started, enabled: !gammaValues.isEmpty)
        if restoreColorSyncWhenComplete, let targetGamma, targetGamma >= 0.999, gammaActive {
            restoreGamma(display: display)
        }
        return (brightness, true, false)
    }

    // Each save replaces the file atomically, so an unchanged journal is left on disk as it is.
    @discardableResult
    private func saveDisplayJournal(_ journal: DisplayRecoveryJournal) throws -> Bool {
        guard journal != displayJournal else { return false }
        try journal.save(to: displayJournalURL)
        displayJournal = journal
        storedDisplay = .some(journal)
        return true
    }

    // The journal left on disk by an earlier session. With the lid open there is none, and the poll asks ten
    // times a second, so the file is read once and then tracked through this worker's own saves and clears.
    private func storedDisplayJournal() -> DisplayRecoveryJournal? {
        if let storedDisplay { return storedDisplay }
        let loaded = DisplayRecoveryJournal.load(from: displayJournalURL)
        storedDisplay = .some(loaded)
        return loaded
    }

    private func clearStoredDisplayJournal() {
        DisplayRecoveryJournal.clear(at: displayJournalURL)
        storedDisplay = .some(nil)
    }

    private func logRamp(kind: String, from: Double, to: Double, steps: Int, maxStep: Double,
                         started: Date, enabled: Bool) {
        guard enabled else { return }
        let elapsed = Int(Date().timeIntervalSince(started) * 1_000)
        logger.info("display ramp kind=\(kind, privacy: .public) from=\(from, privacy: .public) to=\(to, privacy: .public) steps=\(steps, privacy: .public) maxStep=\(maxStep, privacy: .public) ms=\(elapsed, privacy: .public)")
    }

    private func restoreDisplay() {
        // Only a close in progress (or a stale journal) has anything to hand back; restoring the open baseline
        // on every failed keyboard poll would fight the user's own screen brightness ten times a second.
        let baseline = (displayLogic.isDimming ? displayLogic.prepareRestore() : nil) ?? displayJournal?.originalBrightness ?? storedDisplayJournal()?.originalBrightness
        if let baseline { _ = restoreDisplay(to: baseline) }
        else if gammaActive { restoreGamma(display: display) }
    }

    @discardableResult
    private func restoreDisplay(to baseline: Double) -> Bool {
        let baseline = min(max(baseline, 0), 1)
        let device = display ?? (try? makeDisplay())
        display = device
        var resolved = false
        if let device {
            let ramp = try? rampDisplay(brightness: baseline, gammaFactor: gammaActive ? 1 : nil,
                                        display: device, generation: nil, gate: nil,
                                        restoreColorSyncWhenComplete: false)
            let restored = ramp?.completed == true ? ramp?.brightness : nil
            let readback = try? device.read()
            let verified = readback.map { abs($0 - baseline) <= 0.035 } ?? false
            logger.info("display restored brightness=\(restored ?? -1, privacy: .public); writeSucceeded=\(restored != nil, privacy: .public)")
            logger.info("display restore verified brightness=\(readback ?? -1, privacy: .public); withinTolerance=\(verified, privacy: .public)")
            resolved = restored.map { abs($0 - baseline) <= 0.035 } == true && verified
        }
        // Restoring ColorSync settings resets every display, so it is done only to undo our own black fade.
        if gammaActive { restoreGamma(display: device) }
        if resolved {
            clearStoredDisplayJournal()
            displayJournal = nil
        }
        return resolved
    }

    private func restoreGamma(display: (any DisplayBrightnessControlling)?) {
        if let display { display.restoreGamma() }
        else { DisplayBrightness.restoreGamma() }
        display?.clearCapturedGamma()
        logger.info("display gamma off; ColorSync settings restored")
        gammaActive = false
        lastGammaFactor = nil
    }

    private func recoverStaleDisplayState() throws {
        guard let stale = storedDisplayJournal(), let display else { return }
        _ = try display.read()
        let ramp = try rampDisplay(brightness: stale.originalBrightness, gammaFactor: nil,
                                   display: display, generation: nil, gate: nil)
        guard ramp.completed, let restored = ramp.brightness else { throw DisplayBrightnessError.controlsUnavailable }
        let resolved = abs(restored - stale.originalBrightness) <= 0.035
        if resolved {
            logger.info("display recovered brightness=\(restored, privacy: .public)")
            logger.info("display restore verified brightness=\(restored, privacy: .public); withinTolerance=true")
        }
        guard resolved else { throw DisplayBrightnessError.controlsUnavailable }
        clearStoredDisplayJournal()
    }
}

// Every lid sample is published for the features' angle lanes, snap and tests. Keep this separate from the
// observable controller so views that only need display readings do not rebuild the full Settings form per poll.
// Those views read `reading`.
@MainActor
final class LidTelemetry {
    let reading = LidReading()
    @Published fileprivate(set) var angle: Double? {
        didSet {
            // The exact angle, taken whenever it enters another tenth of a degree. Tenths that start at the
            // whole and half degrees keep "Lid N°" rounding the same as the raw angle would.
            if reading.angle.map({ floor($0 * 10) }) != angle.map({ floor($0 * 10) }) { reading.angle = angle }
        }
    }
    @Published fileprivate(set) var rawSample: LidSample?
    @Published fileprivate(set) var keyboardBrightness: Double? {
        didSet {
            let shown = keyboardBrightness.map { Int(($0 * 100).rounded()) }
            if reading.keyboardPercent != shown { reading.keyboardPercent = shown }
        }
    }
    @Published fileprivate(set) var displayBrightness: Double? {
        didSet {
            let shown = displayBrightness.map { Int(($0 * 100).rounded()) }
            if reading.displayPercent != shown { reading.displayPercent = shown }
        }
    }
}

// The live lid values as the views show them: the angle per tenth of a degree, the brightnesses to a whole
// percent. Each changes only when what is shown does, so a still lid redraws nothing.
@Observable
@MainActor
final class LidReading {
    @ObservationIgnored private(set) var untrackedAngle: Double?
    fileprivate(set) var angle: Double? {
        didSet { untrackedAngle = angle }
    }
    fileprivate(set) var keyboardPercent: Int?
    fileprivate(set) var displayPercent: Int?
}

@Observable
@MainActor
final class DimmerController {
    @ObservationIgnored let telemetry = LidTelemetry()
    var reading: LidReading { telemetry.reading }
    private(set) var angle: Double? {
        get { telemetry.angle }
        set {
            telemetry.angle = newValue
        }
    }
    private(set) var rawSample: LidSample? {
        get { telemetry.rawSample }
        set {
            telemetry.rawSample = newValue
            if hasLidSample != (newValue != nil) { hasLidSample = newValue != nil }
        }
    }
    private(set) var keyboardBrightness: Double? {
        get { telemetry.keyboardBrightness }
        set { telemetry.keyboardBrightness = newValue }
    }
    private(set) var displayBrightness: Double? {
        get { telemetry.displayBrightness }
        set { telemetry.displayBrightness = newValue }
    }
    // Whether there is a lid angle at all: the coarse fact the status line and Go dark need, published only when it flips.
    private(set) var lidSensorState = LidSensorState.starting
    var hasLidAngle: Bool { lidSensorState == .available }
    // Whether there is a sample at all, for Go dark: the sample itself is not observed, so a view reading only it
    // would never see the first one arrive.
    private(set) var hasLidSample = false
    private(set) var displayStatus = L10n.string("Dimmer leaves automatic brightness unchanged.")
    private(set) var errorMessage = L10n.string("Starting…")
    private(set) var paused = false { willSet { pausedSubject.send(newValue) } }
    @ObservationIgnored private let pausedSubject = CurrentValueSubject<Bool, Never>(false)
    var pausedPublisher: AnyPublisher<Bool, Never> { pausedSubject.eraseToAnyPublisher() }

    // UI setters clamp ranges before assignment; assigning a published value in its own observer can recurse.
    var keyboardRange: DimRange {
        didSet { Self.persist(keyboardRange, key: "keyboardRange", defaults: defaults) }
    }
    var screenRange: DimRange {
        didSet { Self.persist(screenRange, key: "screenRange", defaults: defaults) }
    }
    var dimsScreen: Bool {
        didSet { defaults.set(dimsScreen, forKey: "dimsScreen") }
    }
    var dimsKeyboard: Bool {
        didSet { defaults.set(dimsKeyboard, forKey: "dimsKeyboard") }
    }
    private(set) var isDark = false { willSet { isDarkSubject.send(newValue) } }
    @ObservationIgnored private let isDarkSubject = CurrentValueSubject<Bool, Never>(false)
    var isDarkPublisher: AnyPublisher<Bool, Never> { isDarkSubject.eraseToAnyPublisher() }

    private(set) var keyboardYielded = false { willSet { keyboardYieldedSubject.send(newValue) } }
    @ObservationIgnored private let keyboardYieldedSubject = CurrentValueSubject<Bool, Never>(false)
    var keyboardYieldedPublisher: AnyPublisher<Bool, Never> { keyboardYieldedSubject.eraseToAnyPublisher() }

    private(set) var screenStatus: ScreenStatus = .ready { willSet { screenStatusSubject.send(newValue) } }
    @ObservationIgnored private let screenStatusSubject = CurrentValueSubject<ScreenStatus, Never>(.ready)
    var screenStatusPublisher: AnyPublisher<ScreenStatus, Never> { screenStatusSubject.eraseToAnyPublisher() }

    var canResumeKeyboard: Bool { keyboardYielded && !paused && !isDark }
    private(set) var keyboardControlFailed = false

    @ObservationIgnored private var darkness = 0.0
    @ObservationIgnored private var darkTimer: Timer?
    @ObservationIgnored private var darkAt: TimeInterval = 0
    @ObservationIgnored private var darkStartAngle: Double?
    @ObservationIgnored private var keyboardEpoch = 0

    @ObservationIgnored private let work = DispatchQueue(label: "uk.co.kalkmancode.dimmer.hardware")
    @ObservationIgnored private let hardware: HardwareWorker
    @ObservationIgnored private let pollGeneration = PollGeneration()
    @ObservationIgnored private let logger = Logger(subsystem: "uk.co.kalkmancode.Dimmer", category: "hardware")
    @ObservationIgnored private var timer: Timer?
    @ObservationIgnored private var darkPollInFlight = false
    @ObservationIgnored private var darkPollPending = false
    @ObservationIgnored private var darkPollLevel = 0.0
    @ObservationIgnored private var darkRestoreStartedAt: Date?
    @ObservationIgnored private var darkRecoveryTimer: Timer?
    @ObservationIgnored private let darkRecoveryGate = PollGeneration()
    @ObservationIgnored private var darkRecoveryInFlight = false
    @ObservationIgnored private var probeRetryTimer: Timer?
    @ObservationIgnored private var failedSensorProbes = 0
    @ObservationIgnored private var keyboardRecoveryTimer: Timer?
    @ObservationIgnored private let keyboardRecoveryGate = PollGeneration()
    @ObservationIgnored private var lastHardwareLog = Date.distantPast
    @ObservationIgnored private var retryAfter = Date.distantPast
    @ObservationIgnored private var pollInFlight = false
    @ObservationIgnored private var pollPending = false
    @ObservationIgnored private var pollSession = 0
    @ObservationIgnored private var controlFailureNeedsResume = false
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let forceSensorless: Bool

    private(set) var resumeAt: Date?
    @ObservationIgnored private(set) var pauseToken: UUID?
    @ObservationIgnored private var preparingForSleep = false
    @ObservationIgnored private var pauseTimer: Timer?
    @ObservationIgnored private let now: () -> Date
    @ObservationIgnored private let lastInput: () -> (seconds: Double, kind: String)

    init(defaults: UserDefaults = .standard, hardware: HardwareWorker = HardwareWorker(),
         forceSensorless: Bool = CommandLine.arguments.contains("--force-sensorless"),
         now: @escaping () -> Date = Date.init,
         lastInput: @escaping () -> (seconds: Double, kind: String) = InputActivity.lastInput) {
        self.defaults = defaults
        self.hardware = hardware
        self.forceSensorless = forceSensorless
        self.now = now
        self.lastInput = lastInput
        let keyboardData = defaults.data(forKey: "keyboardRange")
        let screenData = defaults.data(forKey: "screenRange")
        let migrated = keyboardData == nil && screenData == nil ? DimRange.migrated(
            offAt: defaults.object(forKey: "offAt") as? Double,
            fullAt: defaults.object(forKey: "fullAt") as? Double
        ) : nil
        keyboardRange = keyboardData.flatMap { try? JSONDecoder().decode(DimRange.self, from: $0) }
            ?? migrated ?? .keyboardDefault
        screenRange = screenData.flatMap { try? JSONDecoder().decode(DimRange.self, from: $0) }
            ?? migrated ?? .screenDefault
        dimsScreen = defaults.object(forKey: "dimsScreen") as? Bool ?? true
        dimsKeyboard = defaults.object(forKey: "dimsKeyboard") as? Bool ?? true
        Self.persist(keyboardRange, key: "keyboardRange", defaults: defaults)
        Self.persist(screenRange, key: "screenRange", defaults: defaults)
    }

    private static func persist(_ range: DimRange, key: String, defaults: UserDefaults) {
        guard let data = try? JSONEncoder().encode(range) else { return }
        defaults.set(data, forKey: key)
    }

    func start() {
        guard !paused else { return }
        pollSession += 1
        cancelDarkRecovery()
        probeRetryTimer?.invalidate()
        probeRetryTimer = nil
        failedSensorProbes = 0
        pollPending = false
        timer?.invalidate()
        timer = nil
        hasLidSample = false
        rawSample = nil
        angle = nil
        retryAfter = .distantPast
        lidSensorState = .starting
        if forceSensorless {
            enterSensorlessMode()
            return
        }
        let generation = pollGeneration.current
        probeSensor(generation: generation)
    }

    private func probeSensor(generation: Int) {
        let gate = pollGeneration
        work.async { [weak self, hardware] in
            guard gate.isCurrent(generation) else { return }
            let result = Result { try hardware.probeSensor() }
            Task { @MainActor in
                guard let self, !self.paused, self.pollGeneration.isCurrent(generation) else { return }
                switch result {
                case .success:
                    self.failedSensorProbes = 0
                    self.errorMessage = L10n.string("Active")
                    self.lidSensorState = .available
                    self.startSensorPolling()
                case .failure(let error):
                    if let sensorError = error as? SensorError, case .unavailable = sensorError {
                        self.logger.info("lid angle sensor unavailable: \(error.localizedDescription, privacy: .public)")
                        self.enterSensorlessMode()
                    } else {
                        self.failedSensorProbes += 1
                        self.errorMessage = error.localizedDescription
                        // A sensor that exists but will not read is never treated as absent: a slow wake can
                        // fail for several seconds. Retry every 2 s, then every 30 s so a broken one costs nothing.
                        if self.failedSensorProbes == 5 {
                            self.logger.error("lid angle sensor probe failed five times; retrying every 30 s")
                        }
                        self.probeRetryTimer?.invalidate()
                        self.probeRetryTimer = Timer.scheduledTimer(withTimeInterval: self.failedSensorProbes < 5 ? 2 : 30, repeats: false) { [weak self] _ in
                            Task { @MainActor in
                                guard let self, !self.paused, !self.preparingForSleep, self.pollGeneration.isCurrent(generation) else { return }
                                self.probeSensor(generation: generation)
                            }
                        }
                        self.work.async { [hardware] in hardware.restoreAndClose() }
                    }
                }
            }
        }
    }

    private func enterSensorlessMode() {
        lidSensorState = .unavailable
        errorMessage = L10n.string("No readable lid sensor. Privacy veil, Go dark and Keep awake are available.")
        work.async { [hardware] in hardware.restoreAndClose() }
        if darkTimer == nil { retryDarkRecovery() }
    }

    private func startSensorPolling() {
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self, !self.paused else { return }
                self.poll()
            }
        }
        timer?.tolerance = 0.03
        poll()
    }

    var sensorPollTimerScheduled: Bool { timer != nil }

    var canGoDark: Bool { !paused && !isDark && (hasLidSample || lidSensorState == .unavailable) }

    private static let darkFadeInterval: TimeInterval = 1.0 / 30
    private static let darkHoldInterval: TimeInterval = 0.25

    private var desiredDarkTimerInterval: TimeInterval {
        isDark && darkness >= 1 ? Self.darkHoldInterval : Self.darkFadeInterval
    }

    func goDark() {
        guard canGoDark else { return }
        cancelDarkRecovery()
        darkRestoreStartedAt = nil
        isDark = true
        if DisplayAccessibility.shared.preferences.reduceMotion { darkness = 1 }
        darkAt = ProcessInfo.processInfo.systemUptime
        darkStartAngle = rawSample?.angle
        logger.info("go dark at angle=\(self.rawSample?.angle ?? -1, privacy: .public)°")
        if darkness >= 1, lidSensorState == .unavailable { pollDarkness() }
        runDarkTimer()
    }

    private func wakeFromDark() {
        guard isDark else { return }
        isDark = false
        if DisplayAccessibility.shared.preferences.reduceMotion {
            darkness = 0
            if lidSensorState == .unavailable {
                pollDarkness()
            } else {
                stopDarkTimer()
                return
            }
        }
        runDarkTimer()
    }

    private func cancelDark() {
        darkTimer?.invalidate()
        darkTimer = nil
        cancelDarkRecovery()
        darkRestoreStartedAt = nil
        isDark = false
        darkness = 0
    }

    private func pollDarkness() {
        guard !paused, !preparingForSleep else { return }
        guard !darkPollInFlight else {
            if darkness != darkPollLevel { darkPollPending = true }
            return
        }
        darkPollInFlight = true
        darkPollPending = false
        let level = darkness
        darkPollLevel = level
        let generation = pollGeneration.current
        let gate = pollGeneration
        work.async { [weak self, hardware] in
            let result = Result { try hardware.darkTick(darkness: level, generation: generation, gate: gate) }
            Task { @MainActor in
                guard let self else { return }
                self.darkPollInFlight = false
                guard !self.paused, !self.preparingForSleep, gate.isCurrent(generation) else { return }
                if case .failure(let error) = result {
                    self.errorMessage = error.localizedDescription
                    self.logger.error("sensorless Go dark failed: \(error.localizedDescription, privacy: .public)")
                    self.cancelDark()
                    self.retryDarkRecovery()
                } else if self.darkPollPending || self.darkness != level {
                    self.pollDarkness()
                } else if !self.isDark && self.darkness == 0 {
                    let restored = (try? result.get()) == true
                    if restored {
                        self.darkRestoreStartedAt = nil
                        self.cancelDarkRecovery()
                        self.stopDarkTimer()
                    } else {
                        let currentTime = self.now()
                        if self.darkRestoreStartedAt == nil { self.darkRestoreStartedAt = currentTime }
                        if currentTime.timeIntervalSince(self.darkRestoreStartedAt ?? currentTime) >= 10 {
                            self.logger.error("sensorless Go dark restoration did not finish within ten seconds; continuing recovery every second")
                            self.darkRestoreStartedAt = nil
                            self.stopDarkTimer()
                            self.retryDarkRecovery()
                        }
                    }
                }
            }
        }
    }

    // One timer drives the fade either way and, while dark, watches for the input or lid move that
    // ends it; the hardware poll reads `darkness` and does the ramping and gamma work as it does for the lid.
    private func runDarkTimer() {
        let interval = desiredDarkTimerInterval
        if let darkTimer, abs(darkTimer.timeInterval - interval) < 0.001 { return }
        darkTimer?.invalidate()
        var last = ProcessInfo.processInfo.systemUptime
        let scheduled = Timer.scheduledTimer(withTimeInterval: interval, repeats: true) { [weak self] timer in
            Task { @MainActor in
                guard let self, self.darkTimer === timer else { return }
                guard !self.paused, !self.preparingForSleep else { return }
                let now = ProcessInfo.processInfo.systemUptime
                let step = now - last
                last = now
                self.darkness = GoDark.nextDarkness(self.darkness, isDark: self.isDark, elapsed: step,
                                                   reduceMotion: DisplayAccessibility.shared.preferences.reduceMotion)
                if self.lidSensorState == .unavailable { self.pollDarkness() }
                if self.isDark {
                    let input = self.lastInput()
                    if GoDark.shouldWake(idleSeconds: input.seconds, now: now,
                                         darkAt: self.darkAt, angle: self.rawSample?.angle,
                                         startAngle: self.darkStartAngle) {
                        self.logger.info("go dark woken; last input \(input.kind, privacy: .public) \(input.seconds, privacy: .public) s ago, angle=\(self.rawSample?.angle ?? -1, privacy: .public)° from \(self.darkStartAngle ?? -1, privacy: .public)°")
                        self.wakeFromDark()
                    } else if self.darkness >= 1 {
                        self.runDarkTimer()
                    }
                } else {
                    if self.darkness == 0, self.lidSensorState != .unavailable { self.stopDarkTimer() }
                }
            }
        }
        scheduled.tolerance = interval == Self.darkHoldInterval ? 0.01 : 0.005
        darkTimer = scheduled
    }

    private func stopDarkTimer() {
        darkTimer?.invalidate()
        darkTimer = nil
    }

    private func retryDarkRecovery() {
        cancelDarkRecovery()
        let gate = darkRecoveryGate
        let recoveryGeneration = gate.current
        let pollGate = pollGeneration
        darkRecoveryTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self, !self.paused, !self.preparingForSleep, !self.isDark,
                      self.darkness == 0, self.lidSensorState == .unavailable,
                      gate.isCurrent(recoveryGeneration) else { return }
                guard !self.darkRecoveryInFlight else { return }
                self.darkRecoveryInFlight = true
                let pollGen = pollGate.current
                self.work.async { [weak self, hardware = self.hardware] in
                    guard gate.isCurrent(recoveryGeneration), pollGate.isCurrent(pollGen) else {
                        Task { @MainActor in self?.darkRecoveryInFlight = false }
                        return
                    }
                    let resolved = (try? hardware.darkTick(darkness: 0, generation: pollGen, gate: pollGate)) == true
                    Task { @MainActor in
                        guard let self else { return }
                        self.darkRecoveryInFlight = false
                        if resolved, gate.isCurrent(recoveryGeneration) {
                            self.cancelDarkRecovery()
                        }
                    }
                }
            }
        }
        darkRecoveryTimer?.tolerance = 0.1
    }

    private func cancelDarkRecovery() {
        darkRecoveryGate.cancel()
        darkRecoveryTimer?.invalidate()
        darkRecoveryTimer = nil
        darkRecoveryInFlight = false
    }

    #if DEBUG
    func simulateSensorAvailability(_ state: LidSensorState) {
        lidSensorState = state
    }

    var darkTimerScheduledForTesting: Bool { darkTimer != nil }
    var darkTimerIntervalForTesting: TimeInterval? { darkTimer?.timeInterval }
    var darkRecoveryTimerScheduledForTesting: Bool { darkRecoveryTimer != nil }
    var darknessForTesting: Double { darkness }
    func pollForTesting() { poll() }

    // Tests drive the views through lid angles the sensor would report.
    func simulateLid(angle: Double?) {
        self.angle = angle
        rawSample = angle.map { LidSample(angle: $0, time: ProcessInfo.processInfo.systemUptime) }
    }

    // The dark timer's wake check needs real input and lid motion, so tests end Go dark through here.
    func simulateWake() { wakeFromDark() }
    #endif

    private func performResume() {
        cancelKeyboardRecovery()
        resumeAt = nil
        pauseToken = nil
        pauseTimer?.invalidate()
        pauseTimer = nil

        paused = false
        controlFailureNeedsResume = false
        retryKeyboardControlNow()
        angle = nil
        errorMessage = L10n.string("Reconnecting to lid sensor…")
        start()
    }

    func togglePaused() {
        if paused {
            performResume()
        } else {
            paused = true
            pollSession += 1
            probeRetryTimer?.invalidate()
            probeRetryTimer = nil
            keyboardYielded = false
            cancelKeyboardRecovery()
            cancelDark()
            timer?.invalidate()
            timer = nil
            pollPending = false
            pollGeneration.cancel()
            work.async { [hardware] in hardware.restoreAndClose(forgetScreenBaseline: true) }
            retryPausedRecovery()
            errorMessage = L10n.string("Paused.")
        }
    }

    func pause(for duration: PauseDuration) {
        guard !paused else { return }
        togglePaused()
        let target = now().addingTimeInterval(duration.seconds)
        resumeAt = target
        let token = UUID()
        pauseToken = token
        armPauseTimer(until: target, token: token)
    }

    // A token that no longer matches means the pause it belonged to was resumed or replaced.
    private func armPauseTimer(until target: Date, token: UUID) {
        pauseTimer?.invalidate()
        pauseTimer = Timer.scheduledTimer(withTimeInterval: max(0, target.timeIntervalSince(now())), repeats: false) { [weak self] _ in
            Task { @MainActor in self?.pauseTimerFired(token: token) }
        }
    }

    // A timer can fire a moment before the deadline by the clock `now` reads; re-arm rather than stay paused for good.
    func pauseTimerFired(token: UUID) {
        guard pauseToken == token, !preparingForSleep else { return }
        if !resumeIfPauseExpired(), paused, let target = resumeAt { armPauseTimer(until: target, token: token) }
    }

    @discardableResult
    func resumeIfPauseExpired() -> Bool {
        guard paused, let target = resumeAt, now() >= target else { return false }
        performResume()
        return true
    }

    func prepareForSleep() {
        preparingForSleep = true
        pollSession += 1
        probeRetryTimer?.invalidate()
        probeRetryTimer = nil
        pauseTimer?.invalidate()
        cancelDark()
        cancelKeyboardRecovery()
        timer?.invalidate()
        timer = nil
        pollGeneration.cancel()
        // Synchronous: the Mac may suspend the process before an async restore runs, leaving the screen
        // dim and the gamma black through sleep.
        work.sync { hardware.restoreAndClose(resetKeyboardYield: false, forgetScreenBaseline: true) }
    }

    func resumeAfterWake() {
        preparingForSleep = false
        // Timers do not run while the Mac sleeps, so the deadline is checked on wake.
        if resumeIfPauseExpired() { return }
        if paused, let target = resumeAt, let token = pauseToken { armPauseTimer(until: target, token: token) }
        // A user yield is separate from recoverable control errors.
        if paused { retryPausedRecovery() }
        guard !paused else { return }
        retryKeyboardControlNow()
        errorMessage = L10n.string("Reconnecting after sleep…")
        start()
    }

    func stop() {
        pollSession += 1
        probeRetryTimer?.invalidate()
        probeRetryTimer = nil
        pauseTimer?.invalidate()
        resumeAt = nil
        pauseToken = nil
        cancelDark()
        cancelKeyboardRecovery()
        timer?.invalidate()
        timer = nil
        pollGeneration.cancel()
        work.sync { hardware.restoreAndClose(finalQuit: true) }
    }

    private func retryPausedRecovery() {
        cancelKeyboardRecovery()
        let gate = keyboardRecoveryGate
        let generation = gate.current
        keyboardRecoveryTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.paused, gate.isCurrent(generation) else { return }
                self.work.async { [weak self, hardware = self.hardware] in
                    // A timer task may already be queued when Resume cancels it. The worker serialises
                    // recovery with all hardware polls; reject cancelled work before touching journals.
                    guard gate.isCurrent(generation) else { return }
                    let displayResolved = hardware.retryDisplayRecovery()
                    let keyboardResolved = (try? hardware.retryKeyboardRecovery()) == true
                    let resolved = displayResolved && keyboardResolved
                    Task { @MainActor in
                        if let self, resolved, gate.isCurrent(generation) {
                            self.cancelKeyboardRecovery()
                        }
                    }
                }
            }
        }
        keyboardRecoveryTimer?.tolerance = 0.1
    }

    private func cancelKeyboardRecovery() {
        keyboardRecoveryGate.cancel()
        keyboardRecoveryTimer?.invalidate()
        keyboardRecoveryTimer = nil
    }

    func resumeKeyboard() {
        guard canResumeKeyboard else { return }
        keyboardEpoch += 1
        keyboardYielded = false
        errorMessage = L10n.string("Active")
        work.async { [weak self] in
            guard let self = self else { return }
            self.hardware.resumeKeyboard()
        }
        if timer != nil { poll() }
    }

    private func retryKeyboardControlNow() {
        work.sync { hardware.retryKeyboardControlNow() }
    }

    private func publish(_ sample: HardwarePoll, keyboardEpochCurrent: Bool) {
        angle = sample.angle
        rawSample = sample.sample
        keyboardBrightness = sample.brightness
        displayBrightness = sample.displayBrightness
        // A published value fires on every assignment, equal or not, so the unchanged ones are left alone.
        if displayStatus != sample.displayStatus { displayStatus = sample.displayStatus }
        let newScreenStatus = ScreenStatus.from(sample.displayStatus)
        if screenStatus != newScreenStatus {
            screenStatus = newScreenStatus
        }
        if keyboardEpochCurrent {
            let yieldStatus = L10n.string("Keyboard brightness changed outside Dimmer; control paused to respect it.")
            let isYielded = sample.keyboardStatus == yieldStatus
            if keyboardYielded != isYielded { keyboardYielded = isYielded }
            keyboardControlFailed = sample.keyboardStatus == L10n.string("Keyboard dimming failed; retrying automatically. Screen and privacy control continue.")
            let message = sample.keyboardStatus ?? L10n.string("Active")
            if errorMessage != message { errorMessage = message }
        }
    }

    #if DEBUG
    // Tests replay a hardware poll's result through the same publishing the timer's poll uses.
    func simulatePoll(_ sample: HardwarePoll) { publish(sample, keyboardEpochCurrent: true) }
    #endif

    private func poll() {
        guard !controlFailureNeedsResume, Date() >= retryAfter else { return }
        if pollInFlight {
            pollPending = true
            pollGeneration.cancel()
            return
        }
        pollInFlight = true
        let keyboardRange = keyboardRange
        let screenRange = screenRange
        let screen = dimsScreen
        let keyboard = dimsKeyboard
        let darkness = darkness
        let generation = pollGeneration.current
        let gate = pollGeneration
        let capturedEpoch = keyboardEpoch
        let capturedSession = pollSession
        work.async { [weak self, hardware] in
            let result: Result<HardwarePoll, Error>
            let heldTransientReadFailure: Bool
            do {
                result = .success(try hardware.poll(keyboardRange: keyboardRange, screenRange: screenRange, dimsKeyboard: keyboard, dimsScreen: screen, darkness: darkness, generation: generation, gate: gate))
                heldTransientReadFailure = false
            } catch {
                heldTransientReadFailure = hardware.isHoldingSensorReadFailure
                result = .failure(error)
            }
            Task { @MainActor in
                guard let self else { return }
                self.pollInFlight = false
                guard !self.paused else { return }
                switch result {
                case .success(let sample):
                    self.publish(sample, keyboardEpochCurrent: capturedEpoch == self.keyboardEpoch)
                    if let written = sample.written {
                        self.lastHardwareLog = Date()
                        let target = keyboardRange.level(at: sample.angle)
                        self.logger.info("angle=\(sample.angle, privacy: .public)° target=\(target, privacy: .public) written=\(written, privacy: .public) readback=\(sample.brightness ?? -1, privacy: .public)")
                    } else if Date().timeIntervalSince(self.lastHardwareLog) >= 10 {
                        self.lastHardwareLog = Date()
                        let target = keyboardRange.level(at: sample.angle)
                        self.logger.info("angle=\(sample.angle, privacy: .public)° target=\(target, privacy: .public) readback=\(sample.brightness ?? -1, privacy: .public)")
                    }
                case .failure(let error):
                    if let cancelled = error as? PollCancelled, let sample = cancelled.sample,
                       self.timer != nil, !self.preparingForSleep {
                        self.angle = cancelled.angle
                        self.rawSample = sample
                    }
                    guard capturedSession == self.pollSession, !self.preparingForSleep else { break }
                    if error is PollCancelled || heldTransientReadFailure { break }
                    self.rawSample = nil
                    self.angle = nil
                    self.hasLidSample = false
                    if let sensorError = error as? SensorError, case .unavailable = sensorError {
                        self.pollSession += 1
                        self.pollPending = false
                        self.pollGeneration.cancel()
                        self.timer?.invalidate()
                        self.timer = nil
                        self.enterSensorlessMode()
                    } else if error is SensorError {
                        self.pollPending = false
                        self.retryAfter = Date().addingTimeInterval(2)
                    } else if (error as NSError).domain == "Dimmer" {
                        self.pollPending = false
                        self.controlFailureNeedsResume = true
                        self.timer?.invalidate()
                        self.timer = nil
                    } else {
                        self.pollPending = false
                        self.retryAfter = Date().addingTimeInterval(2)
                    }
                    self.errorMessage = error.localizedDescription
                }
                if self.pollPending {
                    self.pollPending = false
                    self.poll()
                }
            }
        }
    }
}
