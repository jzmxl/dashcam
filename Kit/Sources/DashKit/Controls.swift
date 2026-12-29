import Foundation

/// One camera setting the app can change.
public struct Control: Sendable, Identifiable {
    public struct Choice: Sendable, Hashable { public let name: String, value: String }
    public let id: String, title: String, note: String, choices: [Choice]
    let cgi: String, key: String
    /// Names the camera might use for this in its own list of settings.
    let seen: [String]

    private static let onOff = [Choice(name: "Off", value: "0"), Choice(name: "On", value: "1")]
    private static let levels = [Choice(name: "Low", value: "1"), Choice(name: "Medium", value: "2"), Choice(name: "High", value: "3")]
    public static let all: [Control] = [
        .init(id: "split", title: "Clip length", note: "", choices: [.init(name: "1 min", value: "60"), .init(name: "2 min", value: "120"), .init(name: "3 min", value: "180")], cgi: "setsplittime.cgi", key: "splittime", seen: ["splittime", "split_time"]),
        .init(id: "crash", title: "Crash sensitivity", note: "How hard a knock locks a clip while driving.", choices: [.init(name: "Off", value: "0")] + levels, cgi: "setcollision.cgi", key: "level", seen: ["collision", "collision_level", "gsensor"]),
        .init(id: "park", title: "Parking knock detection", note: "", choices: onOff, cgi: "setparkingenable.cgi", key: "collision_detection_enable", seen: ["collision_detection_enable"]),
        .init(id: "parksens", title: "Parking knock sensitivity", note: "", choices: levels, cgi: "setparkingsens.cgi", key: "collision_detection_sens", seen: ["collision_detection_sens"]),
        .init(id: "motion", title: "Parking motion detection", note: "", choices: onOff, cgi: "setparkingactivityenable.cgi", key: "parking_activity_enable", seen: ["parking_activity_enable"]),
        .init(id: "motionsens", title: "Parking motion sensitivity", note: "", choices: levels, cgi: "setparkingactivitysens.cgi", key: "parking_activity_sens", seen: ["parking_activity_sens"]),
        .init(id: "wifi", title: "Wi-Fi on at start-up", note: "Lets the app connect without touching the camera.", choices: onOff, cgi: "setwifiboot.cgi", key: "enable", seen: ["wifiboot", "wifi_boot", "enablewifi"]),
        .init(id: "stamp", title: "Speed and location stamp", note: "Printed on the video itself.", choices: onOff, cgi: "setgpswatermarkctrl.cgi", key: "enable", seen: ["gpswatermark", "gps_watermark", "gpswatermarkctrl"]),
        .init(id: "hdr", title: "HDR", note: "", choices: onOff, cgi: "setwdr.cgi", key: "enable", seen: ["wdr", "hdr"]),
        .init(id: "mute", title: "Mute the camera's voice", note: "", choices: onOff, cgi: "setspeakermute.cgi", key: "volum_mute_enable", seen: ["volum_mute_enable"]),
        .init(id: "sound", title: "Record sound", note: "Some 70mai models use this the other way round, so play your next clip to check.", choices: onOff, cgi: "setaudioin.cgi", key: "enable", seen: ["audioin", "audio_in", "audioinenable"]),
    ]

    public func current(in menu: [String: String]) -> String? {
        for s in seen { if let v = menu.first(where: { $0.key.lowercased() == s })?.value { return v } }
        return nil
    }
}

extension Camera {
    public enum Change: Sendable { case confirmed, unseen }

    /// Everything the camera says about its settings.
    public func menu() async throws -> [String: String] { Camera.flat(try await call("getAllMenu.cgi").text) }

    static func flat(_ text: String) -> [String: String] {
        var out: [String: String] = [:]
        func walk(_ v: Any, _ key: String) {
            if let d = v as? [String: Any] { for (k, x) in d { walk(x, k) } } else if let a = v as? [Any] { for x in a { walk(x, key) } } else if !key.isEmpty { out[key] = "\(v)" }
        }
        let tidy = text.replacingOccurrences(of: ",\\s*([\\]}])", with: "$1", options: .regularExpression)
        if let j = try? JSONSerialization.jsonObject(with: Data(tidy.utf8)) { walk(j, "") }
        out["ResultCode"] = nil
        return out
    }

    /// Changes a setting, then looks at the camera's own list to see whether it took.
    public func set(_ c: Control, _ value: String) async throws -> Change { try await change(c.cgi, [(c.key, value)], c, value) }

    private func change(_ cgi: String, _ params: [(String, String)], _ c: Control?, _ value: String) async throws -> Change {
        let before = try? await menu()
        try await call(cgi, params)
        try await Task.sleep(nanoseconds: 500_000_000)
        guard let after = try? await menu() else { return .unseen }
        if let c = c, let now = c.current(in: after) { return now == value ? .confirmed : .unseen }
        return before != nil && before != after ? .confirmed : .unseen
    }

    /// The resolutions this camera itself lists, and the one in use. Empty when it doesn't say, because a wrong one could stop it recording.
    public func resolutions() async -> (now: String?, choices: [String]) {
        let now = (try? await call("getparameter.cgi", [("workmode", "0"), ("type", "0")]))?.value("value")
        let text = (try? await call("getcapability.cgi"))?.text ?? ""
        var out: [String] = []
        if let re = try? NSRegularExpression(pattern: "\\d{3,4}x\\d{3,4}P\\d{2}") {
            for m in re.matches(in: text, range: NSRange(text.startIndex..., in: text)) { if let r = Range(m.range, in: text), !out.contains(String(text[r])) { out.append(String(text[r])) } }
        }
        return (now, out)
    }
    public func setResolution(_ v: String) async throws -> Change {
        guard await resolutions().choices.contains(v) else { throw CameraError.notSupported }
        let codec = (try? await call("getparameter.cgi", [("workmode", "0"), ("type", "0")]))?.value("videoencode") ?? "hevc"
        try await call("setparameter.cgi", [("workmode", "0"), ("type", "0"), ("value", v), ("videoencode", codec)])
        try await Task.sleep(nanoseconds: 800_000_000)
        return await resolutions().now == v ? .confirmed : .unseen
    }

    /// Sets the camera's clock to this phone's time.
    public func syncClock(_ now: Date = Date()) async throws {
        let f = DateFormatter(); f.locale = Locale(identifier: "en_US_POSIX"); f.dateFormat = "yyyyMMddHHmmss"
        try await call("setsystime.cgi", [("time", f.string(from: now))])
    }

    /// Nil when the camera doesn't say.
    public func isRecording() async -> Bool? {
        guard let r = try? await call("getdvrstate.cgi") else { return nil }
        for (k, v) in Camera.flat(r.text) where ["recstate", "rec_state", "record", "recording", "dvrstate", "state", "rec"].contains(k.lowercased()) {
            if ["1", "on", "start", "recording", "true"].contains(v.lowercased()) { return true }
            if ["0", "off", "stop", "stopped", "idle", "false"].contains(v.lowercased()) { return false }
        }
        return nil
    }

    /// Deletes one recording from the card, then checks that it has gone.
    public func delete(_ f: CamFile) async throws {
        // Slashes may go as they are. Some firmware is said to want them encoded, so that's the second try.
        do { try await call("delete.cgi", [("path", f.trimmedFolder), ("name", f.name)]) }
        catch CameraError.refused {
            let path = f.trimmedFolder.replacingOccurrences(of: "/", with: "%2F")
            try await call("delete.cgi", [("path", path), ("name", f.name)])
        }
        if let r = try? await bytes(f.path, 0..<2), r.data.count > 0 { throw CameraError.badReply }
    }
}
