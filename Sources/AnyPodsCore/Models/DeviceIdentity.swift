import Foundation

public enum HeadphoneBrand: String, Codable, CaseIterable, Sendable {
    case sony, nothing, cmf, bose, bowersWilkins, apple, jbl, sennheiser
    case jabra, soundcore, beats, shokz, realme, samsung, other, unknown

    public var displayName: String {
        switch self {
        case .sony: "Sony"
        case .nothing: "Nothing"
        case .cmf: "CMF"
        case .bose: "Bose"
        case .bowersWilkins: "Bowers & Wilkins"
        case .apple: "Apple"
        case .jbl: "JBL"
        case .sennheiser: "Sennheiser"
        case .jabra: "Jabra"
        case .soundcore: "Soundcore"
        case .beats: "Beats"
        case .shokz: "Shokz"
        case .realme: "realme"
        case .samsung: "Samsung"
        case .other: "Audio"
        case .unknown: "Bluetooth"
        }
    }

    public static func infer(fromName name: String) -> HeadphoneBrand {
        let n = name.lowercased()
        if n.contains("ult wear") || n.contains("wh-") || n.contains("wf-") || n.contains("sony") || n.contains("linkbuds") { return .sony }
        if n.contains("airpods") { return .apple }
        if n.contains("beats") || n.contains("powerbeats") || n.contains("studio pro") || n.contains("solo") { return .beats }
        if n.contains("cmf") { return .cmf }
        if n.contains("nothing") || n.contains("ear (") || n.contains("headphone (1)") || n.contains("headphone (a)") { return .nothing }
        if n.contains("bose") || n.contains("quietcomfort") || n.contains("qc35") || n.contains("qc45") || n.contains("nc 700") { return .bose }
        if n.contains("px7") || n.contains("px8") || n.contains("bowers") || n.contains("b&w") { return .bowersWilkins }
        if n.contains("jbl") { return .jbl }
        if n.contains("sennheiser") || n.contains("momentum") { return .sennheiser }
        if n.contains("jabra") || n.contains("elite ") { return .jabra }
        if n.contains("soundcore") || n.contains("space one") || n.contains("liberty") { return .soundcore }
        if n.contains("shokz") || n.contains("openrun") || n.contains("openfit") { return .shokz }
        if n.contains("realme") { return .realme }
        if n.contains("galaxy buds") || n.contains("gear iconx") || n.contains("samsung") { return .samsung }
        return .unknown
    }
}

public enum DeviceFormFactor: String, Codable, CaseIterable, Sendable {
    case overEar
    case earbuds
    case speaker
    case headset

    public var symbolName: String {
        switch self {
        case .overEar: "headphones"
        case .earbuds: "earbuds"
        case .speaker: "hifispeaker.fill"
        case .headset: "headphones"
        }
    }

    /// Infers form factor from Bluetooth minor device class (Audio/Video major class 0x04) and device name hints.
    public static func infer(name: String, minorClass: UInt32? = nil) -> DeviceFormFactor {
        let n = name.lowercased()
        if n.contains("speaker") || n.contains("sound outdoor") || n.contains("soundbar") || n.contains("homepod")
            || n.contains("boom") || n.contains("flip") || n.contains("charge ") || n.contains("obage") || n.contains("5.1") {
            return .speaker
        }
        if n.contains("airpods max") { return .overEar }
        if n.contains("airpods") || n.contains("buds") || n.contains("wf-") || n.contains("ear (")
            || n.contains("earbuds") || n.contains("pods") || n.contains("freebuds") || n.contains("tws")
            || n.contains("powerbeats") || n.contains("beats fit") || n.contains("beats studio buds") {
            return .earbuds
        }
        if n.contains("ult wear") || n.contains("wh-") || n.contains("headphone") || n.contains("quietcomfort")
            || n.contains("px7") || n.contains("px8") || n.contains("momentum") || n.contains("solo") || n.contains("studio") {
            return .overEar
        }
        if let minor = minorClass {
            switch minor {
            case 0x05, 0x08, 0x09, 0x0A: return .speaker // Loudspeaker, Portable Audio, Car Audio, Set-top
            case 0x06: return .overEar                   // Headphones
            case 0x01, 0x02: return .headset             // Wearable Headset, Hands-free
            default: break
            }
        }
        return .overEar
    }
}

public struct DeviceIdentity: Codable, Hashable, Sendable {
    public let displayName: String
    public let manufacturer: String?
    public let model: String?
    public let bluetoothAddress: String?
    public let firmwareVersion: String?
    public let brand: HeadphoneBrand
    public let formFactor: DeviceFormFactor

    public init(
        displayName: String,
        manufacturer: String? = nil,
        model: String? = nil,
        bluetoothAddress: String? = nil,
        firmwareVersion: String? = nil,
        brand: HeadphoneBrand = .unknown,
        formFactor: DeviceFormFactor? = nil
    ) {
        self.displayName = displayName
        self.manufacturer = manufacturer
        self.model = model
        self.bluetoothAddress = bluetoothAddress
        self.firmwareVersion = firmwareVersion
        self.brand = brand == .unknown ? HeadphoneBrand.infer(fromName: displayName) : brand
        self.formFactor = formFactor ?? DeviceFormFactor.infer(name: displayName)
    }
}
