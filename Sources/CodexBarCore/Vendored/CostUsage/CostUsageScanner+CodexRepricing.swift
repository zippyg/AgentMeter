import Foundation

extension CostUsageScanner {
    /// Each full read or append rounds some costs as a group. Keep those groups and the individual
    /// request sizes so repricing preserves both that rounding and the long-context price threshold.
    struct CodexPricingBatch: Codable {
        var days: [String: [String: Data]]
        private let priorityModels: [String]

        init(rows: [CodexUsageRow], priorityTurns: [String: CodexPriorityTurnMetadata]) {
            var values: [String: [String: [Int64]]] = [:]
            var priorityIndices: [String: Int] = [:]
            var priorityModels: [String] = []
            for row in rows {
                var priorityIndex = 0
                if let turnID = row.turnID, let priorityTurn = priorityTurns[turnID] {
                    let model = priorityTurn.model ?? ""
                    if let index = priorityIndices[model] {
                        priorityIndex = index
                    } else {
                        priorityModels.append(model)
                        priorityIndex = priorityModels.count
                        priorityIndices[model] = priorityIndex
                    }
                }
                values[row.day, default: [:]][row.model, default: []].append(contentsOf: [
                    Int64(row.input).littleEndian, Int64(row.cached).littleEndian,
                    Int64(row.output).littleEndian, Int64(priorityIndex).littleEndian,
                ])
            }
            self.days = values.mapValues { $0.mapValues { $0.withUnsafeBytes { Data($0) } } }
            self.priorityModels = priorityModels
        }

        var models: Set<String> {
            var result = Set(self.priorityModels.filter { !$0.isEmpty })
            for models in self.days.values {
                result.formUnion(models.keys)
            }
            return result
        }

        func pricingInputs() -> ([CodexUsageRow], [String: CodexPriorityTurnMetadata]) {
            var turns: [String: CodexPriorityTurnMetadata] = [:]
            for (index, model) in self.priorityModels.enumerated() {
                let id = String(index + 1)
                turns[id] = CodexPriorityTurnMetadata(turnID: id, model: model.isEmpty ? nil : model)
            }

            var rows: [CodexUsageRow] = []
            let width = MemoryLayout<Int64>.size
            for (day, models) in self.days {
                for (model, data) in models {
                    data.withUnsafeBytes { bytes in
                        for offset in stride(from: 0, to: bytes.count - bytes.count % (4 * width), by: 4 * width) {
                            func value(_ index: Int) -> Int {
                                let raw = bytes.loadUnaligned(fromByteOffset: offset + index * width, as: Int64.self)
                                return Int(Int64(littleEndian: raw))
                            }
                            let priorityIndex = value(3)
                            rows.append(CodexUsageRow(
                                day: day, model: model, turnID: priorityIndex == 0 ? nil : String(priorityIndex),
                                input: value(0), cached: value(1), output: value(2)))
                        }
                    }
                }
            }
            return (rows, turns)
        }
    }

    static func codexCatalogPriceKeys(cache: CostUsageCache, catalog: ModelsDevCatalog) -> [String: String] {
        var models: Set<String> = []
        for usage in cache.files.values {
            for batch in usage.codexPricingBatches ?? [] { models.formUnion(batch.models) }
        }
        return Dictionary(uniqueKeysWithValues: models.map { ($0, self.codexCatalogPriceKey($0, catalog: catalog)) })
    }

    static func codexCatalogPriceKey(_ model: String, catalog: ModelsDevCatalog) -> String {
        if let publishedKey = CostUsagePricing.codexPublishedPriceKey(model: model) { return publishedKey }
        guard let price = catalog.pricing(providerID: "openai", modelID: model)?.pricing else { return "builtin" }
        return [
            price.inputCostPerToken, price.outputCostPerToken, price.cacheReadInputCostPerToken,
            price.inputCostPerTokenAboveThreshold, price.outputCostPerTokenAboveThreshold,
            price.cacheReadInputCostPerTokenAboveThreshold,
        ].map { $0.map { String($0.bitPattern) } ?? "" }.joined(separator: "|") +
            "|\(price.thresholdTokens ?? -1)"
    }

    static func repriceCodexFile(
        _ usage: inout CostUsageFileUsage,
        batches: [CodexPricingBatch],
        catalog: ModelsDevCatalog)
    {
        usage.codexCostNanos = nil
        usage.codexPrioritySurchargeNanos = nil
        usage.codexStandardCostNanos = nil
        usage.codexPriorityCostNanos = nil
        for batch in batches {
            let days = batch.days.keys
            guard let first = days.min(), let last = days.max() else { continue }
            let range = CostUsageDayRange(sinceKey: first, untilKey: last)
            let (rows, priorityTurns) = batch.pricingInputs()
            let split = Self.codexModeSplitMaps(
                rows: rows, range: range, priorityTurns: priorityTurns,
                modelsDevCatalog: catalog, modelsDevCacheRoot: nil)
            usage.codexStandardCostNanos = Self.mergeCostMaps(usage.codexStandardCostNanos, split.standardCostNanos)
            usage.codexPriorityCostNanos = Self.mergeCostMaps(usage.codexPriorityCostNanos, split.priorityCostNanos)
            usage.codexCostNanos = Self.mergeCostMaps(usage.codexCostNanos, Self.codexCostNanos(
                rows: rows, range: range, modelsDevCatalog: catalog, modelsDevCacheRoot: nil))
            usage.codexPrioritySurchargeNanos = Self.mergeCostMaps(
                usage.codexPrioritySurchargeNanos, Self.codexPrioritySurchargeNanos(
                    rows: rows, range: range, priorityTurns: priorityTurns,
                    modelsDevCatalog: catalog, modelsDevCacheRoot: nil))
        }
    }
}
