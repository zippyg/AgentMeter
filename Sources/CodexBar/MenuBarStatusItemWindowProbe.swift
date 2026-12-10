import AppKit
import CoreGraphics
import Foundation

struct MenuBarStatusItemWindowSnapshot: Equatable, Sendable, CustomStringConvertible {
    let name: String
    let ownerName: String
    let bounds: CGRect
    let isOnscreen: Bool
    let displayBounds: CGRect?

    var isWithinDisplayBounds: Bool {
        guard let displayBounds else { return false }
        return displayBounds.contains(self.bounds)
    }

    var isTahoeBlockedProxy: Bool {
        (self.ownerName == "Control Center" || self.ownerName == "Control Centre")
            && self.isOnscreen
            && abs(self.bounds.minX) <= 1
            && self.bounds.maxY <= 0
            && self.bounds.width > 0
            && self.bounds.height > 0
            && !self.isWithinDisplayBounds
    }

    var description: String {
        let display = self.displayBounds.map {
            "display=\(Int($0.minX)),\(Int($0.minY)) \(Int($0.width))x\(Int($0.height))"
        } ?? "display=nil"
        return "name=\(self.name),owner=\(self.ownerName),x=\(Int(self.bounds.minX)),"
            + "w=\(Int(self.bounds.width)),onscreen=\(self.isOnscreen),"
            + "withinDisplay=\(self.isWithinDisplayBounds),\(display)"
    }
}

enum MenuBarStatusItemWindowProbe {
    @MainActor
    static func snapshots(matching names: Set<String>) -> [MenuBarStatusItemWindowSnapshot] {
        self.snapshots(
            matching: names,
            displayBounds: NSScreen.screens.map(\.frame))
    }

    /// Scans WindowServer's `CFArray` directly via CoreFoundation so non-matching windows avoid
    /// bridging hundreds of `NSDictionary` entries into Swift dictionaries on every watchdog tick.
    static func snapshots(
        matching names: Set<String>,
        displayBounds: [CGRect])
        -> [MenuBarStatusItemWindowSnapshot]
    {
        guard !names.isEmpty,
              let windowList = CGWindowListCopyWindowInfo([.optionAll], kCGNullWindowID)
        else { return [] }
        let count = CFArrayGetCount(windowList)
        guard count > 0 else { return [] }

        let nameKey = Unmanaged.passUnretained(kCGWindowName).toOpaque()
        let boundsKey = Unmanaged.passUnretained(kCGWindowBounds).toOpaque()
        let ownerKey = Unmanaged.passUnretained(kCGWindowOwnerName).toOpaque()
        let onscreenKey = Unmanaged.passUnretained(kCGWindowIsOnscreen).toOpaque()

        var results: [MenuBarStatusItemWindowSnapshot] = []
        results.reserveCapacity(names.count)
        for index in 0..<count {
            guard let rawDict = CFArrayGetValueAtIndex(windowList, index) else { continue }
            let dict = unsafeBitCast(rawDict, to: CFDictionary.self)
            guard let rawName = CFDictionaryGetValue(dict, nameKey) else { continue }
            let cfName = unsafeBitCast(rawName, to: CFTypeRef.self)
            guard CFGetTypeID(cfName) == CFStringGetTypeID(),
                  let name = cfName as? String,
                  names.contains(name)
            else { continue }

            guard let rawBounds = CFDictionaryGetValue(dict, boundsKey) else { continue }
            let cfBounds = unsafeBitCast(rawBounds, to: CFTypeRef.self)
            guard CFGetTypeID(cfBounds) == CFDictionaryGetTypeID() else { continue }
            var bounds = CGRect.zero
            guard CGRectMakeWithDictionaryRepresentation(unsafeBitCast(cfBounds, to: CFDictionary.self), &bounds) else {
                continue
            }

            let ownerName: String = if let rawOwner = CFDictionaryGetValue(dict, ownerKey),
                                       let owner = unsafeBitCast(rawOwner, to: CFTypeRef.self) as? String
            {
                owner
            } else {
                "unknown"
            }
            let isOnscreen: Bool = if let rawOnscreen = CFDictionaryGetValue(dict, onscreenKey),
                                      let flag = unsafeBitCast(rawOnscreen, to: CFTypeRef.self) as? NSNumber
            {
                flag.boolValue
            } else {
                false
            }
            results.append(MenuBarStatusItemWindowSnapshot(
                name: name,
                ownerName: ownerName,
                bounds: bounds,
                isOnscreen: isOnscreen,
                displayBounds: displayBounds.first { $0.intersects(bounds) }))
        }
        return results
    }

    static func snapshots(
        matching names: Set<String>,
        windowInfo: [[String: Any]],
        displayBounds: [CGRect])
        -> [MenuBarStatusItemWindowSnapshot]
    {
        guard !names.isEmpty else { return [] }
        return windowInfo.compactMap { record in
            self.snapshot(record: record, matching: names, displayBounds: displayBounds)
        }
    }

    private static func snapshot(
        record: [String: Any],
        matching names: Set<String>,
        displayBounds: [CGRect])
        -> MenuBarStatusItemWindowSnapshot?
    {
        guard let name = record[kCGWindowName as String] as? String,
              names.contains(name),
              let bounds = self.bounds(record[kCGWindowBounds as String])
        else { return nil }
        let ownerName = record[kCGWindowOwnerName as String] as? String ?? "unknown"
        let isOnscreen = (record[kCGWindowIsOnscreen as String] as? NSNumber)?.boolValue
            ?? record[kCGWindowIsOnscreen as String] as? Bool
            ?? false
        return MenuBarStatusItemWindowSnapshot(
            name: name,
            ownerName: ownerName,
            bounds: bounds,
            isOnscreen: isOnscreen,
            displayBounds: displayBounds.first { $0.intersects(bounds) })
    }

    private static func bounds(_ value: Any?) -> CGRect? {
        guard let dictionary = value as? [String: Any],
              let x = self.double(dictionary["X"]),
              let y = self.double(dictionary["Y"]),
              let width = self.double(dictionary["Width"]),
              let height = self.double(dictionary["Height"])
        else { return nil }
        return CGRect(x: x, y: y, width: width, height: height)
    }

    private static func double(_ value: Any?) -> Double? {
        switch value {
        case let number as NSNumber:
            number.doubleValue
        case let double as Double:
            double
        case let int as Int:
            Double(int)
        case let cgFloat as CGFloat:
            Double(cgFloat)
        default:
            nil
        }
    }
}
