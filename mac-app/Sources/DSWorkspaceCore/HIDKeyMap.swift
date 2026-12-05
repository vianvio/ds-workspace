import Foundation

/// Translates macOS Carbon/CoreGraphics virtual key codes (`kVK_*`) to USB HID Usage IDs
/// (Usage Page 0x07 Keyboard/Keypad) and tracks 6-key rollover report state.
public enum HIDKeyMap {
    // USB HID Modifier bits (byte 0 of Boot Keyboard report)
    public static let modLeftCtrl: UInt8   = 1 << 0
    public static let modLeftShift: UInt8  = 1 << 1
    public static let modLeftAlt: UInt8    = 1 << 2
    public static let modLeftGUI: UInt8    = 1 << 3
    public static let modRightCtrl: UInt8  = 1 << 4
    public static let modRightShift: UInt8 = 1 << 5
    public static let modRightAlt: UInt8   = 1 << 6
    public static let modRightGUI: UInt8   = 1 << 7

    // macOS modifier virtual key codes
    public static let macVKCommand: UInt16      = 55
    public static let macVKRightCommand: UInt16 = 54
    public static let macVKShift: UInt16        = 56
    public static let macVKRightShift: UInt16   = 60
    public static let macVKCapsLock: UInt16     = 57
    public static let macVKOption: UInt16       = 58
    public static let macVKRightOption: UInt16  = 61
    public static let macVKControl: UInt16      = 59
    public static let macVKRightControl: UInt16 = 62
    public static let macVKEscape: UInt16       = 53

    // Device-dependent CGEventFlags masks (IOKit/hidsystem/IOLLEvent.h)
    public static let nxLeftControlMask: UInt64  = 0x00000001
    public static let nxLeftShiftMask: UInt64    = 0x00000002
    public static let nxRightShiftMask: UInt64   = 0x00000004
    public static let nxLeftCommandMask: UInt64  = 0x00000008
    public static let nxRightCommandMask: UInt64 = 0x00000010
    public static let nxLeftAltMask: UInt64      = 0x00000020
    public static let nxRightAltMask: UInt64     = 0x00000040
    public static let nxRightControlMask: UInt64 = 0x00002000

    /// Complete ANSI macOS virtual keyCode -> USB HID Usage ID (Page 0x07) table.
    private static let keyTable: [UInt16: UInt8] = [
        // Letters
        0x00: 0x04, // A
        0x0B: 0x05, // B
        0x08: 0x06, // C
        0x02: 0x07, // D
        0x0E: 0x08, // E
        0x03: 0x09, // F
        0x05: 0x0A, // G
        0x04: 0x0B, // H
        0x22: 0x0C, // I
        0x26: 0x0D, // J
        0x28: 0x0E, // K
        0x25: 0x0F, // L
        0x2E: 0x10, // M
        0x2D: 0x11, // N
        0x1F: 0x12, // O
        0x23: 0x13, // P
        0x0C: 0x14, // Q
        0x0F: 0x15, // R
        0x01: 0x16, // S
        0x11: 0x17, // T
        0x20: 0x18, // U
        0x09: 0x19, // V
        0x0D: 0x1A, // W
        0x07: 0x1B, // X
        0x10: 0x1C, // Y
        0x06: 0x1D, // Z

        // Top-row digits
        0x12: 0x1E, // 1
        0x13: 0x1F, // 2
        0x14: 0x20, // 3
        0x15: 0x21, // 4
        0x17: 0x22, // 5
        0x16: 0x23, // 6
        0x1A: 0x24, // 7
        0x1C: 0x25, // 8
        0x19: 0x26, // 9
        0x1D: 0x27, // 0

        // Editing & whitespace
        0x24: 0x28, // Return
        0x35: 0x29, // Escape
        0x33: 0x2A, // Delete (Backspace)
        0x30: 0x2B, // Tab
        0x31: 0x2C, // Space
        0x1B: 0x2D, // Minus (-)
        0x18: 0x2E, // Equal (=)
        0x21: 0x2F, // Left Bracket ([)
        0x1E: 0x30, // Right Bracket (])
        0x2A: 0x31, // Backslash (\)
        0x29: 0x33, // Semicolon (;)
        0x27: 0x34, // Quote (')
        0x32: 0x35, // Grave (`)
        0x2B: 0x36, // Comma (,)
        0x2F: 0x37, // Period (.)
        0x2C: 0x38, // Slash (/)
        0x39: 0x39, // Caps Lock

        // Function keys
        0x7A: 0x3A, // F1
        0x78: 0x3B, // F2
        0x63: 0x3C, // F3
        0x76: 0x3D, // F4
        0x60: 0x3E, // F5
        0x61: 0x3F, // F6
        0x62: 0x40, // F7
        0x64: 0x41, // F8
        0x65: 0x42, // F9
        0x6D: 0x43, // F10
        0x67: 0x44, // F11
        0x6F: 0x45, // F12

        // Navigation
        0x73: 0x4A, // Home
        0x74: 0x4B, // Page Up
        0x75: 0x4C, // Forward Delete
        0x77: 0x4D, // End
        0x79: 0x4E, // Page Down
        0x7C: 0x4F, // Right Arrow
        0x7B: 0x50, // Left Arrow
        0x7D: 0x51, // Down Arrow
        0x7E: 0x52, // Up Arrow

        // Keypad
        0x47: 0x53, // Keypad Clear / NumLock
        0x4B: 0x54, // Keypad /
        0x43: 0x55, // Keypad *
        0x4E: 0x56, // Keypad -
        0x45: 0x57, // Keypad +
        0x4C: 0x58, // Keypad Enter
        0x53: 0x59, // Keypad 1
        0x54: 0x5A, // Keypad 2
        0x55: 0x5B, // Keypad 3
        0x56: 0x5C, // Keypad 4
        0x57: 0x5D, // Keypad 5
        0x58: 0x5E, // Keypad 6
        0x59: 0x5F, // Keypad 7
        0x5B: 0x60, // Keypad 8
        0x5C: 0x61, // Keypad 9
        0x52: 0x62, // Keypad 0
        0x41: 0x63, // Keypad .
        0x51: 0x67, // Keypad =
    ]

    public static func hidUsage(forMacKeyCode keyCode: UInt16) -> UInt8? {
        keyTable[keyCode]
    }

    /// Build USB HID modifier byte from raw macOS `CGEventFlags.rawValue`.
    /// When `mapCommandToControl` is true, Left/Right Command map to USB HID Control
    /// so Cmd+C / Cmd+V / Cmd+A / Cmd+Z work naturally on Android!
    public static func hidModifiers(
        fromRawFlags rawFlags: UInt64,
        mapCommandToControl: Bool = true,
        suppressRightOption: Bool = true
    ) -> UInt8 {
        var mod: UInt8 = 0
        if (rawFlags & nxLeftControlMask) != 0 { mod |= modLeftCtrl }
        if (rawFlags & nxRightControlMask) != 0 { mod |= modRightCtrl }
        if (rawFlags & nxLeftShiftMask) != 0 { mod |= modLeftShift }
        if (rawFlags & nxRightShiftMask) != 0 { mod |= modRightShift }
        if (rawFlags & nxLeftAltMask) != 0 { mod |= modLeftAlt }
        if !suppressRightOption && (rawFlags & nxRightAltMask) != 0 {
            mod |= modRightAlt
        }
        if (rawFlags & nxLeftCommandMask) != 0 {
            mod |= mapCommandToControl ? modLeftCtrl : modLeftGUI
        }
        if (rawFlags & nxRightCommandMask) != 0 {
            mod |= mapCommandToControl ? modRightCtrl : modRightGUI
        }
        return mod
    }
}

/// Tracks currently pressed USB HID keys (up to 6-key rollover) + modifiers.
public struct HIDKeyboardState {
    public private(set) var modifiers: UInt8 = 0
    public private(set) var pressedKeys: [UInt8] = []

    public init() {}

    public mutating func setModifiers(_ mod: UInt8) {
        modifiers = mod
    }

    public mutating func keyDown(_ usage: UInt8) {
        if !pressedKeys.contains(usage) {
            if pressedKeys.count >= 6 {
                pressedKeys.removeFirst()
            }
            pressedKeys.append(usage)
        }
    }

    public mutating func keyUp(_ usage: UInt8) {
        pressedKeys.removeAll { $0 == usage }
    }

    public mutating func reset() {
        modifiers = 0
        pressedKeys.removeAll()
    }

    public func encodeFrame() -> [UInt8] {
        DSWProtocol.encodeKeyReport(modifiers: modifiers, keys: pressedKeys)
    }
}
