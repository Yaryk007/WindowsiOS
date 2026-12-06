// SPDX-License-Identifier: GPL-2.0-or-later

struct HardwareKeyboardMouse {
    enum Action: Equatable {
        case key(UInt8, down: Bool)
        case togglePointer
        case pointerChanged
    }

    static let leftControl: UInt8 = 0xe0
    static let rightControl: UInt8 = 0xe4
    private static let controls: Set<UInt8> = [leftControl, rightControl]
    private static let arrows: ClosedRange<UInt8> = 0x4f...0x52
    private static let keypadZero: UInt8 = 0x62
    private static let keypadDecimal: UInt8 = 0x63

    var isEnabled = false {
        didSet {
            if !isEnabled { pointerKeys.removeAll() }
        }
    }

    private var held = Set<UInt8>()
    private var guestKeys = Set<UInt8>()
    private var consumed = Set<UInt8>()
    private var pointerKeys = Set<UInt8>()
    private var chordHeld = false

    var horizontal: Int { position(positive: 0x4f, negative: 0x50) }
    var vertical: Int { position(positive: 0x51, negative: 0x52) }
    var buttons: UInt8 {
        (pointerKeys.contains(Self.keypadZero) ? 1 : 0) | (pointerKeys.contains(Self.keypadDecimal) ? 2 : 0)
    }

    private func position(positive: UInt8, negative: UInt8) -> Int {
        (pointerKeys.contains(positive) ? 1 : 0) - (pointerKeys.contains(negative) ? 1 : 0)
    }

    mutating func press(_ code: UInt8) -> [Action] {
        guard held.insert(code).inserted else { return [] }
        if Self.controls.contains(code) {
            if chordHeld { return [] }
            if Self.controls.isSubset(of: held) {
                chordHeld = true
                let releases = guestKeys.intersection(Self.controls).sorted().map { Action.key($0, down: false) }
                guestKeys.subtract(Self.controls)
                return releases + [.togglePointer]
            }
        } else if isEnabled && (Self.arrows.contains(code) || code == Self.keypadZero || code == Self.keypadDecimal) {
            consumed.insert(code)
            pointerKeys.insert(code)
            return [.pointerChanged]
        }
        guestKeys.insert(code)
        return [.key(code, down: true)]
    }

    mutating func release(_ code: UInt8) -> [Action] {
        held.remove(code)
        if held.isDisjoint(with: Self.controls) { chordHeld = false }
        if consumed.remove(code) != nil {
            pointerKeys.remove(code)
            return [.pointerChanged]
        }
        return guestKeys.remove(code) == nil ? [] : [.key(code, down: false)]
    }

    mutating func releaseAll() -> [Action] {
        let releases = guestKeys.sorted().map { Action.key($0, down: false) }
        held.removeAll()
        guestKeys.removeAll()
        consumed.removeAll()
        pointerKeys.removeAll()
        chordHeld = false
        return releases + [.pointerChanged]
    }
}
