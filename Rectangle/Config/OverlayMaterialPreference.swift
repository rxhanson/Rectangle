import AppKit

enum OverlayMaterial: Int {
    case standard = 0
    case liquidGlass = 1
    case noBlur = 2

    var usesBlur: Bool { self != .noBlur }

    static var supportsLiquidGlass: Bool {
        if #available(macOS 26, *) { return true }
        return false
    }

    func effective(supportsLiquidGlass: Bool, reduceTransparency: Bool) -> Self {
        if reduceTransparency { return .noBlur }
        return self == .liquidGlass && !supportsLiquidGlass ? .standard : self
    }
}

struct OverlayMaterialPreference: Default {
    private static let footprintKey = "footprintBlur"
    private static let footprintMaterialKey = "blurMaterial"

    let key = "overlayMaterial"
    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    var value: OverlayMaterial {
        get { storedSelection ?? .noBlur }
        nonmutating set { defaults.set(newValue.rawValue, forKey: key) }
    }

    private var storedSelection: OverlayMaterial? {
        (defaults.object(forKey: key) as? Int).flatMap(OverlayMaterial.init(rawValue:))
    }

    func migrateFootprintSetting() {
        guard defaults.object(forKey: Self.footprintKey) != nil else { return }
        if storedSelection == nil {
            value = footprintSelection(blurred: defaults.bool(forKey: Self.footprintKey),
                                       rawMaterial: defaults.object(forKey: Self.footprintMaterialKey) as? Int)
        }
        defaults.removeObject(forKey: Self.footprintMaterialKey)
        defaults.removeObject(forKey: Self.footprintKey)
    }

    func importSelection(from entries: [String: CodableDefault]) {
        if let rawValue = entries[key]?.int, let material = OverlayMaterial(rawValue: rawValue) {
            value = material
        } else if let enabled = entries[Self.footprintKey]?.bool {
            value = footprintSelection(blurred: enabled, rawMaterial: entries[Self.footprintMaterialKey]?.int)
        }
    }

    private func footprintSelection(blurred: Bool, rawMaterial: Int?) -> OverlayMaterial {
        guard blurred else { return .noBlur }
        return rawMaterial == OverlayMaterial.liquidGlass.rawValue ? .liquidGlass : .standard
    }

    func load(from codable: CodableDefault) {
        if let raw = codable.int, let material = OverlayMaterial(rawValue: raw) { value = material }
    }

    func toCodable() -> CodableDefault { CodableDefault(int: value.rawValue) }
}
