import Foundation

nonisolated struct PortraitDeckTile: Codable, Hashable, Identifiable, Sendable {
    static let tileCount = 12
    static let defaultOpenDelayMs = 350
    static let defaultSubmitDelayMs = 200
    static let openDelayRange = 100...2000
    static let submitDelayRange = 80...1500

    struct AppPreset: Identifiable, Hashable, Sendable {
        let name: String
        let label: String
        let sfSymbol: String

        var id: String { name }
    }

    static let appPresets: [AppPreset] = [
        AppPreset(name: "Safari", label: "Safari", sfSymbol: "safari"),
        AppPreset(name: "Terminal", label: "Terminal", sfSymbol: "terminal"),
        AppPreset(name: "Finder", label: "Finder", sfSymbol: "folder"),
        AppPreset(name: "Visual Studio Code", label: "VS Code", sfSymbol: "chevron.left.forwardslash.chevron.right"),
        AppPreset(name: "Notes", label: "Notes", sfSymbol: "note.text"),
        AppPreset(name: "Messages", label: "Messages", sfSymbol: "message"),
        AppPreset(name: "WeChat", label: "WeChat", sfSymbol: "bubble.left.and.bubble.right"),
        AppPreset(name: "Xcode", label: "Xcode", sfSymbol: "hammer"),
        AppPreset(name: "Google Chrome", label: "Chrome", sfSymbol: "globe"),
        AppPreset(name: "Activity Monitor", label: "Monitor", sfSymbol: "waveform.path.ecg"),
        AppPreset(name: "System Settings", label: "Settings", sfSymbol: "gearshape"),
        AppPreset(name: "Music", label: "Music", sfSymbol: "music.note"),
    ]

    static let appSymbolChoices: [String] = [
        "app.fill",
        "safari",
        "terminal",
        "folder",
        "chevron.left.forwardslash.chevron.right",
        "note.text",
        "message",
        "bubble.left.and.bubble.right",
        "hammer",
        "globe",
        "waveform.path.ecg",
        "gearshape",
        "music.note",
        "play.rectangle",
        "tray",
        "sparkles",
    ]

    enum BuiltInAction: String, CaseIterable, Identifiable, Sendable {
        case escapeKey
        case tabKey
        case leftClick
        case rightClick
        case returnKey
        case deleteKey
        case copy
        case paste
        case undo
        case selectAll
        case spotlight
        case missionControl
        case showDesktop
        case unlockOrSwitch
        case startMenu
        case switchApp
        case closeTab
        case pcDesktop

        var id: String { rawValue }

        var action: Action {
            switch self {
            case .escapeKey: .escapeKey
            case .tabKey: .tabKey
            case .leftClick: .leftClick
            case .rightClick: .rightClick
            case .returnKey: .returnKey
            case .deleteKey: .deleteKey
            case .copy: .copy
            case .paste: .paste
            case .undo: .undo
            case .selectAll: .selectAll
            case .spotlight: .spotlight
            case .missionControl: .missionControl
            case .showDesktop: .showDesktop
            case .unlockOrSwitch: .unlockOrSwitch
            case .startMenu: .startMenu
            case .switchApp: .switchApp
            case .closeTab: .closeTab
            case .pcDesktop: .pcDesktop
            }
        }
    }

    enum Action: Hashable, Sendable {
        case escapeKey
        case tabKey
        case leftClick
        case rightClick
        case returnKey
        case deleteKey
        case copy
        case paste
        case undo
        case selectAll
        case spotlight
        case missionControl
        case showDesktop
        case unlockOrSwitch
        case startMenu
        case switchApp
        case closeTab
        case pcDesktop
        case openApp(name: String, sfSymbol: String, openDelayMs: Int, submitDelayMs: Int)
        case quickInput(id: UUID)
        case empty

        var defaultTitle: String {
            switch self {
            case .escapeKey: String(localized: "Esc")
            case .tabKey: String(localized: "Tab")
            case .leftClick: String(localized: "Left")
            case .rightClick: String(localized: "Right")
            case .returnKey: String(localized: "Return")
            case .deleteKey: String(localized: "Delete")
            case .copy: String(localized: "Copy")
            case .paste: String(localized: "Paste")
            case .undo: String(localized: "Undo")
            case .selectAll: String(localized: "Select All")
            case .spotlight: String(localized: "Spotlight")
            case .missionControl: String(localized: "Mission")
            case .showDesktop: String(localized: "Desktop")
            case .unlockOrSwitch: String(localized: "Unlock / Switch")
            case .startMenu: String(localized: "Start")
            case .switchApp: String(localized: "Switch")
            case .closeTab: String(localized: "Close Tab")
            case .pcDesktop: String(localized: "Desktop")
            case .openApp(let name, _, _, _):
                name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? String(localized: "App") : name
            case .quickInput: String(localized: "Quick Input")
            case .empty: ""
            }
        }

        var defaultSystemImage: String {
            switch self {
            case .escapeKey: "escape"
            case .tabKey: "arrow.right.to.line"
            case .leftClick: "cursorarrow.click"
            case .rightClick: "cursorarrow.click.2"
            case .returnKey: "return"
            case .deleteKey: "delete.left"
            case .copy: "doc.on.doc"
            case .paste: "doc.on.clipboard"
            case .undo: "arrow.uturn.backward"
            case .selectAll: "checkmark.square"
            case .spotlight: "magnifyingglass"
            case .missionControl: "rectangle.3.group"
            case .showDesktop: "menubar.dock.rectangle"
            case .unlockOrSwitch: "lock.open"
            case .startMenu: "magnifyingglass"
            case .switchApp: "rectangle.on.rectangle"
            case .closeTab: "xmark.square"
            case .pcDesktop: "menubar.dock.rectangle"
            case .openApp(_, let symbol, _, _):
                symbol.isEmpty ? "app.fill" : symbol
            case .quickInput: "text.insert"
            case .empty: "plus"
            }
        }

        var builtIn: BuiltInAction? {
            switch self {
            case .escapeKey: .escapeKey
            case .tabKey: .tabKey
            case .leftClick: .leftClick
            case .rightClick: .rightClick
            case .returnKey: .returnKey
            case .deleteKey: .deleteKey
            case .copy: .copy
            case .paste: .paste
            case .undo: .undo
            case .selectAll: .selectAll
            case .spotlight: .spotlight
            case .missionControl: .missionControl
            case .showDesktop: .showDesktop
            case .unlockOrSwitch: .unlockOrSwitch
            case .startMenu: .startMenu
            case .switchApp: .switchApp
            case .closeTab: .closeTab
            case .pcDesktop: .pcDesktop
            case .openApp, .quickInput, .empty: nil
            }
        }
    }

    var id: UUID
    var label: String?
    var action: Action

    init(id: UUID = UUID(), label: String? = nil, action: Action) {
        self.id = id
        self.label = label
        self.action = action
    }

    func displayTitle(quickInputs: [QuickInput] = []) -> String {
        let custom = label?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !custom.isEmpty { return custom }
        if case .quickInput(let inputID) = action,
           let matched = quickInputs.first(where: { $0.id == inputID }) {
            let trimmed = matched.name.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty { return trimmed }
        }
        return action.defaultTitle
    }

    static func clampedOpenDelay(_ value: Int) -> Int {
        min(max(value, openDelayRange.lowerBound), openDelayRange.upperBound)
    }

    static func clampedSubmitDelay(_ value: Int) -> Int {
        min(max(value, submitDelayRange.lowerBound), submitDelayRange.upperBound)
    }

    static func defaultMacDeck() -> [PortraitDeckTile] {
        [
            PortraitDeckTile(action: .escapeKey),
            PortraitDeckTile(action: .tabKey),
            PortraitDeckTile(action: .returnKey),
            PortraitDeckTile(action: .deleteKey),
            PortraitDeckTile(action: .copy),
            PortraitDeckTile(action: .paste),
            PortraitDeckTile(action: .undo),
            PortraitDeckTile(action: .closeTab),
            PortraitDeckTile(action: .switchApp),
            PortraitDeckTile(action: .spotlight),
            PortraitDeckTile(action: .missionControl),
            PortraitDeckTile(action: .showDesktop),
        ]
    }

    static func defaultPCDeck() -> [PortraitDeckTile] {
        [
            PortraitDeckTile(action: .escapeKey),
            PortraitDeckTile(action: .tabKey),
            PortraitDeckTile(action: .returnKey),
            PortraitDeckTile(action: .deleteKey),
            PortraitDeckTile(action: .copy),
            PortraitDeckTile(action: .paste),
            PortraitDeckTile(action: .undo),
            PortraitDeckTile(action: .closeTab),
            PortraitDeckTile(action: .switchApp),
            PortraitDeckTile(action: .startMenu),
            PortraitDeckTile(action: .pcDesktop),
            PortraitDeckTile(action: .selectAll),
        ]
    }

    static let legacyV1MacDefaultActions: [Action] = [
        .leftClick, .rightClick, .returnKey, .deleteKey,
        .copy, .paste, .undo, .selectAll,
        .spotlight, .missionControl, .showDesktop, .unlockOrSwitch,
    ]

    static let legacyV1PCDefaultActions: [Action] = [
        .leftClick, .rightClick, .returnKey, .deleteKey,
        .copy, .paste, .undo, .selectAll,
        .startMenu, .switchApp, .closeTab, .pcDesktop,
    ]

    static func matchesLegacyV1MacDefault(_ tiles: [PortraitDeckTile]) -> Bool {
        matchesLegacyDefault(tiles, expectedActions: legacyV1MacDefaultActions)
    }

    static func matchesLegacyV1PCDefault(_ tiles: [PortraitDeckTile]) -> Bool {
        matchesLegacyDefault(tiles, expectedActions: legacyV1PCDefaultActions)
    }

    private static func matchesLegacyDefault(_ tiles: [PortraitDeckTile], expectedActions: [Action]) -> Bool {
        guard tiles.count == expectedActions.count else { return false }
        for (tile, expectedAction) in zip(tiles, expectedActions) {
            let customLabel = tile.label?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if !customLabel.isEmpty || tile.action != expectedAction {
                return false
            }
        }
        return true
    }

    static func normalized(_ tiles: [PortraitDeckTile], fallback: [PortraitDeckTile]) -> [PortraitDeckTile] {
        if tiles.count == tileCount { return tiles }
        if tiles.count > tileCount { return Array(tiles.prefix(tileCount)) }
        var result = tiles
        while result.count < tileCount {
            let index = result.count
            if index < fallback.count {
                result.append(fallback[index])
            } else {
                result.append(PortraitDeckTile(action: .empty))
            }
        }
        return result
    }
}

nonisolated extension PortraitDeckTile.Action: Codable {
    private enum CodingKeys: String, CodingKey {
        case type
        case name
        case sfSymbol
        case openDelayMs
        case submitDelayMs
        case id
    }

    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let type = (try? container.decode(String.self, forKey: .type)) ?? ""
        switch type {
        case "escapeKey": self = .escapeKey
        case "tabKey": self = .tabKey
        case "leftClick": self = .leftClick
        case "rightClick": self = .rightClick
        case "returnKey": self = .returnKey
        case "deleteKey": self = .deleteKey
        case "copy": self = .copy
        case "paste": self = .paste
        case "undo": self = .undo
        case "selectAll": self = .selectAll
        case "spotlight": self = .spotlight
        case "missionControl": self = .missionControl
        case "showDesktop": self = .showDesktop
        case "unlockOrSwitch": self = .unlockOrSwitch
        case "startMenu": self = .startMenu
        case "switchApp": self = .switchApp
        case "closeTab": self = .closeTab
        case "pcDesktop": self = .pcDesktop
        case "openApp":
            let name = (try? container.decode(String.self, forKey: .name)) ?? ""
            let symbol = (try? container.decode(String.self, forKey: .sfSymbol)) ?? "app.fill"
            let openDelay = (try? container.decode(Int.self, forKey: .openDelayMs)) ?? PortraitDeckTile.defaultOpenDelayMs
            let submitDelay = (try? container.decode(Int.self, forKey: .submitDelayMs)) ?? PortraitDeckTile.defaultSubmitDelayMs
            self = .openApp(
                name: name,
                sfSymbol: symbol.isEmpty ? "app.fill" : symbol,
                openDelayMs: PortraitDeckTile.clampedOpenDelay(openDelay),
                submitDelayMs: PortraitDeckTile.clampedSubmitDelay(submitDelay)
            )
        case "quickInput":
            if let id = try? container.decode(UUID.self, forKey: .id) {
                self = .quickInput(id: id)
            } else {
                self = .empty
            }
        default:
            self = .empty
        }
    }

    func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .escapeKey: try container.encode("escapeKey", forKey: .type)
        case .tabKey: try container.encode("tabKey", forKey: .type)
        case .leftClick: try container.encode("leftClick", forKey: .type)
        case .rightClick: try container.encode("rightClick", forKey: .type)
        case .returnKey: try container.encode("returnKey", forKey: .type)
        case .deleteKey: try container.encode("deleteKey", forKey: .type)
        case .copy: try container.encode("copy", forKey: .type)
        case .paste: try container.encode("paste", forKey: .type)
        case .undo: try container.encode("undo", forKey: .type)
        case .selectAll: try container.encode("selectAll", forKey: .type)
        case .spotlight: try container.encode("spotlight", forKey: .type)
        case .missionControl: try container.encode("missionControl", forKey: .type)
        case .showDesktop: try container.encode("showDesktop", forKey: .type)
        case .unlockOrSwitch: try container.encode("unlockOrSwitch", forKey: .type)
        case .startMenu: try container.encode("startMenu", forKey: .type)
        case .switchApp: try container.encode("switchApp", forKey: .type)
        case .closeTab: try container.encode("closeTab", forKey: .type)
        case .pcDesktop: try container.encode("pcDesktop", forKey: .type)
        case .openApp(let name, let sfSymbol, let openDelayMs, let submitDelayMs):
            try container.encode("openApp", forKey: .type)
            try container.encode(name, forKey: .name)
            try container.encode(sfSymbol, forKey: .sfSymbol)
            try container.encode(PortraitDeckTile.clampedOpenDelay(openDelayMs), forKey: .openDelayMs)
            try container.encode(PortraitDeckTile.clampedSubmitDelay(submitDelayMs), forKey: .submitDelayMs)
        case .quickInput(let id):
            try container.encode("quickInput", forKey: .type)
            try container.encode(id, forKey: .id)
        case .empty:
            try container.encode("empty", forKey: .type)
        }
    }
}
