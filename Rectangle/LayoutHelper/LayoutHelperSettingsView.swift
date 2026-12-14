import AppKit
import SwiftUI

@Observable
final class LayoutHelperSettingsModel {
    private var reloading = false
    private var stageObservation: NSObject?
    private var observers: [NSObjectProtocol] = []

    var layoutHelper = false {
        didSet {
            guard !reloading, oldValue != layoutHelper else { return }
            Defaults.layoutHelper.enabled = layoutHelper
            LayoutHelperManager.refreshMonitoring()
            if layoutHelper {
                LayoutHelperCapturePermission.requestHelperPreviews { [weak self] in self?.refreshPreviewPermission() }
            }
        }
    }

    var layoutHelperKeyboard = false {
        didSet { store(layoutHelperKeyboard, changedFrom: oldValue, in: Defaults.layoutHelperKeyboard) }
    }

    var layoutHelperCloseButton = true {
        didSet { store(layoutHelperCloseButton, changedFrom: oldValue, in: Defaults.layoutHelperCloseButton) }
    }

    var layoutHelperDenseGrids = false {
        didSet { store(layoutHelperDenseGrids, changedFrom: oldValue, in: Defaults.layoutHelperDenseGrids) }
    }

    var stageManagerEnabled = false
    /// The sub-options only apply while Layout Helper is on and Stage Manager is off.
    var optionsDisabled: Bool { !layoutHelper || stageManagerEnabled }

    /// Saves a sub-option and closes any open chooser so the change applies to the next snap.
    private func store(_ value: Bool, changedFrom oldValue: Bool, in setting: BoolDefault) {
        guard !reloading, oldValue != value else { return }
        setting.enabled = value
        LayoutHelperManager.cancelSession()
    }
    var previewPermissionAllowed = false

    init() {
        reloadFromDefaults()
        stageManagerEnabled = StageUtil.stageCapable && StageUtil.stageEnabled
        refreshPreviewPermission()
        LayoutHelperCapturePermission.refresh()
        observers.append(NotificationCenter.default.addObserver(forName: LayoutHelperCapturePermission.changed, object: nil, queue: .main) { [weak self] _ in
            self?.refreshPreviewPermission()
        })
        // Returning from System Settings is when Screen Recording access usually changes.
        observers.append(NotificationCenter.default.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main) { _ in
            LayoutHelperCapturePermission.refresh()
        })
        observers.append(NotificationCenter.default.addObserver(forName: .configImported, object: nil, queue: .main) { [weak self] _ in
            self?.reloadFromDefaults()
        })
        stageObservation = StageUtil.observeEnabled { [weak self] in
            self?.stageManagerEnabled = StageUtil.stageCapable && StageUtil.stageEnabled
        }
    }

    deinit { observers.forEach(NotificationCenter.default.removeObserver) }

    func reloadFromDefaults() {
        reloading = true
        defer { reloading = false }
        layoutHelper = Defaults.layoutHelper.userEnabled
        layoutHelperKeyboard = Defaults.layoutHelperKeyboard.enabled
        layoutHelperCloseButton = Defaults.layoutHelperCloseButton.enabled
        layoutHelperDenseGrids = Defaults.layoutHelperDenseGrids.enabled
    }

    func refreshPreviewPermission() { previewPermissionAllowed = LayoutHelperCapturePermission.previewsAllowed }

    func enablePreviews() {
        LayoutHelperManager.cancelSession()
        LayoutHelperCapturePermission.requestHelperPreviews { [weak self] in self?.refreshPreviewPermission() }
    }
}

@MainActor
struct LayoutHelperSettingsSection: View {
    @State private var model = LayoutHelperSettingsModel()
    @State private var showingExample = false

    var body: some View {
        Section {
            CustomDisclosureGroup {
                VStack(alignment: .leading, spacing: 12) {
                    Divider()
                    VStack(alignment: .leading, spacing: 4) {
                        Toggle("Layout Helper", isOn: $model.layoutHelper)
                            .disabled(model.stageManagerEnabled)
                            .accessibilityIdentifier("layoutHelper")
                        if model.stageManagerEnabled {
                            Text("Layout Helper is unavailable while Stage Manager is enabled.")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    Toggle("Show close button", isOn: $model.layoutHelperCloseButton)
                        .disabled(model.optionsDisabled)
                        .accessibilityIdentifier("layoutHelperCloseButton")
                    VStack(alignment: .leading, spacing: 6) {
                        Text("Show Layout Helper for")
                            .font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                        VStack(alignment: .leading, spacing: 12) {
                            Toggle("Keyboard and menu snaps", isOn: $model.layoutHelperKeyboard)
                                .disabled(model.optionsDisabled)
                            Toggle("Grids with eight or more cells", isOn: $model.layoutHelperDenseGrids)
                                .disabled(model.optionsDisabled)
                        }
                    }
                    if model.layoutHelper {
                        if !LayoutHelperCapturePermission.previewsSupported {
                            Text("Window thumbnails require macOS 14 or later.")
                                .font(.caption).foregroundStyle(.secondary)
                        } else if model.previewPermissionAllowed {
                            Text("Window thumbnails enabled.")
                                .font(.caption).foregroundStyle(.secondary)
                        } else {
                            Button("Enable previews…") { model.enablePreviews() }
                                .disabled(model.stageManagerEnabled)
                            Text("Thumbnails need Screen Recording access. Icons and titles work without it.")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
                .padding(.leading, 12)
            } label: {
                HStack(spacing: 6) {
                    Label("Layout Helper", systemImage: "rectangle.3.group")
                    Button(action: { showingExample.toggle() }) {
                        Image(systemName: "info.circle").foregroundColor(.secondary)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Layout Helper example")
                    .popover(isPresented: $showingExample, arrowEdge: .trailing) {
                        LayoutHelperExampleView()
                    }
                }
            }
        }
    }
}

private struct LayoutHelperExampleView: View {
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Snap a window. Choose its neighbor.")
                .font(.system(size: 13)).foregroundStyle(.secondary)
            HStack(spacing: 10) {
                mockWindow("Notes", accent: .blue)
                ZStack {
                    RoundedRectangle(cornerRadius: 10, style: .continuous).fill(.regularMaterial)
                    VStack(spacing: 10) {
                        mockWindow("Research", accent: .blue)
                            .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous)
                                .strokeBorder(.blue.opacity(0.6), lineWidth: 1.5))
                        mockWindow("Tasks", accent: .green)
                    }
                    .padding(14)
                }
            }
            .padding(10)
            .background(LinearGradient(
                colors: colorScheme == .dark
                    ? [Color(red: 0.20, green: 0.24, blue: 0.33), Color(red: 0.20, green: 0.29, blue: 0.27)]
                    : [Color(red: 0.88, green: 0.90, blue: 0.95), Color(red: 0.82, green: 0.89, blue: 0.87)],
                startPoint: .topTrailing, endPoint: .bottomLeading))
            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            .frame(height: 220)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("Drag Notes to the left edge, then choose Research in Layout Helper to fill the right side.")
        }
        .padding(16)
        .frame(width: 420)
    }

    private func mockWindow(_ title: LocalizedStringKey, accent: Color) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 6) {
                HStack(spacing: 3) {
                    ForEach(0..<3) { _ in Circle().fill(.secondary.opacity(0.4)).frame(width: 4, height: 4) }
                }
                Text(title).font(.system(size: 11)).lineLimit(1)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 8).frame(height: 22)
            .background(.primary.opacity(0.03))
            VStack(alignment: .leading, spacing: 6) {
                Capsule().fill(accent.opacity(0.55)).frame(width: 64, height: 5)
                Capsule().fill(Color.secondary.opacity(0.14)).frame(height: 4)
                Capsule().fill(Color.secondary.opacity(0.14)).frame(height: 4)
            }
            .padding(10)
            Spacer(minLength: 0)
        }
        .background(Color(nsColor: .windowBackgroundColor))
        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        .shadow(color: .black.opacity(0.10), radius: 4, y: 2)
    }
}
