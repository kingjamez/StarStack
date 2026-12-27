import PhotosUI
import SwiftUI

struct ContentView: View {
    @ObservedObject var vm: StarStackViewModel
    @State private var dsoTab: DrawerTab = .capture
    @State private var planetaryTab: PlanetaryDrawerTab = .capture
    @State private var drawerExpanded: Bool = true
    @State private var zoomScale: CGFloat = 1.0
    @State private var lastZoomScale: CGFloat = 1.0
    @State private var panOffset: CGSize = .zero
    @State private var lastPanOffset: CGSize = .zero
    @State private var showResetConfirm: Bool = false
    @State private var selectedPhotoItems: [PhotosPickerItem] = []

    private var bg: Color { .black }
    private var panel: Color { vm.redNightChrome ? Color(red: 0.10, green: 0.02, blue: 0.02) : Color(white: 0.10) }
    private var border: Color { vm.redNightChrome ? Color(red: 0.45, green: 0.08, blue: 0.08) : Color(white: 0.25) }
    private var fg: Color { vm.redNightChrome ? Color(red: 1.0, green: 0.34, blue: 0.28) : .white }
    private var fgDim: Color { vm.redNightChrome ? Color(red: 0.72, green: 0.22, blue: 0.18) : Color(white: 0.68) }
    private var accent: Color { vm.redNightChrome ? Color(red: 1.0, green: 0.22, blue: 0.16) : Color.cyan }
    private var good: Color { vm.redNightChrome ? Color(red: 1.0, green: 0.56, blue: 0.20) : Color.green }

    private var activeStackedImage: UIImage? {
        vm.imagingMode == .planetary ? vm.planetaryImage : vm.stackedImage
    }

    private var isShowingStack: Bool {
        activeStackedImage != nil && !vm.showRawLivePreview
    }

    var body: some View {
        ZStack {
            bg.ignoresSafeArea()

            VStack(spacing: 0) {
                topStatusBar
                liveViewport
                bottomDrawer
            }

            if vm.isImportingPhotos {
                VStack {
                    HStack(spacing: 8) {
                        ProgressView().tint(good)
                        Text(vm.importProgressText)
                            .font(.caption.monospaced().bold())
                            .foregroundColor(.white)
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
                    .background(Color.black.opacity(0.86))
                    .overlay(Capsule().stroke(good, lineWidth: 1.2))
                    .clipShape(Capsule())
                    .padding(.top, 92)
                    Spacer()
                }
                .allowsHitTesting(false)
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
                        .padding(.bottom, drawerExpanded ? 295 : 95)
                }
                .allowsHitTesting(false)
                .transition(.opacity)
            }
        }
        .foregroundColor(fg)
        .tint(accent)
        .onChange(of: selectedPhotoItems) { _, newItems in
            guard !newItems.isEmpty else { return }
            let picked = newItems
            selectedPhotoItems = []
            vm.importAndStackPhotos(picked)
        }
        .confirmationDialog(
            vm.imagingMode == .planetary ? "Clear planetary burst & stack?" : "Clear current deep-sky stack?",
            isPresented: $showResetConfirm,
            titleVisibility: .visible
        ) {
            Button("Clear", role: .destructive) {
                if vm.imagingMode == .planetary {
                    vm.resetPlanetaryAll()
                } else {
                    vm.resetStack()
                }
            }
            Button("Cancel", role: .cancel) {}
        }
    }

    // MARK: - Top Telemetry & Mode Switcher Header
    private var topStatusBar: some View {
        VStack(spacing: 6) {
            HStack(spacing: 8) {
                // Mode Switcher: Deep Sky | Planetary
                Picker("Mode", selection: Binding(
                    get: { vm.imagingMode },
                    set: { vm.switchImagingMode($0) }
                )) {
                    ForEach(ImagingMode.allCases) { m in
                        Text(m.rawValue).tag(m)
                    }
                }
                .pickerStyle(.segmented)
                .frame(maxWidth: 210)

                Spacer(minLength: 4)

                // Compact live Guider status badge (tap to jump straight to Guide tab!)
                Button {
                    drawerExpanded = true
                    if vm.imagingMode == .planetary {
                        planetaryTab = .guide
                    } else {
                        dsoTab = .guide
                    }
                } label: {
                    let gState = vm.guideTelemetry.state
                    let label: String = {
                        switch gState {
                        case .idle: return "GUIDE"
                        case .calibratingEast: return "CAL E"
                        case .calibratingNorth: return "CAL N"
                        case .guiding: return String(format: "G %.1fpx", vm.guideTelemetry.total_rms_px)
                        }
                    }()
                    let col: Color = gState == .guiding ? good : (gState.isCalibrating ? accent : fgDim)
                    HStack(spacing: 4) {
                        Circle()
                            .fill(gState.isActive ? col : fgDim.opacity(0.4))
                            .frame(width: 6, height: 6)
                        Text(label)
                            .font(.caption2.monospaced().bold())
                    }
                    .padding(.horizontal, 7)
                    .padding(.vertical, 5)
                    .background(panel)
                    .overlay(Capsule().stroke(gState.isActive ? col : border, lineWidth: 1))
                    .clipShape(Capsule())
                    .foregroundColor(col)
                }
                .buttonStyle(.plain)

                if activeStackedImage != nil {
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

            HStack(spacing: 6) {
                Circle()
                    .fill(statusDotColor)
                    .frame(width: 7, height: 7)
                Text(statusHeadline)
                    .font(.system(size: 11, weight: .bold, design: .monospaced))
                    .foregroundColor(statusDotColor)
                Spacer(minLength: 4)
                Text(telemetrySubtitle)
                    .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                    .foregroundColor(fgDim)
                    .lineLimit(1)
                    .minimumScaleFactor(0.75)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        .background(Color.black.opacity(0.94))
    }

    private var statusDotColor: Color {
        if vm.imagingMode == .planetary {
            if vm.isPlanetaryRecording { return Color.red }
            if vm.isPlanetaryStacking { return accent }
            return vm.planetaryTelemetry.stacked_frames > 0 ? good : fgDim
        }
        switch vm.runState {
        case .stacking: return good
        case .capturingDark, .capturingFlat: return accent
        case .framing: return vm.telemetry.accepted_frames > 0 ? fg : fgDim
        }
    }

    private var statusHeadline: String {
        if vm.imagingMode == .planetary {
            if vm.isPlanetaryRecording {
                return String(
                    format: "REC %.0fs · %df · %.0f fps",
                    vm.planetaryRecordSeconds,
                    vm.planetaryTelemetry.captured_frames,
                    vm.planetaryFPS
                )
            }
            if vm.isPlanetaryStacking {
                return "STACKING BEST..."
            }
            if vm.planetaryTelemetry.stacked_frames > 0 {
                return "STACKED \(vm.planetaryTelemetry.stacked_frames)f (\(vm.planetaryTelemetry.master_width)px)"
            }
            if vm.planetaryTelemetry.kept_frames > 0 {
                return "READY: \(vm.planetaryTelemetry.kept_frames) BEST KEPT"
            }
            return "PLANETARY 60 FPS"
        }

        switch vm.runState {
        case .stacking:
            return String(
                format: "STACKING · %df · %@",
                vm.telemetry.accepted_frames,
                formatDuration(vm.telemetry.total_exposure_s)
            )
        case .capturingDark(let c, let t):
            return "DARK \(c)/\(t) (COVER LENS)"
        case .capturingFlat(let c, let t):
            return "FLAT \(c)/\(t) (EVEN LIGHT)"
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
        if vm.imagingMode == .planetary {
            let pt = vm.planetaryTelemetry
            let lockTag = pt.target_locked ? "LOCK" : "SEARCH"
            return String(
                format: "%@ · Sharp %.1f (best %.1f) · Kept %d",
                lockTag, pt.current_sharpness, pt.best_sharpness, pt.kept_frames
            )
        }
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
            return String(format: "Stars: %d · %@ · Gyro %.2f°/s", vm.liveFocusStars, fwhmStr, vm.liveGyroRms)
        }
    }

    private func formatDuration(_ s: Double) -> String {
        if s >= 60.0 {
            return String(format: "%dm %02ds", Int(s) / 60, Int(s) % 60)
        }
        return String(format: "%.1fs", s)
    }

    // MARK: - Full-Color Pinch-to-Zoom Viewport (Live + Stack + Tracking ROI)
    private var liveViewport: some View {
        GeometryReader { geo in
            ZStack {
                Color.black

                // Persistent camera preview layer (zero MainActor deadlocks!)
                CameraPreviewView(session: vm.cameraManager.session)
                    .opacity(isShowingStack ? 0 : 1)

                if let img = activeStackedImage, isShowingStack {
                    Image(uiImage: img)
                        .resizable()
                        .scaledToFit()
                }

                // Planetary Auto-Tracking ROI Box overlay while live framing/recording
                if vm.imagingMode == .planetary && !isShowingStack {
                    let pt = vm.planetaryTelemetry
                    let boxW = max(54, geo.size.width * CGFloat(pt.roi_width_norm))
                    let boxH = max(54, geo.size.height * CGFloat(pt.roi_height_norm))
                    let boxSide = min(boxW, boxH)
                    let cx = geo.size.width * CGFloat(pt.roi_center_norm_x)
                    let cy = geo.size.height * CGFloat(pt.roi_center_norm_y)
                    ZStack {
                        RoundedRectangle(cornerRadius: 4)
                            .stroke(pt.target_locked ? good : accent, style: StrokeStyle(lineWidth: 1.5, dash: pt.target_locked ? [] : [5, 4]))
                            .frame(width: boxSide, height: boxSide)
                            .position(x: cx, y: cy)
                        Text(pt.target_locked ? "ROI \(pt.roi_size)px LOCK" : "ROI \(pt.roi_size)px")
                            .font(.system(size: 9, weight: .bold, design: .monospaced))
                            .foregroundColor(pt.target_locked ? good : accent)
                            .padding(.horizontal, 4)
                            .background(Color.black.opacity(0.65))
                            .position(x: cx, y: max(12, cy - boxSide * 0.5 - 10))
                    }
                    .allowsHitTesting(false)
                }

                // Deep Sky Eyepiece centering reticle & vignette preview circle
                if vm.imagingMode == .deepSky && vm.showEyepieceReticle && (!isShowingStack || vm.processParams.vignette_radius < 0.99) {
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
                            zoomScale = max(1.0, min(12.0, lastZoomScale * v))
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
                let statusMsg = vm.imagingMode == .planetary ? vm.planetaryTelemetry.status : vm.telemetry.last_status
                if !statusMsg.isEmpty {
                    Text(statusMsg)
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
            // Primary Action Row
            HStack(spacing: 10) {
                if vm.imagingMode == .planetary {
                    Button {
                        vm.togglePlanetaryRecording()
                    } label: {
                        HStack(spacing: 7) {
                            Image(systemName: vm.isPlanetaryRecording ? "stop.fill" : "record.circle")
                                .font(.subheadline.bold())
                            Text(vm.isPlanetaryRecording ? "STOP BURST" : "RECORD BURST")
                                .font(.subheadline.bold())
                        }
                        .padding(.horizontal, 16)
                        .padding(.vertical, 11)
                        .background((vm.isPlanetaryRecording ? Color.red : accent).opacity(0.24))
                        .foregroundColor(vm.isPlanetaryRecording ? Color.red : fg)
                        .overlay(Capsule().stroke(vm.isPlanetaryRecording ? Color.red : accent, lineWidth: 1.8))
                        .clipShape(Capsule())
                    }
                    .buttonStyle(.plain)

                    if !vm.isPlanetaryRecording && vm.planetaryTelemetry.kept_frames > 0 {
                        Button {
                            planetaryTab = .stack
                            vm.stackBestPlanetaryFrames()
                        } label: {
                            Label(vm.isPlanetaryStacking ? "Stacking..." : "Stack", systemImage: "square.stack.3d.up.fill")
                                .font(.caption.bold())
                                .padding(.horizontal, 11)
                                .padding(.vertical, 9)
                                .background(good.opacity(0.22))
                                .foregroundColor(good)
                                .overlay(Capsule().stroke(good, lineWidth: 1.2))
                                .clipShape(Capsule())
                        }
                        .buttonStyle(.plain)
                        .disabled(vm.isPlanetaryStacking)
                    }

                    if vm.planetaryImage != nil {
                        Button {
                            vm.saveToPhotos()
                        } label: {
                            Image(systemName: "square.and.arrow.down")
                                .font(.caption.bold())
                                .padding(9)
                                .background(panel)
                                .overlay(Circle().stroke(border, lineWidth: 1))
                                .clipShape(Circle())
                        }
                        .buttonStyle(.plain)
                    }

                    if vm.planetaryTelemetry.kept_frames > 0 || vm.planetaryImage != nil {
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
                } else {
                    Button {
                        vm.toggleStacking()
                    } label: {
                        HStack(spacing: 7) {
                            Image(systemName: vm.runState == .stacking ? "pause.fill" : "sparkles")
                                .font(.subheadline.bold())
                            Text(vm.runState == .stacking ? "PAUSE" : "START STACK")
                                .font(.subheadline.bold())
                        }
                        .padding(.horizontal, 16)
                        .padding(.vertical, 11)
                        .background((vm.runState == .stacking ? good : accent).opacity(0.22))
                        .foregroundColor(vm.runState == .stacking ? good : fg)
                        .overlay(Capsule().stroke(vm.runState == .stacking ? good : accent, lineWidth: 1.8))
                        .clipShape(Capsule())
                    }
                    .buttonStyle(.plain)
                    .disabled(vm.isImportingPhotos)

                    let showPhotosLabel = vm.telemetry.accepted_frames == 0
                    PhotosPicker(
                        selection: $selectedPhotoItems,
                        maxSelectionCount: 60,
                        matching: .images,
                        photoLibrary: .shared()
                    ) {
                        HStack(spacing: 4) {
                            Image(systemName: "photo.stack")
                                .font(.caption.bold())
                            if showPhotosLabel {
                                Text("Photos")
                                    .font(.caption.bold())
                            }
                        }
                        .padding(.horizontal, showPhotosLabel ? 11 : 9)
                        .padding(.vertical, 9)
                        .background(panel)
                        .overlay(Capsule().stroke(border, lineWidth: 1))
                        .clipShape(Capsule())
                    }
                    .buttonStyle(.plain)
                    .disabled(vm.isImportingPhotos)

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
                if vm.imagingMode == .planetary {
                    Picker("Planetary Controls", selection: $planetaryTab) {
                        ForEach(PlanetaryDrawerTab.allCases) { tab in
                            Text(tab.rawValue).tag(tab)
                        }
                    }
                    .pickerStyle(.segmented)
                    .padding(.horizontal, 12)
                    .padding(.bottom, 6)

                    ScrollView {
                        VStack(spacing: 10) {
                            switch planetaryTab {
                            case .capture:
                                planetaryCaptureTab
                            case .stack:
                                planetaryStackTab
                            case .wavelets:
                                planetaryWaveletsTab
                            case .guide:
                                mountGuiderTab
                            }
                        }
                        .padding(.horizontal, 14)
                        .padding(.vertical, 6)
                    }
                    .frame(height: 225)
                    .background(panel)
                } else {
                    Picker("Controls", selection: $dsoTab) {
                        ForEach(DrawerTab.allCases) { tab in
                            Text(tab.rawValue).tag(tab)
                        }
                    }
                    .pickerStyle(.segmented)
                    .padding(.horizontal, 12)
                    .padding(.bottom, 6)

                    ScrollView {
                        VStack(spacing: 10) {
                            switch dsoTab {
                            case .capture:
                                captureTabContent
                            case .stretch:
                                stretchTabContent
                            case .calibrate:
                                calibrateTabContent
                            case .guide:
                                mountGuiderTab
                            }
                        }
                        .padding(.horizontal, 14)
                        .padding(.vertical, 6)
                    }
                    .frame(height: 225)
                    .background(panel)
                }
            }
        }
        .overlay(Rectangle().frame(height: 1).foregroundColor(border), alignment: .top)
    }

    // MARK: - Planetary Tab 1: High-Speed 60fps Capture & Focus
    private var planetaryCaptureTab: some View {
        VStack(spacing: 10) {
            HStack {
                Text("Target")
                    .font(.caption.bold())
                Spacer()
                Picker("Target", selection: $vm.planetaryConfig.target_mode) {
                    ForEach(PlanetaryTargetModeModel.allCases) { mode in
                        Text(mode.displayName).tag(mode)
                    }
                }
                .pickerStyle(.segmented)
                .frame(width: 245)
            }

            // Focus Assist + Sharpness Score
            VStack(spacing: 4) {
                HStack {
                    Toggle("Manual Focus", isOn: $vm.manualFocus)
                        .onChange(of: vm.manualFocus) { _, _ in vm.applyCameraControls() }
                        .font(.caption.bold())
                    Spacer()
                    Text(String(format: "Sharp %.1f", vm.planetaryTelemetry.current_sharpness))
                        .font(.caption.monospaced().bold())
                        .foregroundColor(good)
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

            // Fast Planetary Shutter (`1/2000s` to `1/15s`) & Low ISO
            Toggle("Auto Exposure", isOn: $vm.autoExposure)
                .font(.caption.bold())
                .onChange(of: vm.autoExposure) { _, _ in vm.applyCameraControls() }

            if !vm.autoExposure {
                let shutterLabel: String = {
                    let s = max(0.0005, vm.exposureSeconds)
                    if s < 0.05 {
                        return String(format: "1/%.0fs", (1.0 / s).rounded())
                    }
                    return String(format: "%.3fs", s)
                }()
                sliderRow(
                    title: "Shutter",
                    valueText: shutterLabel,
                    value: $vm.exposureSeconds,
                    range: vm.minExposureSeconds...max(vm.minExposureSeconds + 0.002, vm.maxExposureSeconds),
                    onCommit: { vm.applyCameraControls() }
                )
                sliderRowFloat(
                    title: "ISO",
                    valueText: String(format: "%.0f", vm.isoValue),
                    value: $vm.isoValue,
                    range: vm.minISO...min(max(vm.minISO + 50, vm.maxISO), 1600),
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

            HStack {
                Text("ROI Box Size")
                    .font(.caption.bold())
                Spacer()
                Picker("ROI", selection: $vm.planetaryConfig.roi_size) {
                    Text("256px").tag(UInt32(256))
                    Text("320px").tag(UInt32(320))
                    Text("448px").tag(UInt32(448))
                }
                .pickerStyle(.segmented)
                .frame(width: 210)
            }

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
        }
    }

    // MARK: - Planetary Tab 2: AutoStakkert-Style Quality Curve & Stack Top X%
    private var planetaryStackTab: some View {
        VStack(spacing: 10) {
            // Sorted Sharpness Quality Curve Chart
            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text("Frame Quality Curve (Sharpest → Blurriest)")
                        .font(.caption.bold())
                    Spacer()
                    Text("\(vm.planetaryTelemetry.kept_frames) kept")
                        .font(.caption2.monospaced())
                        .foregroundColor(fgDim)
                }

                GeometryReader { g in
                    let curve = vm.planetaryTelemetry.quality_curve
                    let keepFrac = CGFloat(vm.planetaryConfig.stack_top_percent / 100.0)
                    ZStack(alignment: .leading) {
                        RoundedRectangle(cornerRadius: 6)
                            .fill(Color.black.opacity(0.65))
                            .overlay(RoundedRectangle(cornerRadius: 6).stroke(border, lineWidth: 1))

                        // Highlighted "Kept Top X%" zone
                        Rectangle()
                            .fill(good.opacity(0.18))
                            .frame(width: g.size.width * keepFrac)
                            .clipShape(RoundedRectangle(cornerRadius: 6))

                        if curve.count >= 2 {
                            Path { path in
                                for (i, val) in curve.enumerated() {
                                    let x = g.size.width * CGFloat(i) / CGFloat(curve.count - 1)
                                    let y = g.size.height * (1.0 - CGFloat(val) * 0.88 - 0.06)
                                    if i == 0 {
                                        path.move(to: CGPoint(x: x, y: y))
                                    } else {
                                        path.addLine(to: CGPoint(x: x, y: y))
                                    }
                                }
                            }
                            .stroke(good, lineWidth: 2)

                            // Cutoff vertical line
                            Path { path in
                                let cx = g.size.width * keepFrac
                                path.move(to: CGPoint(x: cx, y: 0))
                                path.addLine(to: CGPoint(x: cx, y: g.size.height))
                            }
                            .stroke(accent, style: StrokeStyle(lineWidth: 1.5, dash: [4, 3]))
                        } else {
                            Text("Record a 15–60s burst to populate sharpness curve")
                                .font(.caption2)
                                .foregroundColor(fgDim)
                                .frame(maxWidth: .infinity, maxHeight: .infinity)
                        }
                    }
                }
                .frame(height: 68)
            }

            let estFrames = max(1, Int((Float(vm.planetaryTelemetry.kept_frames) * vm.planetaryConfig.stack_top_percent / 100.0).rounded()))
            sliderRowFloat(
                title: "Stack Top %",
                valueText: String(format: "%.0f%% (%df)", vm.planetaryConfig.stack_top_percent, vm.planetaryTelemetry.kept_frames > 0 ? estFrames : 0),
                value: $vm.planetaryConfig.stack_top_percent,
                range: 5.0...100.0
            )

            Toggle("1.5× Sub-Pixel Drizzle (Fine Detail Upsample)", isOn: $vm.planetaryConfig.drizzle_15x)
                .font(.caption.bold())

            Button {
                vm.stackBestPlanetaryFrames()
            } label: {
                HStack {
                    if vm.isPlanetaryStacking {
                        ProgressView().tint(good)
                    } else {
                        Image(systemName: "square.stack.3d.up.fill")
                    }
                    Text(vm.isPlanetaryStacking ? "Aligning & Stacking..." : "Stack Top \(Int(vm.planetaryConfig.stack_top_percent))% Best Frames")
                        .font(.subheadline.bold())
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 10)
                .background(good.opacity(0.22))
                .foregroundColor(good)
                .overlay(RoundedRectangle(cornerRadius: 10).stroke(good, lineWidth: 1.5))
                .clipShape(RoundedRectangle(cornerRadius: 10))
            }
            .buttonStyle(.plain)
            .disabled(vm.isPlanetaryStacking || vm.planetaryTelemetry.kept_frames == 0)
        }
    }

    // MARK: - Planetary Tab 3: RegiStax Wavelets & RGB Atmospheric Dispersion Align
    private var planetaryWaveletsTab: some View {
        VStack(spacing: 10) {
            HStack(spacing: 8) {
                Button {
                    vm.autoPlanetaryRGBAlign()
                } label: {
                    Label("Auto RGB Align", systemImage: "prism")
                        .font(.caption.bold())
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 7)
                        .background(accent.opacity(0.22))
                        .overlay(RoundedRectangle(cornerRadius: 8).stroke(accent, lineWidth: 1))
                        .clipShape(RoundedRectangle(cornerRadius: 8))
                }
                .buttonStyle(.plain)

                Button {
                    vm.resetPlanetaryParams()
                } label: {
                    Text("Reset")
                        .font(.caption.bold())
                        .padding(.horizontal, 12)
                        .padding(.vertical, 7)
                        .background(Color.black.opacity(0.5))
                        .overlay(RoundedRectangle(cornerRadius: 8).stroke(border, lineWidth: 1))
                        .clipShape(RoundedRectangle(cornerRadius: 8))
                }
                .buttonStyle(.plain)

                if vm.planetaryImage != nil {
                    Button {
                        vm.export16BitMasterPNG()
                    } label: {
                        Label("16-bit", systemImage: "square.and.arrow.up")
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
                title: "Wavelet Fine",
                valueText: String(format: "%.0f%%", vm.planetaryParams.wavelet_fine * 100),
                value: $vm.planetaryParams.wavelet_fine,
                range: 0.0...2.0
            )
            sliderRowFloat(
                title: "Wavelet Mid",
                valueText: String(format: "%.0f%%", vm.planetaryParams.wavelet_medium * 100),
                value: $vm.planetaryParams.wavelet_medium,
                range: 0.0...2.0
            )
            sliderRowFloat(
                title: "Wavelet Coarse",
                valueText: String(format: "%.0f%%", vm.planetaryParams.wavelet_coarse * 100),
                value: $vm.planetaryParams.wavelet_coarse,
                range: 0.0...2.0
            )
            sliderRowFloat(
                title: "Denoise Gate",
                valueText: String(format: "%.0f%%", vm.planetaryParams.denoise * 100),
                value: $vm.planetaryParams.denoise,
                range: 0.0...1.0
            )
            sliderRowFloat(
                title: "Gamma",
                valueText: String(format: "%.2f", vm.planetaryParams.gamma),
                value: $vm.planetaryParams.gamma,
                range: 0.5...2.0
            )
            sliderRowFloat(
                title: "Saturation",
                valueText: String(format: "%.2f×", vm.planetaryParams.saturation),
                value: $vm.planetaryParams.saturation,
                range: 0.0...2.2
            )
            sliderRowFloat(
                title: "Contrast",
                valueText: String(format: "%.2f×", vm.planetaryParams.contrast),
                value: $vm.planetaryParams.contrast,
                range: 0.6...1.8
            )

            Toggle("Auto Planet Highlight White Balance", isOn: $vm.planetaryParams.auto_white_balance)
                .font(.caption.bold())

            // Fine manual RGB atmospheric dispersion trim
            HStack(spacing: 8) {
                VStack(spacing: 2) {
                    Text(String(format: "R dX %+.1f", vm.planetaryParams.red_shift_x)).font(.caption2.monospaced())
                    Slider(value: $vm.planetaryParams.red_shift_x, in: -4.0...4.0, step: 0.1)
                }
                VStack(spacing: 2) {
                    Text(String(format: "R dY %+.1f", vm.planetaryParams.red_shift_y)).font(.caption2.monospaced())
                    Slider(value: $vm.planetaryParams.red_shift_y, in: -4.0...4.0, step: 0.1)
                }
            }
            HStack(spacing: 8) {
                VStack(spacing: 2) {
                    Text(String(format: "B dX %+.1f", vm.planetaryParams.blue_shift_x)).font(.caption2.monospaced())
                    Slider(value: $vm.planetaryParams.blue_shift_x, in: -4.0...4.0, step: 0.1)
                }
                VStack(spacing: 2) {
                    Text(String(format: "B dY %+.1f", vm.planetaryParams.blue_shift_y)).font(.caption2.monospaced())
                    Slider(value: $vm.planetaryParams.blue_shift_y, in: -4.0...4.0, step: 0.1)
                }
            }
        }
    }

    // MARK: - Deep Sky Tab 1: Capture & Focus
    private var captureTabContent: some View {
        VStack(spacing: 10) {
            // Capture Pipeline Mode: Live 8-bit | Burst OIS (0.25s) | 12-bit ProRAW/RAW
            VStack(alignment: .leading, spacing: 5) {
                HStack {
                    Text("Capture Mode")
                        .font(.caption.bold())
                    Spacer()
                    Text(captureModeBadge)
                        .font(.system(size: 10, weight: .semibold, design: .monospaced))
                        .foregroundColor(good)
                }
                Picker("Capture Mode", selection: Binding(
                    get: { vm.deepSkyCaptureMode },
                    set: { vm.selectDeepSkyCaptureMode($0) }
                )) {
                    ForEach(DeepSkyCaptureMode.allCases) { mode in
                        Text(mode.rawValue).tag(mode)
                    }
                }
                .pickerStyle(.segmented)
            }

            // Stack Real Apple Night Mode / ProRAW Shots from Photos Library
            PhotosPicker(
                selection: $selectedPhotoItems,
                maxSelectionCount: 60,
                matching: .images,
                photoLibrary: .shared()
            ) {
                HStack(spacing: 8) {
                    Image(systemName: "photo.stack.fill")
                        .font(.caption.bold())
                    VStack(alignment: .leading, spacing: 1) {
                        Text("Stack Apple Night Mode / ProRAW from Photos")
                            .font(.caption.bold())
                        Text("Import 2–60 native Camera.app 10s–30s shots to align & stack")
                            .font(.system(size: 9.5))
                            .foregroundColor(fgDim)
                    }
                    Spacer()
                    Image(systemName: "chevron.right")
                        .font(.caption2.bold())
                        .foregroundColor(fgDim)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 8)
                .background(accent.opacity(0.14))
                .overlay(RoundedRectangle(cornerRadius: 8).stroke(accent.opacity(0.65), lineWidth: 1))
                .clipShape(RoundedRectangle(cornerRadius: 8))
            }
            .buttonStyle(.plain)
            .disabled(vm.isImportingPhotos)

            Divider().background(border)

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

            Toggle("Hardware OIS Stabilization (Anti-Shake)", isOn: $vm.enableOIS)
                .font(.caption.bold())
                .onChange(of: vm.enableOIS) { _, _ in vm.applyCameraControls() }

            Toggle("Lucky-Imaging Blur/Shake Rejection", isOn: $vm.stackConfig.lucky_imaging_enabled)
                .font(.caption.bold())

            Toggle("Lock Neutral White Balance (5200K)", isOn: $vm.lockWhiteBalance)
                .font(.caption.bold())
                .onChange(of: vm.lockWhiteBalance) { _, _ in vm.applyCameraControls() }
        }
    }

    private var captureModeBadge: String {
        switch vm.deepSkyCaptureMode {
        case .liveVideo:
            return vm.enableOIS ? "8-bit · OIS + IMU" : "8-bit · IMU"
        case .handheldBurst:
            return "0.25s · OIS + IMU"
        case .rawStill12Bit:
            if vm.supportsProRAW { return "12-bit Apple ProRAW" }
            if vm.supportsBayerRAW { return "12-bit Bayer RAW" }
            return "HQ Still + OIS"
        }
    }

    // MARK: - Deep Sky Tab 2: Real-Time Astrophotography Stretch & Color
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

    // MARK: - Deep Sky Tab 3: Eyepiece Calibration & Optics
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

    // MARK: - Shared Telescope Target-Centering Guider Tab (PHD2 Multi-Star + Planetary Disk)
    private var mountGuiderTab: some View {
        VStack(spacing: 10) {
            // Mode Switcher: Multi-Star (PHD2) vs Planetary Disk
            HStack {
                Text("Tracking Mode")
                    .font(.caption.bold())
                Spacer()
                Picker("Track Mode", selection: $vm.guideConfig.track_mode) {
                    ForEach(GuideTrackModeModel.allCases) { m in
                        Text(m.displayName).tag(m)
                    }
                }
                .pickerStyle(.segmented)
                .frame(width: 235)
            }

            // Primary Guider Actions: Auto-Calibrate + Start/Stop Guiding + Re-Center
            HStack(spacing: 8) {
                Button {
                    vm.toggleGuider()
                } label: {
                    let isOn = vm.guideTelemetry.state.isActive
                    HStack(spacing: 5) {
                        Image(systemName: isOn ? "stop.fill" : "scope")
                        Text(isOn ? "Stop Guide" : "Start Guide")
                    }
                    .font(.caption.bold())
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 8)
                    .background((isOn ? Color.red : good).opacity(0.22))
                    .foregroundColor(isOn ? Color.red : good)
                    .overlay(RoundedRectangle(cornerRadius: 8).stroke(isOn ? Color.red : good, lineWidth: 1.2))
                    .clipShape(RoundedRectangle(cornerRadius: 8))
                }
                .buttonStyle(.plain)

                Button {
                    vm.startGuiderCalibration()
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "arrow.up.and.down.and.arrow.left.and.right")
                        Text(vm.guideTelemetry.calibration.calibrated ? "Re-Cal" : "Auto-Cal")
                    }
                    .font(.caption.bold())
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .background(accent.opacity(0.20))
                    .foregroundColor(accent)
                    .overlay(RoundedRectangle(cornerRadius: 8).stroke(accent, lineWidth: 1))
                    .clipShape(RoundedRectangle(cornerRadius: 8))
                }
                .buttonStyle(.plain)

                if vm.guideTelemetry.state == .guiding {
                    Button {
                        vm.recenterGuiderLock()
                    } label: {
                        Image(systemName: "dot.scope")
                            .font(.caption.bold())
                            .padding(8)
                            .background(Color.black.opacity(0.55))
                            .overlay(RoundedRectangle(cornerRadius: 8).stroke(border, lineWidth: 1))
                            .clipShape(RoundedRectangle(cornerRadius: 8))
                    }
                    .buttonStyle(.plain)
                }
            }

            // Live PHD2-Style RA / Dec Drift Graph & RMS Readout
            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text(String(
                        format: "RA RMS %.1fpx · Dec RMS %.1fpx · %d★",
                        vm.guideTelemetry.ra_rms_px,
                        vm.guideTelemetry.dec_rms_px,
                        vm.guideTelemetry.matched_stars
                    ))
                    .font(.system(size: 10.5, weight: .bold, design: .monospaced))
                    .foregroundColor(fg)
                    Spacer()
                    Text(vm.guideTelemetry.calibration.calibrated
                         ? String(format: "PA %.0f° ✓", vm.guideTelemetry.calibration.camera_angle_deg)
                         : "Uncalibrated")
                        .font(.system(size: 10, weight: .semibold, design: .monospaced))
                        .foregroundColor(vm.guideTelemetry.calibration.calibrated ? good : fgDim)
                }

                GeometryReader { g in
                    let hist = vm.guideTelemetry.history
                    let midY = g.size.height * 0.5
                    let maxScale = max(12.0, vm.guideConfig.deadband_px * 3.0)
                    let dbFrac = CGFloat(min(0.45, vm.guideConfig.deadband_px / maxScale))
                    ZStack {
                        RoundedRectangle(cornerRadius: 6)
                            .fill(Color.black.opacity(0.68))
                            .overlay(RoundedRectangle(cornerRadius: 6).stroke(border, lineWidth: 1))

                        // Deadband safe band
                        Rectangle()
                            .fill(good.opacity(0.10))
                            .frame(height: g.size.height * dbFrac)

                        // Center zero rail
                        Path { p in
                            p.move(to: CGPoint(x: 0, y: midY))
                            p.addLine(to: CGPoint(x: g.size.width, y: midY))
                        }
                        .stroke(border, style: StrokeStyle(lineWidth: 0.8, dash: [4, 4]))

                        if hist.count >= 2 {
                            // RA error curve (cyan/blue)
                            Path { p in
                                for (i, pt) in hist.enumerated() {
                                    let x = g.size.width * CGFloat(i) / CGFloat(max(1, hist.count - 1))
                                    let norm = max(-1.0, min(1.0, pt.ra_err_px / maxScale))
                                    let y = midY - CGFloat(norm) * (midY - 4)
                                    if i == 0 { p.move(to: CGPoint(x: x, y: y)) }
                                    else { p.addLine(to: CGPoint(x: x, y: y)) }
                                }
                            }
                            .stroke(Color.cyan, lineWidth: 1.6)

                            // Dec error curve (orange/red)
                            Path { p in
                                for (i, pt) in hist.enumerated() {
                                    let x = g.size.width * CGFloat(i) / CGFloat(max(1, hist.count - 1))
                                    let norm = max(-1.0, min(1.0, pt.dec_err_px / maxScale))
                                    let y = midY - CGFloat(norm) * (midY - 4)
                                    if i == 0 { p.move(to: CGPoint(x: x, y: y)) }
                                    else { p.addLine(to: CGPoint(x: x, y: y)) }
                                }
                            }
                            .stroke(Color.orange, lineWidth: 1.6)
                        } else {
                            Text(vm.guideTelemetry.status)
                                .font(.caption2)
                                .foregroundColor(fgDim)
                                .multilineTextAlignment(.center)
                                .padding(.horizontal, 8)
                        }
                    }
                }
                .frame(height: 62)

                HStack {
                    Text("RA (Cyan) · Dec (Orange)")
                        .font(.system(size: 9.5, design: .monospaced))
                        .foregroundColor(fgDim)
                    Spacer()
                    Text(vm.lastMountPulseLog)
                        .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
                        .foregroundColor(good)
                        .lineLimit(1)
                }
            }

            Divider().background(border)

            // Configurable Cadence, Deadband, Aggressiveness & Max Pulse
            sliderRow(
                title: "Guide Cadence",
                valueText: String(format: "%.1fs", vm.guideConfig.cadence_seconds),
                value: $vm.guideConfig.cadence_seconds,
                range: 0.5...10.0
            )
            sliderRow(
                title: "Deadband",
                valueText: String(format: "%.1f px", vm.guideConfig.deadband_px),
                value: $vm.guideConfig.deadband_px,
                range: 1.0...25.0
            )
            sliderRow(
                title: "Aggressiveness",
                valueText: String(format: "%.0f%%", vm.guideConfig.aggressiveness * 100),
                value: $vm.guideConfig.aggressiveness,
                range: 0.15...1.0
            )
            sliderRow(
                title: "Hysteresis",
                valueText: String(format: "%.0f%%", vm.guideConfig.hysteresis * 100),
                value: $vm.guideConfig.hysteresis,
                range: 0.0...0.50
            )

            HStack(spacing: 12) {
                Toggle("Inv RA", isOn: $vm.guideConfig.invert_ra).font(.caption2.bold())
                Toggle("Inv Dec", isOn: $vm.guideConfig.invert_dec).font(.caption2.bold())
            }

            Divider().background(border)

            // Mount Protocol & Connection Controls (LX200 / INDI / Alpaca / Dry-Run)
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text("Mount Control")
                        .font(.caption.bold())
                    Spacer()
                    Picker("Protocol", selection: Binding(
                        get: { vm.mountConfig.proto },
                        set: { vm.selectMountProtocol($0) }
                    )) {
                        ForEach(MountProtocolType.allCases) { p in
                            Text(p.rawValue).tag(p)
                        }
                    }
                    .pickerStyle(.menu)
                }

                if vm.mountConfig.proto != .dryRun {
                    HStack(spacing: 8) {
                        TextField("Mount IP (e.g. 192.168.4.1)", text: $vm.mountConfig.host)
                            .textFieldStyle(.roundedBorder)
                            .font(.caption.monospaced())
                            .autocorrectionDisabled()
                            .textInputAutocapitalization(.never)
                        TextField("Port", value: $vm.mountConfig.port, format: .number)
                            .textFieldStyle(.roundedBorder)
                            .keyboardType(.numberPad)
                            .font(.caption.monospaced())
                            .frame(width: 72)
                        Button(vm.mountConnected ? "Reconnect" : "Connect") {
                            vm.connectMount()
                        }
                        .font(.caption.bold())
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .background(accent.opacity(0.22))
                        .overlay(RoundedRectangle(cornerRadius: 6).stroke(accent, lineWidth: 1))
                        .clipShape(RoundedRectangle(cornerRadius: 6))
                        .buttonStyle(.plain)
                    }
                }

                if vm.mountConfig.proto == .indi {
                    TextField("INDI Device Name (e.g. EQMod Mount)", text: $vm.mountConfig.indiDeviceName)
                        .textFieldStyle(.roundedBorder)
                        .font(.caption.monospaced())
                        .autocorrectionDisabled()
                }

                HStack {
                    Circle()
                        .fill(vm.mountConnected ? good : accent)
                        .frame(width: 7, height: 7)
                    Text(vm.mountStatusText)
                        .font(.caption2.monospaced())
                        .foregroundColor(fgDim)
                    Spacer()
                }

                // Manual Test Nudge Buttons (verify mount moves before calibrating!)
                HStack(spacing: 8) {
                    Text("Test Nudge (500ms):")
                        .font(.caption2)
                        .foregroundColor(fgDim)
                    Spacer()
                    ForEach([("W", -500, 0), ("E", 500, 0), ("N", 0, 500), ("S", 0, -500)], id: \.0) { dir, rMs, dMs in
                        Button(dir) {
                            vm.sendManualMountNudge(raMs: rMs, decMs: dMs)
                        }
                        .font(.caption2.monospaced().bold())
                        .frame(width: 32, height: 26)
                        .background(Color.black.opacity(0.6))
                        .overlay(RoundedRectangle(cornerRadius: 6).stroke(border, lineWidth: 1))
                        .clipShape(RoundedRectangle(cornerRadius: 6))
                        .buttonStyle(.plain)
                    }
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
                .frame(width: 58, alignment: .trailing)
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
                .frame(width: 58, alignment: .trailing)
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
