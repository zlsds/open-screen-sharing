import Foundation

nonisolated enum FloatingToolbarCoreItem: String, CaseIterable, Codable, Sendable {
    case disconnect = "core.disconnect"
    case collapse = "core.collapse"
}

nonisolated enum FloatingToolbarPreset: String, CaseIterable, Identifiable, Sendable {
    case minimal
    case balanced
    case power

    var id: Self { self }

    var title: String.LocalizationValue {
        switch self {
        case .minimal: "Minimal"
        case .balanced: "Balanced"
        case .power: "Power"
        }
    }

    var subtitle: String.LocalizationValue {
        switch self {
        case .minimal: "2 essentials"
        case .balanced: "5 daily tools"
        case .power: "6 pro controls"
        }
    }

    var systemImage: String {
        switch self {
        case .minimal: "circle.dashed"
        case .balanced: "slider.horizontal.3"
        case .power: "bolt.horizontal.circle"
        }
    }

    var visibleCommandIDs: [String] {
        switch self {
        case .minimal:
            ["keyboard", "zoomMode"]
        case .balanced:
            ["keyboard", "zoomMode", "clipboard", "screenshot", "audio"]
        case .power:
            ["keyboard", "quickInput", "clipboard", "zoomMode", "resolution", "debugInfo"]
        }
    }
}

nonisolated struct FloatingToolbarItemConfig: Codable, Equatable, Identifiable, Sendable {
    let id: String
    var isVisible: Bool

    var isCore: Bool {
        FloatingToolbarCoreItem(rawValue: id) != nil
    }

    init(id: String, isVisible: Bool) {
        self.id = id
        self.isVisible = FloatingToolbarCoreItem(rawValue: id) != nil ? true : isVisible
    }
}

/// Upgrade-stable floating toolbar configuration persisted by stable string raw-value IDs + schema version.
/// Core controls (`core.disconnect` and `core.collapse`) can never be hidden or removed, even under corrupted input.
nonisolated struct FloatingToolbarConfiguration: Codable, Equatable, Sendable {
    static let currentSchemaVersion = 1

    /// Stable raw-value IDs matching `SessionCommand.rawValue` (note: observe uses `"control"`).
    /// Order here is only for canonical backfill when newly added commands appear across upgrades.
    static let knownCommandIDs: [String] = [
        "remoteApps",
        "files",
        "screenshot",
        "unlockWithBiometrics",
        "zoomMode",
        "scale",
        "displays",
        "quality",
        "resolution",
        "hdr",
        "sharpenText",
        "streamMode",
        "fullChroma",
        "audio",
        "sendAudio",
        "control",
        "pointerLock",
        "nativeTouch",
        "keyboard",
        "quickInput",
        "missionControl",
        "appWindows",
        "showDesktop",
        "launchpad",
        "clipboard",
        "debugInfo",
        "diagnostics",
    ]

    static let defaultVisibleCommandIDs: [String] = FloatingToolbarPreset.balanced.visibleCommandIDs

    var schemaVersion: Int
    var items: [FloatingToolbarItemConfig]
    var unknownItems: [FloatingToolbarItemConfig]

    init(
        schemaVersion: Int = Self.currentSchemaVersion,
        items: [FloatingToolbarItemConfig],
        unknownItems: [FloatingToolbarItemConfig] = []
    ) {
        self.schemaVersion = schemaVersion
        self.items = items
        self.unknownItems = unknownItems
    }

    var hasRequiredCoreItems: Bool {
        FloatingToolbarCoreItem.allCases.allSatisfy { core in
            items.contains { $0.id == core.rawValue && $0.isVisible }
        }
    }

    static func defaultConfiguration(knownIDs: [String] = Self.knownCommandIDs) -> FloatingToolbarConfiguration {
        configuration(for: .balanced, knownIDs: knownIDs)
    }

    static func configuration(
        for preset: FloatingToolbarPreset,
        knownIDs: [String] = Self.knownCommandIDs
    ) -> FloatingToolbarConfiguration {
        let presetVisible = preset.visibleCommandIDs
        let visibleSet = Set(presetVisible)
        var entries: [FloatingToolbarItemConfig] = [
            FloatingToolbarItemConfig(id: FloatingToolbarCoreItem.disconnect.rawValue, isVisible: true),
            FloatingToolbarItemConfig(id: FloatingToolbarCoreItem.collapse.rawValue, isVisible: true),
        ]
        var seen = Set(entries.map(\.id))

        for id in presetVisible where knownIDs.contains(id) && !seen.contains(id) {
            entries.append(FloatingToolbarItemConfig(id: id, isVisible: true))
            seen.insert(id)
        }
        for id in knownIDs where !seen.contains(id) {
            entries.append(FloatingToolbarItemConfig(id: id, isVisible: visibleSet.contains(id)))
            seen.insert(id)
        }
        return FloatingToolbarConfiguration(
            schemaVersion: currentSchemaVersion,
            items: entries,
            unknownItems: []
        )
    }

    func matchingPreset(excluding excluded: Set<String> = []) -> FloatingToolbarPreset? {
        let current = visibleCommandIDs(excluding: excluded)
        return FloatingToolbarPreset.allCases.first { preset in
            preset.visibleCommandIDs.filter { !excluded.contains($0) } == current
        }
    }

    mutating func apply(preset: FloatingToolbarPreset, knownIDs: [String] = Self.knownCommandIDs) {
        self = Self.configuration(for: preset, knownIDs: knownIDs)
    }

    static func normalized(
        _ raw: FloatingToolbarConfiguration,
        knownIDs: [String] = Self.knownCommandIDs,
        defaults: FloatingToolbarConfiguration? = nil
    ) -> FloatingToolbarConfiguration {
        let fallback = defaults ?? defaultConfiguration(knownIDs: knownIDs)
        let knownSet = Set(knownIDs)
        let coreSet = Set(FloatingToolbarCoreItem.allCases.map(\.rawValue))

        var normalizedItems: [FloatingToolbarItemConfig] = []
        var preservedUnknowns: [FloatingToolbarItemConfig] = []
        var seen = Set<String>()

        for entry in raw.items {
            let rawTrimmed = entry.id.trimmingCharacters(in: .whitespacesAndNewlines)
            let trimmed = rawTrimmed == "receiveAudio" ? "audio" : rawTrimmed
            guard !trimmed.isEmpty, !seen.contains(trimmed) else { continue }
            seen.insert(trimmed)
            if coreSet.contains(trimmed) {
                normalizedItems.append(FloatingToolbarItemConfig(id: trimmed, isVisible: true))
            } else if knownSet.contains(trimmed) {
                normalizedItems.append(FloatingToolbarItemConfig(id: trimmed, isVisible: entry.isVisible))
            } else {
                preservedUnknowns.append(FloatingToolbarItemConfig(id: trimmed, isVisible: entry.isVisible))
            }
        }

        for entry in raw.unknownItems {
            let rawTrimmed = entry.id.trimmingCharacters(in: .whitespacesAndNewlines)
            let trimmed = rawTrimmed == "receiveAudio" ? "audio" : rawTrimmed
            guard !trimmed.isEmpty, !seen.contains(trimmed) else { continue }
            seen.insert(trimmed)
            if knownSet.contains(trimmed) {
                // Upgraded app now recognizes a previously unknown ID.
                normalizedItems.append(FloatingToolbarItemConfig(id: trimmed, isVisible: entry.isVisible))
            } else {
                preservedUnknowns.append(FloatingToolbarItemConfig(id: trimmed, isVisible: entry.isVisible))
            }
        }

        // Guarantee mandatory core controls exist and are visible even if missing or corrupted.
        for core in FloatingToolbarCoreItem.allCases.reversed() where !seen.contains(core.rawValue) {
            normalizedItems.insert(FloatingToolbarItemConfig(id: core.rawValue, isVisible: true), at: 0)
            seen.insert(core.rawValue)
        }

        // Append any missing known commands (e.g. introduced in newer app versions) cleanly.
        for id in knownIDs where !seen.contains(id) {
            let defaultVisible = fallback.items.first(where: { $0.id == id })?.isVisible ?? false
            normalizedItems.append(FloatingToolbarItemConfig(id: id, isVisible: defaultVisible))
            seen.insert(id)
        }

        return FloatingToolbarConfiguration(
            schemaVersion: currentSchemaVersion,
            items: normalizedItems,
            unknownItems: preservedUnknowns
        )
    }

    static func decode(
        from data: Data,
        knownIDs: [String] = Self.knownCommandIDs,
        defaults: FloatingToolbarConfiguration? = nil
    ) -> FloatingToolbarConfiguration {
        let fallback = defaults ?? defaultConfiguration(knownIDs: knownIDs)
        let decoder = JSONDecoder()

        // 1. Primary schema-versioned format.
        if let decoded = try? decoder.decode(FloatingToolbarConfiguration.self, from: data) {
            return normalized(decoded, knownIDs: knownIDs, defaults: fallback)
        }

        // 2. Partial JSON object (e.g. older version without schemaVersion or unknownItems).
        struct PartialPayload: Decodable {
            var schemaVersion: Int?
            var items: [FloatingToolbarItemConfig]?
            var unknownItems: [FloatingToolbarItemConfig]?
        }
        if let partial = try? decoder.decode(PartialPayload.self, from: data), let partialItems = partial.items {
            return normalized(
                FloatingToolbarConfiguration(
                    schemaVersion: partial.schemaVersion ?? 0,
                    items: partialItems,
                    unknownItems: partial.unknownItems ?? []
                ),
                knownIDs: knownIDs,
                defaults: fallback
            )
        }

        // 3. Legacy `[String]` migration format (raw command IDs from pre-230 ToolbarLayout).
        if let legacyIDs = try? decoder.decode([String].self, from: data) {
            var migrated: [FloatingToolbarItemConfig] = [
                FloatingToolbarItemConfig(id: FloatingToolbarCoreItem.disconnect.rawValue, isVisible: true),
                FloatingToolbarItemConfig(id: FloatingToolbarCoreItem.collapse.rawValue, isVisible: true),
            ]
            for id in legacyIDs {
                migrated.append(FloatingToolbarItemConfig(id: id, isVisible: true))
            }
            return normalized(
                FloatingToolbarConfiguration(schemaVersion: 0, items: migrated),
                knownIDs: knownIDs,
                defaults: fallback
            )
        }

        // 4. Corrupted data: fall back cleanly to defaults with core controls intact.
        return normalized(fallback, knownIDs: knownIDs, defaults: fallback)
    }

    func encodedData() -> Data? {
        try? JSONEncoder().encode(self)
    }

    func isVisible(id: String) -> Bool {
        if FloatingToolbarCoreItem(rawValue: id) != nil {
            return true
        }
        return items.first(where: { $0.id == id })?.isVisible ?? false
    }

    func visibleCommandIDs(excluding excluded: Set<String> = []) -> [String] {
        items
            .filter { !$0.isCore && $0.isVisible && !excluded.contains($0.id) }
            .map(\.id)
    }

    var customizableItems: [FloatingToolbarItemConfig] {
        items.filter { !$0.isCore }
    }

    var coreItems: [FloatingToolbarItemConfig] {
        FloatingToolbarCoreItem.allCases.map { core in
            FloatingToolbarItemConfig(id: core.rawValue, isVisible: true)
        }
    }

    @discardableResult
    mutating func setVisible(_ visible: Bool, forID id: String) -> Bool {
        guard FloatingToolbarCoreItem(rawValue: id) == nil else {
            // Core controls cannot be hidden.
            enforceCoreSafety()
            return false
        }
        guard let index = items.firstIndex(where: { $0.id == id }) else {
            return false
        }
        items[index].isVisible = visible
        return true
    }

    @discardableResult
    mutating func remove(id: String) -> Bool {
        guard FloatingToolbarCoreItem(rawValue: id) == nil else {
            enforceCoreSafety()
            return false
        }
        let before = items.count
        items.removeAll { $0.id == id }
        return items.count != before
    }

    mutating func move(fromIndex source: Int, toIndex destination: Int) {
        guard items.indices.contains(source) else { return }
        let clampedDest = min(max(destination, 0), items.count - 1)
        guard source != clampedDest else { return }
        let item = items.remove(at: source)
        items.insert(item, at: clampedDest)
    }

    mutating func move(id: String, by offset: Int) {
        guard let index = items.firstIndex(where: { $0.id == id }) else { return }
        let target = index + offset
        guard items.indices.contains(target) else { return }
        items.swapAt(index, target)
    }

    mutating func moveCustomizable(fromOffsets sourceIndices: [Int], toOffset destination: Int) {
        var nonCore = items.filter { !$0.isCore }
        let cores = coreItems
        let validSources = sourceIndices.filter { nonCore.indices.contains($0) }.sorted()
        guard !validSources.isEmpty else { return }
        let moving = validSources.map { nonCore[$0] }
        for index in validSources.reversed() {
            nonCore.remove(at: index)
        }
        let adjustedDest = destination - validSources.filter { $0 < destination }.count
        let clampedDest = min(max(adjustedDest, 0), nonCore.count)
        nonCore.insert(contentsOf: moving, at: clampedDest)
        items = cores + nonCore
    }

    mutating func moveCustomizable(id: String, by offset: Int) {
        guard FloatingToolbarCoreItem(rawValue: id) == nil else { return }
        var nonCore = items.filter { !$0.isCore }
        guard let index = nonCore.firstIndex(where: { $0.id == id }) else { return }
        let target = index + offset
        guard nonCore.indices.contains(target) else { return }
        nonCore.swapAt(index, target)
        items = coreItems + nonCore
    }

    @discardableResult
    mutating func pin(id: String) -> Bool {
        guard FloatingToolbarCoreItem(rawValue: id) == nil else {
            enforceCoreSafety()
            return false
        }
        var nonCore = items.filter { !$0.isCore }
        var pinned = nonCore.filter(\.isVisible)
        var unpinned = nonCore.filter { !$0.isVisible }
        if pinned.contains(where: { $0.id == id }) {
            return false
        }
        if let idx = unpinned.firstIndex(where: { $0.id == id }) {
            var item = unpinned.remove(at: idx)
            item.isVisible = true
            pinned.append(item)
        } else {
            pinned.append(FloatingToolbarItemConfig(id: id, isVisible: true))
        }
        nonCore = pinned + unpinned
        items = coreItems + nonCore
        return true
    }

    @discardableResult
    mutating func unpin(id: String) -> Bool {
        setVisible(false, forID: id)
    }

    mutating func movePinned(fromOffsets sourceIndices: [Int], toOffset destination: Int) {
        let nonCore = items.filter { !$0.isCore }
        var pinned = nonCore.filter(\.isVisible)
        let unpinned = nonCore.filter { !$0.isVisible }
        let validSources = sourceIndices.filter { pinned.indices.contains($0) }.sorted()
        guard !validSources.isEmpty else { return }
        let moving = validSources.map { pinned[$0] }
        for index in validSources.reversed() {
            pinned.remove(at: index)
        }
        let adjustedDest = destination - validSources.filter { $0 < destination }.count
        let clampedDest = min(max(adjustedDest, 0), pinned.count)
        pinned.insert(contentsOf: moving, at: clampedDest)
        items = coreItems + pinned + unpinned
    }

    mutating func movePinned(id: String, by offset: Int) {
        guard FloatingToolbarCoreItem(rawValue: id) == nil else { return }
        let nonCore = items.filter { !$0.isCore }
        var pinned = nonCore.filter(\.isVisible)
        let unpinned = nonCore.filter { !$0.isVisible }
        guard let index = pinned.firstIndex(where: { $0.id == id }) else { return }
        let target = index + offset
        guard pinned.indices.contains(target) else { return }
        pinned.swapAt(index, target)
        items = coreItems + pinned + unpinned
    }

    mutating func resetToDefaults(knownIDs: [String] = Self.knownCommandIDs) {
        self = Self.defaultConfiguration(knownIDs: knownIDs)
    }

    private mutating func enforceCoreSafety() {
        for core in FloatingToolbarCoreItem.allCases {
            if let index = items.firstIndex(where: { $0.id == core.rawValue }) {
                items[index].isVisible = true
            } else {
                items.insert(FloatingToolbarItemConfig(id: core.rawValue, isVisible: true), at: 0)
            }
        }
    }
}
