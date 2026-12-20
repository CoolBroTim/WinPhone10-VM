// SPDX-License-Identifier: GPL-2.0-or-later
import QuartzCore
import SwiftUI
import UIKit

// MARK: - Authentic 4-Pane Windows Phone Emblem

struct WindowsLogoMark: View {
    var size: CGFloat = 14
    var color: Color = .white

    var body: some View {
        let gap = max(1.2, size * 0.12)
        let tile = (size - gap) * 0.5
        VStack(spacing: gap) {
            HStack(spacing: gap) {
                Rectangle().fill(color).frame(width: tile, height: tile)
                Rectangle().fill(color).frame(width: tile, height: tile)
            }
            HStack(spacing: gap) {
                Rectangle().fill(color).frame(width: tile, height: tile)
                Rectangle().fill(color).frame(width: tile, height: tile)
            }
        }
        .frame(width: size, height: size)
    }
}

// MARK: - Shared Pointer Controller for USB HID Absolute Tablet

@MainActor
final class PointerController {
    static let shared = PointerController()

    var cursorX: Double = 0.5
    var cursorY: Double = 0.5
    private(set) var heldButtons: UInt8 = 0

    private var lastTapTime: CFTimeInterval = 0
    private var lastTapX: Double = 0.5
    private var lastTapY: Double = 0.5

    private init() {}

    func moveAbsolute(x: Double, y: Double, extraButtons: UInt8 = 0) {
        cursorX = min(1.0, max(0.0, x))
        cursorY = min(1.0, max(0.0, y))
        WinIOSBridge.shared.sendTabletNormalizedX(cursorX, y: cursorY, buttons: heldButtons | extraButtons, wheel: 0)
    }

    func moveRelative(dxPoints: CGFloat, dyPoints: CGFloat, padWidth: CGFloat, padHeight: CGFloat, extraButtons: UInt8 = 0) {
        let dist = hypot(Double(dxPoints), Double(dyPoints))
        let gain = min(2.35, 0.95 + dist * 0.055)
        let refW = Double(max(220.0, padWidth))
        let refH = Double(max(130.0, padHeight))
        let dx = (Double(dxPoints) / refW) * gain
        let dy = (Double(dyPoints) / refH) * gain
        cursorX = min(1.0, max(0.0, cursorX + dx))
        cursorY = min(1.0, max(0.0, cursorY + dy))
        WinIOSBridge.shared.sendTabletNormalizedX(cursorX, y: cursorY, buttons: heldButtons | extraButtons, wheel: 0)
    }

    func setHeldButton(_ mask: UInt8, down: Bool) {
        if down {
            heldButtons |= mask
        } else {
            heldButtons &= ~mask
        }
        WinIOSBridge.shared.sendTabletNormalizedX(cursorX, y: cursorY, buttons: heldButtons, wheel: 0)
    }

    func scroll(steps: Int8) {
        guard steps != 0 else { return }
        WinIOSBridge.shared.sendTabletNormalizedX(cursorX, y: cursorY, buttons: heldButtons, wheel: steps)
    }

    /// Direct-touch tap with rapid double-click coordinate snapping and hover-before-press sequencing.
    func directTapAt(x: Double, y: Double, buttonMask: UInt8) {
        let now = CACurrentMediaTime()
        let dist = hypot(x - lastTapX, y - lastTapY)
        if now - lastTapTime < 0.40 && dist < 0.045 {
            cursorX = lastTapX
            cursorY = lastTapY
        } else {
            cursorX = min(1.0, max(0.0, x))
            cursorY = min(1.0, max(0.0, y))
            lastTapX = cursorX
            lastTapY = cursorY
        }
        lastTapTime = now

        let tx = cursorX
        let ty = cursorY
        WinIOSBridge.shared.sendTabletNormalizedX(tx, y: ty, buttons: heldButtons, wheel: 0)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.014) { [weak self] in
            guard let self else { return }
            WinIOSBridge.shared.sendTabletNormalizedX(tx, y: ty, buttons: self.heldButtons | buttonMask, wheel: 0)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.055) { [weak self] in
                guard let self else { return }
                WinIOSBridge.shared.sendTabletNormalizedX(tx, y: ty, buttons: self.heldButtons, wheel: 0)
            }
        }
    }

    func clickAtCurrent(buttonMask: UInt8) {
        let tx = cursorX
        let ty = cursorY
        WinIOSBridge.shared.sendTabletNormalizedX(tx, y: ty, buttons: heldButtons | buttonMask, wheel: 0)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.048) { [weak self] in
            guard let self else { return }
            WinIOSBridge.shared.sendTabletNormalizedX(tx, y: ty, buttons: self.heldButtons, wheel: 0)
        }
    }
}

// MARK: - iOS System Edge Gesture Deferral Host (iOS 17+ Safe)

final class EdgeDeferringController: UIViewController {
    override var prefersStatusBarHidden: Bool { true }
    override var preferredScreenEdgesDeferringSystemGestures: UIRectEdge { .all }
    override var prefersHomeIndicatorAutoHidden: Bool { true }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .clear
        view.isUserInteractionEnabled = false
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        setNeedsUpdateOfScreenEdgesDeferringSystemGestures()
        setNeedsUpdateOfHomeIndicatorAutoHidden()
        parent?.setNeedsUpdateOfScreenEdgesDeferringSystemGestures()
        parent?.setNeedsUpdateOfHomeIndicatorAutoHidden()
    }
}

struct EdgeDeferringHostView: UIViewControllerRepresentable {
    func makeUIViewController(context: Context) -> EdgeDeferringController {
        EdgeDeferringController()
    }
    func updateUIViewController(_ uiViewController: EdgeDeferringController, context: Context) {}
}
