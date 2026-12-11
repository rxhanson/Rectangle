import XCTest
@testable import Rectangle

final class OverlayMaterialPreferenceTests: XCTestCase {
    private let canonical = "overlayMaterial"
    private let footprint = "footprintBlur"
    private let footprintMaterial = "blurMaterial"
    private var suiteName: String!
    private var defaults: UserDefaults!

    override func setUp() {
        super.setUp()
        suiteName = "RectangleOverlayMaterialTests-\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)!
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suiteName)
        super.tearDown()
    }

    func testUnconfiguredAndLegacyMigration() {
        let empty = OverlayMaterialPreference(defaults: defaults)
        empty.migrateFootprintSetting()
        XCTAssertEqual(empty.value, .noBlur)
        XCTAssertNil(defaults.object(forKey: canonical))

        let cases: [([String: Any], OverlayMaterial)] = [
            ([footprint: true], .standard),
            ([footprint: false], .noBlur),
            ([footprint: true, footprintMaterial: 0], .standard),
            ([footprint: true, footprintMaterial: 1], .liquidGlass),
            ([footprint: false, footprintMaterial: 1], .noBlur),
            ([canonical: 99, footprint: true], .standard),
            ([canonical: 1, footprint: true, footprintMaterial: 0], .liquidGlass)
        ]
        for (entries, expected) in cases {
            defaults.removePersistentDomain(forName: suiteName)
            for (k, v) in entries { defaults.set(v, forKey: k) }
            let pref = OverlayMaterialPreference(defaults: defaults)
            pref.migrateFootprintSetting()
            XCTAssertEqual(pref.value, expected)
            XCTAssertNil(defaults.object(forKey: footprint))
            XCTAssertNil(defaults.object(forKey: footprintMaterial))
        }
    }

    func testSystemFallbacksAndLegacyPresentationMapping() {
        let pref = OverlayMaterialPreference(defaults: defaults)
        for selection: OverlayMaterial in [.noBlur, .standard, .liquidGlass] {
            pref.value = selection
            XCTAssertEqual(selection.effective(supportsLiquidGlass: true, reduceTransparency: false), selection)
            let legacy: OverlayMaterial = selection == .liquidGlass ? .standard : selection
            XCTAssertEqual(selection.effective(supportsLiquidGlass: false, reduceTransparency: false), legacy)
            XCTAssertEqual(selection.effective(supportsLiquidGlass: true, reduceTransparency: true), .noBlur)
        }
        let standard = BlurSurfaceView.Presentation(usesLiquidGlass: false, appearance: nil)
        XCTAssertEqual(standard.material, .standard)
        let dark = NSAppearance(named: .darkAqua)
        let glass = BlurSurfaceView.Presentation(usesLiquidGlass: true, appearance: dark)
        XCTAssertEqual(glass.material, .liquidGlass)
        XCTAssertEqual(glass.appearance?.name, .darkAqua)
    }

    @MainActor
    func testBlurSurfaceViewSwitchesMaterialsAndPreservesContent() {
        var policy = BlurSurfaceView.Presentation(material: .standard, appearance: nil)
        let notifications = NotificationCenter()
        let surface = BlurSurfaceView(frame: CGRect(x: 0, y: 0, width: 240, height: 160), material: .popover,
                                      cornerRadius: 12, notifications: notifications, presentation: { policy })
        let child = NSView(frame: CGRect(x: 10, y: 10, width: 80, height: 40))
        surface.content.addSubview(child)

        for choice: OverlayMaterial in [.liquidGlass, .noBlur, .standard] {
            policy.material = choice
            notifications.post(name: .blurStyleChanged, object: nil)
            let expected = choice.effective(supportsLiquidGlass: OverlayMaterial.supportsLiquidGlass,
                                            reduceTransparency: NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency)
            XCTAssertEqual(surface.effectiveMaterial, expected)
            XCTAssertTrue(child.superview === surface.content)
        }
    }

    @MainActor
    func testOverlaysRespectEffectiveMaterialAndReduceTransparency() throws {
        let saved = UserDefaults.standard.object(forKey: Defaults.overlayMaterial.key)
        defer {
            UserDefaults.standard.set(saved, forKey: Defaults.overlayMaterial.key)
            Notification.Name.blurStyleChanged.post()
        }

        Defaults.overlayMaterial.value = .liquidGlass
        var reduceTransparency = true
        let footprint = FootprintWindow(accessibility: { .init(reduceMotion: false, reduceTransparency: reduceTransparency) })
        defer { footprint.close() }
        XCTAssertFalse(footprint.usesLiquidGlass)
        XCTAssertFalse(footprint.presentation.usesBlur)
        reduceTransparency = false
        footprint.refreshAccessibility()
        XCTAssertTrue(footprint.presentation.usesBlur)
        XCTAssertEqual(footprint.usesLiquidGlass, OverlayMaterial.supportsLiquidGlass)

        let stackPanel = StackBadgeListPanel(
            windows: [StackBadgeStackedWindow(windowId: 1, pid: getpid(), title: "One")],
            selectedWindowId: 1, listTop: CGPoint(x: 20, y: 200),
            screenFrame: CGRect(x: 0, y: 0, width: 800, height: 600),
            onSelect: { _ in }, onDismiss: {}, onLostKey: {})
        defer { stackPanel.close() }
        let stackHUD = try XCTUnwrap(stackPanel.contentView as? BlurSurfaceView)
        let settings = AppSettingsViewModel()
        for material: OverlayMaterial in [.noBlur, .standard, .liquidGlass] {
            settings.overlayMaterial = material
            let expected = material.effective(supportsLiquidGlass: OverlayMaterial.supportsLiquidGlass,
                                              reduceTransparency: NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency)
            XCTAssertEqual(stackHUD.effectiveMaterial, expected)
        }
    }
}
