import Foundation
#if os(iOS)
import UIKit
#endif

nonisolated enum Keysym {
    static let backSpace: UInt32 = 0xff08
    static let tab: UInt32 = 0xff09
    static let returnKey: UInt32 = 0xff0d
    static let escape: UInt32 = 0xff1b
    static let forwardDelete: UInt32 = 0xffff
    static let home: UInt32 = 0xff50
    static let left: UInt32 = 0xff51
    static let up: UInt32 = 0xff52
    static let right: UInt32 = 0xff53
    static let down: UInt32 = 0xff54
    static let pageUp: UInt32 = 0xff55
    static let pageDown: UInt32 = 0xff56
    static let end: UInt32 = 0xff57
    static let insert: UInt32 = 0xff63
    static let menu: UInt32 = 0xff67
    static let help: UInt32 = 0xff6a
    static let numLock: UInt32 = 0xff7f
    static let scrollLock: UInt32 = 0xff14
    static let pause: UInt32 = 0xff13
    static let printScreen: UInt32 = 0xff61
    static let keypadEnter: UInt32 = 0xff8d
    static let keypadMultiply: UInt32 = 0xffaa
    static let keypadPlus: UInt32 = 0xffab
    static let keypadMinus: UInt32 = 0xffad
    static let keypadDecimal: UInt32 = 0xffae
    static let keypadDivide: UInt32 = 0xffaf
    static let keypadEqual: UInt32 = 0xffbd
    static let space: UInt32 = 0x20

    static let shiftLeft: UInt32 = 0xffe1
    static let shiftRight: UInt32 = 0xffe2
    static let controlLeft: UInt32 = 0xffe3
    static let controlRight: UInt32 = 0xffe4
    static let capsLock: UInt32 = 0xffe5
    static let optionLeft: UInt32 = 0xffe9
    static let optionRight: UInt32 = 0xffea
    static let commandLeft: UInt32 = 0xffeb
    static let commandRight: UInt32 = 0xffec

    static func function(_ number: Int) -> UInt32 {
        0xffbe + UInt32(max(1, min(number, 35)) - 1)
    }

    static func keypad(_ digit: Int) -> UInt32 {
        0xffb0 + UInt32(max(0, min(digit, 9)))
    }

    static func character(_ scalar: Unicode.Scalar) -> UInt32 {
        switch scalar.value {
        case 0x0a, 0x0d: returnKey
        case 0x09: tab
        case 0x08, 0x7f: backSpace
        case 0x1b: escape
        case 0x20...0x7e, 0xa0...0xff: scalar.value
        default: 0x0100_0000 | scalar.value
        }
    }

    static func typesInSecureInput(_ keysym: UInt32) -> Bool {
        // ScreensharingAgent's PostKeyEvent rejects the Unicode fallback under secure input
        // (ScreensharingAgent 756.36.5.2, macOS 27.0.1 26A434, UUID DA1CD9BA-97A1-3758-B425-00FA34B428A3,
        // sub_100027410 0x100027720..0x1000277a4; ScreensharingAgent 766.8, macOS 27.2 26B5101f,
        // UUID D8791A89-6EDB-3A0A-A720-EC3F5FB1AD4F, sub_10002749c 0x1000277ac..0x100027830).
        keysym < 0x80 || (0xff00...0xffff).contains(keysym)
    }

    static func isModifier(_ keysym: UInt32) -> Bool {
        (shiftLeft...0xffee).contains(keysym)
    }

    #if os(iOS)
    static func special(for usage: UIKeyboardHIDUsage) -> UInt32? {
        let raw = usage.rawValue
        guard raw >= 0, raw < specialUsageTable.count else { return nil }
        let value = specialUsageTable[raw]
        return value == 0 ? nil : value
    }

    private static let specialUsageTable: [UInt32] = {
        var table = [UInt32](repeating: 0, count: 256)
        let mappings: [(UIKeyboardHIDUsage, UInt32)] = [
            (.keyboardReturnOrEnter, returnKey), (.keyboardReturn, returnKey),
            (.keyboardEscape, escape), (.keyboardDeleteOrBackspace, backSpace),
            (.keyboardTab, tab), (.keyboardSpacebar, space),
            (.keyboardDeleteForward, forwardDelete), (.keyboardHome, home),
            (.keyboardEnd, end), (.keyboardPageUp, pageUp), (.keyboardPageDown, pageDown),
            (.keyboardLeftArrow, left), (.keyboardRightArrow, right),
            (.keyboardUpArrow, up), (.keyboardDownArrow, down),
            (.keyboardInsert, insert), (.keyboardPrintScreen, printScreen),
            (.keyboardScrollLock, scrollLock), (.keyboardPause, pause),
            (.keyboardHelp, help), (.keyboardMenu, menu), (.keyboardApplication, menu),
            (.keypadNumLock, numLock), (.keypadEnter, keypadEnter),
            (.keypadAsterisk, keypadMultiply), (.keypadPlus, keypadPlus),
            (.keypadHyphen, keypadMinus), (.keypadPeriod, keypadDecimal),
            (.keypadSlash, keypadDivide), (.keypadEqualSign, keypadEqual),
            (.keypad0, 0xffb0), (.keypad1, 0xffb1), (.keypad2, 0xffb2), (.keypad3, 0xffb3),
            (.keypad4, 0xffb4), (.keypad5, 0xffb5), (.keypad6, 0xffb6), (.keypad7, 0xffb7),
            (.keypad8, 0xffb8), (.keypad9, 0xffb9),
            (.keyboardLeftShift, shiftLeft), (.keyboardRightShift, shiftRight),
            (.keyboardLeftControl, controlLeft), (.keyboardRightControl, controlRight),
            (.keyboardLeftAlt, optionLeft), (.keyboardRightAlt, optionRight),
            (.keyboardLeftGUI, commandLeft), (.keyboardRightGUI, commandRight),
        ]
        for (usage, keysym) in mappings where usage.rawValue >= 0 && usage.rawValue < table.count {
            table[usage.rawValue] = keysym
        }
        let f1 = UIKeyboardHIDUsage.keyboardF1.rawValue
        for offset in 0..<12 where f1 + offset < table.count {
            table[f1 + offset] = function(offset + 1)
        }
        let f13 = UIKeyboardHIDUsage.keyboardF13.rawValue
        for offset in 0..<12 where f13 + offset < table.count {
            table[f13 + offset] = function(offset + 13)
        }
        return table
    }()
    #else
    static func special(forKeyCode keyCode: UInt16) -> UInt32? {
        guard keyCode < 128 else { return nil }
        let value = specialKeyCodeTable[Int(keyCode)]
        return value == 0 ? nil : value
    }

    private static let specialKeyCodeTable: [UInt32] = {
        var table = [UInt32](repeating: 0, count: 128)
        let mappings: [(UInt16, UInt32)] = [
            (36, returnKey), (53, escape), (51, backSpace), (48, tab), (49, space), (117, forwardDelete),
            (115, home), (119, end), (116, pageUp), (121, pageDown), (123, left), (124, right), (126, up), (125, down),
            (114, help), (110, menu), (71, numLock), (76, keypadEnter), (67, keypadMultiply), (69, keypadPlus),
            (78, keypadMinus), (65, keypadDecimal), (75, keypadDivide), (81, keypadEqual),
            (82, 0xffb0), (83, 0xffb1), (84, 0xffb2), (85, 0xffb3), (86, 0xffb4), (87, 0xffb5),
            (88, 0xffb6), (89, 0xffb7), (91, 0xffb8), (92, 0xffb9),
            (56, shiftLeft), (60, shiftRight), (59, controlLeft), (62, controlRight),
            (58, optionLeft), (61, optionRight), (55, commandLeft), (54, commandRight),
        ]
        for (keyCode, keysym) in mappings {
            table[Int(keyCode)] = keysym
        }
        for number in 1...20 {
            if let keyCode = MacKey.function(number).keyCode, keyCode < 128 {
                table[Int(keyCode)] = function(number)
            }
        }
        return table
    }()
    #endif
}

nonisolated enum ModifierKey: String, Codable, CaseIterable, Sendable {
    case control
    case option
    case shift
    case command

    static let pcOrder: [ModifierKey] = [.control, .command, .option, .shift]

    init?(keysym: UInt32) {
        switch keysym {
        case Keysym.controlLeft, Keysym.controlRight: self = .control
        case Keysym.optionLeft, Keysym.optionRight: self = .option
        case Keysym.shiftLeft, Keysym.shiftRight: self = .shift
        case Keysym.commandLeft, Keysym.commandRight: self = .command
        default: return nil
        }
    }

    var keysym: UInt32 {
        switch self {
        case .control: Keysym.controlLeft
        case .option: Keysym.optionLeft
        case .shift: Keysym.shiftLeft
        case .command: Keysym.commandLeft
        }
    }

    var symbol: String {
        switch self {
        case .control: "⌃"
        case .option: "⌥"
        case .shift: "⇧"
        case .command: "⌘"
        }
    }

    var systemImage: String {
        switch self {
        case .control: "control"
        case .option: "option"
        case .shift: "shift"
        case .command: "command"
        }
    }

    var title: String.LocalizationValue {
        switch self {
        case .control: "Control Key"
        case .option: "Option Key"
        case .shift: "Shift Key"
        case .command: "Command Key"
        }
    }

    var pcLabel: (text: String, title: String.LocalizationValue)? {
        switch self {
        case .control: ("ctrl", "Ctrl Key")
        case .option: ("alt", "Alt Key")
        case .shift: nil
        case .command: ("win", "Windows Key")
        }
    }
}

nonisolated struct KeyChord: Hashable, Sendable {
    var modifiers: [ModifierKey]
    var key: MacKey

    init(modifiers: [ModifierKey], key: MacKey) {
        self.modifiers = modifiers
        self.key = key
    }

    init(modifiers: [ModifierKey], keysym: UInt32) {
        self.init(modifiers: modifiers, key: MacKey(keysym: keysym))
    }
}

extension KeyChord {
    static let previousInputSource = KeyChord(modifiers: [.control], key: .space)
}

extension SystemCommand {
    var fallbackChord: KeyChord? {
        switch self {
        case .missionControl: KeyChord(modifiers: [.control], key: .up)
        case .appWindows: KeyChord(modifiers: [.control], key: .down)
        case .showDesktop: KeyChord(modifiers: [], key: MacKey.function(11))
        case .launchpad: nil
        }
    }
}
