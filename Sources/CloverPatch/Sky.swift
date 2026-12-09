import Foundation

/// "Follow the Time of Day": which light the patch is in right now, from local sunrise and sunset.
/// The place comes from the Mac's time zone (the city it is named for, in the system's zone table),
/// so no location permission is needed: close enough for the sun's times, within half an hour or so.
enum Sky {
    /// The light at a moment: a blend of two day lights, and how far into Night it is (0–1).
    struct Now: Equatable { var from: String; var to: String; var k: Float; var night: Float }

    /// A fixed light (not following the time).
    static func fixed(_ light: String) -> Now {
        light == "Night" ? Now(from: "Dusk", to: "Dusk", k: 0, night: 1) : Now(from: light, to: light, k: 0, night: 0)
    }

    static func now(_ date: Date = Date()) -> Now {
        guard let (rise, set) = sunTimes(on: date) else {
            // the sun doesn't rise or set today (far north or south)
            return polarDay(date) ? fixed("Morning") : fixed("Night")
        }
        let m = { (d: Date) in Float(date.timeIntervalSince(d) / 60) }   // minutes since
        let r = m(rise), s = m(set)
        func ease(_ x: Float, _ a: Float, _ b: Float) -> Float { let u = min(1, max(0, (x - a) / (b - a))); return u * u * (3 - 2 * u) }
        // dawn: Night lifts into Morning
        if r < 20 { return Now(from: "Morning", to: "Morning", k: 0, night: 1 - ease(r, -40, 20)) }
        // the day: Morning, then Golden hour, then Dusk around sunset
        if s < -120 { return fixed("Morning") }
        if s < -60 { return Now(from: "Morning", to: "Golden hour", k: ease(s, -120, -60), night: 0) }
        if s < -25 { return fixed("Golden hour") }
        if s < 5 { return Now(from: "Golden hour", to: "Dusk", k: ease(s, -25, 5), night: 0) }
        // evening: Dusk deepens into Night
        return Now(from: "Dusk", to: "Dusk", k: 0, night: ease(s, 25, 65))
    }

    // MARK: - the sun

    private static var cached: (day: Int, times: (Date, Date)?)?

    /// Today's sunrise and sunset here (nil when the sun stays up or down all day).
    static func sunTimes(on date: Date) -> (Date, Date)? {
        let cal = Calendar.current
        let day = cal.ordinality(of: .day, in: .era, for: date) ?? 0
        if let c = cached, c.day == day { return c.times }
        let t = compute(date)
        cached = (day, t)
        return t
    }

    private static func compute(_ date: Date) -> (Date, Date)? {
        let (lat, lon) = place()
        let ha = hourAngle(date, lat)
        guard ha > 0, ha < .pi else { return nil }
        let (eq, _) = solar(date)
        let noonUTC = utcMidnight(date)
        let rise = 720 - 4 * (lon + ha * 180 / .pi) - eq, set = 720 - 4 * (lon - ha * 180 / .pi) - eq
        return (noonUTC.addingTimeInterval(rise * 60), noonUTC.addingTimeInterval(set * 60))
    }

    private static func polarDay(_ date: Date) -> Bool { hourAngle(date, place().0) >= .pi }

    /// The sunrise hour angle (radians): 0 if the sun never rises, π if it never sets.
    private static func hourAngle(_ date: Date, _ lat: Double) -> Double {
        let (_, decl) = solar(date), phi = lat * .pi / 180
        let x = cos(90.833 * .pi / 180) / (cos(phi) * cos(decl)) - tan(phi) * tan(decl)
        return acos(min(1, max(-1, x)))
    }

    /// NOAA's approximations: the equation of time (minutes) and the sun's declination (radians).
    private static func solar(_ date: Date) -> (Double, Double) {
        var utc = Calendar(identifier: .gregorian); utc.timeZone = TimeZone(identifier: "UTC")!
        let n = Double(utc.ordinality(of: .day, in: .year, for: localNoon(date)) ?? 1)
        let g = 2 * Double.pi / 365 * (n - 1)
        let eq = 229.18 * (0.000075 + 0.001868 * cos(g) - 0.032077 * sin(g) - 0.014615 * cos(2 * g) - 0.040849 * sin(2 * g))
        let decl = 0.006918 - 0.399912 * cos(g) + 0.070257 * sin(g) - 0.006758 * cos(2 * g) + 0.000907 * sin(2 * g)
            - 0.002697 * cos(3 * g) + 0.00148 * sin(3 * g)
        return (eq, decl)
    }

    private static func localNoon(_ date: Date) -> Date {
        Calendar.current.date(bySettingHour: 12, minute: 0, second: 0, of: date) ?? date
    }

    /// Midnight UTC at the start of the UTC day holding today's local noon.
    private static func utcMidnight(_ date: Date) -> Date {
        var utc = Calendar(identifier: .gregorian); utc.timeZone = TimeZone(identifier: "UTC")!
        return utc.startOfDay(for: localNoon(date))
    }

    private static var placeCache: (Double, Double)?

    /// Latitude and longitude (degrees, east positive) of the time zone's city.
    static func place() -> (Double, Double) {
        if let p = placeCache { return p }
        let tz = TimeZone.current
        var p = (40.0, Double(tz.secondsFromGMT()) / 240)   // fallback: on the zone's meridian
        if let tab = try? String(contentsOfFile: "/usr/share/zoneinfo/zone.tab", encoding: .utf8) {
            for line in tab.split(separator: "\n") where !line.hasPrefix("#") {
                let f = line.split(separator: "\t")
                if f.count >= 3, f[2] == tz.identifier, let c = coords(String(f[1])) { p = c; break }
            }
        }
        placeCache = p
        return p
    }

    /// "+404251-0740023" or "+4339-07923" (ISO 6709) to degrees.
    private static func coords(_ s: String) -> (Double, Double)? {
        guard let split = s.dropFirst().firstIndex(where: { $0 == "+" || $0 == "-" }) else { return nil }
        func deg(_ part: Substring, _ degDigits: Int) -> Double? {
            let sign: Double = part.first == "-" ? -1 : 1
            let d = Array(part.dropFirst())
            guard d.count >= degDigits + 2, let dd = Double(String(d[0..<degDigits])), let mm = Double(String(d[degDigits..<degDigits + 2])) else { return nil }
            let ss = d.count >= degDigits + 4 ? Double(String(d[(degDigits + 2)..<(degDigits + 4)])) ?? 0 : 0
            return sign * (dd + mm / 60 + ss / 3600)
        }
        guard let lat = deg(s[s.startIndex..<split], 2), let lon = deg(s[split...], 3) else { return nil }
        return (lat, lon)
    }
}
