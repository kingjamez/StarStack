import SwiftUI

struct ContentView: View {
    @ObservedObject var vm: StarStackViewModel
    @State private var activeTab: DrawerTab = .capture
    @State private var drawerExpanded: Bool = true
    @State private var zoomScale: CGFloat = 1.0
    @State private var lastZoomScale: CGFloat = 1.0
    @State private var panOffset: CGSize = .zero
    @State private var lastPanOffset: CGSize = .zero
    @State private var showResetConfirm: Bool = false

    private var bg: Color { .black }
    private var panel: Color { vm.redNightChrome ? Color(red: 0.10, green: 0.02, blue: 0.02) : Color(white: 0.10) }
    private var border: Color { vm.redNightChrome ? Color(red: 0.45, green: 0.08, blue: 0.08) : Color(white: 0.25) }
    private var fg: Color { vm.redNightChrome ? Color(red: 1.0, green: 0.34, blue: 0.28) : .white }
    private var fgDim: Color { vm.redNightChrome ? Color(red: 0.72, green: 0.22, blue: 0.18) : Color(white: 0.68) }
    private var accent: Color { vm.redNightChrome ? Color(red: 1.0, green: 0.22, blue: 0.16) : Color.cyan }
    private var good: Color { vm.redNightChrome ? Color(red: 1.0, green: 0.56, blue: 0.20) : Color.green }

    private var isShowingStack: Bool {
        vm.stackedImage != nil && !vm.showRawLivePreview
    }

    var body: some View {
        ZStack {
            bg.ignoresSafeArea()

            VStack(spacing: 0) {
                topStatusBar
                liveViewport
                bottomDrawer
            }

            if let toast = vm.toastMessage {
                VStack {
                    Spacer()
                    Text(toast)
                        .font(.caption.bold())
                        .foregroundColor(.white)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 8)
                        .background(Color.black.opacity(0.86))
                        .overlay(Capsule().stroke(accent, lineWidth: 1))
                        .clipShape(Capsule())
                        .padding(.bottom, drawerExpanded ? 290 : 95)
                }
                .allowsHitTesting(false)
                .transition(.opacity)
            }
        }
        .foregroundColor(fg)
        .tint(accent)
        .confirmationDialog("Clear current stacked image?", isPresented: $showResetConfirm, titleVisibility: .visible) {
            Button("Clear Stack", role: .destructive) { vm.resetStack() }
            Button("Cancel", role: .cancel) {}
        }
    }

    // MARK: - Top Telemetry Header
    private var topStatusBar: some View {
        HStack(spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Circle()
                        .fill(statusDotColor)
                        .frame(width: 8, height: 8)
                    Text(statusHeadline)
                        .font(.caption.monospaced().bold())
                        .foregroundColor(statusDotColor)
                }
                Text(telemetrySubtitle)
                    .font(.system(size: 11, weight: .medium, design: .monospaced))
                    .foregroundColor(fgDim)
                    .lineLimit(1)
                    .minimumScaleFactor(0.75)
            }

            Spacer(minLength: 4)

            if vm.stackedImage != nil {
                Button {
                    vm.showRawLivePreview.toggle()
                } label: {
                    Text(vm.showRawLivePreview ? "LIVE" : "STACK")
                        .font(.caption2.monospaced().bold())
                        .padding(.horizontal, 8)
                        .padding(.vertical, 5)
                        .background(panel)
                        .overlay(Capsule().stroke(vm.showRawLivePreview ? accent : good, lineWidth: 1))
                        .clipShape(Capsule())
                        .foregroundColor(vm.showRawLivePreview ? accent : good)
                }
                .buttonStyle(.plain)
            }

            Button {
                vm.redNightChrome.toggle()
            } label: {
                Image(systemName: vm.redNightChrome ? "moon.fill" : "sun.max.fill")
                    .font(.caption.bold())
                    .padding(7)
                    .background(panel)
                    .overlay(Circle().stroke(border, lineWidth: 1))
                    .clipShape(Circle())
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(Color.black.opacity(0.92))
    }

    private var statusDotColor: Color {
        switch vm.runState {
        case .stacking: return good
        case .capturingDark, .capturingFlat: return accent
        case .framing: return vm.telemetry.accepted_frames > 0 ? fg : fgDim
        }
    }

    private var statusHeadline: String {
        switch vm.runState {
        case .stacking:
            return String(
                format: "STACKING · %df · %@",
                vm.telemetry.accepted_frames,
                formatDuration(vm.telemetry.total_exposure_s)
            )
        case .capturingDark(let c, let t):
            return "CAPTURING DARK \(c)/\(t) (COVER LENS)"
        case .capturingFlat(let c, let t):
            return "CAPTURING FLAT \(c)/\(t) (EVEN LIGHT)"
        case .framing:
            if vm.telemetry.accepted_frames > 0 {
                return String(
                    format: "PAUSED · %df · %@",
                    vm.telemetry.accepted_frames,
                    formatDuration(vm.telemetry.total_exposure_s)
                )
            }
            return "FRAMING · FOCUS ASSIST"
        }
    }

    private var telemetrySubtitle: String {
        if vm.telemetry.accepted_frames > 0 {
            let fwhmStr = vm.telemetry.last_fwhm_px.map { String(format: "FWHM %.1fpx", $0) } ?? "FWHM --"
            return String(
                format: "%d rej · %@ · Δ%.1fpx %.1f° · SNR ×%.1f",
                vm.telemetry.rejected_frames,
                fwhmStr,
                vm.telemetry.last_shift_px,
                vm.telemetry.last_rotation_deg,
                vm.telemetry.snr_gain
            )
        } else {
            let fwhmStr = vm.liveFocusFwhm.map { String(format: "FWHM %.1fpx", $0) } ?? "FWHM --"
            return String(
                format: "Stars: %d · %@ · Gyro %.2f°/s",
                vm.liveFocusStars,
                fwhmStr,
                vm.liveGyroRms
            )
        }
    }

    private func formatDuration(_ s: Double) -> String {
        if s >= 60.0 {
            let m = Int(s) / 60
            let rem = Int(s) % 60
            return String(format: "%dm %02ds", m, rem)
        }
        return String(format: "%.1fs", s)
    }

    // MARK: - Full-Color Pinch-to-Zoom Live Stack Viewport
    private var liveViewport: some View {
        GeometryReader { geo in
            ZStack {
                Color.black

                // Persistent camera preview layer (never destroyed/recreated -> zero MainActor deadlock!)
                CameraPreviewView(session: vm.cameraManager.session)
                    .opacity(isShowingStack ? 0 : 1)

                if let img = vm.stackedImage, isShowingStack {
                    Image(uiImage: img)
                        .resizable()
                        .scaledToFit()
                }

                // Eyepiece centering reticle & vignette preview circle while framing
                if vm.showEyepieceReticle && (!isShowingStack || vm.processParams.vignette_radius < 0.99) {
                    let minSide = min(geo.size.width, geo.size.height)
                    let vigDiam = minSide * CGFloat(vm.processParams.vignette_radius)
                    ZStack {
                        Circle()
                            .stroke(accent.opacity(0.45), style: StrokeStyle(lineWidth: 1, dash: [6, 5]))
                            .frame(width: vigDiam, height: vigDiam)
                        if !isShowingStack {
                            Path { p in
                                let cx = geo.size.width * 0.5
                                let cy = geo.size.height * 0.5
                                p.move(to: CGPoint(x: cx - 14, y: cy))
                                p.addLine(to: CGPoint(x: cx + 14, y: cy))
                                p.move(to: CGPoint(x: cx, y: cy - 14))
                                p.addLine(to: CGPoint(x: cx, y: cy + 14))
                            }
                            .stroke(accent.opacity(0.6), lineWidth: 1)
                        }
                    }
                    .allowsHitTesting(false)
                }
            }
            .frame(width: geo.size.width, height: geo.size.height)
            .scaleEffect(zoomScale)
            .offset(panOffset)
            .clipped()
            .contentShape(Rectangle())
            .gesture(
                SimultaneousGesture(
                    MagnificationGesture()
                        .onChanged { v in
                            zoomScale = max(1.0, min(8.0, lastZoomScale * v))
                        }
                        .onEnded { _ in
                            lastZoomScale = zoomScale
                            if zoomScale <= 1.02 {
                                withAnimation(.easeOut(duration: 0.2)) {
                                    zoomScale = 1.0
                                    lastZoomScale = 1.0
                                    panOffset = .zero
                                    lastPanOffset = .zero
                                }
                            }
                        },
                    DragGesture()
                        .onChanged { v in
                            guard zoomScale > 1.05 else { return }
                            panOffset = CGSize(
                                width: lastPanOffset.width + v.translation.width,
                                height: lastPanOffset.height + v.translation.height
                            )
                        }
                        .onEnded { _ in
                            lastPanOffset = panOffset
                        }
                )
            )
            .onTapGesture(count: 2) {
                withAnimation(.easeOut(duration: 0.2)) {
                    if zoomScale > 1.2 {
                        zoomScale = 1.0
                        lastZoomScale = 1.0
                        panOffset = .zero
                        lastPanOffset = .zero
                    } else {
                        zoomScale = 3.0
                        lastZoomScale = 3.0
                    }
                }
            }
            .overlay(alignment: .bottomLeading) {
                if !vm.telemetry.last_status.isEmpty {
                    Text(vm.telemetry.last_status)
                        .font(.system(size: 10, weight: .semibold, design: .monospaced))
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(Color.black.opacity(0.72))
                        .overlay(RoundedRectangle(cornerRadius: 6).stroke(border, lineWidth: 0.8))
                        .clipShape(RoundedRectangle(cornerRadius: 6))
                        .padding(8)
                        .allowsHitTesting(false)
                }
            }
            .overlay(alignment: .bottomTrailing) {
                if zoomScale > 1.05 {
                    Button {
                        withAnimation(.easeOut(duration: 0.2)) {
                            zoomScale = 1.0
                            lastZoomScale = 1.0
                            panOffset = .zero
                            lastPanOffset = .zero
                        }
                    } label: {
                        Text(String(format: "%.1f× · Reset", zoomScale))
                            .font(.caption2.monospaced().bold())
                            .padding(.horizontal, 8)
                            .padding(.vertical, 4)
                            .background(Color.black.opacity(0.78))
                            .overlay(Capsule().stroke(border, lineWidth: 1))
                            .clipShape(Capsule())
                    }
                    .buttonStyle(.plain)
                    .padding(8)
                }
            }
        }
    }

    // MARK: - Bottom Action & Processing Drawer
    private var bottomDrawer: some View {
        VStack(spacing: 0) {
            // Primary Action Row (always visible!)
            HStack(spacing: 10) {
                Button {
                    vm.toggleStacking()
                } label: {
                    HStack(spacing: 7) {
                        Image(systemName: vm.runState == .stacking ? "pause.fill" : "sparkles")
                            .font(.subheadline.bold())
                        Text(vm.runState == .stacking ? "PAUSE STACK" : "START STACK")
                            .font(.subheadline.bold())
                    }
                    .padding(.horizontal, 18)
                    .padding(.vertical, 11)
                    .background((vm.runState == .stacking ? good : accent).opacity(0.22))
                    .foregroundColor(vm.runState == .stacking ? good : fg)
                    .overlay(Capsule().stroke(vm.runState == .stacking ? good : accent, lineWidth: 1.8))
                    .clipShape(Capsule())
                }
                .buttonStyle(.plain)

                if vm.telemetry.accepted_frames > 0 {
                    Button {
                        vm.saveToPhotos()
                    } label: {
                        Label("Save", systemImage: "square.and.arrow.down")
                            .font(.caption.bold())
                            .padding(.horizontal, 11)
                            .padding(.vertical, 9)
                            .background(panel)
                            .overlay(Capsule().stroke(border, lineWidth: 1))
                            .clipShape(Capsule())
                    }
                    .buttonStyle(.plain)

                    Button {
                        showResetConfirm = true
                    } label: {
                        Image(systemName: "arrow.counterclockwise")
                            .font(.caption.bold())
                            .padding(9)
                            .background(panel)
                            .overlay(Circle().stroke(border, lineWidth: 1))
                            .clipShape(Circle())
                    }
                    .buttonStyle(.plain)
                }

                Spacer()

                Button {
                    withAnimation(.easeInOut(duration: 0.2)) {
                        drawerExpanded.toggle()
                    }
                } label: {
                    Image(systemName: drawerExpanded ? "chevron.down" : "slider.horizontal.3")
                        .font(.caption.bold())
                        .padding(9)
                        .background(panel)
                        .overlay(Circle().stroke(border, lineWidth: 1))
                        .clipShape(Circle())
                }
                .buttonStyle(.plain)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(Color.black.opacity(0.95))

            if drawerExpanded {
                // Tab Selector
                Picker("Controls", selection: $activeTab) {
                    ForEach(DrawerTab.allCases) { tab in
                        Text(tab.rawValue).tag(tab)
                    }
                }
                .pickerStyle(.segmented)
                .padding(.horizontal, 12)
                .padding(.bottom, 6)

                ScrollView {
                    VStack(spacing: 10) {
                        switch activeTab {
                        case .capture:
                            captureTabContent
                        case .stretch:
                            stretchTabContent
                        case .calibrate:
                            calibrateTabContent
                        }
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 6)
                }
                .frame(height: 210)
                .background(panel)
            }
        }
        .overlay(Rectangle().frame(height: 1).foregroundColor(border), alignment: .top)
    }

    // MARK: - Tab 1: Capture & Focus
    private var captureTabContent: some View {
        VStack(spacing: 10) {
            // Focus Assist Row (critical for digiscoping at the eyepiece!)
            VStack(spacing: 4) {
                HStack {
                    Toggle("Manual Focus", isOn: $vm.manualFocus)
                        .onChange(of: vm.manualFocus) { _, _ in vm.applyCameraControls() }
                        .font(.caption.bold())
                    Spacer()
                    if let f = vm.telemetry.last_fwhm_px ?? vm.liveFocusFwhm {
                        Text(String(format: "FWHM %.1f px", f))
                            .font(.caption.monospaced().bold())
                            .foregroundColor(f <= 3.5 ? good : accent)
                    }
                }
                if vm.manualFocus {
                    HStack {
                        Text(String(format: "Lens %.2f", vm.focusPosition))
                            .font(.caption2.monospaced())
                            .foregroundColor(fgDim)
                            .frame(width: 68, alignment: .leading)
                        Slider(value: $vm.focusPosition, in: 0.0...1.0, step: 0.01) { editing in
                            if !editing { vm.applyCameraControls() }
                        }
                        .onChange(of: vm.focusPosition) { _, _ in vm.applyCameraControls() }
                        Button("∞") {
                            vm.focusPosition = 1.0
                            vm.applyCameraControls()
                        }
                        .font(.caption.bold())
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(Color.black.opacity(0.6))
                        .overlay(Capsule().stroke(border, lineWidth: 1))
                        .clipShape(Capsule())
                        .buttonStyle(.plain)
                    }
                }
            }

            Divider().background(border)

            // Exposure & ISO
            Toggle("Auto Exposure", isOn: $vm.autoExposure)
                .font(.caption.bold())
                .onChange(of: vm.autoExposure) { _, _ in vm.applyCameraControls() }

            if !vm.autoExposure {
                sliderRow(
                    title: "Sub-Frame",
                    valueText: String(format: "%.2fs", vm.exposureSeconds),
                    value: $vm.exposureSeconds,
                    range: vm.minExposureSeconds...max(vm.minExposureSeconds + 0.01, vm.maxExposureSeconds),
                    onCommit: { vm.applyCameraControls() }
                )
                sliderRowFloat(
                    title: "ISO",
                    valueText: String(format: "%.0f", vm.isoValue),
                    value: $vm.isoValue,
                    range: vm.minISO...max(vm.minISO + 10, vm.maxISO),
                    onCommit: { vm.applyCameraControls() }
                )
            }

            sliderRowCG(
                title: "Eyepiece Zoom",
                valueText: String(format: "%.1f×", vm.videoZoomFactor),
                value: $vm.videoZoomFactor,
                range: 1.0...max(1.5, vm.maxZoomFactor),
                onCommit: { vm.applyCameraControls() }
            )

            Toggle("Lucky-Imaging Blur/Shake Rejection", isOn: $vm.stackConfig.lucky_imaging_enabled)
                .font(.caption.bold())

            Toggle("Lock Neutral White Balance (5200K)", isOn: $vm.lockWhiteBalance)
                .font(.caption.bold())
                .onChange(of: vm.lockWhiteBalance) { _, _ in vm.applyCameraControls() }
        }
    }

    // MARK: - Tab 2: Real-Time Astrophotography Stretch & Color
    private var stretchTabContent: some View {
        VStack(spacing: 10) {
            HStack(spacing: 8) {
                Button {
                    vm.autoStretch()
                } label: {
                    Label("Auto Stretch", systemImage: "wand.and.stars")
                        .font(.caption.bold())
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 7)
                        .background(accent.opacity(0.22))
                        .overlay(RoundedRectangle(cornerRadius: 8).stroke(accent, lineWidth: 1))
                        .clipShape(RoundedRectangle(cornerRadius: 8))
                }
                .buttonStyle(.plain)

                Button {
                    vm.resetProcessingParams()
                } label: {
                    Text("Reset")
                        .font(.caption.bold())
                        .padding(.horizontal, 14)
                        .padding(.vertical, 7)
                        .background(Color.black.opacity(0.5))
                        .overlay(RoundedRectangle(cornerRadius: 8).stroke(border, lineWidth: 1))
                        .clipShape(RoundedRectangle(cornerRadius: 8))
                }
                .buttonStyle(.plain)

                if vm.telemetry.accepted_frames > 0 {
                    Button {
                        vm.export16BitMasterPNG()
                    } label: {
                        Label("16-bit PNG", systemImage: "square.and.arrow.up")
                            .font(.caption.bold())
                            .padding(.horizontal, 10)
                            .padding(.vertical, 7)
                            .background(Color.black.opacity(0.5))
                            .overlay(RoundedRectangle(cornerRadius: 8).stroke(border, lineWidth: 1))
                            .clipShape(RoundedRectangle(cornerRadius: 8))
                    }
                    .buttonStyle(.plain)
                }
            }

            if let exportURL = vm.exportedFileURL {
                ShareLink(item: exportURL) {
                    Label("Share / AirDrop 16-bit Master PNG", systemImage: "paperplane.fill")
                        .font(.caption.bold())
                        .foregroundColor(good)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 6)
                        .background(Color.black.opacity(0.55))
                        .overlay(RoundedRectangle(cornerRadius: 8).stroke(good, lineWidth: 1))
                        .clipShape(RoundedRectangle(cornerRadius: 8))
                }
            }

            sliderRowFloat(
                title: "asinh Stretch",
                valueText: String(format: "%.0f%%", vm.processParams.asinh_stretch * 100),
                value: $vm.processParams.asinh_stretch,
                range: 0.0...1.0
            )
            sliderRowFloat(
                title: "Black Point",
                valueText: String(format: "%.3f", vm.processParams.black_point),
                value: $vm.processParams.black_point,
                range: -0.02...0.30
            )
            sliderRowFloat(
                title: "Midtones",
                valueText: String(format: "%.2f", vm.processParams.midtones),
                value: $vm.processParams.midtones,
                range: 0.10...0.85
            )
            sliderRowFloat(
                title: "Sky Gradient Sub",
                valueText: String(format: "%.0f%%", vm.processParams.gradient_removal * 100),
                value: $vm.processParams.gradient_removal,
                range: 0.0...1.0
            )
            sliderRowFloat(
                title: "Color Saturation",
                valueText: String(format: "%.2f×", vm.processParams.saturation),
                value: $vm.processParams.saturation,
                range: 0.0...2.2
            )
            sliderRowFloat(
                title: "Contrast",
                valueText: String(format: "%.2f×", vm.processParams.contrast),
                value: $vm.processParams.contrast,
                range: 0.6...1.7
            )
            sliderRowFloat(
                title: "Sky Denoise",
                valueText: String(format: "%.0f%%", vm.processParams.denoise * 100),
                value: $vm.processParams.denoise,
                range: 0.0...1.0
            )
            sliderRowFloat(
                title: "Sharpen",
                valueText: String(format: "%.0f%%", vm.processParams.sharpen * 100),
                value: $vm.processParams.sharpen,
                range: 0.0...1.0
            )

            Toggle("Auto Sky Color Neutralization", isOn: $vm.processParams.auto_color_balance)
                .font(.caption.bold())

            HStack(spacing: 8) {
                VStack(spacing: 2) {
                    Text(String(format: "R %.2f", vm.processParams.red_gain)).font(.caption2.monospaced())
                    Slider(value: $vm.processParams.red_gain, in: 0.6...1.5)
                }
                VStack(spacing: 2) {
                    Text(String(format: "G %.2f", vm.processParams.green_gain)).font(.caption2.monospaced())
                    Slider(value: $vm.processParams.green_gain, in: 0.6...1.5)
                }
                VStack(spacing: 2) {
                    Text(String(format: "B %.2f", vm.processParams.blue_gain)).font(.caption2.monospaced())
                    Slider(value: $vm.processParams.blue_gain, in: 0.6...1.5)
                }
            }
        }
    }

    // MARK: - Tab 3: Eyepiece Calibration & Optics
    private var calibrateTabContent: some View {
        VStack(spacing: 10) {
            if !vm.availableLenses.isEmpty {
                HStack {
                    Text("Camera Lens")
                        .font(.caption.bold())
                    Spacer()
                    Picker("Lens", selection: Binding(
                        get: { vm.selectedLens ?? vm.availableLenses[0] },
                        set: { vm.selectLens($0) }
                    )) {
                        ForEach(vm.availableLenses) { lens in
                            Text(lens.displayName).tag(lens)
                        }
                    }
                    .pickerStyle(.menu)
                }
            }

            sliderRowFloat(
                title: "Eyepiece Crop",
                valueText: vm.processParams.vignette_radius >= 0.99
                    ? "Full"
                    : String(format: "%.0f%%", vm.processParams.vignette_radius * 100),
                value: $vm.processParams.vignette_radius,
                range: 0.40...1.00
            )

            Toggle("Show Eyepiece Reticle", isOn: $vm.showEyepieceReticle)
                .font(.caption.bold())

            Toggle("Sigma-Clip Satellite / Hot Pixels (N ≥ 4)", isOn: $vm.stackConfig.sigma_clip_enabled)
                .font(.caption.bold())

            HStack {
                Text("Working Resolution")
                    .font(.caption.bold())
                Spacer()
                Picker("Res", selection: $vm.stackConfig.max_working_dim) {
                    Text("1280px (Fast)").tag(UInt32(1280))
                    Text("1920px (Detail)").tag(UInt32(1920))
                }
                .pickerStyle(.segmented)
                .frame(width: 200)
            }

            Divider().background(border)

            // Calibration Master Dark & Flat
            HStack(spacing: 8) {
                Button {
                    vm.startDarkCalibration(frames: 5)
                } label: {
                    VStack(spacing: 2) {
                        Text(vm.telemetry.has_master_dark ? "Dark ✓ (\(vm.telemetry.dark_frame_count)f)" : "Capture Dark (5f)")
                            .font(.caption.bold())
                        Text("Cover lens").font(.caption2).foregroundColor(fgDim)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 7)
                    .background(Color.black.opacity(0.55))
                    .overlay(RoundedRectangle(cornerRadius: 8).stroke(vm.telemetry.has_master_dark ? good : border, lineWidth: 1))
                    .clipShape(RoundedRectangle(cornerRadius: 8))
                }
                .buttonStyle(.plain)

                if vm.telemetry.has_master_dark {
                    Button { vm.clearDark() } label: {
                        Image(systemName: "xmark.circle").foregroundColor(fgDim)
                    }.buttonStyle(.plain)
                }

                Button {
                    vm.startFlatCalibration(frames: 5)
                } label: {
                    VStack(spacing: 2) {
                        Text(vm.telemetry.has_master_flat ? "Flat ✓ (\(vm.telemetry.flat_frame_count)f)" : "Capture Flat (5f)")
                            .font(.caption.bold())
                        Text("Even light / sky").font(.caption2).foregroundColor(fgDim)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 7)
                    .background(Color.black.opacity(0.55))
                    .overlay(RoundedRectangle(cornerRadius: 8).stroke(vm.telemetry.has_master_flat ? good : border, lineWidth: 1))
                    .clipShape(RoundedRectangle(cornerRadius: 8))
                }
                .buttonStyle(.plain)

                if vm.telemetry.has_master_flat {
                    Button { vm.clearFlat() } label: {
                        Image(systemName: "xmark.circle").foregroundColor(fgDim)
                    }.buttonStyle(.plain)
                }
            }
        }
    }

    // MARK: - Compact Slider Helpers
    private func sliderRow(
        title: String,
        valueText: String,
        value: Binding<Double>,
        range: ClosedRange<Double>,
        onCommit: (() -> Void)? = nil
    ) -> some View {
        HStack(spacing: 8) {
            Text(title)
                .font(.caption)
                .frame(width: 96, alignment: .leading)
            Slider(value: value, in: range) { editing in
                if !editing { onCommit?() }
            }
            Text(valueText)
                .font(.caption2.monospaced())
                .foregroundColor(fgDim)
                .frame(width: 48, alignment: .trailing)
        }
    }

    private func sliderRowFloat(
        title: String,
        valueText: String,
        value: Binding<Float>,
        range: ClosedRange<Float>,
        onCommit: (() -> Void)? = nil
    ) -> some View {
        HStack(spacing: 8) {
            Text(title)
                .font(.caption)
                .frame(width: 108, alignment: .leading)
            Slider(value: value, in: range) { editing in
                if !editing { onCommit?() }
            }
            Text(valueText)
                .font(.caption2.monospaced())
                .foregroundColor(fgDim)
                .frame(width: 46, alignment: .trailing)
        }
    }

    private func sliderRowCG(
        title: String,
        valueText: String,
        value: Binding<CGFloat>,
        range: ClosedRange<CGFloat>,
        onCommit: (() -> Void)? = nil
    ) -> some View {
        HStack(spacing: 8) {
            Text(title)
                .font(.caption)
                .frame(width: 96, alignment: .leading)
            Slider(value: value, in: range) { editing in
                if !editing { onCommit?() }
            }
            Text(valueText)
                .font(.caption2.monospaced())
                .foregroundColor(fgDim)
                .frame(width: 48, alignment: .trailing)
        }
    }
}
