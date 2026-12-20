// SPDX-License-Identifier: GPL-2.0-or-later
import Metal
import QuartzCore
import SwiftUI
import UIKit

final class MetalCanvasUIView: UIView, UIKeyInput {
    override class var layerClass: AnyClass { CAMetalLayer.self }

    var metalLayer: CAMetalLayer { layer as! CAMetalLayer }
    var inputMode: TouchInputMode = .touchscreen {
        didSet {
            if oldValue != inputMode {
                if oldValue == .touchscreen {
                    cancelAllActiveTouches()
                }
                updateGestureEnabledState()
            }
        }
    }
    var rightClickArmed: Bool = false
    var rotationQuarters: Int = 0
    var aspectFill: Bool = false
    var onRightClickConsumed: (() -> Void)?
    var onThreeFingerTap: (() -> Void)?

    private struct ActiveTouch {
        let touch: UITouch
        let id: UInt8
        var nx: Double
        var ny: Double
    }

    private var activeTouches: [ActiveTouch] = []
    private var nextContactID: UInt8 = 1
    private var fallbackMouseTouch: UITouch? = nil
    private var mouseRecognizers: [UIGestureRecognizer] = []

    private var activeDragButtons: UInt8 = 0
    private var panLastPoint: CGPoint = .zero
    private var scrollAccum: CGFloat = 0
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

        metalLayer.device = MTLCreateSystemDefaultDevice()
        metalLayer.pixelFormat = .bgra8Unorm
        metalLayer.framebufferOnly = true
        metalLayer.contentsGravity = .resizeAspect
        updateDrawableScale()

        let singleTap = UITapGestureRecognizer(target: self, action: #selector(handleSingleTap(_:)))
        singleTap.numberOfTouchesRequired = 1
        addGestureRecognizer(singleTap)

        let twoFingerTap = UITapGestureRecognizer(target: self, action: #selector(handleTwoFingerTap(_:)))
        twoFingerTap.numberOfTouchesRequired = 2
        addGestureRecognizer(twoFingerTap)

        let threeFingerTap = UITapGestureRecognizer(target: self, action: #selector(handleThreeFingerTap(_:)))
        threeFingerTap.numberOfTouchesRequired = 3
        threeFingerTap.cancelsTouchesInView = false
        threeFingerTap.delaysTouchesBegan = false
        threeFingerTap.delaysTouchesEnded = false
        addGestureRecognizer(threeFingerTap)

        let dragPan = UIPanGestureRecognizer(target: self, action: #selector(handleOneFingerPan(_:)))
        dragPan.minimumNumberOfTouches = 1
        dragPan.maximumNumberOfTouches = 1
        addGestureRecognizer(dragPan)

        let scrollPan = UIPanGestureRecognizer(target: self, action: #selector(handleTwoFingerScroll(_:)))
        scrollPan.minimumNumberOfTouches = 2
        scrollPan.maximumNumberOfTouches = 2
        if #available(iOS 13.4, *) {
            scrollPan.allowedScrollTypesMask = .all
        }
        addGestureRecognizer(scrollPan)

        let longPress = UILongPressGestureRecognizer(target: self, action: #selector(handleLongPress(_:)))
        longPress.minimumPressDuration = 0.45
        longPress.allowableMovement = 12
        addGestureRecognizer(longPress)

        mouseRecognizers = [singleTap, twoFingerTap, dragPan, scrollPan, longPress]
        updateGestureEnabledState()

        if #available(iOS 13.4, *) {
            let hover = UIHoverGestureRecognizer(target: self, action: #selector(handleHover(_:)))
            addGestureRecognizer(hover)
        }
    }

    private func updateGestureEnabledState() {
        let useMouseGestures = (inputMode != .touchscreen)
        for gr in mouseRecognizers {
            gr.isEnabled = useMouseGestures
        }
    }

    override func willMove(toWindow newWindow: UIWindow?) {
        super.willMove(toWindow: newWindow)
        if newWindow == nil {
            cancelAllActiveTouches()
        }
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        updateDrawableScale()
        if window != nil {
            WinIOSBridge.shared.bindMetalLayer(metalLayer)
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
        if let winBounds = window?.bounds.size, winBounds.width > 0 {
            WinIOSBridge.shared.updateScreenSize(winBounds, scale: scale)
        }
    }

    /// Maps a UIView point to normalized guest framebuffer coordinates [0, 1] x [0, 1],
    /// accounting for Metal rotation (0/90/180/270 deg) and aspect-fit vs aspect-fill scaling.
    private func normalizedPoint(for pt: CGPoint) -> (Double, Double) {
        let bw = max(1.0, bounds.width)
        let bh = max(1.0, bounds.height)
        let rawW = Double(WinIOSBridge.shared.framebufferWidth)
        let rawH = Double(WinIOSBridge.shared.framebufferHeight)

        let rot = ((rotationQuarters % 4) + 4) % 4
        let swapped = (rot == 1 || rot == 3)
        let effW = swapped ? rawH : rawW
        let effH = swapped ? rawW : rawH

        var rect = bounds
        if effW > 0 && effH > 0 {
            let viewAspect = Double(bw / bh)
            let srcAspect = effW / effH
            if aspectFill {
                if viewAspect > srcAspect {
                    let drawnH = CGFloat(Double(bw) / srcAspect)
                    rect = CGRect(x: 0, y: (bh - drawnH) * 0.5, width: bw, height: drawnH)
                } else {
                    let drawnW = CGFloat(Double(bh) * srcAspect)
                    rect = CGRect(x: (bw - drawnW) * 0.5, y: 0, width: drawnW, height: bh)
                }
            } else {
                if viewAspect > srcAspect {
                    let fittedW = CGFloat(Double(bh) * srcAspect)
                    rect = CGRect(x: (bw - fittedW) * 0.5, y: 0, width: fittedW, height: bh)
                } else {
                    let fittedH = CGFloat(Double(bw) / srcAspect)
                    rect = CGRect(x: 0, y: (bh - fittedH) * 0.5, width: bw, height: fittedH)
                }
            }
        }

        let sx = min(1.0, max(0.0, Double((pt.x - rect.minX) / max(1.0, rect.width))))
        let sy = min(1.0, max(0.0, Double((pt.y - rect.minY) / max(1.0, rect.height))))

        // Exact inverse of the Metal shader UV rotation in devices/fb_metal.m
        switch rot {
        case 1:  return (sy, 1.0 - sx)
        case 2:  return (1.0 - sx, 1.0 - sy)
        case 3:  return (1.0 - sy, sx)
        default: return (sx, sy)
        }
    }

    // MARK: - True 5-Finger USB HID Multi-Touch Touchscreen (Port 3)

    private func allocateContactID() -> UInt8 {
        let id = nextContactID
        nextContactID = nextContactID >= 250 ? 1 : (nextContactID + 1)
        return id
    }

    private func emitTouchFrame(lifted: [ActiveTouch]) {
        var ids = [UInt8](repeating: 0, count: 5)
        var tips = [UInt8](repeating: 0, count: 5)
        var xs = [Double](repeating: 0, count: 5)
        var ys = [Double](repeating: 0, count: 5)
        var count = 0

        for item in lifted where count < 5 {
            ids[count] = item.id
            tips[count] = 0
            xs[count] = item.nx
            ys[count] = item.ny
            count += 1
        }
        for item in activeTouches where count < 5 {
            ids[count] = item.id
            tips[count] = 1
            xs[count] = item.nx
            ys[count] = item.ny
            count += 1
        }
        guard count > 0 else { return }
        ids.withUnsafeBufferPointer { idBuf in
            tips.withUnsafeBufferPointer { tipBuf in
                xs.withUnsafeBufferPointer { xBuf in
                    ys.withUnsafeBufferPointer { yBuf in
                        WinIOSBridge.shared.sendTouchContactIDs(
                            idBuf.baseAddress!,
                            tips: tipBuf.baseAddress!,
                            xs: xBuf.baseAddress!,
                            ys: yBuf.baseAddress!,
                            count: count
                        )
                    }
                }
            }
        }
    }

    private func cancelAllActiveTouches() {
        if let fb = fallbackMouseTouch {
            let (nx, ny) = normalizedPoint(for: fb.location(in: self))
            PointerController.shared.moveAbsolute(x: nx, y: ny, extraButtons: 0)
            fallbackMouseTouch = nil
        }
        guard !activeTouches.isEmpty else { return }
        let lifted = activeTouches
        activeTouches.removeAll()
        emitTouchFrame(lifted: lifted)
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard inputMode == .touchscreen else {
            super.touchesBegan(touches, with: event)
            return
        }
        if rightClickArmed, activeTouches.isEmpty, let first = touches.first {
            rightClickArmed = false
            onRightClickConsumed?()
            tapHaptic.impactOccurred(intensity: 0.6)
            let (nx, ny) = normalizedPoint(for: first.location(in: self))
            PointerController.shared.directTapAt(x: nx, y: ny, buttonMask: 2)
            return
        }
        if !WinIOSBridge.shared.usbTouchReady {
            // Early boot / UEFI fallback before Windows loads hidusb.sys for Port 3
            if fallbackMouseTouch == nil, let first = touches.first {
                fallbackMouseTouch = first
                let (nx, ny) = normalizedPoint(for: first.location(in: self))
                PointerController.shared.moveAbsolute(x: nx, y: ny, extraButtons: 1)
            }
            return
        }
        for touch in touches {
            if activeTouches.contains(where: { $0.touch === touch }) { continue }
            guard activeTouches.count < 5 else { break }
            let (nx, ny) = normalizedPoint(for: touch.location(in: self))
            activeTouches.append(ActiveTouch(touch: touch, id: allocateContactID(), nx: nx, ny: ny))
        }
        emitTouchFrame(lifted: [])
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard inputMode == .touchscreen else {
            super.touchesMoved(touches, with: event)
            return
        }
        if let fb = fallbackMouseTouch, touches.contains(fb) {
            let (nx, ny) = normalizedPoint(for: fb.location(in: self))
            PointerController.shared.moveAbsolute(x: nx, y: ny, extraButtons: 1)
            return
        }
        var changed = false
        for touch in touches {
            if let idx = activeTouches.firstIndex(where: { $0.touch === touch }) {
                let (nx, ny) = normalizedPoint(for: touch.location(in: self))
                activeTouches[idx].nx = nx
                activeTouches[idx].ny = ny
                changed = true
            }
        }
        if changed {
            emitTouchFrame(lifted: [])
        }
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard inputMode == .touchscreen else {
            super.touchesEnded(touches, with: event)
            return
        }
        if let fb = fallbackMouseTouch, touches.contains(fb) {
            let (nx, ny) = normalizedPoint(for: fb.location(in: self))
            PointerController.shared.moveAbsolute(x: nx, y: ny, extraButtons: 0)
            fallbackMouseTouch = nil
            return
        }
        var lifted: [ActiveTouch] = []
        for touch in touches {
            if let idx = activeTouches.firstIndex(where: { $0.touch === touch }) {
                var item = activeTouches.remove(at: idx)
                let (nx, ny) = normalizedPoint(for: touch.location(in: self))
                item.nx = nx
                item.ny = ny
                lifted.append(item)
            }
        }
        if !lifted.isEmpty {
            emitTouchFrame(lifted: lifted)
        }
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard inputMode == .touchscreen else {
            super.touchesCancelled(touches, with: event)
            return
        }
        touchesEnded(touches, with: event)
    }

    // MARK: - Trackpad & Direct Mouse Gesture Handlers (Port 2)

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
        if inputMode == .trackpad {
            PointerController.shared.clickAtCurrent(buttonMask: mask)
        } else {
            let (nx, ny) = normalizedPoint(for: gr.location(in: self))
            PointerController.shared.directTapAt(x: nx, y: ny, buttonMask: mask)
        }
    }

    @objc private func handleTwoFingerTap(_ gr: UITapGestureRecognizer) {
        guard gr.state == .ended else { return }
        UIImpactFeedbackGenerator(style: .medium).impactOccurred(intensity: 0.6)
        PointerController.shared.clickAtCurrent(buttonMask: 2)
    }

    @objc private func handleThreeFingerTap(_ gr: UITapGestureRecognizer) {
        guard gr.state == .ended else { return }
        UIImpactFeedbackGenerator(style: .soft).impactOccurred()
        onThreeFingerTap?()
    }

    @objc private func handleLongPress(_ gr: UILongPressGestureRecognizer) {
        guard gr.state == .began else { return }
        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
        if inputMode == .trackpad {
            PointerController.shared.clickAtCurrent(buttonMask: 2)
        } else {
            let (nx, ny) = normalizedPoint(for: gr.location(in: self))
            PointerController.shared.directTapAt(x: nx, y: ny, buttonMask: 2)
        }
    }

    @objc private func handleOneFingerPan(_ gr: UIPanGestureRecognizer) {
        let loc = gr.location(in: self)
        switch gr.state {
        case .began:
            panLastPoint = loc
            if inputMode != .trackpad {
                let (nx, ny) = normalizedPoint(for: loc)
                activeDragButtons = rightClickArmed ? 2 : 1
                if rightClickArmed {
                    rightClickArmed = false
                    onRightClickConsumed?()
                }
                PointerController.shared.moveAbsolute(x: nx, y: ny, extraButtons: activeDragButtons)
            }
        case .changed:
            if inputMode == .trackpad {
                let dx = loc.x - panLastPoint.x
                let dy = loc.y - panLastPoint.y
                panLastPoint = loc
                let rot = ((rotationQuarters % 4) + 4) % 4
                let (rdx, rdy): (CGFloat, CGFloat)
                switch rot {
                case 1:  (rdx, rdy) = (dy, -dx)
                case 2:  (rdx, rdy) = (-dx, -dy)
                case 3:  (rdx, rdy) = (-dy, dx)
                default: (rdx, rdy) = (dx, dy)
                }
                PointerController.shared.moveRelative(
                    dxPoints: rdx,
                    dyPoints: rdy,
                    padWidth: bounds.width,
                    padHeight: bounds.height,
                    extraButtons: activeDragButtons
                )
            } else {
                let (nx, ny) = normalizedPoint(for: loc)
                PointerController.shared.moveAbsolute(x: nx, y: ny, extraButtons: activeDragButtons)
            }
        case .ended, .cancelled, .failed:
            if activeDragButtons != 0 {
                activeDragButtons = 0
                PointerController.shared.moveAbsolute(
                    x: PointerController.shared.cursorX,
                    y: PointerController.shared.cursorY,
                    extraButtons: 0
                )
            }
        default:
            break
        }
    }

    @objc private func handleTwoFingerScroll(_ gr: UIPanGestureRecognizer) {
        let trans = gr.translation(in: self)
        if gr.state == .began {
            scrollAccum = 0
        } else if gr.state == .changed {
            let delta = trans.y - scrollAccum
            if abs(delta) >= 12 {
                let steps = Int(delta / 12)
                scrollAccum += CGFloat(steps) * 12
                let clamped = Int8(clamping: max(-8, min(8, steps)))
                PointerController.shared.scroll(steps: clamped)
            }
        }
    }

    @objc private func handleHover(_ gr: UIHoverGestureRecognizer) {
        let (nx, ny) = normalizedPoint(for: gr.location(in: self))
        PointerController.shared.moveAbsolute(x: nx, y: ny, extraButtons: activeDragButtons)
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
        var handled = false
        for press in presses {
            if let key = press.key {
                let code = key.keyCode.rawValue
                if code >= 0x04 && code <= 0xe7 {
                    WinIOSBridge.shared.sendKeyHid(UInt8(code), down: true)
                    handled = true
                }
            }
        }
        if !handled { super.pressesBegan(presses, with: event) }
    }

    override func pressesEnded(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        var handled = false
        for press in presses {
            if let key = press.key {
                let code = key.keyCode.rawValue
                if code >= 0x04 && code <= 0xe7 {
                    WinIOSBridge.shared.sendKeyHid(UInt8(code), down: false)
                    handled = true
                }
            }
        }
        if !handled { super.pressesEnded(presses, with: event) }
    }

    override func pressesCancelled(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        pressesEnded(presses, with: event)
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
            case 97...122: return (UInt8(0x04 + Int(ascii - 97)), false)
            case 65...90:  return (UInt8(0x04 + Int(ascii - 65)), true)
            case 49...57:  return (UInt8(0x1e + Int(ascii - 49)), false)
            case 48:       return (0x27, false)
            case 10, 13:   return (0x28, false)
            case 9:        return (0x2b, false)
            case 32:       return (0x2c, false)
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
    @Binding var inputMode: TouchInputMode
    @Binding var rightClickArmed: Bool
    @Binding var keyboardVisible: Bool
    var rotationQuarters: Int
    var aspectFill: Bool
    var onThreeFingerTap: () -> Void

    func makeUIView(context: Context) -> MetalCanvasUIView {
        let view = MetalCanvasUIView(frame: .zero)
        view.inputMode = inputMode
        view.rotationQuarters = rotationQuarters
        view.aspectFill = aspectFill
        view.onThreeFingerTap = onThreeFingerTap
        view.onRightClickConsumed = {
            DispatchQueue.main.async { self.rightClickArmed = false }
        }
        return view
    }

    func updateUIView(_ uiView: MetalCanvasUIView, context: Context) {
        uiView.inputMode = inputMode
        uiView.rightClickArmed = rightClickArmed
        uiView.rotationQuarters = rotationQuarters
        uiView.aspectFill = aspectFill
        uiView.onThreeFingerTap = onThreeFingerTap
        if keyboardVisible && !uiView.isFirstResponder {
            DispatchQueue.main.async { _ = uiView.becomeFirstResponder() }
        } else if !keyboardVisible && uiView.isFirstResponder {
            DispatchQueue.main.async { _ = uiView.resignFirstResponder() }
        }
    }
}
