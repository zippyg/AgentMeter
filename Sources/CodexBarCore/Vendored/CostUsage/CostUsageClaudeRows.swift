import Foundation

extension CodingUserInfoKey {
    static let claudeIdentifierArena = Self(rawValue: "agentmeter.claude.identifierArena")!
    static let claudeIdentifierOffset = Self(rawValue: "agentmeter.claude.identifierOffset")!
}

extension CostUsageScanner {
    /// Keep a transcript's rows in a contiguous buffer. The warm cache maps identifier bytes
    /// from disk and uses digests to look up candidates before comparing the original text.
    struct ClaudeStoredRows: RandomAccessCollection, Codable {
        private struct Row: Codable {
            let day: Int32
            let model: Int32
            let session: Int32
            let message: Int32
            let request: Int32
            let account: Int32
            let timestamp: Int64?
            let input: Int
            let cacheRead: Int
            let cacheCreate: Int
            let cacheCreate1h: Int?
            let output: Int
            let costNanos: Int
            let costPriced: Bool?
            let isSidechain: Bool
            let pathRole: ClaudePathRole

            init(_ row: ClaudeUsageRow, message: Int32, request: Int32, intern: (String?) -> Int32) {
                self.day = intern(row.dayKey)
                self.model = intern(row.model)
                self.session = intern(row.sessionId)
                self.message = message
                self.request = request
                self.account = intern(row.account)
                self.timestamp = row.timestampUnixMs
                self.input = row.input
                self.cacheRead = row.cacheRead
                self.cacheCreate = row.cacheCreate
                self.cacheCreate1h = row.cacheCreate1h
                self.output = row.output
                self.costNanos = row.costNanos
                self.costPriced = row.costPriced
                self.isSidechain = row.isSidechain
                self.pathRole = row.pathRole
            }

            // The cache only needs the values. An unkeyed row keeps its JSON parse table
            // small even for long transcripts with tens of thousands of messages.
            init(from decoder: Decoder) throws {
                var fields = try decoder.unkeyedContainer()
                self.day = try fields.decode(Int32.self)
                self.model = try fields.decode(Int32.self)
                self.session = try fields.decode(Int32.self)
                self.message = try fields.decode(Int32.self)
                self.request = try fields.decode(Int32.self)
                self.account = try fields.decode(Int32.self)
                self.timestamp = try fields.decode(Int64?.self)
                self.input = try fields.decode(Int.self)
                self.cacheRead = try fields.decode(Int.self)
                self.cacheCreate = try fields.decode(Int.self)
                self.cacheCreate1h = try fields.decode(Int?.self)
                self.output = try fields.decode(Int.self)
                self.costNanos = try fields.decode(Int.self)
                self.costPriced = try fields.decode(Bool?.self)
                self.isSidechain = try fields.decode(Bool.self)
                self.pathRole = try fields.decode(ClaudePathRole.self)
            }

            func encode(to encoder: Encoder) throws {
                var fields = encoder.unkeyedContainer()
                try fields.encode(self.day)
                try fields.encode(self.model)
                try fields.encode(self.session)
                try fields.encode(self.message)
                try fields.encode(self.request)
                try fields.encode(self.account)
                try fields.encode(self.timestamp)
                try fields.encode(self.input)
                try fields.encode(self.cacheRead)
                try fields.encode(self.cacheCreate)
                try fields.encode(self.cacheCreate1h)
                try fields.encode(self.output)
                try fields.encode(self.costNanos)
                try fields.encode(self.costPriced)
                try fields.encode(self.isSidechain)
                try fields.encode(self.pathRole)
            }
        }

        struct IdentifierDigest: Hashable {
            let first: Int
            let second: Int

            init(_ text: String) {
                // Use String's equality semantics, including Unicode canonical equivalence.
                // The seeds are process-local, so the cache stores the original UTF-8 only.
                var first = Hasher()
                var second = Hasher()
                second.combine(1)
                first.combine(text)
                second.combine(text)
                self.first = first.finalize()
                self.second = second.finalize()
            }
        }

        private struct Identifier {
            let range: Range<Int32>
            let digest: IdentifierDigest
        }

        private struct Builder {
            var rows: [Row] = []
            var strings: [String] = []
            var indices: [String: Int32] = [:]
            var identifiers: [Identifier] = []
            var identifierIndices: [String: Int32] = [:]
            var identifierBytes = Data()

            mutating func append(_ row: ClaudeUsageRow) {
                let message = self.internIdentifier(row.messageId)
                let request = self.internIdentifier(row.requestId)
                let packed = Row(row, message: message, request: request) { self.intern($0) }
                self.rows.append(packed)
            }

            private mutating func internIdentifier(_ text: String?) -> Int32 {
                guard let text else { return -1 }
                if let index = self.identifierIndices[text] { return index }
                let index = Int32(self.identifiers.count)
                let start = Int32(self.identifierBytes.count)
                self.identifierBytes.append(contentsOf: text.utf8)
                let range = start..<Int32(self.identifierBytes.count)
                self.identifiers.append(Identifier(range: range, digest: IdentifierDigest(text)))
                self.identifierIndices[text] = index
                return index
            }

            private mutating func intern(_ string: String?) -> Int32 {
                guard let string else { return -1 }
                if let index = self.indices[string] { return index }
                let index = Int32(self.strings.count)
                self.strings.append(string)
                self.indices[string] = index
                return index
            }
        }

        private let rows: [Row]
        private let strings: [String]
        private let identifiers: [Identifier]
        let identifierBytes: Data

        private struct CacheRecord: Codable {
            let rows: [Row]
            let strings: [String]
            let identifierRanges: [Range<Int32>]
            let identifierOffset: Int
        }

        private enum CacheError: Error { case invalidIdentifiers }

        private init(_ builder: Builder) {
            self.rows = builder.rows
            self.strings = builder.strings
            self.identifiers = builder.identifiers
            self.identifierBytes = builder.identifierBytes
        }

        init(_ rows: [ClaudeUsageRow]) {
            var builder = Builder()
            builder.rows.reserveCapacity(rows.count)
            for row in rows { builder.append(row) }
            self.init(builder)
        }

        init<S: Sequence>(keyedRows: S, unkeyedRows: [ClaudeUsageRow], count: Int)
            where S.Element == ClaudeUsageRow
        {
            var builder = Builder()
            builder.rows.reserveCapacity(count)
            for row in keyedRows { builder.append(row) }
            for row in unkeyedRows { builder.append(row) }
            self.init(builder)
        }

        init(from decoder: Decoder) throws {
            if let arena = decoder.userInfo[.claudeIdentifierArena] as? Data {
                try self.init(record: CacheRecord(from: decoder), arena: arena)
                return
            }

            // Migrate legacy JSON one row at a time.
            var container = try decoder.unkeyedContainer()
            var builder = Builder()
            builder.rows.reserveCapacity(container.count ?? 0)
            while !container.isAtEnd {
                try builder.append(container.decode(ClaudeUsageRow.self))
            }
            self.init(builder)
        }

        private init(record: CacheRecord, arena: Data) throws {
            let length = Int(record.identifierRanges.last?.upperBound ?? 0)
            guard record.identifierOffset >= 0, length >= 0, record.identifierOffset <= arena.count - length
            else { throw CacheError.invalidIdentifiers }
            let start = arena.startIndex + record.identifierOffset
            let bytes = arena[start..<(start + length)]
            let identifiers = try bytes.withUnsafeBytes { raw in
                try record.identifierRanges.map { range -> Identifier in
                    guard range.lowerBound >= 0, Int(range.upperBound) <= length,
                          let text = String(bytes: raw[Int(range.lowerBound)..<Int(range.upperBound)], encoding: .utf8)
                    else { throw CacheError.invalidIdentifiers }
                    return Identifier(range: range, digest: IdentifierDigest(text))
                }
            }
            let lastText = record.strings.count - 1
            let lastIdentifier = identifiers.count - 1
            for row in record.rows {
                guard row.day >= 0, Int(row.day) <= lastText, row.model >= 0, Int(row.model) <= lastText,
                      row.session >= -1, Int(row.session) <= lastText, row.account >= -1, Int(row.account) <= lastText,
                      row.message >= -1, Int(row.message) <= lastIdentifier, row.request >= -1, Int(row.request) <= lastIdentifier
                else { throw CacheError.invalidIdentifiers }
            }
            self.rows = record.rows
            self.strings = record.strings
            self.identifiers = identifiers
            self.identifierBytes = bytes
        }

        func encode(to encoder: Encoder) throws {
            if let offset = encoder.userInfo[.claudeIdentifierOffset] as? Int {
                try CacheRecord(
                    rows: self.rows, strings: self.strings, identifierRanges: self.identifiers.map(\.range),
                    identifierOffset: offset).encode(to: encoder)
                return
            }
            var container = encoder.unkeyedContainer()
            for row in self { try container.encode(row) }
        }

        var startIndex: Int { self.rows.startIndex }
        var endIndex: Int { self.rows.endIndex }

        subscript(index: Int) -> ClaudeUsageRow { self.row(at: index, includeIdentifiers: true) }

        func row(at index: Int, includeIdentifiers: Bool) -> ClaudeUsageRow {
            let row = self.rows[index]
            return ClaudeUsageRow(
                dayKey: self.strings[Int(row.day)],
                model: self.strings[Int(row.model)],
                sessionId: self.text(row.session),
                messageId: includeIdentifiers ? self.identifierText(row.message) : nil,
                requestId: includeIdentifiers ? self.identifierText(row.request) : nil,
                timestampUnixMs: row.timestamp,
                isSidechain: row.isSidechain,
                pathRole: row.pathRole,
                input: row.input,
                cacheRead: row.cacheRead,
                cacheCreate: row.cacheCreate,
                cacheCreate1h: row.cacheCreate1h,
                output: row.output,
                costNanos: row.costNanos,
                costPriced: row.costPriced,
                account: self.text(row.account))
        }

        func dayKey(at index: Int) -> String {
            self.strings[Int(self.rows[index].day)]
        }

        func sessionID(at index: Int) -> String? {
            self.text(self.rows[index].session)
        }

        func messageDigest(at index: Int) -> IdentifierDigest? {
            self.digest(self.rows[index].message)
        }

        func requestDigest(at index: Int) -> IdentifierDigest? {
            self.digest(self.rows[index].request)
        }

        private func digest(_ index: Int32) -> IdentifierDigest? {
            index < 0 ? nil : self.identifiers[Int(index)].digest
        }

        private func identifierText(_ index: Int32) -> String? {
            guard index >= 0 else { return nil }
            let range = self.identifiers[Int(index)].range
            return self.identifierBytes.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
                String(decoding: raw[Int(range.lowerBound)..<Int(range.upperBound)], as: UTF8.self)
            }
        }

        private func text(_ index: Int32) -> String? {
            index < 0 ? nil : self.strings[Int(index)]
        }
    }
}
