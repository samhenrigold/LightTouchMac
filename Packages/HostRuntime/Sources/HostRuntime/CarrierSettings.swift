import Foundation

/// The fake carrier network a radio board's modem offers (qemu-ios hw/misc/ios_baseband.c): what the Carrier panel
/// edits, persists per device and applies at every boot as `-global ios-baseband.<property>=…`. Synthetic values only;
/// the defaults are the 3GPP test network (MCC/MNC 001/01). The validators are the modem's own rules, so a value the
/// panel accepts is one the modem accepts.
public struct CarrierSettings: Codable, Equatable, Sendable {
    public var carrier = "Light Touch"
    /// MCC (3 digits) + MNC (2 or 3 digits).
    public var mccMNC = "00101"
    public var registered = true
    public var simPresent = true
    /// Status-bar bars, 0...5 (signalDBM maps them onto the modem's dBm).
    public var bars = 5
    /// Where the GPS receiver is. The 3GS's is part of its modem (qemu-ios ios_baseband_gps.c); every modem takes
    /// the position, and only one with a receiver (ModemStatus.hasGPS) reports it to the phone.
    /// The Mac's city until one is chosen (`place`).
    public var location: GPSLocation {
        get { place ?? .mac }
        set { place = newValue }
    }
    private var place: GPSLocation?

    public init() {}

    /// The version that draws the bars (CarrierModem), for `signalDBM`; not saved.
    public var iosVersion = ""

    /// A level each version shows as that many bars, where it has settled: iOS 4.0.1 drew the lines anew. None shows no
    /// bars while the phone is registered.
    public var signalDBM: Int {
        let levels =
            iosVersion.compare("4.0.1", options: .numeric) == .orderedAscending
            ? [-113, -103, -93, -88, -84, -63] : [-113, -109, -99, -92, -83, -63]
        return levels[max(0, min(5, bars))]
    }

    /// The modem's properties for these settings, in the order a boot applies them.
    public var properties: [(name: String, value: String)] {
        [
            ("carrier", carrier), ("mcc-mnc", mccMNC), ("registered", registered ? "on" : "off"),
            ("sim-present", simPresent ? "on" : "off"), ("signal-dbm", String(signalDBM)),
            ("gps-fix", location.fix())
        ]
    }

    /// `-global` arguments that start the modem with these settings (any board's: M68's, N88's, N90's).
    /// Each is one argv element, and -global takes everything after the first '=' as the value verbatim
    /// (no comma escaping, unlike -M), so a carrier name with a comma passes as typed.
    public var globals: [String] {
        properties.flatMap { ["-global", "ios-baseband.\($0.name)=\($0.value)"] }
    }

    public var isValid: Bool {
        Self.carrierOK(carrier) && Self.plmnOK(mccMNC) && (0...5).contains(bars) && location.isValid
    }

    // MARK: The modem's rules (ios_bb_carrier_ok, ios_bb_plmn_ok, ios_bb_sms_sender_ok)

    /// 1-32 bytes of printable ASCII-or-UTF-8, no '"' (it goes out quoted in +COPS/+XCOPS).
    public static func carrierOK(_ s: String) -> Bool {
        let bytes = Array(s.utf8)
        return !bytes.isEmpty && bytes.count <= 32 && !bytes.contains { $0 < 0x20 || $0 == 0x7F || $0 == 0x22 }
    }

    /// 5 or 6 digits: MCC + a 2- or 3-digit MNC.
    public static func plmnOK(_ s: String) -> Bool {
        (s.count == 5 || s.count == 6) && s.allSatisfy { $0.isASCII && $0.isNumber }
    }

    /// An SMS sender or caller: 1-20 digits, optionally after a '+'.
    public static func numberOK(_ s: String) -> Bool {
        let digits = s.hasPrefix("+") ? s.dropFirst() : Substring(s)
        return !digits.isEmpty && digits.count <= 20 && digits.allSatisfy { $0.isASCII && $0.isNumber }
    }

    /// An incoming SMS body: non-empty, no NUL (the modem's property is a C string), at most 160 characters,
    /// one SMS-DELIVER's worth of GSM 7-bit text.
    public static func smsTextOK(_ s: String) -> Bool { !s.isEmpty && s.count <= 160 && !s.contains("\0") }
}

extension CarrierSettings {
    private enum CodingKeys: String, CodingKey {
        case carrier, mccMNC, registered, simPresent, bars, place, location
    }

    /// The default name was "LightTouch" before 2026-10: a device saved with it takes the new default, and any other
    /// name is kept as typed.
    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let name = try c.decode(String.self, forKey: .carrier)
        carrier = name == "LightTouch" ? Self().carrier : name
        mccMNC = try c.decode(String.self, forKey: .mccMNC)
        registered = try c.decode(Bool.self, forKey: .registered)
        simPresent = try c.decode(Bool.self, forKey: .simPresent)
        bars = try c.decode(Int.self, forKey: .bars)
        // Before 2027 `location` was saved with any other change: Apple Park is no one's choice there.
        let saved = try c.decodeIfPresent(GPSLocation.self, forKey: .location)
        place = try c.decodeIfPresent(GPSLocation.self, forKey: .place) ?? (saved == .applePark ? nil : saved)
    }

    public func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(carrier, forKey: .carrier)
        try c.encode(mccMNC, forKey: .mccMNC)
        try c.encode(registered, forKey: .registered)
        try c.encode(simPresent, forKey: .simPresent)
        try c.encode(bars, forKey: .bars)
        try c.encodeIfPresent(place, forKey: .place)
    }
}

/// A position for the GPS receiver, in degrees (WGS84).
public struct GPSLocation: Codable, Equatable, Sendable {
    public var latitude: Double
    public var longitude: Double

    public init(latitude: Double, longitude: Double) {
        self.latitude = latitude
        self.longitude = longitude
    }

    public static let applePark = GPSLocation(latitude: 37.3349, longitude: -122.0090)

    /// The city of the Mac's time zone. iOS sets its zone by where it is, so a device anywhere else would leave the
    /// Mac's. Apple Park for a zone without a city (UTC).
    public static var mac: GPSLocation { city(of: TimeZone.current.identifier) ?? .applePark }

    /// The system's own table of zones: country, "+DDMM-DDDMM" or "+DDMMSS-DDDMMSS", zone, comment.
    public static func city(of zone: String) -> GPSLocation? {
        let root = URL(fileURLWithPath: "/usr/share/zoneinfo")
        guard let table = try? String(contentsOf: root.appendingPathComponent("zone.tab"), encoding: .utf8) else {
            return nil
        }
        let rows = table.split(separator: "\n").filter { !$0.hasPrefix("#") }.map { $0.split(separator: "\t") }
        func rules(_ zone: String) -> Data? { try? Data(contentsOf: root.appendingPathComponent(zone)) }
        // An older name (Asia/Calcutta) isn't in it: the zone with the same rules is.
        let row =
            rows.first { $0.count > 2 && $0[2] == zone }
            ?? rules(zone).flatMap { own in rows.first { $0.count > 2 && rules(String($0[2])) == own } }
        guard let row, let second = row[1].dropFirst().firstIndex(where: { "+-".contains($0) }) else { return nil }
        func degrees(_ text: Substring, whole: Int) -> Double? {
            let digits = text.dropFirst()
            guard let d = Double(digits.prefix(whole)), let m = Double(digits.dropFirst(whole).prefix(2)) else {
                return nil
            }
            let s = Double(digits.dropFirst(whole + 2)) ?? 0
            return (text.hasPrefix("-") ? -1 : 1) * (d + m / 60 + s / 3600)
        }
        guard let latitude = degrees(row[1][..<second], whole: 2),
            let longitude = degrees(row[1][second...], whole: 3)
        else { return nil }
        return GPSLocation(latitude: latitude, longitude: longitude)
    }

    public var isValid: Bool { abs(latitude) <= 90 && abs(longitude) <= 180 }

    /// The modem's gps-fix: "lat,lon,altitude,speed,course,accuracy" (meters, m/s, degrees or -1 for none, meters).
    public func fix(speed: Double = 0, course: Double = -1) -> String {
        String(format: "%.6f,%.6f,0,%.2f,%.1f,5", latitude, longitude, speed, course)
    }

    /// `meters` along `course` (degrees from north): flat-earth, fine for a walk of a few hundred meters.
    public func moved(meters: Double, course: Double) -> GPSLocation {
        let radians = course * .pi / 180
        let metersPerDegree = 111_320.0
        return GPSLocation(
            latitude: latitude + meters * cos(radians) / metersPerDegree,
            longitude: longitude + meters * sin(radians) / (metersPerDegree * cos(latitude * .pi / 180))
        )
    }
}

/// The modem's state as `qemu_ios_ui_modem_status` reports it (a JSON object).
public struct ModemStatus: Equatable, Sendable {
    public var carrier = "", mccMNC = "", callState = "idle", lastDialed = ""
    public var registered = false, simPresent = false
    /// The call `callState` describes is to an emergency number.
    public var emergencyCall = false
    public var signalDBM = -113, moSMSCount = 0
    /// The modem has a GPS receiver (the 3GS's), and the position it reports ("" for none).
    public var hasGPS = false, gpsFix = ""
    /// The last outgoing SMS: destination and text.
    public var lastMOSMS: (number: String, text: String)? = nil
    /// The modem's refusal of the last write, if it refused it.
    public var error: String?

    public init() {}

    public init?(json: String) {
        guard let o = (try? JSONSerialization.jsonObject(with: Data(json.utf8))) as? [String: Any] else { return nil }
        carrier = o["carrier"] as? String ?? ""
        mccMNC = o["mcc-mnc"] as? String ?? ""
        callState = o["call-state"] as? String ?? "idle"
        lastDialed = o["last-dialed"] as? String ?? ""
        registered = o["registered"] as? Bool ?? false
        simPresent = o["sim-present"] as? Bool ?? false
        emergencyCall = o["emergency-call"] as? Bool ?? false
        signalDBM = o["signal-dbm"] as? Int ?? -113
        moSMSCount = o["mo-sms-count"] as? Int ?? 0
        error = o["error"] as? String
        hasGPS = o["gps"] as? Bool ?? false
        gpsFix = o["gps-fix"] as? String ?? ""
        if let mo = o["last-mo-sms"] as? String, let bar = mo.firstIndex(of: "|"), mo.count > 1 {
            lastMOSMS = (String(mo[..<bar]), String(mo[mo.index(after: bar)...]))
        }
    }

    public static func == (a: ModemStatus, b: ModemStatus) -> Bool {
        a.carrier == b.carrier && a.mccMNC == b.mccMNC && a.callState == b.callState && a.lastDialed == b.lastDialed
            && a.registered == b.registered && a.simPresent == b.simPresent && a.emergencyCall == b.emergencyCall
            && a.signalDBM == b.signalDBM
            && a.moSMSCount == b.moSMSCount && a.error == b.error && a.hasGPS == b.hasGPS && a.gpsFix == b.gpsFix
            && a.lastMOSMS?.number == b.lastMOSMS?.number && a.lastMOSMS?.text == b.lastMOSMS?.text
    }
}
