// SPDX-License-Identifier: GPL-2.0-or-later
import SwiftUI
import UIKit
import UniformTypeIdentifiers

struct SessionView: View {
    @ObservedObject var vm: VMViewModel
    @State private var activeImportSlot: ImportSlot? = nil
    @State private var showFileImporter: Bool = false

    private let accent = Color(red: 0.0, green: 0.471, blue: 0.843) // Windows Phone Cobalt #0078D7
    private let uiHaptic = UIImpactFeedbackGenerator(style: .light)
    private let navHaptic = UIImpactFeedbackGenerator(style: .medium)

    var body: some View {
        GeometryReader { geo in
            ZStack {
                Color.black.ignoresSafeArea()

                // iOS 17+ safe system edge-gesture deferral host
                EdgeDeferringHostView()
                    .frame(width: 0, height: 0)
                    .allowsHitTesting(false)

                VStack(spacing: 0) {
                    // Edge-to-edge Windows 10 Mobile Metal Viewport
                    MetalDisplayView(
                        inputMode: $vm.inputMode,
                        rightClickArmed: $vm.rightClickArmed,
                        keyboardVisible: $vm.systemKeyboardVisible,
                        rotationQuarters: vm.rotationQuarters,
                        aspectFill: vm.aspectFillMode,
                        onThreeFingerTap: {
                            withAnimation(.easeOut(duration: 0.2)) {
                                vm.navBarVisible.toggle()
                            }
                        }
                    )
                    .frame(maxWidth: .infinity, maxHeight: .infinity)

                    if vm.isVMRunning && vm.navBarVisible {
                        windowsPhoneNavBar(bottomInset: geo.safeAreaInsets.bottom)
                    }
                }

                // Floating subtle restore pill when nav bar is hidden
                if vm.isVMRunning && !vm.navBarVisible {
                    VStack {
                        Spacer()
                        HStack {
                            Spacer()
                            Button {
                                uiHaptic.impactOccurred()
                                withAnimation(.easeOut(duration: 0.2)) {
                                    vm.navBarVisible = true
                                }
                            } label: {
                                WindowsLogoMark(size: 11, color: .white.opacity(0.85))
                                    .padding(10)
                                    .background(Color.black.opacity(0.75), in: Circle())
                                    .overlay(Circle().strokeBorder(Color.white.opacity(0.25), lineWidth: 0.7))
                            }
                            .buttonStyle(.plain)
                            .padding(.trailing, 14)
                            .padding(.bottom, max(geo.safeAreaInsets.bottom, 12))
                        }
                    }
                }

                // Setup & Boot Metro Hub when VM is not running
                if !vm.isVMRunning {
                    metroBootHub(geo: geo)
                        .transition(.opacity)
                }

                // Toast banner
                if let toast = vm.toastMessage {
                    VStack {
                        Text(toast)
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 16)
                            .padding(.vertical, 10)
                            .frame(maxWidth: .infinity)
                            .background(accent)
                            .padding(.top, max(geo.safeAreaInsets.top, 8))
                        Spacer()
                    }
                    .transition(.move(edge: .top).combined(with: .opacity))
                    .allowsHitTesting(false)
                }
            }
            .onChange(of: geo.size) { _, newSize in
                WinIOSBridge.shared.updateScreenSize(newSize, scale: UIScreen.main.scale)
            }
            .sheet(item: $vm.activeSafariURL) { item in
                SafariSheet(url: item.url)
                    .ignoresSafeArea()
                    .preferredColorScheme(.dark)
            }
            .sheet(isPresented: $vm.showQuickDrawer) {
                quickControlsDrawer
                    .presentationDetents([.medium, .large])
                    .presentationDragIndicator(.visible)
                    .preferredColorScheme(.dark)
            }
            .fileImporter(
                isPresented: $showFileImporter,
                allowedContentTypes: [.data, .item],
                allowsMultipleSelection: activeImportSlot == .disk
            ) { result in
                guard let slot = activeImportSlot else { return }
                switch result {
                case .success(let urls):
                    if !urls.isEmpty {
                        vm.importFiles(urls: urls, slot: slot)
                    }
                case .failure(let error):
                    vm.showToast("Picker error: \(error.localizedDescription)")
                }
            }
        }
        .ignoresSafeArea()
        .statusBarHidden(true)
        .persistentSystemOverlays(.hidden)
        .defersSystemGestures(on: .all)
    }

    // MARK: - Authentic Windows Phone Capacitive Navigation Bar

    private func windowsPhoneNavBar(bottomInset: CGFloat) -> some View {
        HStack(spacing: 0) {
            // Back (tap = UWP Win+Backspace, long-press = Task View Win+Tab)
            Button {
                navHaptic.impactOccurred(intensity: 0.7)
                WinIOSBridge.shared.sendBackKey()
            } label: {
                Image(systemName: "arrow.left")
                    .font(.system(size: 17, weight: .light))
                    .foregroundStyle(.white)
                    .frame(maxWidth: .infinity, minHeight: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .simultaneousGesture(
                LongPressGesture(minimumDuration: 0.45).onEnded { _ in
                    navHaptic.impactOccurred(intensity: 1.0)
                    WinIOSBridge.shared.sendTaskViewKey()
                }
            )

            // Start (Windows key -> Metro Live Tiles Start Screen)
            Button {
                navHaptic.impactOccurred(intensity: 0.75)
                WinIOSBridge.shared.sendWindowsKey()
            } label: {
                WindowsLogoMark(size: 17, color: .white)
                    .frame(maxWidth: .infinity, minHeight: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            // Search (tap = Win+S, long-press = Action Center Win+A)
            Button {
                navHaptic.impactOccurred(intensity: 0.7)
                WinIOSBridge.shared.sendSearchKey()
            } label: {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 16, weight: .light))
                    .foregroundStyle(.white)
                    .frame(maxWidth: .infinity, minHeight: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .simultaneousGesture(
                LongPressGesture(minimumDuration: 0.45).onEnded { _ in
                    navHaptic.impactOccurred(intensity: 1.0)
                    WinIOSBridge.shared.sendActionCenterKey()
                }
            )

            // Quick Drawer / Keyboard / Rotate / Controls
            Button {
                uiHaptic.impactOccurred()
                vm.showQuickDrawer = true
            } label: {
                Image(systemName: "ellipsis")
                    .font(.system(size: 16, weight: .medium))
                    .foregroundStyle(.white.opacity(0.75))
                    .frame(width: 54, height: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        }
        .padding(.bottom, max(bottomInset * 0.5, 4))
        .background(Color.black)
        .overlay(alignment: .top) {
            Rectangle().fill(Color.white.opacity(0.14)).frame(height: 0.5)
        }
    }

    // MARK: - Metro-Styled Boot & Setup Hub

    private func metroBootHub(geo: GeometryProxy) -> some View {
        ScrollView(showsIndicators: false) {
            VStack(alignment: .leading, spacing: 20) {
                // Metro Panorama Title
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 10) {
                        WindowsLogoMark(size: 20, color: accent)
                        Text("WINDOWS PHONE 10 VM")
                            .font(.system(size: 12, weight: .bold))
                            .tracking(2.0)
                            .foregroundStyle(accent)
                    }
                    Text("windows 10")
                        .font(.system(size: 46, weight: .ultraLight))
                        .foregroundStyle(.white)
                    Text("ARM64 Direct JIT · iPhone 12 Pro Max Edition")
                        .font(.system(size: 13, weight: .regular))
                        .foregroundStyle(.white.opacity(0.65))
                }
                .padding(.top, max(geo.safeAreaInsets.top + 16, 36))

                // Environment & JIT Status Strip
                VStack(alignment: .leading, spacing: 10) {
                    HStack(spacing: 8) {
                        statusBadge(
                            title: vm.isJITLive ? "JIT LIVE" : (vm.isDebuggerAttached ? "DEBUGGER ATTACHED" : "JIT NEEDED"),
                            color: vm.isJITLive ? Color.green : Color.orange
                        )
                        statusBadge(
                            title: vm.isRunningInLiveContainer ? "LIVECONTAINER" : "STANDALONE",
                            color: accent
                        )
                        statusBadge(
                            title: "\(vm.physicalMemoryMB > 0 ? vm.physicalMemoryMB : 6144) MB RAM",
                            color: Color.white.opacity(0.22)
                        )
                    }

                    Text(vm.jitStatusText)
                        .font(.system(size: 12, weight: .medium, design: .monospaced))
                        .foregroundStyle(.white.opacity(0.85))
                    Text(vm.vmStatusText)
                        .font(.system(size: 13, weight: .regular))
                        .foregroundStyle(.white.opacity(0.70))

                    if vm.isUnpacking {
                        ProgressView(value: vm.unpackProgress, total: 1.0)
                            .tint(accent)
                    }
                }
                .padding(14)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.white.opacity(0.06))
                .overlay(Rectangle().strokeBorder(Color.white.opacity(0.14), lineWidth: 1))

                // Primary Actions (JIT + Boot)
                if !vm.isUnpacking {
                    VStack(spacing: 10) {
                        Button {
                            navHaptic.impactOccurred()
                            vm.startOrRetry()
                        } label: {
                            HStack {
                                WindowsLogoMark(size: 16, color: .white)
                                Text(vm.isJITLive ? "BOOT WINDOWS 10 MOBILE" : "CHECK JIT & BOOT")
                                    .font(.system(size: 14, weight: .bold))
                                    .tracking(1.0)
                                Spacer()
                                Image(systemName: "arrow.right")
                            }
                            .foregroundStyle(.white)
                            .padding(.horizontal, 16)
                            .padding(.vertical, 15)
                            .background(accent)
                        }
                        .buttonStyle(.plain)

                        HStack(spacing: 10) {
                            Button {
                                uiHaptic.impactOccurred()
                                vm.requestStikDebugJIT()
                            } label: {
                                Label("Enable JIT (StikDebug)", systemImage: "bolt.fill")
                                    .font(.system(size: 12.5, weight: .semibold))
                                    .foregroundStyle(.white)
                                    .frame(maxWidth: .infinity)
                                    .padding(.vertical, 12)
                                    .background(Color.white.opacity(0.10))
                                    .overlay(Rectangle().strokeBorder(Color.white.opacity(0.22), lineWidth: 1))
                            }
                            .buttonStyle(.plain)

                            Button {
                                uiHaptic.impactOccurred()
                                vm.copyJITScriptToClipboard()
                            } label: {
                                Label("Copy JIT Script", systemImage: "doc.on.doc")
                                    .font(.system(size: 12.5, weight: .semibold))
                                    .foregroundStyle(.white)
                                    .frame(maxWidth: .infinity)
                                    .padding(.vertical, 12)
                                    .background(Color.white.opacity(0.10))
                                    .overlay(Rectangle().strokeBorder(Color.white.opacity(0.22), lineWidth: 1))
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }

                // Machine Files Import Section (100% LiveContainer Documents compatible)
                VStack(alignment: .leading, spacing: 10) {
                    Text("MACHINE FILES")
                        .font(.system(size: 11.5, weight: .bold))
                        .tracking(1.6)
                        .foregroundStyle(accent)

                    fileSlotRow(
                        title: "UEFI Firmware (code.fd)",
                        present: vm.hasCodeFD,
                        detail: vm.hasCodeFD ? "Ready" : "Required (64 MB ArmVirtQemu)",
                        slot: .code
                    )
                    fileSlotRow(
                        title: "UEFI NVRAM (vars.fd)",
                        present: vm.hasVarsFD,
                        detail: vm.hasVarsFD ? "Ready" : "Required (64 MB NVRAM)",
                        slot: .vars
                    )
                    fileSlotRow(
                        title: "Windows 10 ARM64 Disk",
                        present: vm.hasDiskImage,
                        detail: vm.hasDiskImage ? vm.detectedDiskFilename : "Select windows10m.hvspz.part1 + part2 (multi-select!)",
                        slot: .disk
                    )

                    Text("Folder: Documents/Machines/Win10Mobile (also accessible directly in iOS Files under LiveContainer)")
                        .font(.system(size: 11))
                        .foregroundStyle(.white.opacity(0.45))
                }

                // VM Hardware Tuning for iPhone 12 Pro Max (6 GB RAM)
                VStack(alignment: .leading, spacing: 12) {
                    Text("HARDWARE & DISPLAY")
                        .font(.system(size: 11.5, weight: .bold))
                        .tracking(1.6)
                        .foregroundStyle(accent)

                    // Guest RAM selector
                    VStack(alignment: .leading, spacing: 6) {
                        Text("Guest RAM (Recommended for 6 GB iPhone 12 Pro Max: 2.5 GB)")
                            .font(.system(size: 12))
                            .foregroundStyle(.white.opacity(0.75))
                        HStack(spacing: 8) {
                            ForEach([UInt64(2048), 2560, 3072, 3584], id: \.self) { mb in
                                metroChoiceTile(
                                    label: String(format: "%.1f GB", Double(mb) / 1024.0),
                                    selected: vm.preferredRamMB == mb
                                ) {
                                    vm.setRamMB(mb)
                                }
                            }
                        }
                    }

                    // vCPUs + Rotation
                    HStack(spacing: 12) {
                        VStack(alignment: .leading, spacing: 6) {
                            Text("vCPUs")
                                .font(.system(size: 12))
                                .foregroundStyle(.white.opacity(0.75))
                            HStack(spacing: 8) {
                                metroChoiceTile(label: "2", selected: vm.preferredCPUs == 2) { vm.setCPUs(2) }
                                metroChoiceTile(label: "4", selected: vm.preferredCPUs == 4) { vm.setCPUs(4) }
                            }
                        }
                        .frame(width: 110)

                        VStack(alignment: .leading, spacing: 6) {
                            Text("Portrait Rotation")
                                .font(.system(size: 12))
                                .foregroundStyle(.white.opacity(0.75))
                            HStack(spacing: 8) {
                                metroChoiceTile(label: "0°", selected: vm.rotationQuarters == 0) { vm.setRotationQuarters(0) }
                                metroChoiceTile(label: "90°", selected: vm.rotationQuarters == 1) { vm.setRotationQuarters(1) }
                                metroChoiceTile(label: "270°", selected: vm.rotationQuarters == 3) { vm.setRotationQuarters(3) }
                            }
                        }
                    }
                }
                .padding(.bottom, max(geo.safeAreaInsets.bottom + 24, 36))
            }
            .padding(.horizontal, 20)
        }
        .background(Color.black.ignoresSafeArea())
    }

    private func statusBadge(title: String, color: Color) -> some View {
        Text(title)
            .font(.system(size: 10, weight: .bold, design: .monospaced))
            .foregroundStyle(.white)
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(color)
    }

    private func fileSlotRow(title: String, present: Bool, detail: String, slot: ImportSlot) -> some View {
        HStack {
            Image(systemName: present ? "checkmark.square.fill" : "square")
                .font(.system(size: 18))
                .foregroundStyle(present ? Color.green : Color.white.opacity(0.4))
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.system(size: 13.5, weight: .semibold))
                    .foregroundStyle(.white)
                Text(detail)
                    .font(.system(size: 11.5))
                    .foregroundStyle(.white.opacity(0.55))
            }
            Spacer()
            Button {
                uiHaptic.impactOccurred()
                activeImportSlot = slot
                showFileImporter = true
            } label: {
                Text(present ? "Replace" : "Import")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 7)
                    .background(present ? Color.white.opacity(0.12) : accent)
            }
            .buttonStyle(.plain)
        }
        .padding(12)
        .background(Color.white.opacity(0.05))
        .overlay(Rectangle().strokeBorder(Color.white.opacity(0.12), lineWidth: 0.7))
    }

    private func metroChoiceTile(label: String, selected: Bool, action: @escaping () -> Void) -> some View {
        Button {
            uiHaptic.impactOccurred()
            action()
        } label: {
            Text(label)
                .font(.system(size: 12.5, weight: .semibold))
                .foregroundStyle(.white)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 10)
                .background(selected ? accent : Color.white.opacity(0.08))
                .overlay(Rectangle().strokeBorder(selected ? accent : Color.white.opacity(0.16), lineWidth: 1))
        }
        .buttonStyle(.plain)
    }

    // MARK: - In-Session Quick Controls Drawer

    private var quickControlsDrawer: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    Text("FB: \(vm.fbWidth)×\(vm.fbHeight) · \(vm.rotationQuarters * 90)° · \(vm.usbTouchReady ? "TOUCHSCREEN READY" : "TOUCH PENDING")")
                        .font(.system(size: 11, weight: .medium, design: .monospaced))
                        .foregroundStyle(vm.usbTouchReady ? Color.green.opacity(0.9) : Color.white.opacity(0.55))

                    LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible()), GridItem(.flexible())], spacing: 10) {
                        drawerTile(icon: "keyboard", title: "iOS Keyboard", active: vm.systemKeyboardVisible) {
                            vm.showQuickDrawer = false
                            vm.systemKeyboardVisible.toggle()
                        }
                        drawerTile(icon: vm.inputMode.icon,
                                   title: vm.inputMode.title,
                                   active: vm.inputMode == .touchscreen) {
                            vm.cycleInputMode()
                        }
                        drawerTile(icon: "computermouse", title: "Right-Click", active: vm.rightClickArmed) {
                            vm.rightClickArmed.toggle()
                            vm.showQuickDrawer = false
                        }
                        drawerTile(icon: "rotate.right", title: "Rotate \(vm.rotationQuarters * 90)°") {
                            vm.cycleRotation()
                        }
                        drawerTile(icon: vm.aspectFillMode ? "arrow.up.left.and.arrow.down.right" : "aspectratio",
                                   title: vm.aspectFillMode ? "Fill" : "Fit",
                                   active: vm.aspectFillMode) {
                            vm.toggleAspectFill()
                        }
                        drawerTile(icon: "gearshape", title: "Win Settings") {
                            vm.showQuickDrawer = false
                            WinIOSBridge.shared.sendSettingsKey()
                        }
                        drawerTile(icon: "bell.badge", title: "Action Center") {
                            vm.showQuickDrawer = false
                            WinIOSBridge.shared.sendActionCenterKey()
                        }
                        drawerTile(icon: "square.stack", title: "Task View") {
                            vm.showQuickDrawer = false
                            WinIOSBridge.shared.sendTaskViewKey()
                        }
                        drawerTile(icon: "waveform.path.ecg", title: "Task Mgr") {
                            vm.showQuickDrawer = false
                            WinIOSBridge.shared.sendKeyCombo(withModifiers: [NSNumber(value: 0xe0), NSNumber(value: 0xe1)], key: 0x29)
                        }
                        drawerTile(icon: "keyboard.badge.ellipsis", title: "Win Touch Kbd") {
                            vm.showQuickDrawer = false
                            WinIOSBridge.shared.sendTouchKeyboardKey()
                        }
                        drawerTile(icon: "escape", title: "Escape") {
                            vm.showQuickDrawer = false
                            WinIOSBridge.shared.sendEscape()
                        }
                        drawerTile(icon: "safari", title: vm.useSafariForOAuth ? "OAuth: Safari" : "OAuth: Edge",
                                   active: vm.useSafariForOAuth) {
                            vm.toggleOAuthBrowserMode()
                        }
                        drawerTile(icon: "eye.slash", title: "Hide Bar") {
                            vm.showQuickDrawer = false
                            vm.navBarVisible = false
                        }
                        drawerTile(icon: "externaldrive.badge.checkmark", title: "Flush Disk") {
                            WinIOSBridge.shared.flushDisks()
                            vm.showToast("Disk flushed to NVMe image")
                        }
                        drawerTile(icon: "power", title: "Power Btn", tint: .red.opacity(0.85)) {
                            WinIOSBridge.shared.pressPowerButton()
                            vm.showQuickDrawer = false
                        }
                    }

                    Button {
                        WinIOSBridge.shared.flushDisks()
                        WinIOSBridge.shared.stopVM()
                        vm.showQuickDrawer = false
                    } label: {
                        Text("STOP VIRTUAL MACHINE")
                            .font(.system(size: 13, weight: .bold))
                            .tracking(1.0)
                            .foregroundStyle(.white)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 13)
                            .background(Color.red.opacity(0.85))
                    }
                    .buttonStyle(.plain)
                }
                .padding(18)
            }
            .background(Color.black)
            .navigationTitle("Windows Phone 10 Controls")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done") { vm.showQuickDrawer = false }
                }
            }
        }
    }

    private func drawerTile(
        icon: String,
        title: String,
        active: Bool = false,
        tint: Color? = nil,
        action: @escaping () -> Void
    ) -> some View {
        Button {
            uiHaptic.impactOccurred()
            action()
        } label: {
            VStack(spacing: 8) {
                Image(systemName: icon)
                    .font(.system(size: 20, weight: .light))
                Text(title)
                    .font(.system(size: 11.5, weight: .medium))
                    .lineLimit(1)
            }
            .foregroundStyle(.white)
            .frame(maxWidth: .infinity)
            .frame(height: 76)
            .background(tint ?? (active ? accent : Color.white.opacity(0.09)))
            .overlay(Rectangle().strokeBorder(Color.white.opacity(0.14), lineWidth: 0.7))
        }
        .buttonStyle(.plain)
    }
}
