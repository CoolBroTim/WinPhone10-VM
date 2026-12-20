// SPDX-License-Identifier: GPL-2.0-or-later
import Combine
import Foundation
import SafariServices
import SwiftUI
import UIKit

struct IdentifiableURL: Identifiable {
    let id = UUID()
    let url: URL
}

struct SafariSheet: UIViewControllerRepresentable {
    let url: URL
    func makeUIViewController(context: Context) -> SFSafariViewController {
        let vc = SFSafariViewController(url: url)
        vc.preferredBarTintColor = UIColor(red: 0.0, green: 0.0, blue: 0.0, alpha: 1.0)
        vc.preferredControlTintColor = UIColor(red: 0.0, green: 0.47, blue: 0.84, alpha: 1.0)
        vc.dismissButtonStyle = .done
        return vc
    }
    func updateUIViewController(_ uiViewController: SFSafariViewController, context: Context) {}
}

enum TouchInputMode: Int, CaseIterable {
    case touchscreen = 0
    case trackpad = 1
    case mouse = 2

    var title: String {
        switch self {
        case .touchscreen: return "Touchscreen"
        case .trackpad: return "Trackpad"
        case .mouse: return "Direct Mouse"
        }
    }

    var icon: String {
        switch self {
        case .touchscreen: return "hand.draw.fill"
        case .trackpad: return "rectangle.and.hand.point.up.left"
        case .mouse: return "cursorarrow.click"
        }
    }

    var next: TouchInputMode {
        TouchInputMode(rawValue: (rawValue + 1) % Self.allCases.count) ?? .touchscreen
    }
}

enum ImportSlot: String, Identifiable {
    case code
    case vars
    case disk
    var id: String { rawValue }
    var title: String {
        switch self {
        case .code: return "UEFI Firmware (code.fd)"
        case .vars: return "UEFI NVRAM (vars.fd)"
        case .disk: return "Windows 10 ARM64 Disk (.hvsparse / .img)"
        }
    }
}

@MainActor
final class VMViewModel: ObservableObject {
    @Published var isJITLive: Bool = false
    @Published var isDebuggerAttached: Bool = false
    @Published var isRunningInLiveContainer: Bool = false
    @Published var isVMRunning: Bool = false
    @Published var isUnpacking: Bool = false
    @Published var unpackProgress: Double = 0
    @Published var jitStatusText: String = "Checking JIT..."
    @Published var vmStatusText: String = "Initializing..."
    @Published var fbWidth: UInt32 = 0
    @Published var fbHeight: UInt32 = 0
    @Published var presentedFrames: UInt64 = 0
    @Published var availableMemoryMB: UInt64 = 0
    @Published var physicalMemoryMB: UInt64 = 0
    @Published var recommendedRamMB: UInt64 = 2560

    @Published var hasCodeFD: Bool = false
    @Published var hasVarsFD: Bool = false
    @Published var hasDiskImage: Bool = false
    @Published var detectedDiskFilename: String = "None"
    @Published var machineDirectoryPath: String = ""

    @Published var preferredRamMB: UInt64 = 2560
    @Published var preferredCPUs: Int = 4
    @Published var rotationQuarters: Int = 0
    @Published var aspectFillMode: Bool = false

    @Published var usbKeyboardReady: Bool = false
    @Published var usbTabletReady: Bool = false
    @Published var usbTouchReady: Bool = false
    @Published var usbEventsDelivered: UInt64 = 0

    @Published var navBarVisible: Bool = true
    @Published var showQuickDrawer: Bool = false
    @Published var inputMode: TouchInputMode = .touchscreen
    @Published var rightClickArmed: Bool = false
    @Published var systemKeyboardVisible: Bool = false
    @Published var activeSafariURL: IdentifiableURL? = nil
    @Published var useSafariForOAuth: Bool = WinIOSBridge.shared.useSafariForGuestLinks
    @Published var toastMessage: String? = nil

    private var didAutoLaunchAttempt = false
    private var oauthPollTimer: Timer? = nil

    init() {
        let bridge = WinIOSBridge.shared
        bridge.installTrapGuard()
        bridge.onStateChanged = { [weak self] in
            Task { @MainActor in
                self?.syncFromBridge()
            }
        }
        syncFromBridge()
        startOAuthPoller()
        Task { @MainActor [weak self] in
            self?.onAppBecameActive()
        }
    }

    private func startOAuthPoller() {
        oauthPollTimer?.invalidate()
        oauthPollTimer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                let b = WinIOSBridge.shared
                if b.takeGuestOAuthDone() {
                    if self.activeSafariURL != nil {
                        UINotificationFeedbackGenerator().notificationOccurred(.success)
                        self.activeSafariURL = nil
                    }
                }
                if let urlStr = b.takeGuestOpenURL(), let u = URL(string: urlStr) {
                    UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                    self.activeSafariURL = IdentifiableURL(url: u)
                }
            }
        }
    }

    func showToast(_ msg: String) {
        toastMessage = msg
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.6) { [weak self] in
            if self?.toastMessage == msg {
                self?.toastMessage = nil
            }
        }
    }

    func syncFromBridge() {
        let b = WinIOSBridge.shared
        isJITLive = b.isJITLive
        isDebuggerAttached = b.isDebuggerAttached
        isRunningInLiveContainer = b.isRunningInLiveContainer
        isVMRunning = b.isVMRunning
        isUnpacking = b.isUnpacking
        unpackProgress = b.unpackProgress
        jitStatusText = b.jitStatusText
        vmStatusText = b.vmStatusText
        fbWidth = b.framebufferWidth
        fbHeight = b.framebufferHeight
        presentedFrames = b.presentedFrames
        availableMemoryMB = b.availableMemoryMB
        physicalMemoryMB = b.physicalMemoryMB
        recommendedRamMB = b.recommendedRamMB
        hasCodeFD = b.hasCodeFD
        hasVarsFD = b.hasVarsFD
        hasDiskImage = b.hasDiskImage
        detectedDiskFilename = b.detectedDiskFilename
        machineDirectoryPath = b.machineDirectoryPath
        preferredRamMB = b.preferredRamMB
        preferredCPUs = Int(b.preferredCPUs)
        rotationQuarters = Int(b.displayRotationQuarters)
        aspectFillMode = b.aspectFillMode
        usbKeyboardReady = b.usbKeyboardReady
        usbTabletReady = b.usbTabletReady
        usbTouchReady = b.usbTouchReady
        usbEventsDelivered = b.usbEventsDelivered
    }

    func cycleInputMode() {
        inputMode = inputMode.next
        switch inputMode {
        case .touchscreen:
            showToast("Input: Native 5-Finger Touchscreen (scroll, pinch & edge swipes)")
        case .trackpad:
            showToast("Input: Trackpad Cursor (1-finger move, 2-finger scroll)")
        case .mouse:
            showToast("Input: Direct Mouse (tap to click, drag to select)")
        }
    }

    func setRamMB(_ mb: UInt64) {
        WinIOSBridge.shared.preferredRamMB = mb
        syncFromBridge()
    }

    func setCPUs(_ n: Int) {
        WinIOSBridge.shared.preferredCPUs = Int32(n)
        syncFromBridge()
    }

    func setRotationQuarters(_ q: Int) {
        WinIOSBridge.shared.displayRotationQuarters = Int32(((q % 4) + 4) % 4)
        syncFromBridge()
    }

    func cycleRotation() {
        setRotationQuarters((rotationQuarters + 1) % 4)
        showToast("Display rotation: \(rotationQuarters * 90)°")
    }

    func toggleAspectFill() {
        WinIOSBridge.shared.aspectFillMode.toggle()
        syncFromBridge()
        showToast(aspectFillMode ? "Display: Edge-to-Edge Fill" : "Display: Aspect Fit")
    }

    func toggleOAuthBrowserMode() {
        useSafariForOAuth.toggle()
        WinIOSBridge.shared.useSafariForGuestLinks = useSafariForOAuth
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
    }

    func importFiles(urls: [URL], slot: ImportSlot) {
        var imported = 0
        var lastErr: Error? = nil
        for url in urls {
            do {
                try WinIOSBridge.shared.importFile(at: url, forSlot: slot.rawValue)
                imported += 1
            } catch {
                lastErr = error
            }
        }
        syncFromBridge()
        if imported > 0 && lastErr == nil {
            UINotificationFeedbackGenerator().notificationOccurred(.success)
            showToast("Imported \(imported) file\(imported == 1 ? "" : "s") for \(slot.title)")
        } else if imported > 0 {
            showToast("Imported \(imported)/\(urls.count): \(lastErr?.localizedDescription ?? "")")
        } else {
            UINotificationFeedbackGenerator().notificationOccurred(.error)
            showToast("Import failed: \(lastErr?.localizedDescription ?? "Unknown error")")
        }
    }

    func onAppBecameActive() {
        let b = WinIOSBridge.shared
        if !b.isJITLive && b.isDebuggerAttached {
            _ = b.tryAcquireJIT(true)
        }
        syncFromBridge()
        if b.isJITLive && !b.isVMRunning && !b.isUnpacking && b.hasProvisionedMachine() && !didAutoLaunchAttempt {
            didAutoLaunchAttempt = true
            b.prepareAndStart(with: nil)
            syncFromBridge()
        }
    }

    func startOrRetry() {
        didAutoLaunchAttempt = true
        WinIOSBridge.shared.prepareAndStart(with: nil)
        syncFromBridge()
    }

    func copyJITScriptToClipboard() {
        if let scriptPath = Bundle.main.path(forResource: "henge-jit", ofType: "js"),
           let script = try? String(contentsOfFile: scriptPath, encoding: .utf8) {
            UIPasteboard.general.string = script
            UINotificationFeedbackGenerator().notificationOccurred(.success)
            showToast("Copied henge-jit.js to clipboard (paste in StikDebug / BariStore)")
        } else {
            showToast("henge-jit.js resource not found")
        }
    }

    func requestStikDebugJIT() {
        let bundleID = Bundle.main.bundleIdentifier ?? "com.winphone.winphone10vm"
        var urlStr = "stikjit://enable-jit?bundle-id=\(bundleID)&pid=\(getpid())"
        if let scriptPath = Bundle.main.path(forResource: "henge-jit", ofType: "js"),
           let script = try? String(contentsOfFile: scriptPath, encoding: .utf8),
           let data = script.data(using: .utf8) {
            let b64 = data.base64EncodedString()
                .replacingOccurrences(of: "+", with: "-")
                .replacingOccurrences(of: "/", with: "_")
                .trimmingCharacters(in: CharacterSet(charactersIn: "="))
            if let encoded = b64.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) {
                urlStr += "&script-data=\(encoded)"
            }
        }
        if let url = URL(string: urlStr) {
            UIApplication.shared.open(url, options: [:]) { [weak self] opened in
                if !opened {
                    Task { @MainActor in
                        self?.showToast("Open StikDebug or launch with JIT from BariStore / LiveContainer")
                    }
                }
            }
        }
    }
}
