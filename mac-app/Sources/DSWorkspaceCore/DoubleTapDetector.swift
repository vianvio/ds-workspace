import Foundation

/// Clean, zero-false-positive state machine for detecting a bare double-tap of Right Option.
///
/// Rules:
/// - Only triggers on clean taps of `kVK_RightOption` (keyCode 61, NX_DEVICERALTKEYMASK 0x40).
/// - Holding Right Option longer than `maxHoldDuration` (default 300ms) is ignored.
/// - Pressing any other key or clicking mouse while Right Option is down or between taps cancels the sequence.
/// - Pressing other modifiers (Cmd/Ctrl/Shift/Left Option) alongside Right Option cancels the sequence.
/// - Releasing tap #1 and pressing tap #2 within `maxDoubleTapGap` (default 380ms) fires `.toggle`.
public final class DoubleTapDetector {
    public enum Action: Equatable {
        case none
        case toggle
    }

    public let maxHoldDuration: TimeInterval
    public let maxDoubleTapGap: TimeInterval
    public let cooldownAfterToggle: TimeInterval

    private var isRightOptionDown: Bool = false
    private var pressStartTime: TimeInterval = 0
    private var tapInterrupted: Bool = false
    private var lastCleanTapReleaseTime: TimeInterval? = nil
    private var lastToggleTime: TimeInterval = -10.0

    private static let forbiddenOtherModifiersMask: UInt64 =
        HIDKeyMap.nxLeftControlMask
        | HIDKeyMap.nxRightControlMask
        | HIDKeyMap.nxLeftShiftMask
        | HIDKeyMap.nxRightShiftMask
        | HIDKeyMap.nxLeftCommandMask
        | HIDKeyMap.nxRightCommandMask
        | HIDKeyMap.nxLeftAltMask

    public init(
        maxHoldDuration: TimeInterval = 0.30,
        maxDoubleTapGap: TimeInterval = 0.38,
        cooldownAfterToggle: TimeInterval = 0.25
    ) {
        self.maxHoldDuration = maxHoldDuration
        self.maxDoubleTapGap = maxDoubleTapGap
        self.cooldownAfterToggle = cooldownAfterToggle
    }

    /// Feed a `.flagsChanged` event.
    public func handleFlagsChanged(
        keyCode: UInt16,
        rawFlags: UInt64,
        timestamp: TimeInterval
    ) -> Action {
        let rightOptDown = (rawFlags & HIDKeyMap.nxRightAltMask) != 0
        let otherModDown = (rawFlags & Self.forbiddenOtherModifiersMask) != 0

        if otherModDown {
            cancelSequence()
            isRightOptionDown = rightOptDown
            return .none
        }

        // Only track transitions driven by Right Option itself.
        guard keyCode == HIDKeyMap.macVKRightOption else {
            if isRightOptionDown {
                tapInterrupted = true
            }
            lastCleanTapReleaseTime = nil
            return .none
        }

        if rightOptDown && !isRightOptionDown {
            // Right Option pressed
            isRightOptionDown = true
            pressStartTime = timestamp
            tapInterrupted = false

            if timestamp - lastToggleTime < cooldownAfterToggle {
                lastCleanTapReleaseTime = nil
                return .none
            }

            if let prevRelease = lastCleanTapReleaseTime,
               (timestamp - prevRelease) <= maxDoubleTapGap {
                // Second clean tap! Fire immediately on 2nd press for snappy responsiveness.
                lastCleanTapReleaseTime = nil
                lastToggleTime = timestamp
                tapInterrupted = true // Prevent release of 2nd tap from starting a new pair
                return .toggle
            }
            return .none
        } else if !rightOptDown && isRightOptionDown {
            // Right Option released
            isRightOptionDown = false
            let held = timestamp - pressStartTime
            if !tapInterrupted && held <= maxHoldDuration {
                lastCleanTapReleaseTime = timestamp
            } else {
                lastCleanTapReleaseTime = nil
            }
            tapInterrupted = false
            return .none
        }

        return .none
    }

    /// Notify detector that another key or mouse button was pressed (cancels pending tap).
    public func notifyOtherInput() {
        cancelSequence()
    }

    public func reset() {
        isRightOptionDown = false
        pressStartTime = 0
        tapInterrupted = false
        lastCleanTapReleaseTime = nil
    }

    private func cancelSequence() {
        if isRightOptionDown {
            tapInterrupted = true
        }
        lastCleanTapReleaseTime = nil
    }
}
