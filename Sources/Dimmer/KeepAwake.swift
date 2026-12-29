import Foundation
import IOKit.pwr_mgt
import Observation

@Observable
@MainActor
final class KeepAwake {
    private(set) var awakeDuration: AwakeDuration = .off
    var awakeUntilTime = Calendar.current.date(bySettingHour: 17, minute: 0, second: 0, of: .now) ?? .now {
        didSet { if awakeDuration == .untilTime { applyAssertion() } }
    }
    var keepsDisplayAwake = false {
        didSet { if awakeDuration != .off { applyAssertion(preservingDeadline: true) } }
    }
    private(set) var awakeError: String?
    private(set) var awakeDeadline: Date?

    @ObservationIgnored private var assertionID: IOPMAssertionID?
    @ObservationIgnored private var expiryTask: Task<Void, Never>?
    @ObservationIgnored private var scheduleID = UUID()

    func setAwakeDuration(_ duration: AwakeDuration) {
        awakeDuration = duration
        applyAssertion()
    }

    func suspendForSleep() {
        expiryTask?.cancel()
        expiryTask = nil
        if let assertionID {
            IOPMAssertionRelease(assertionID)
            self.assertionID = nil
        }
    }

    func resumeAfterSleep(at date: Date = .now) {
        guard awakeDuration != .off else { return }
        if let awakeDeadline, awakeDeadline <= date {
            setAwakeDuration(.off)
            return
        }
        applyAssertion(preservingDeadline: true)
    }

    private func applyAssertion(preservingDeadline: Bool = false) {
        let previousDeadline = preservingDeadline ? awakeDeadline : nil
        expiryTask?.cancel()
        expiryTask = nil
        scheduleID = UUID()
        awakeDeadline = nil
        if let assertionID {
            IOPMAssertionRelease(assertionID)
            self.assertionID = nil
        }
        awakeError = nil
        guard awakeDuration != .off else { return }

        let type = keepsDisplayAwake
            ? kIOPMAssertionTypePreventUserIdleDisplaySleep as CFString
            : kIOPMAssertionTypePreventUserIdleSystemSleep as CFString
        var newAssertion: IOPMAssertionID = 0
        let result = IOPMAssertionCreateWithDescription(
            type,
            L10n.string("Dimmer keep awake") as CFString,
            L10n.string("Selected in the Dimmer menu bar panel") as CFString,
            L10n.string("Keep the Mac awake") as CFString,
            nil,
            0,
            nil,
            &newAssertion
        )
        guard result == kIOReturnSuccess else {
            awakeError = L10n.string("Could not create a keep-awake assertion (\(result)).")
            awakeDuration = .off
            return
        }
        assertionID = newAssertion

        let deadline = previousDeadline ?? AwakeSchedule.deadline(
            for: awakeDuration,
            startedAt: Date(),
            untilTime: awakeUntilTime
        )
        guard let deadline else { return }
        awakeDeadline = deadline
        let delay = deadline.timeIntervalSinceNow
        guard delay > 0 else {
            setAwakeDuration(.off)
            return
        }
        let expectedDuration = awakeDuration
        let expectedScheduleID = scheduleID
        expiryTask = Task { [weak self] in
            do {
                try await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            } catch {
                return
            }
            guard let self, self.awakeDuration == expectedDuration,
                  self.scheduleID == expectedScheduleID else { return }
            self.setAwakeDuration(.off)
        }
    }
}
