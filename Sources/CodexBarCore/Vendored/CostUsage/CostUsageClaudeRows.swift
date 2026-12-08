import Foundation

extension CostUsageScanner {
    /// Keep a transcript's rows in a contiguous buffer, with repeating text stored once.
    /// Reconciliation and repricing can still recover the exact fields and original row order.
    struct ClaudeStoredRows: RandomAccessCollection, Codable {
        private struct Row {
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

            init(_ row: ClaudeUsageRow, intern: (String?) -> Int32) {
                self.day = intern(row.dayKey)
                self.model = intern(row.model)
                self.session = intern(row.sessionId)
                self.message = intern(row.messageId)
                self.request = intern(row.requestId)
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
        }

        private struct Builder {
            var rows: [Row] = []
            var strings: [String] = []
            var indices: [String: Int32] = [:]

            mutating func append(_ row: ClaudeUsageRow) {
                // Copy the indices into the row before mutating the row buffer.
                let packed = Row(row) { self.intern($0) }
                self.rows.append(packed)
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

        init(_ rows: [ClaudeUsageRow]) {
            var builder = Builder()
            builder.rows.reserveCapacity(rows.count)
            for row in rows { builder.append(row) }
            self.rows = builder.rows
            self.strings = builder.strings
        }

        init(from decoder: Decoder) throws {
            // Preserve the on-disk representation and migrate legacy JSON one row at a time.
            var container = try decoder.unkeyedContainer()
            var builder = Builder()
            builder.rows.reserveCapacity(container.count ?? 0)
            while !container.isAtEnd {
                try builder.append(container.decode(ClaudeUsageRow.self))
            }
            self.rows = builder.rows
            self.strings = builder.strings
        }

        func encode(to encoder: Encoder) throws {
            var container = encoder.unkeyedContainer()
            for row in self { try container.encode(row) }
        }

        var startIndex: Int { self.rows.startIndex }
        var endIndex: Int { self.rows.endIndex }

        subscript(index: Int) -> ClaudeUsageRow {
            let row = self.rows[index]
            return ClaudeUsageRow(
                dayKey: self.strings[Int(row.day)],
                model: self.strings[Int(row.model)],
                sessionId: self.text(row.session),
                messageId: self.text(row.message),
                requestId: self.text(row.request),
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

        private func text(_ index: Int32) -> String? {
            index < 0 ? nil : self.strings[Int(index)]
        }
    }
}
