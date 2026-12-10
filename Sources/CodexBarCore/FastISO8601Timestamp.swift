import Foundation

/// High-speed, zero-allocation ASCII ISO-8601 timestamp and calendar-day utilities.
package enum FastISO8601Timestamp {
    /// Parses an ISO-8601 date-time string directly from UTF-8 bytes.
    ///
    /// Supports `YYYY-MM-DDT...` (and optionally space separator), arbitrary fractional second digits,
    /// and `Z` / `±HH:MM` / `±HHMM` offsets (or implicit UTC when `defaultUTCIfNoOffset` is true).
    package static func parseEpochSeconds(
        _ raw: String,
        trimWhitespace: Bool = false,
        allowSpaceSeparator: Bool = false,
        defaultUTCIfNoOffset: Bool = false) -> TimeInterval?
    {
        raw.utf8.withContiguousStorageIfAvailable { buffer in
            self.parseEpochSeconds(
                bytes: buffer,
                trimWhitespace: trimWhitespace,
                allowSpaceSeparator: allowSpaceSeparator,
                defaultUTCIfNoOffset: defaultUTCIfNoOffset)
        } ?? {
            let array = Array(raw.utf8)
            return array.withUnsafeBufferPointer { buffer in
                self.parseEpochSeconds(
                    bytes: buffer,
                    trimWhitespace: trimWhitespace,
                    allowSpaceSeparator: allowSpaceSeparator,
                    defaultUTCIfNoOffset: defaultUTCIfNoOffset)
            }
        }()
    }

    package static func parseDate(
        _ raw: String,
        trimWhitespace: Bool = false,
        allowSpaceSeparator: Bool = false,
        defaultUTCIfNoOffset: Bool = false) -> Date?
    {
        self.parseEpochSeconds(
            raw,
            trimWhitespace: trimWhitespace,
            allowSpaceSeparator: allowSpaceSeparator,
            defaultUTCIfNoOffset: defaultUTCIfNoOffset)
            .map(Date.init(timeIntervalSince1970:))
    }

    private static func parseEpochSeconds(
        bytes: UnsafeBufferPointer<UInt8>,
        trimWhitespace: Bool,
        allowSpaceSeparator: Bool,
        defaultUTCIfNoOffset: Bool) -> TimeInterval?
    {
        var start = 0
        var end = bytes.count
        if trimWhitespace {
            while start < end, self.isASCIIWhitespace(bytes[start]) { start += 1 }
            while end > start, self.isASCIIWhitespace(bytes[end - 1]) { end -= 1 }
        }
        let count = end - start
        // Minimum length: "YYYY-MM-DDTHH:MM:SS" = 19 (or 20 with Z)
        guard count >= 19 else { return nil }

        guard bytes[start + 4] == 0x2D, // '-'
              bytes[start + 7] == 0x2D, // '-'
              bytes[start + 13] == 0x3A, // ':'
              bytes[start + 16] == 0x3A // ':'
        else { return nil }

        let sep = bytes[start + 10]
        if sep != 0x54 && sep != 0x74 { // 'T' or 't'
            guard allowSpaceSeparator, sep == 0x20 else { return nil }
        }

        guard let year = self.parse4(bytes, at: start),
              let month = self.parse2(bytes, at: start + 5),
              let day = self.parse2(bytes, at: start + 8),
              let hour = self.parse2(bytes, at: start + 11),
              let minute = self.parse2(bytes, at: start + 14),
              let second = self.parse2(bytes, at: start + 17)
        else { return nil }

        guard (1...12).contains(month),
              (1...self.daysInMonth(year: year, month: month)).contains(day),
              (0...23).contains(hour),
              (0...59).contains(minute),
              (0...59).contains(second)
        else { return nil }

        var idx = start + 19
        var microseconds = 0
        if idx < end, bytes[idx] == 0x2E { // '.'
            idx += 1
            let fracStart = idx
            var digitsConsumed = 0
            var multiplier = 100_000
            while idx < end {
                let b = bytes[idx]
                guard b >= 0x30, b <= 0x39 else { break }
                // Truncate sub-microsecond digits instead of rounding so e.g. `.999999999`
                // never rounds up into the following second or calendar day.
                if digitsConsumed < 6 {
                    microseconds += Int(b - 0x30) * multiplier
                    multiplier /= 10
                    digitsConsumed += 1
                }
                idx += 1
            }
            guard idx > fracStart else { return nil }
        }

        var offsetSeconds = 0
        if idx == end {
            guard defaultUTCIfNoOffset else { return nil }
        } else {
            let tz = bytes[idx]
            if tz == 0x5A || tz == 0x7A { // 'Z' or 'z'
                idx += 1
                guard idx == end else { return nil }
            } else if tz == 0x2B || tz == 0x2D { // '+' or '-'
                let sign = tz == 0x2B ? 1 : -1
                idx += 1
                guard idx + 2 <= end, let tzHours = self.parse2(bytes, at: idx), tzHours <= 23 else { return nil }
                idx += 2
                var tzMinutes = 0
                if idx < end {
                    if bytes[idx] == 0x3A { // ':'
                        idx += 1
                        guard idx + 2 == end, let mins = self.parse2(bytes, at: idx), mins <= 59 else { return nil }
                        tzMinutes = mins
                        idx += 2
                    } else {
                        guard idx + 2 == end, let mins = self.parse2(bytes, at: idx), mins <= 59 else { return nil }
                        tzMinutes = mins
                        idx += 2
                    }
                }
                guard idx == end else { return nil }
                offsetSeconds = sign * (tzHours * 3600 + tzMinutes * 60)
            } else {
                return nil
            }
        }

        let days = self.daysFromCivil(year: year, month: month, day: day)
        let wholeSeconds = days * 86400 + Int64(hour * 3600 + minute * 60 + second - offsetSeconds)
        let base = Double(wholeSeconds)
        guard microseconds > 0 else { return base }
        let combined = base + Double(microseconds) / 1_000_000.0
        let nextSecond = Double(wholeSeconds + 1)
        return combined >= nextSecond ? nextSecond.nextDown : combined
    }

    @inline(__always)
    package static func daysFromCivil(year: Int, month: Int, day: Int) -> Int64 {
        let y = month <= 2 ? year - 1 : year
        let era = (y >= 0 ? y : y - 399) / 400
        let yoe = y - era * 400
        let m = month + (month > 2 ? -3 : 9)
        let doy = (153 * m + 2) / 5 + day - 1
        let doe = yoe * 365 + yoe / 4 - yoe / 100 + doy
        return Int64(era) * 146097 + Int64(doe) - 719468
    }

    @inline(__always)
    package static func civilFromDays(_ z: Int64) -> (year: Int, month: Int, day: Int) {
        let z1 = z + 719468
        let era = (z1 >= 0 ? z1 : z1 - 146096) / 146097
        let doe = z1 - era * 146097
        let yoe = (doe - doe / 1460 + doe / 36524 - doe / 146096) / 365
        let y = yoe + era * 400
        let doy = doe - (365 * yoe + yoe / 4 - yoe / 100)
        let mp = (5 * doy + 2) / 153
        let d = doy - (153 * mp + 2) / 5 + 1
        let m = mp + (mp < 10 ? 3 : -9)
        return (Int(y + (m <= 2 ? 1 : 0)), Int(m), Int(d))
    }

    /// Formats `YYYY-MM-DD` directly from ASCII digits without `String(format:)`.
    @inline(__always)
    package static func formatDayKey(year: Int, month: Int, day: Int) -> String {
        let y = max(0, min(9999, year))
        let m = max(0, min(99, month))
        let d = max(0, min(99, day))
        let bytes: [UInt8] = [
            UInt8(0x30 + (y / 1000) % 10),
            UInt8(0x30 + (y / 100) % 10),
            UInt8(0x30 + (y / 10) % 10),
            UInt8(0x30 + y % 10),
            0x2D,
            UInt8(0x30 + (m / 10) % 10),
            UInt8(0x30 + m % 10),
            0x2D,
            UInt8(0x30 + (d / 10) % 10),
            UInt8(0x30 + d % 10),
        ]
        return String(decoding: bytes, as: UTF8.self)
    }

    /// UTC epoch day floor (`floor(epoch / 86400)`).
    @inline(__always)
    package static func utcDayIndex(from epochSeconds: TimeInterval) -> Int64 {
        Int64(floor(epochSeconds / 86400.0))
    }

    private static func daysInMonth(year: Int, month: Int) -> Int {
        switch month {
        case 1, 3, 5, 7, 8, 10, 12: 31
        case 4, 6, 9, 11: 30
        case 2:
            ((year % 4 == 0 && year % 100 != 0) || (year % 400 == 0)) ? 29 : 28
        default: 0
        }
    }

    @inline(__always)
    private static func isASCIIWhitespace(_ b: UInt8) -> Bool {
        b == 0x20 || b == 0x09 || b == 0x0A || b == 0x0D
    }

    @inline(__always)
    private static func parse2(_ bytes: UnsafeBufferPointer<UInt8>, at index: Int) -> Int? {
        let b0 = bytes[index]
        let b1 = bytes[index + 1]
        guard b0 >= 0x30, b0 <= 0x39, b1 >= 0x30, b1 <= 0x39 else { return nil }
        return Int(b0 - 0x30) * 10 + Int(b1 - 0x30)
    }

    @inline(__always)
    private static func parse4(_ bytes: UnsafeBufferPointer<UInt8>, at index: Int) -> Int? {
        let b0 = bytes[index]
        let b1 = bytes[index + 1]
        let b2 = bytes[index + 2]
        let b3 = bytes[index + 3]
        guard b0 >= 0x30, b0 <= 0x39, b1 >= 0x30, b1 <= 0x39,
              b2 >= 0x30, b2 <= 0x39, b3 >= 0x30, b3 <= 0x39
        else { return nil }
        return Int(b0 - 0x30) * 1000 + Int(b1 - 0x30) * 100 + Int(b2 - 0x30) * 10 + Int(b3 - 0x30)
    }
}

/// Caches local calendar day boundaries `[start, end)` so batch timestamp-to-dayKey conversion
/// avoids calling `Calendar.current.dateComponents` on every row.
package struct LocalDayKeyCache {
    private struct Bucket {
        let start: TimeInterval
        let end: TimeInterval
        let key: String
    }

    private let calendar: Calendar
    private var last: Bucket?
    private var buckets: [Bucket] = []

    package init(calendar: Calendar = .current) {
        self.calendar = calendar
    }

    package mutating func dayKey(forEpochSeconds epoch: TimeInterval) -> String {
        if let last = self.last, epoch >= last.start, epoch < last.end {
            return last.key
        }
        for bucket in self.buckets where epoch >= bucket.start && epoch < bucket.end {
            self.last = bucket
            return bucket.key
        }
        let date = Date(timeIntervalSince1970: epoch)
        let interval = self.calendar.dateInterval(of: .day, for: date)
        let comps = self.calendar.dateComponents([.year, .month, .day], from: date)
        let key = FastISO8601Timestamp.formatDayKey(
            year: comps.year ?? 1970,
            month: comps.month ?? 1,
            day: comps.day ?? 1)
        if let interval {
            let bucket = Bucket(
                start: interval.start.timeIntervalSince1970,
                end: interval.end.timeIntervalSince1970,
                key: key)
            self.last = bucket
            if self.buckets.count < 64 {
                self.buckets.append(bucket)
            }
        }
        return key
    }

    package mutating func dayKey(for date: Date) -> String {
        self.dayKey(forEpochSeconds: date.timeIntervalSince1970)
    }
}
