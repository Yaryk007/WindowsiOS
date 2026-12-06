// SPDX-License-Identifier: GPL-2.0-or-later
import Combine
import GameController
import Metal
import QuartzCore
import SwiftUI
import UIKit

final class MetalCanvasUIView: UIView, UIKeyInput, UIGestureRecognizerDelegate {
    private let metalLayer = CAMetalLayer()
    var userTrackpadMode = false {
        didSet { if userTrackpadMode != oldValue { releaseContacts() } }
    }
    private var hardwareMode = false
    private var trackpadMode: Bool { userTrackpadMode || hardwareMode }
    var wantsKeyboard = false { didSet { updateKeyboardFocus() } }
    private var deviceObservers = Set<AnyCancellable>()
    private var contacts: [UITouch: UInt8] = [:]
    private var mouseButtons: UInt8 = 0
    private var hardwareKeys = HardwareKeyboardMouse()
    private var pointerTask: Task<Void, Never>?
    private var keyboardButtons: UInt8 = 0
    var onArrowKeyMouseChanged: ((Bool) -> Void)?
    var arrowKeyMouseEnabled: Bool {
        get { hardwareKeys.isEnabled }
        set {
            guard newValue != hardwareKeys.isEnabled else { return }
            hardwareKeys.isEnabled = newValue
            updateKeyboardPointer()
        }
    }

    private func updateKeyboardFocus() {
        guard window != nil else { return }
        if wantsKeyboard || GCKeyboard.coalesced != nil {
            if !isFirstResponder { becomeFirstResponder() }
        } else if isFirstResponder { resignFirstResponder() }
    }

    private func refreshDevices() {
        let connected = GCKeyboard.coalesced != nil && !GCMouse.mice().isEmpty
        guard connected != hardwareMode else {
            if GCKeyboard.coalesced == nil { releaseHardwareInput() }
            updateKeyboardFocus()
            return
        }
        releaseContacts()
        releaseGuestDrag()
        releaseHardwareInput()
        hardwareMode = connected
        updateKeyboardFocus()
    }

    private func releaseHardwareInput() {
        performKeyboardActions(hardwareKeys.releaseAll())
        if mouseButtons != 0 {
            mouseButtons = 0
            PointerController.shared.moveAbsolute(x: PointerController.shared.cursorX, y: PointerController.shared.cursorY)
        }
    }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        if gestureRecognizer is UIHoverGestureRecognizer { return true }
        if touch.type == .indirectPointer { return false }
        return touch.type != .direct || trackpadMode || rightClickArmed
    }

    private func releaseContacts() {
        if !contacts.isEmpty { sendContacts(ending: Set(contacts.keys)) }
    }

    private func sendContacts(ending: Set<UITouch> = []) {
        // HID report 1: two packed finger records, scan time and contact count.
        var bytes = [UInt8](repeating: 0, count: 16)
        bytes[0] = 1
        bytes[15] = UInt8(contacts.count)
        for (index, contact) in contacts.sorted(by: { $0.value < $1.value }).enumerated() {
            let offset = 1 + 6 * index
            let (x, y) = normalizedPoint(for: contact.key.location(in: self))
            bytes[offset] = ending.contains(contact.key) ? 0 : 1
            bytes[offset + 1] = contact.value
            for (axis, coordinate) in [x, y].enumerated() {
                let value = UInt16((coordinate * 32767).rounded())
                bytes[offset + 2 + axis * 2] = UInt8(truncatingIfNeeded: value)
                bytes[offset + 3 + axis * 2] = UInt8(value >> 8)
            }
        }
        let scan = UInt16(truncatingIfNeeded: UInt64(CACurrentMediaTime() * 10000))
        bytes[13] = UInt8(truncatingIfNeeded: scan)
        bytes[14] = UInt8(scan >> 8)
        WinIOSBridge.shared.sendTouchFrame(Data(bytes))
        for touch in ending { contacts.removeValue(forKey: touch) }
    }

    private func updateMouse(_ touches: Set<UITouch>, event: UIEvent?, cancelled: Bool = false) {
        guard let mouse = touches.first(where: { $0.type == .indirectPointer }) else { return }
        let (x, y) = normalizedPoint(for: mouse.location(in: self))
        mouseButtons = cancelled ? 0 : UInt8(truncatingIfNeeded: event?.buttonMask.rawValue ?? 0) & 7
        PointerController.shared.moveAbsolute(x: x, y: y, extraButtons: mouseButtons)
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        updateMouse(touches, event: event)
        guard !trackpadMode, !rightClickArmed else { return }
        for touch in touches where touch.type == .direct && zoom.picture(in: fittedPicture).contains(touch.location(in: self)) {
            if let id = (UInt8(0)...1).first(where: { !contacts.values.contains($0) }) { contacts[touch] = id }
        }
        if !contacts.isEmpty { sendContacts() }
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
        updateMouse(touches, event: event)
        if touches.contains(where: { contacts[$0] != nil }) { sendContacts() }
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
        updateMouse(touches, event: event)
        if touches.contains(where: { contacts[$0] != nil }) { sendContacts(ending: touches) }
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
        updateMouse(touches, event: event, cancelled: true)
        if touches.contains(where: { contacts[$0] != nil }) { sendContacts(ending: touches) }
    }
    var fillsDisplay = false {
        didSet {
            if fillsDisplay != oldValue {
                metalLayer.contentsGravity = fillsDisplay ? .resize : .resizeAspect
                applyZoom()
            }
        }
    }
    var zoomResetRequest: Int? {
        didSet {
            guard zoomResetRequest != oldValue else { return }
            pinchRecognizer.isEnabled = zoomResetRequest != nil
            zoom = DisplayZoom()
            applyZoom()
        }
    }
    var framebufferSize: CGSize? {
        didSet {
            if zoom.isMagnified && framebufferSize != oldValue { applyZoom() }
        }
    }
    var rightClickArmed: Bool = false
    var onRightClickConsumed: (() -> Void)?
    var onThreeFingerTap: (() -> Void)?

    private var activeDragButtons: UInt8 = 0
    private var panLastPoint: CGPoint = .zero
    private var scrollAccum: CGFloat = 0
    private var positionedScroll = false
    private var zoom = DisplayZoom()
    private var panMovesPicture = false
    private var zoomedHoldStart: CGPoint?
    private var lastSurfaceTouch: CFTimeInterval = 0
    private var pointerObservation: AnyCancellable?
    private lazy var pinchRecognizer = UIPinchGestureRecognizer(target: self, action: #selector(handlePinch(_:)))
    private let tapHaptic = UIImpactFeedbackGenerator(style: .light)

    override init(frame: CGRect) {
        super.init(frame: frame)
        configure()
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        configure()
    }

    private func configure() {
        backgroundColor = .black
        isMultipleTouchEnabled = true
        isUserInteractionEnabled = true
        clipsToBounds = true

        metalLayer.device = MTLCreateSystemDefaultDevice()
        metalLayer.pixelFormat = .bgra8Unorm
        metalLayer.framebufferOnly = true
        metalLayer.contentsGravity = .resizeAspect
        layer.addSublayer(metalLayer)
        updateDrawableScale()

        pinchRecognizer.delegate = self
        pinchRecognizer.isEnabled = false
        pinchRecognizer.allowedTouchTypes = [NSNumber(value: UITouch.TouchType.direct.rawValue)]
        addGestureRecognizer(pinchRecognizer)

        let singleTap = UITapGestureRecognizer(target: self, action: #selector(handleSingleTap(_:)))
        singleTap.numberOfTouchesRequired = 1
        addGestureRecognizer(singleTap)

        let twoFingerTap = UITapGestureRecognizer(target: self, action: #selector(handleTwoFingerTap(_:)))
        twoFingerTap.numberOfTouchesRequired = 2
        addGestureRecognizer(twoFingerTap)

        let threeFingerTap = UITapGestureRecognizer(target: self, action: #selector(handleThreeFingerTap(_:)))
        threeFingerTap.numberOfTouchesRequired = 3
        addGestureRecognizer(threeFingerTap)

        let dragPan = UIPanGestureRecognizer(target: self, action: #selector(handleOneFingerPan(_:)))
        dragPan.minimumNumberOfTouches = 1
        dragPan.maximumNumberOfTouches = 1
        dragPan.delegate = self
        addGestureRecognizer(dragPan)

        let scrollPan = UIPanGestureRecognizer(target: self, action: #selector(handleTwoFingerScroll(_:)))
        scrollPan.minimumNumberOfTouches = 2
        scrollPan.maximumNumberOfTouches = 2
        scrollPan.delegate = self
        if #available(iOS 13.4, *) {
            scrollPan.allowedScrollTypesMask = .all
        }
        addGestureRecognizer(scrollPan)

        let longPress = UILongPressGestureRecognizer(target: self, action: #selector(handleLongPress(_:)))
        longPress.minimumPressDuration = 0.45
        longPress.allowableMovement = 12
        addGestureRecognizer(longPress)

        if #available(iOS 13.4, *) {
            let hover = UIHoverGestureRecognizer(target: self, action: #selector(handleHover(_:)))
            addGestureRecognizer(hover)
        }
        for recognizer in gestureRecognizers ?? [] { recognizer.delegate = self }
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        updateDrawableScale()
        deviceObservers.removeAll()
        if window != nil {
            for name: Notification.Name in [.GCKeyboardDidConnect, .GCKeyboardDidDisconnect,
                                           .GCMouseDidConnect, .GCMouseDidDisconnect] {
                NotificationCenter.default.publisher(for: name).receive(on: RunLoop.main)
                    .sink { [weak self] _ in self?.refreshDevices() }.store(in: &deviceObservers)
            }
            NotificationCenter.default.publisher(for: UIApplication.willResignActiveNotification)
                .receive(on: RunLoop.main)
                .sink { [weak self] _ in self?.releaseHardwareInput() }.store(in: &deviceObservers)
            refreshDevices()
            WinIOSBridge.shared.bindMetalLayer(metalLayer)
            pointerObservation = PointerController.shared.relativeMovements.sink { [weak self] point in
                guard let self, self.zoom.isMagnified, CACurrentMediaTime() - self.lastSurfaceTouch > 0.4 else { return }
                self.zoom.follow(point)
                self.applyZoom()
            }
        } else {
            releaseContacts()
            releaseHardwareInput()
            pointerObservation = nil
            releaseGuestDrag()
            WinIOSBridge.shared.unbindMetalLayerIfCurrent(metalLayer)
        }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        updateDrawableScale()
    }

    private func updateDrawableScale() {
        let scale = window?.screen.scale ?? UIScreen.main.scale
        contentScaleFactor = scale
        metalLayer.contentsScale = scale
        let w = max(1.0, bounds.width * scale)
        let h = max(1.0, bounds.height * scale)
        metalLayer.drawableSize = CGSize(width: w, height: h)
        applyZoom()
        if let winBounds = window?.bounds.size, winBounds.width > 0 {
            WinIOSBridge.shared.updateScreenSize(winBounds, scale: scale)
        }
    }

    private var fittedPicture: CGRect {
        let bridge = WinIOSBridge.shared
        let size = framebufferSize ?? CGSize(width: Int(bridge.framebufferWidth), height: Int(bridge.framebufferHeight))
        return DisplayZoom.fittedRect(in: bounds, framebuffer: size, fillsDisplay: fillsDisplay)
    }

    private func applyZoom() {
        let base = fittedPicture
        let image = zoom.picture(in: base)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        // Transform the displayed layer and keep the Metal drawable at viewport resolution.
        metalLayer.bounds = CGRect(origin: .zero, size: bounds.size)
        metalLayer.position = CGPoint(x: image.minX + (bounds.midX - base.minX) * zoom.scale,
                                      y: image.minY + (bounds.midY - base.minY) * zoom.scale)
        metalLayer.setAffineTransform(CGAffineTransform(scaleX: zoom.scale, y: zoom.scale))
        CATransaction.commit()
    }

    private func normalizedPoint(for point: CGPoint) -> (Double, Double) {
        lastSurfaceTouch = CACurrentMediaTime()
        let mapped = zoom.normalized(point, in: fittedPicture)
        return (Double(mapped.x), Double(mapped.y))
    }

    private var isPinching: Bool {
        pinchRecognizer.state == .began || pinchRecognizer.state == .changed
    }

    func gestureRecognizer(
        _ gestureRecognizer: UIGestureRecognizer,
        shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer
    ) -> Bool {
        (gestureRecognizer === pinchRecognizer && otherGestureRecognizer is UIPanGestureRecognizer) ||
            (otherGestureRecognizer === pinchRecognizer && gestureRecognizer is UIPanGestureRecognizer)
    }

    @objc private func handlePinch(_ recognizer: UIPinchGestureRecognizer) {
        switch recognizer.state {
        case .began, .changed:
            releaseGuestDrag()
            zoomedHoldStart = nil
            lastSurfaceTouch = CACurrentMediaTime()
            zoom.magnify(by: recognizer.scale, at: recognizer.location(in: self), in: fittedPicture)
            recognizer.scale = 1
            applyZoom()
        case .ended, .cancelled, .failed:
            if zoom.scale < 1.05 { zoom = DisplayZoom() }
            lastSurfaceTouch = CACurrentMediaTime()
            applyZoom()
        default:
            break
        }
    }

    @objc private func handleSingleTap(_ gr: UITapGestureRecognizer) {
        guard gr.state == .ended else { return }
        tapHaptic.impactOccurred(intensity: 0.45)
        let mask: UInt8
        if rightClickArmed {
            rightClickArmed = false
            onRightClickConsumed?()
            mask = 2
        } else {
            mask = 1
        }
        if trackpadMode {
            PointerController.shared.clickAtCurrent(buttonMask: mask)
        } else {
            let (nx, ny) = normalizedPoint(for: gr.location(in: self))
            PointerController.shared.directTapAt(x: nx, y: ny, buttonMask: mask)
        }
    }

    @objc private func handleTwoFingerTap(_ gr: UITapGestureRecognizer) {
        guard gr.state == .ended else { return }
        UIImpactFeedbackGenerator(style: .medium).impactOccurred(intensity: 0.6)
        if zoom.isMagnified && !trackpadMode {
            let (nx, ny) = normalizedPoint(for: gr.location(in: self))
            PointerController.shared.directTapAt(x: nx, y: ny, buttonMask: 2)
        } else {
            PointerController.shared.clickAtCurrent(buttonMask: 2)
        }
    }

    @objc private func handleThreeFingerTap(_ gr: UITapGestureRecognizer) {
        guard gr.state == .ended else { return }
        UIImpactFeedbackGenerator(style: .soft).impactOccurred()
        onThreeFingerTap?()
    }

    @objc private func handleLongPress(_ gr: UILongPressGestureRecognizer) {
        let point = gr.location(in: self)
        let cursor = PointerController.shared
        if gr.state == .began, zoom.isMagnified, !trackpadMode {
            zoomedHoldStart = point
            let (nx, ny) = normalizedPoint(for: point)
            cursor.moveAbsolute(x: nx, y: ny)
            UIImpactFeedbackGenerator(style: .medium).impactOccurred()
            return
        }
        if let start = zoomedHoldStart {
            switch gr.state {
            case .changed:
                if activeDragButtons == 0 {
                    guard hypot(point.x - start.x, point.y - start.y) > 8 else { return }
                    let (nx, ny) = normalizedPoint(for: start)
                    activeDragButtons = 1
                    cursor.moveAbsolute(x: nx, y: ny, extraButtons: activeDragButtons)
                }
                let (nx, ny) = normalizedPoint(for: point)
                cursor.moveAbsolute(x: nx, y: ny, extraButtons: activeDragButtons)
            case .ended, .cancelled, .failed:
                zoomedHoldStart = nil
                if activeDragButtons != 0 {
                    releaseGuestDrag()
                } else if gr.state == .ended {
                    let (nx, ny) = normalizedPoint(for: start)
                    cursor.directTapAt(x: nx, y: ny, buttonMask: 2)
                }
            default:
                break
            }
            return
        }
        guard gr.state == .began else { return }
        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
        if trackpadMode {
            PointerController.shared.clickAtCurrent(buttonMask: 2)
        } else {
            let (nx, ny) = normalizedPoint(for: gr.location(in: self))
            PointerController.shared.directTapAt(x: nx, y: ny, buttonMask: 2)
        }
    }

    @objc private func handleOneFingerPan(_ gr: UIPanGestureRecognizer) {
        let loc = gr.location(in: self)
        if isPinching {
            panLastPoint = loc
            return
        }
        switch gr.state {
        case .began:
            panLastPoint = loc
            panMovesPicture = zoom.isMagnified && !trackpadMode
            if panMovesPicture {
                let translation = gr.translation(in: self)
                panLastPoint = CGPoint(x: loc.x - translation.x, y: loc.y - translation.y)
                panPicture(to: loc)
            } else if !trackpadMode {
                let (nx, ny) = normalizedPoint(for: loc)
                activeDragButtons = rightClickArmed ? 2 : 1
                if rightClickArmed {
                    rightClickArmed = false
                    onRightClickConsumed?()
                }
                PointerController.shared.moveAbsolute(x: nx, y: ny, extraButtons: activeDragButtons)
            }
        case .changed:
            if panMovesPicture {
                panPicture(to: loc)
            } else if trackpadMode {
                let dx = loc.x - panLastPoint.x
                let dy = loc.y - panLastPoint.y
                panLastPoint = loc
                PointerController.shared.moveRelative(
                    dxPoints: dx,
                    dyPoints: dy,
                    padWidth: bounds.width,
                    padHeight: bounds.height,
                    extraButtons: activeDragButtons
                )
            } else {
                let (nx, ny) = normalizedPoint(for: loc)
                PointerController.shared.moveAbsolute(x: nx, y: ny, extraButtons: activeDragButtons)
            }
        case .ended, .cancelled, .failed:
            panMovesPicture = false
            releaseGuestDrag()
        default:
            break
        }
    }

    private func panPicture(to point: CGPoint) {
        zoom.pan(by: CGPoint(x: point.x - panLastPoint.x, y: point.y - panLastPoint.y), in: fittedPicture)
        panLastPoint = point
        lastSurfaceTouch = CACurrentMediaTime()
        applyZoom()
    }

    private func releaseGuestDrag() {
        guard activeDragButtons != 0 else { return }
        activeDragButtons = 0
        let cursor = PointerController.shared
        cursor.moveAbsolute(x: cursor.cursorX, y: cursor.cursorY)
    }

    @objc private func handleTwoFingerScroll(_ gr: UIPanGestureRecognizer) {
        let trans = gr.translation(in: self)
        if gr.state == .began {
            scrollAccum = 0
            positionedScroll = false
        }
        if isPinching {
            scrollAccum = trans.y
            return
        }
        if gr.state == .changed {
            let delta = trans.y - scrollAccum
            if abs(delta) >= 12 {
                let steps = Int(delta / 12)
                scrollAccum += CGFloat(steps) * 12
                let clamped = Int8(clamping: max(-8, min(8, steps)))
                if zoom.isMagnified && !trackpadMode && !positionedScroll {
                    let (nx, ny) = normalizedPoint(for: gr.location(in: self))
                    PointerController.shared.moveAbsolute(x: nx, y: ny)
                    positionedScroll = true
                }
                PointerController.shared.scroll(steps: clamped)
            }
        }
    }

    @objc private func handleHover(_ gr: UIHoverGestureRecognizer) {
        let (nx, ny) = normalizedPoint(for: gr.location(in: self))
        PointerController.shared.moveAbsolute(x: nx, y: ny, extraButtons: activeDragButtons | mouseButtons)
    }

    // MARK: - Software & Hardware Keyboard (USB HID Page 0x07)

    override var canBecomeFirstResponder: Bool { true }
    var hasText: Bool { true }

    func insertText(_ text: String) {
        for ch in text {
            sendCharacterAsHID(ch)
        }
    }

    func deleteBackward() {
        WinIOSBridge.shared.tapKeyHid(0x2a) // Backspace
    }

    override func pressesBegan(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        let (codes, unhandled) = keyboardPresses(presses)
        // HID modifiers come first when UIKit sends the entire chord in one event.
        for code in codes.sorted(by: >) {
            performKeyboardActions(hardwareKeys.press(code))
        }
        if !unhandled.isEmpty { super.pressesBegan(unhandled, with: event) }
    }

    override func pressesEnded(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        let (codes, unhandled) = keyboardPresses(presses)
        for code in codes { performKeyboardActions(hardwareKeys.release(code)) }
        if !unhandled.isEmpty { super.pressesEnded(unhandled, with: event) }
    }

    override func pressesCancelled(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        let (codes, unhandled) = keyboardPresses(presses)
        for code in codes { performKeyboardActions(hardwareKeys.release(code)) }
        if !unhandled.isEmpty { super.pressesCancelled(unhandled, with: event) }
    }

    private func keyboardPresses(_ presses: Set<UIPress>) -> ([UInt8], Set<UIPress>) {
        var codes: [UInt8] = []
        var unhandled = Set<UIPress>()
        for press in presses {
            if let code = press.key?.keyCode.rawValue, (0x04...0xe7).contains(code) {
                codes.append(UInt8(code))
            } else {
                unhandled.insert(press)
            }
        }
        return (codes, unhandled)
    }

    private func performKeyboardActions(_ actions: [HardwareKeyboardMouse.Action]) {
        for action in actions {
            switch action {
            case .key(let code, let down):
                WinIOSBridge.shared.sendKeyHid(code, down: down)
            case .togglePointer:
                arrowKeyMouseEnabled.toggle()
                onArrowKeyMouseChanged?(arrowKeyMouseEnabled)
                tapHaptic.impactOccurred()
            case .pointerChanged:
                updateKeyboardPointer()
            }
        }
    }

    private func updateKeyboardPointer() {
        let buttons = hardwareKeys.buttons
        if keyboardButtons != buttons {
            keyboardButtons = buttons
            PointerController.shared.setKeyboardButtons(buttons, extraButtons: activeDragButtons | mouseButtons)
        }
        guard hardwareKeys.horizontal != 0 || hardwareKeys.vertical != 0 else {
            pointerTask?.cancel()
            pointerTask = nil
            return
        }
        guard pointerTask == nil else { return }
        moveKeyboardPointer(step: 2)
        pointerTask = Task { @MainActor [weak self] in
            let start = CACurrentMediaTime()
            try? await Task.sleep(for: .milliseconds(170))
            while self != nil && !Task.isCancelled {
                let held = max(0, CACurrentMediaTime() - start - 0.17)
                self?.moveKeyboardPointer(step: min(9, 2 + CGFloat(held) * 12))
                try? await Task.sleep(for: .milliseconds(16))
            }
        }
    }

    private func moveKeyboardPointer(step: CGFloat) {
        let x = CGFloat(hardwareKeys.horizontal)
        let y = CGFloat(hardwareKeys.vertical)
        let length = hypot(x, y)
        guard length > 0 else { return }
        PointerController.shared.moveRelative(dxPoints: x * step / length, dyPoints: y * step / length,
                                              padWidth: bounds.width, padHeight: bounds.height,
                                              extraButtons: activeDragButtons | mouseButtons)
    }

    private func sendCharacterAsHID(_ ch: Character) {
        guard let (usage, shift) = Self.asciiToHID(ch) else { return }
        if shift { WinIOSBridge.shared.sendKeyHid(0xe1, down: true) }
        WinIOSBridge.shared.sendKeyHid(usage, down: true)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.03) {
            WinIOSBridge.shared.sendKeyHid(usage, down: false)
            if shift { WinIOSBridge.shared.sendKeyHid(0xe1, down: false) }
        }
    }

    static func asciiToHID(_ ch: Character) -> (UInt8, Bool)? {
        if let ascii = ch.asciiValue {
            switch ascii {
            case 97...122: return (UInt8(0x04 + Int(ascii - 97)), false) // a-z
            case 65...90:  return (UInt8(0x04 + Int(ascii - 65)), true)  // A-Z
            case 49...57:  return (UInt8(0x1e + Int(ascii - 49)), false) // 1-9
            case 48:       return (0x27, false) // 0
            case 10, 13:   return (0x28, false) // Enter
            case 9:        return (0x2b, false) // Tab
            case 32:       return (0x2c, false) // Space
            default: break
            }
        }
        let symbols: [Character: (UInt8, Bool)] = [
            "!": (0x1e, true), "@": (0x1f, true), "#": (0x20, true), "$": (0x21, true),
            "%": (0x22, true), "^": (0x23, true), "&": (0x24, true), "*": (0x25, true),
            "(": (0x26, true), ")": (0x27, true), "-": (0x2d, false), "_": (0x2d, true),
            "=": (0x2e, false), "+": (0x2e, true), "[": (0x2f, false), "{": (0x2f, true),
            "]": (0x30, false), "}": (0x30, true), "\\": (0x31, false), "|": (0x31, true),
            ";": (0x33, false), ":": (0x33, true), "'": (0x34, false), "\"": (0x34, true),
            "`": (0x35, false), "~": (0x35, true), ",": (0x36, false), "<": (0x36, true),
            ".": (0x37, false), ">": (0x37, true), "/": (0x38, false), "?": (0x38, true),
        ]
        return symbols[ch]
    }
}

struct MetalDisplayView: UIViewRepresentable {
    @Binding var trackpadMode: Bool
    @Binding var rightClickArmed: Bool
    @Binding var keyboardVisible: Bool
    var arrowKeyMouse: Binding<Bool>?
    var fillsDisplay = false
    var zoomResetRequest: Int?
    var framebufferSize: CGSize?
    var onThreeFingerTap: () -> Void

    func makeUIView(context: Context) -> MetalCanvasUIView {
        let view = MetalCanvasUIView(frame: .zero)
        view.onThreeFingerTap = onThreeFingerTap
        view.onRightClickConsumed = {
            DispatchQueue.main.async { self.rightClickArmed = false }
        }
        return view
    }

    func updateUIView(_ uiView: MetalCanvasUIView, context: Context) {
        uiView.userTrackpadMode = trackpadMode
        uiView.fillsDisplay = fillsDisplay
        uiView.framebufferSize = framebufferSize
        uiView.zoomResetRequest = zoomResetRequest
        uiView.rightClickArmed = rightClickArmed
        uiView.onThreeFingerTap = onThreeFingerTap
        if let arrowKeyMouse {
            uiView.arrowKeyMouseEnabled = arrowKeyMouse.wrappedValue
            uiView.onArrowKeyMouseChanged = { arrowKeyMouse.wrappedValue = $0 }
        }
        uiView.wantsKeyboard = keyboardVisible
    }
}
