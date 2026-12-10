import Foundation

public struct AgyUsage: Decodable, Equatable, Sendable {
    public enum State: String, Decodable, Sendable {
        case ok, unparsed, failed
        case notSignedIn = "not_signed_in"
    }

    public struct Window: Decodable, Equatable, Sendable {
        public let used: Double
        public let resetsAt: Date
    }

    public struct Windows: Decodable, Equatable, Sendable {
        public let fiveHour: Window?
        public let weekly: Window?

        /// At least one window, each within 0...1: agy can report only one of them.
        var isValid: Bool {
            let present = [self.fiveHour, self.weekly].compactMap { $0 }
            return !present.isEmpty && present.allSatisfy { (0...1).contains($0.used) }
        }
    }

    public let readAt: Date?
    public let state: State
    public let windows: Windows?

    public func isStale(at now: Date) -> Bool {
        self.readAt.map { now.timeIntervalSince($0) > 30 * 60 } ?? false
    }

    public static func decode(_ data: Data) -> Self {
        guard let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            return .unavailable
        }
        let readAt = (root["read_at"] as? String).flatMap { GXSpendLedger.parseTimestamp($0) }
        let state = (root["state"] as? String).flatMap(State.init(rawValue:)) ?? .failed
        let windows: Windows? = if state == .ok, let rawWindows = root["windows"] as? [String: Any] {
            Self.decodeWindows(rawWindows)
        } else {
            nil
        }
        if state == .ok, let windows, readAt != nil, windows.isValid {
            return Self(readAt: readAt, state: .ok, windows: windows)
        }
        return Self(readAt: readAt, state: state == .ok ? .failed : state, windows: nil)
    }

    private static func decodeWindows(_ dict: [String: Any]) -> Windows? {
        func parseWindow(_ key: String) -> (valid: Bool, window: Window?) {
            guard let raw = dict[key], !(raw is NSNull) else { return (true, nil) }
            guard let obj = raw as? [String: Any],
                  let usedNum = obj["used"] as? NSNumber,
                  CFGetTypeID(usedNum) != CFBooleanGetTypeID(),
                  let resetsStr = obj["resets_at"] as? String,
                  let resetsAt = GXSpendLedger.parseTimestamp(resetsStr)
            else { return (false, nil) }
            let used = usedNum.doubleValue
            guard used.isFinite else { return (false, nil) }
            return (true, Window(used: used, resetsAt: resetsAt))
        }

        let fiveHour = parseWindow("five_hour")
        guard fiveHour.valid else { return nil }
        let weekly = parseWindow("weekly")
        guard weekly.valid else { return nil }
        return Windows(fiveHour: fiveHour.window, weekly: weekly.window)
    }

    private enum CodingKeys: String, CodingKey {
        case readAt, state, windows
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.readAt = try? container.decode(Date.self, forKey: .readAt)
        let state = (try? container.decode(State.self, forKey: .state)) ?? .failed
        let windows = state == .ok ? try? container.decode(Windows.self, forKey: .windows) : nil
        if state == .ok, let windows, self.readAt != nil, windows.isValid {
            self.state = .ok
            self.windows = windows
        } else {
            self.state = state == .ok ? .failed : state
            self.windows = nil
        }
    }

    private static let unavailable = Self(readAt: nil, state: .failed, windows: nil)

    private init(readAt: Date?, state: State, windows: Windows?) {
        self.readAt = readAt
        self.state = state
        self.windows = windows
    }

    public struct Cache {
        private var file: URL?
        private var modifiedAt: Date?
        private var reading: AgyUsage?

        public init() {}

        public mutating func load(from url: URL) -> AgyUsage? {
            let attributes: [FileAttributeKey: Any]
            do {
                attributes = try FileManager.default.attributesOfItem(atPath: url.path)
            } catch let error as CocoaError where error.code == .fileNoSuchFile || error.code == .fileReadNoSuchFile {
                self = Self()
                return nil
            } catch {
                return .unavailable
            }
            let modifiedAt = attributes[.modificationDate] as? Date
            if let modifiedAt, self.file == url, self.modifiedAt == modifiedAt {
                return self.reading
            }
            guard let data = try? Data(contentsOf: url) else { return .unavailable }
            let reading = AgyUsage.decode(data)
            self.file = url
            self.modifiedAt = modifiedAt
            self.reading = reading
            return reading
        }
    }
}
