import Perception
import SwiftUI
#if os(iOS)
import UIKit
#else
import AppKit
#endif

struct ComputersView: View {
    private enum ConnectionFilter: String, CaseIterable, Identifiable {
        case all
        case online
        case pinned
        case nearby

        var id: String { rawValue }
    }

    let connect: (SessionRoute) -> Void
    let openInNewWindow: ((SessionRoute) -> Void)?
    let edit: (Computer) -> Void
    let newConnection: () -> Void
    var connectNearby: ((NearbyComputer) -> Void)? = nil
    var openFileTransfer: ((SessionRoute) -> Void)? = nil

    @Environment(AvailabilityMonitor.self) private var availabilityMonitor
    @Environment(NearbyBrowser.self) private var nearby
    private let store = ComputerStore.shared
    private let settings = AppSettings.shared
    private let activity = SessionActivity.shared
    @State private var computerToDelete: Computer?
    @State private var alert: AlertState?
    @State private var visibleSize: CGSize = .zero
    @State private var searchText = ""
    @State private var filter: ConnectionFilter = .all
    @State private var cardLabelHeights: [Computer.ID: CGFloat] = [:]
    #if os(iOS)
    @Environment(\.horizontalSizeClass) private var sizeClass
    @Environment(\.locale) private var locale
    @State private var margin: CGFloat = 16
    private static let cardWidth: CGFloat = 340
    #else
    @State private var selection: Set<Computer.ID> = []
    @FocusState private var focusedLayout: ComputerLayout?
    private let margin: CGFloat = 20
    private static let cardWidth: CGFloat = 220
    #endif
    private static let cardSpacing: CGFloat = 20
    private static let rowSpacing: CGFloat = 24
    private static let gridPadding: CGFloat = 12

    var body: some View {
        WithPerceptionTracking {
            mainContent
            .navigationTitle("Connections")
            .searchable(text: $searchText, prompt: Text("Search Connections"))
            .primaryActionsCompat {
                Button(action: newConnection) { Label("New Connection", systemImage: "plus") }
            } trailing: {
                Menu {
                    Picker(selection: Binding(get: { settings.computerLayout }, set: { settings.computerLayout = $0 })) {
                        Label("Icons", systemImage: "square.grid.2x2").tag(ComputerLayout.grid)
                        Label("List", systemImage: "list.bullet").tag(ComputerLayout.list)
                    } label: {
                        Text("View As")
                    }
                    .pickerStyle(.inline)
                    Section {
                        Button {
                            refreshDiscovery()
                        } label: {
                            Label("Refresh Status", systemImage: "arrow.clockwise")
                        }
                    }
                } label: {
                    Label("View As", systemImage: settings.computerLayout == .grid ? "square.grid.2x2" : "list.bullet")
                }
            }
            .confirmationDialog(
                "Delete “\(computerToDelete?.displayName ?? "")”?",
                isPresented: Binding(get: { computerToDelete != nil }, set: { if !$0 { computerToDelete = nil } }),
                titleVisibility: .visible
            ) {
                Button("Delete", role: .destructive) {
                    if let computer = computerToDelete { delete(computer) }
                    computerToDelete = nil
                }
            }
            .alert($alert)
            .onChangeCompat(of: monitoredServers, initial: true) { servers in
                availabilityMonitor.update(servers: servers)
            }
        }
    }

    @ViewBuilder
    private var mainContent: some View {
        #if os(iOS)
        content
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .onGeometryChangeCompat(for: CGSize.self, of: { $0.size }) { visibleSize = $0 }
            .background(NavigationBarMarginReader(margin: $margin))
        #else
        VStack(spacing: 0) {
            if showsFilterBar {
                filterBar(horizontalPadding: margin)
            }
            content
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .onGeometryChangeCompat(for: CGSize.self, of: { $0.size }) { visibleSize = $0 }
        }
        #endif
    }

    private var trimmedSearch: String {
        searchText.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var searchMatchedComputers: [Computer] {
        let query = trimmedSearch
        guard !query.isEmpty else { return store.orderedComputers }
        return store.orderedComputers.filter { computer in
            computer.displayName.localizedCaseInsensitiveContains(query)
                || computer.name.localizedCaseInsensitiveContains(query)
                || settings.group(for: computer.id)?.localizedCaseInsensitiveContains(query) == true
                || computer.endpoints.contains {
                    $0.address.description(defaultPort: computer.remoteProtocol.defaultPort).localizedCaseInsensitiveContains(query)
                }
        }
    }

    private var filteredComputers: [Computer] {
        switch filter {
        case .all:
            return searchMatchedComputers
        case .online:
            return searchMatchedComputers.filter { isComputerOnline($0) }
        case .pinned:
            return searchMatchedComputers.filter { settings.isFavorite($0.id) }
        case .nearby:
            return []
        }
    }

    private var pinnedComputers: [Computer] {
        filteredComputers.filter { settings.isFavorite($0.id) }
    }

    private var unpinnedComputers: [Computer] {
        filteredComputers.filter { !settings.isFavorite($0.id) }
    }

    private var nearbyUnadded: [NearbyComputer] {
        let query = trimmedSearch
        return nearby.computers.filter { found in
            let isSaved = store.computers.contains { saved in
                saved.remoteProtocol == found.remoteProtocol
                    && saved.endpoints.contains { endpoint in
                        found.address.map(endpoint.address.matches) == true
                            || nearby.computer(matching: endpoint.address, remoteProtocol: saved.remoteProtocol)?.id == found.id
                    }
            }
            guard !isSaved else { return false }
            guard !query.isEmpty else { return true }
            let addressText = found.address?.description(defaultPort: found.remoteProtocol.defaultPort) ?? ""
            return found.name.localizedCaseInsensitiveContains(query)
                || addressText.localizedCaseInsensitiveContains(query)
        }
    }

    private var visibleNearby: [NearbyComputer] {
        switch filter {
        case .all, .nearby:
            return nearbyUnadded
        case .online, .pinned:
            return []
        }
    }

    private var showsFilterBar: Bool {
        !store.orderedComputers.isEmpty || !nearbyUnadded.isEmpty || filter != .all
    }

    private var onlineSavedCount: Int {
        store.orderedComputers.count(where: { isComputerOnline($0) })
    }

    private var pinnedSavedCount: Int {
        store.orderedComputers.count(where: { settings.isFavorite($0.id) })
    }

    private var canReorder: Bool {
        trimmedSearch.isEmpty && filter == .all && pinnedComputers.isEmpty
    }

    private func isComputerOnline(_ computer: Computer) -> Bool {
        availabilityMonitor.availability(of: computer) == .available || activity.activeComputerIDs.contains(computer.id)
    }

    private var cardLabelHeight: CGFloat {
        cardLabelHeights.values.max() ?? 56
    }

    private func recordCardLabelHeight(_ height: CGFloat, for id: Computer.ID) {
        guard height > 0, abs((cardLabelHeights[id] ?? 0) - height) > 1 else { return }
        cardLabelHeights[id] = height
    }

    private var monitoredServers: [ComputerAddress: RemoteProtocol] {
        var result = Dictionary(
            store.computers.flatMap { computer in computer.endpoints.map { ($0.address, computer.remoteProtocol) } },
            uniquingKeysWith: { first, _ in first }
        )
        for found in nearbyUnadded where found.remoteProtocol == .vnc {
            guard let address = found.address, result[address] == nil else { continue }
            result[address] = .vnc
        }
        return result
    }

    private func nearbyLatencyDisplay(for computer: NearbyComputer) -> LatencyDisplay? {
        guard computer.remoteProtocol == .vnc else { return .unmeasured }
        guard let address = computer.address else { return nil }
        return availabilityMonitor.latencyDisplay(of: address, remoteProtocol: .vnc)
    }

    private func refreshDiscovery() {
        availabilityMonitor.refreshNow()
        nearby.refreshNow()
    }

    private func filterBar(horizontalPadding: CGFloat) -> some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                filterPill(.all, title: String(localized: "All"), count: store.orderedComputers.count + nearbyUnadded.count)
                filterPill(.online, title: String(localized: "Online"), count: onlineSavedCount)
                if pinnedSavedCount > 0 || filter == .pinned {
                    filterPill(.pinned, title: String(localized: "Pinned"), count: pinnedSavedCount)
                }
                if !nearbyUnadded.isEmpty || !nearby.hasSearched || filter == .nearby {
                    filterPill(.nearby, title: String(localized: "Nearby"), count: nearbyUnadded.count)
                }
            }
            .padding(.horizontal, horizontalPadding)
            .padding(.vertical, 6)
        }
    }

    private func filterPill(_ item: ConnectionFilter, title: String, count: Int) -> some View {
        let selected = filter == item
        return Button {
            withAnimation(.smoothCompat(duration: 0.2)) {
                filter = item
            }
        } label: {
            HStack(spacing: 5) {
                Text(title)
                if count > 0 {
                    Text(verbatim: "\(count)")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(selected ? Color.white.opacity(0.85) : .secondary)
                }
            }
            .font(.subheadline.weight(selected ? .semibold : .regular))
            .foregroundStyle(selected ? .white : .primary)
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .background(
                Capsule().fill(selected ? Color.accentColor : pillFill)
            )
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private var pillFill: Color {
        #if os(iOS)
        Color(uiColor: .secondarySystemFill)
        #else
        Color(nsColor: .quaternarySystemFill)
        #endif
    }

    @ViewBuilder
    private var content: some View {
        let pinned = pinnedComputers
        let unpinned = unpinnedComputers
        let shown = filteredComputers
        let discovered = visibleNearby
        if store.orderedComputers.isEmpty, nearbyUnadded.isEmpty, filter == .all, trimmedSearch.isEmpty {
            #if os(iOS)
            ScrollView {
                WithPerceptionTracking {
                    initialEmptyContent
                        .frame(maxWidth: .infinity, minHeight: max(240, visibleSize.height - 48))
                }
            }
            .refreshable {
                refreshDiscovery()
                try? await Task.sleep(seconds: 0.4)
            }
            #else
            initialEmptyContent
            #endif
        } else if shown.isEmpty, discovered.isEmpty {
            #if os(iOS)
            ScrollView {
                WithPerceptionTracking {
                    VStack(spacing: 0) {
                        if showsFilterBar {
                            filterBar(horizontalPadding: margin)
                        }
                        emptyFilteredContent
                            .frame(maxWidth: .infinity, minHeight: max(200, visibleSize.height - 72))
                    }
                }
            }
            .refreshable {
                refreshDiscovery()
                try? await Task.sleep(seconds: 0.4)
            }
            #else
            emptyFilteredContent
            #endif
        } else if settings.computerLayout == .list {
            #if os(iOS)
            List {
                if showsFilterBar {
                    Section {
                        WithPerceptionTracking {
                            filterBar(horizontalPadding: 0)
                        }
                        .listRowInsets(EdgeInsets())
                        .listRowBackground(Color.clear)
                        .listRowSeparator(.hidden)
                    }
                }
                if !pinned.isEmpty {
                    Section("Pinned") {
                        ForEach(pinned) { computer in WithPerceptionTracking { row(computer) } }
                    }
                }
                if !unpinned.isEmpty {
                    Section {
                        ForEach(unpinned) { computer in WithPerceptionTracking { row(computer) } }
                            .onMove(perform: canReorder ? { move(from: $0, to: $1) } : nil)
                    } header: {
                        if !pinned.isEmpty {
                            Text("Connections")
                        }
                    }
                }
                nearbyListSection(discovered)
            }
            .listStyle(.insetGrouped)
            .listSectionSpacingCompat()
            .refreshable {
                refreshDiscovery()
                try? await Task.sleep(seconds: 0.4)
            }
            #else
            List(selection: $selection) {
                if !pinned.isEmpty {
                    Section("Pinned") {
                        ForEach(pinned) { row($0) }
                    }
                }
                if !unpinned.isEmpty {
                    Section {
                        ForEach(unpinned) { row($0) }
                            .onMove(perform: canReorder ? { move(from: $0, to: $1) } : nil)
                    } header: {
                        if !pinned.isEmpty {
                            Text("Connections")
                        }
                    }
                }
                nearbyListSection(discovered)
            }
            .listStyle(.inset)
            .focused($focusedLayout, equals: .list)
            .onAppear { focusedLayout = .list }
            .contextMenu(forSelectionType: Computer.ID.self) { ids in
                if let computer = selectedComputer(in: ids) {
                    menu(computer)
                }
            } primaryAction: { ids in
                ids.compactMap { id in store.computers.first { $0.id == id } }.forEach { connect(SessionRoute(computer: $0)) }
            }
            .onDeleteCommand(perform: deleteSelection)
            #endif
        } else if #available(iOS 27, macOS 27, *), canReorder {
            let constrainUnpinned = constrainForMixedGrid(in: unpinned)
            cardGrid(pinned: [], unpinned: unpinned, nearby: discovered) {
                ForEach(unpinned) { computer in WithPerceptionTracking { card(computer, constrainForMixedGrid: constrainUnpinned) } }
                    .reorderable()
            }
            .reorderContainer(for: Computer.self) { move($0) }
        } else {
            let constrainUnpinned = constrainForMixedGrid(in: unpinned)
            cardGrid(pinned: pinned, unpinned: unpinned, nearby: discovered) {
                ForEach(unpinned) { computer in WithPerceptionTracking { card(computer, constrainForMixedGrid: constrainUnpinned) } }
            }
        }
    }

    private var initialEmptyContent: some View {
        VStack(spacing: 16) {
            ContentUnavailableViewCompat {
                Label("No Connections", systemImage: "desktopcomputer")
            } description: {
                #if os(iOS)
                Text("Tap \(Image(systemName: "plus")) to add a connection.")
                #else
                Text("Click \(Image(systemName: "plus")) to add a connection.")
                #endif
            }
            Button(action: newConnection) {
                Label("Add Computer", systemImage: "plus")
            }
            .buttonStyle(.borderedProminent)
            if !nearby.hasSearched {
                HStack(spacing: 8) {
                    ProgressView()
                        .controlSize(.small)
                    Text("Scanning local network…")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
                .padding(.top, 4)
            }
        }
    }

    @ViewBuilder
    private var emptyFilteredContent: some View {
        if filter == .nearby, trimmedSearch.isEmpty, !nearby.hasSearched {
            VStack(spacing: 12) {
                ProgressView()
                Text("Scanning local network…")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
        } else {
            VStack(spacing: 14) {
                ContentUnavailableViewCompat {
                    Label(emptyTitle, systemImage: emptySystemImage)
                } description: {
                    Text(emptyDescription)
                }
                if filter != .all {
                    Button("Show All") {
                        withAnimation(.smoothCompat(duration: 0.2)) {
                            filter = .all
                        }
                    }
                    .buttonStyle(.bordered)
                }
            }
        }
    }

    private var emptyTitle: String {
        if !trimmedSearch.isEmpty { return String(localized: "No Results") }
        switch filter {
        case .all: return String(localized: "No Connections")
        case .online: return String(localized: "No Online Connections")
        case .pinned: return String(localized: "No Pinned Connections")
        case .nearby: return String(localized: "No Nearby Computers")
        }
    }

    private var emptySystemImage: String {
        if !trimmedSearch.isEmpty { return "magnifyingglass" }
        switch filter {
        case .all: return "desktopcomputer"
        case .online: return "wifi.slash"
        case .pinned: return "star"
        case .nearby: return "dot.radiowaves.left.and.right"
        }
    }

    private var emptyDescription: String {
        if !trimmedSearch.isEmpty {
            return String(localized: "No connections match “\(trimmedSearch)”.")
        }
        switch filter {
        case .all: return String(localized: "Add a computer to get started.")
        case .online: return String(localized: "None of your saved computers are currently reachable.")
        case .pinned: return String(localized: "Pin frequently used computers from their menu to keep them at the top.")
        case .nearby: return String(localized: "No unadded computers were found on your local network.")
        }
    }

    @ViewBuilder
    private func nearbyListSection(_ discovered: [NearbyComputer]) -> some View {
        if !discovered.isEmpty {
            Section("Nearby") {
                ForEach(discovered) { computer in
                    Button {
                        if let connectNearby { connectNearby(computer) } else { newConnection() }
                    } label: {
                        ComputerRow(
                            name: computer.name,
                            detail: computer.secondaryAddressDetail,
                            device: DeviceAppearance(model: computer.model ?? ""),
                            availability: .available,
                            latencyDisplay: nearbyLatencyDisplay(for: computer),
                            protocolBadge: computer.remoteProtocol == .rdp ? "RDP" : "VNC",
                            linkBadge: "LAN",
                            isResolving: computer.address == nil
                        )
                    }
                    #if os(macOS)
                    .buttonStyle(.plain)
                    #endif
                    .foregroundStyle(.primary)
                    .disabled(computer.address == nil)
                }
            }
        }
    }

    @ViewBuilder
    private func nearbyGridSection(_ discovered: [NearbyComputer]) -> some View {
        if !discovered.isEmpty {
            VStack(alignment: .leading, spacing: 12) {
                Text("Nearby")
                    .font(.headline)
                    .foregroundStyle(.secondary)
                LazyVGrid(columns: gridColumns, alignment: .leading, spacing: Self.rowSpacing) {
                    ForEach(discovered) { computer in
                        Button {
                            if let connectNearby { connectNearby(computer) } else { newConnection() }
                        } label: {
                            ComputerCard(
                                name: computer.name,
                                detail: computer.secondaryAddressDetail,
                                device: DeviceAppearance(model: computer.model ?? ""),
                                availability: .available,
                                latencyDisplay: nearbyLatencyDisplay(for: computer),
                                protocolBadge: computer.remoteProtocol == .rdp ? "RDP" : "VNC",
                                linkBadge: "LAN",
                                isResolving: computer.address == nil
                            )
                        }
                        .buttonStyle(.plain)
                        .hoverEffectDisabledCompat()
                        .disabled(computer.address == nil)
                    }
                }
            }
        }
    }

    private func cardGrid(
        pinned: [Computer],
        unpinned: [Computer],
        nearby discovered: [NearbyComputer],
        @ViewBuilder unpinnedCards: () -> some View
    ) -> some View {
        #if os(iOS)
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                if showsFilterBar {
                    WithPerceptionTracking {
                        filterBar(horizontalPadding: margin)
                    }
                }
                VStack(alignment: .leading, spacing: Self.rowSpacing) {
                    if !pinned.isEmpty {
                        let constrainPinned = constrainForMixedGrid(in: pinned)
                        VStack(alignment: .leading, spacing: 12) {
                            Text("Pinned")
                                .font(.headline)
                                .foregroundStyle(.secondary)
                            LazyVGrid(columns: gridColumns, alignment: .leading, spacing: Self.rowSpacing) {
                                ForEach(pinned) { computer in WithPerceptionTracking { card(computer, constrainForMixedGrid: constrainPinned) } }
                            }
                        }
                    }
                    if !unpinned.isEmpty {
                        VStack(alignment: .leading, spacing: 12) {
                            if !pinned.isEmpty {
                                Text("Connections")
                                    .font(.headline)
                                    .foregroundStyle(.secondary)
                            }
                            LazyVGrid(columns: gridColumns, alignment: .leading, spacing: Self.rowSpacing, content: unpinnedCards)
                        }
                    }
                    nearbyGridSection(discovered)
                }
                .padding(.horizontal, margin)
                .padding(.vertical, Self.gridPadding)
            }
        }
        .refreshable {
            refreshDiscovery()
            try? await Task.sleep(seconds: 0.4)
        }
        #else
        let unpinnedCardsView = unpinnedCards()
        return ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: Self.rowSpacing) {
                    if !pinned.isEmpty {
                        let constrainPinned = constrainForMixedGrid(in: pinned)
                        VStack(alignment: .leading, spacing: 12) {
                            Text("Pinned")
                                .font(.headline)
                                .foregroundStyle(.secondary)
                            LazyVGrid(columns: gridColumns, alignment: .leading, spacing: Self.rowSpacing) {
                                ForEach(pinned) { computer in WithPerceptionTracking { card(computer, constrainForMixedGrid: constrainPinned) } }
                            }
                        }
                    }
                    if !unpinned.isEmpty {
                        VStack(alignment: .leading, spacing: 12) {
                            if !pinned.isEmpty {
                                Text("Connections")
                                    .font(.headline)
                                    .foregroundStyle(.secondary)
                            }
                            LazyVGrid(columns: gridColumns, alignment: .leading, spacing: Self.rowSpacing) { unpinnedCardsView }
                        }
                    }
                    nearbyGridSection(discovered)
                }
                .padding(.horizontal, margin)
                .padding(.vertical, Self.gridPadding)
                .frame(maxWidth: .infinity, minHeight: max(0, visibleSize.height), alignment: .topLeading)
                .background {
                    Color.clear
                        .contentShape(Rectangle())
                        .onTapGesture {
                            selection = []
                            focusedLayout = .grid
                        }
                }
            }
            .onChangeCompat(of: selection) { selection in
                if let id = selection.first {
                    proxy.scrollTo(id)
                }
            }
        }
        .focusable(interactions: .edit)
        .focused($focusedLayout, equals: .grid)
        .onAppear { focusedLayout = .grid }
        .focusEffectDisabled()
        .onKeyPress(.return) {
            guard let computer = selectedComputer(in: selection) else { return .ignored }
            connect(SessionRoute(computer: computer))
            return .handled
        }
        .onMoveCommand(perform: moveSelection)
        .onDeleteCommand(perform: deleteSelection)
        #endif
    }

    private func move(from source: IndexSet, to destination: Int) {
        var shown = store.orderedComputers
        shown.move(fromOffsets: source, toOffset: destination)
        settings.computerOrder = shown.map(\.id)
    }

    @available(iOS 27, macOS 27, *)
    private func move(_ difference: ReorderDifference<UUID, ReorderableSingleCollectionIdentifier>) {
        var shown = store.orderedComputers
        let moved = shown.filter { difference.sources.contains($0.id) }
        shown.removeAll { difference.sources.contains($0.id) }
        let index = switch difference.destination.position {
        case .before(let id): shown.firstIndex { $0.id == id } ?? shown.endIndex
        case .end: shown.endIndex
        }
        shown.insert(contentsOf: moved, at: index)
        settings.computerOrder = shown.map(\.id)
    }

    private var gridColumns: [GridItem] {
        #if os(iOS)
        if sizeClass == .compact {
            return [GridItem(.flexible(), alignment: .top)]
        }
        #endif
        let layout = gridLayout
        return Array(
            repeating: GridItem(layout.cardWidth.map { .fixed($0) } ?? .flexible(), spacing: Self.cardSpacing, alignment: .top),
            count: layout.columns)
    }

    private func previewAspectRatios(for computers: [Computer]) -> [CGFloat?] {
        computers.map { $0.thumbnail.flatMap(ThumbnailCache.aspectRatio(for:)) }
    }

    private func constrainForMixedGrid(in computers: [Computer]) -> Bool {
        #if os(iOS)
        if sizeClass == .compact { return false }
        #endif
        guard gridLayout.columns > 1 else { return false }
        return ComputerCardLayout.hasMixedOrientations(previewAspectRatios(for: computers))
    }

    private var gridCardAspectRatio: CGFloat {
        let sections = [pinnedComputers, unpinnedComputers].filter { !$0.isEmpty }
        var effectiveRatios: [CGFloat] = []
        for section in sections {
            let ratios = previewAspectRatios(for: section)
            let constrain = ComputerCardLayout.hasMixedOrientations(ratios)
            for raw in ratios {
                effectiveRatios.append(
                    ComputerCardLayout.containerAspectRatio(
                        imageWidth: raw,
                        imageHeight: raw.map { _ in 1 },
                        constrainForMixedGrid: constrain
                    )
                )
            }
        }
        return effectiveRatios.min() ?? ComputerCard.aspectRatio
    }

    private var gridLayout: (columns: Int, cardWidth: CGFloat?) {
        let count = max(1, max(pinnedComputers.count, max(unpinnedComputers.count, visibleNearby.count)))
        let width = visibleSize.width - margin * 2
        let height = visibleSize.height - Self.gridPadding * 2
        let maxColumns = max(1, Int((width + Self.cardSpacing) / (Self.cardWidth + Self.cardSpacing)))
        let cardAspect = gridCardAspectRatio
        for columns in 1...max(1, min(count, maxColumns)) {
            let rows = (count + columns - 1) / columns
            let cardWidth = (width - Self.cardSpacing * CGFloat(columns - 1)) / CGFloat(columns)
            let cardHeight = cardWidth / cardAspect + cardLabelHeight
            if CGFloat(rows) * cardHeight + Self.rowSpacing * CGFloat(rows - 1) <= height {
                return (max(1, columns), nil)
            }
        }
        let cardWidth = ((height - cardLabelHeight) * cardAspect).rounded(.down)
        if count <= maxColumns, cardWidth >= Self.cardWidth {
            return (max(1, count), cardWidth)
        }
        return (max(1, maxColumns), nil)
    }

    #if os(iOS)
    private func card(_ computer: Computer, constrainForMixedGrid: Bool = false) -> some View {
        let aspectRatio = ComputerCard.previewAspectRatio(
            for: computer.thumbnail,
            constrainForMixedGrid: constrainForMixedGrid
        )
        return Button {
            connect(SessionRoute(computer: computer))
        } label: {
            ComputerCard(
                name: computer.displayName,
                detail: computer.secondaryAddressDetail,
                device: computer.device,
                secondaryDetail: computer.lastConnectedText(in: locale),
                thumbnail: computer.thumbnail,
                availability: availabilityMonitor.availability(of: computer),
                latencyDisplay: availabilityMonitor.latencyDisplay(of: computer),
                protocolBadge: computer.protocolBadge,
                linkBadge: computer.linkBadge,
                groupBadge: settings.group(for: computer.id),
                isFavorite: settings.isFavorite(computer.id),
                isLiveSession: activity.activeComputerIDs.contains(computer.id),
                constrainForMixedGrid: constrainForMixedGrid
            )
        }
        .buttonStyle(.plain)
        .hoverEffectDisabledCompat()
        .onGeometryChangeCompat(for: CGFloat.self, of: { max(0, $0.size.height - $0.size.width / aspectRatio) }) {
            recordCardLabelHeight($0, for: computer.id)
        }
        .contextMenu { menu(computer) }
    }

    private func row(_ computer: Computer) -> some View {
        Button {
            connect(SessionRoute(computer: computer))
        } label: {
            ComputerRow(
                name: computer.displayName,
                detail: computer.secondaryAddressDetail,
                device: computer.device,
                secondaryDetail: computer.lastConnectedText(in: locale),
                thumbnail: computer.thumbnail,
                availability: availabilityMonitor.availability(of: computer),
                latencyDisplay: availabilityMonitor.latencyDisplay(of: computer),
                protocolBadge: computer.protocolBadge,
                linkBadge: computer.linkBadge,
                groupBadge: settings.group(for: computer.id),
                isFavorite: settings.isFavorite(computer.id),
                isLiveSession: activity.activeComputerIDs.contains(computer.id)
            )
        }
        .foregroundStyle(.primary)
        .contextMenu { menu(computer) }
        .swipeActions(edge: .leading, allowsFullSwipe: false) {
            Button {
                edit(computer)
            } label: {
                Label("Edit", systemImage: "pencil")
            }
            .tint(.accentColor)
            Button {
                withAnimation(.smoothCompat(duration: 0.2)) {
                    settings.toggleFavorite(computer.id)
                }
            } label: {
                Label(
                    settings.isFavorite(computer.id) ? "Unpin" : "Pin",
                    systemImage: settings.isFavorite(computer.id) ? "star.slash" : "star.fill"
                )
            }
            .tint(.orange)
        }
        .swipeActions(edge: .trailing) {
            Button(role: .destructive) {
                computerToDelete = computer
            } label: { Label("Delete", systemImage: "trash") }
        }
    }
    #else
    private func card(_ computer: Computer, constrainForMixedGrid: Bool = false) -> some View {
        let aspectRatio = ComputerCard.previewAspectRatio(
            for: computer.thumbnail,
            constrainForMixedGrid: constrainForMixedGrid
        )
        return ComputerCard(
            name: computer.displayName,
            detail: computer.secondaryAddressDetail,
            device: computer.device,
            secondaryDetail: computer.lastConnectedText(in: .current),
            thumbnail: computer.thumbnail,
            availability: availabilityMonitor.availability(of: computer),
            latencyDisplay: availabilityMonitor.latencyDisplay(of: computer),
            protocolBadge: computer.protocolBadge,
            linkBadge: computer.linkBadge,
            groupBadge: settings.group(for: computer.id),
            isFavorite: settings.isFavorite(computer.id),
            isLiveSession: activity.activeComputerIDs.contains(computer.id),
            isSelected: selection.contains(computer.id),
            constrainForMixedGrid: constrainForMixedGrid
        )
        .onGeometryChangeCompat(for: CGFloat.self, of: { max(0, $0.size.height - $0.size.width / aspectRatio) }) {
            recordCardLabelHeight($0, for: computer.id)
        }
        .onTapGesture(count: 2) { connect(SessionRoute(computer: computer)) }
        .simultaneousGesture(
            TapGesture().onEnded {
                selection = [computer.id]
                focusedLayout = .grid
            })
        .contextMenu { menu(computer) }
        .accessibilityAction { connect(SessionRoute(computer: computer)) }
    }

    private func row(_ computer: Computer) -> some View {
        ComputerRow(
            name: computer.displayName,
            detail: computer.secondaryAddressDetail,
            device: computer.device,
            secondaryDetail: computer.lastConnectedText(in: .current),
            thumbnail: computer.thumbnail,
            availability: availabilityMonitor.availability(of: computer),
            latencyDisplay: availabilityMonitor.latencyDisplay(of: computer),
            protocolBadge: computer.protocolBadge,
            linkBadge: computer.linkBadge,
            groupBadge: settings.group(for: computer.id),
            isFavorite: settings.isFavorite(computer.id),
            isLiveSession: activity.activeComputerIDs.contains(computer.id)
        )
    }

    private func selectedComputer(in ids: Set<Computer.ID>) -> Computer? {
        guard ids.count == 1 else { return nil }
        return filteredComputers.first { ids.contains($0.id) }
    }

    private func deleteSelection() {
        computerToDelete = selectedComputer(in: selection)
    }

    private func moveSelection(_ direction: MoveCommandDirection) {
        let sections = [pinnedComputers, unpinnedComputers].filter { !$0.isEmpty }
        let shown = sections.flatMap { $0 }
        guard let first = shown.first else { return }
        guard let flatIndex = shown.firstIndex(where: { selection.contains($0.id) }) else {
            selection = [first.id]
            return
        }
        let columns = max(1, gridLayout.columns)
        switch direction {
        case .left:
            let target = flatIndex - 1
            if shown.indices.contains(target) { selection = [shown[target].id] }
        case .right:
            let target = flatIndex + 1
            if shown.indices.contains(target) { selection = [shown[target].id] }
        case .up, .down:
            var rows: [[Computer]] = []
            for section in sections {
                var offset = 0
                while offset < section.count {
                    let end = min(offset + columns, section.count)
                    rows.append(Array(section[offset..<end]))
                    offset = end
                }
            }
            for (rowIndex, row) in rows.enumerated() {
                if let colIndex = row.firstIndex(where: { selection.contains($0.id) }) {
                    let targetRowIndex = direction == .up ? rowIndex - 1 : rowIndex + 1
                    guard rows.indices.contains(targetRowIndex) else { return }
                    let targetRow = rows[targetRowIndex]
                    selection = [targetRow[min(colIndex, targetRow.count - 1)].id]
                    return
                }
            }
        @unknown default:
            return
        }
    }
    #endif

    @ViewBuilder
    private func menu(_ computer: Computer) -> some View {
        #if os(macOS)
        Section {
            Button("Connect") {
                connect(SessionRoute(computer: computer))
            }
        }
        #endif
        if let openInNewWindow {
            Section {
                Button {
                    openInNewWindow(SessionRoute(computer: computer))
                } label: { Label("Open in New Window", systemImage: "macwindow.badge.plus") }
            }
        }
        if let openFileTransfer {
            Section {
                Button {
                    openFileTransfer(SessionRoute(computer: computer))
                } label: {
                    Label("File Transfer…", systemImage: "arrow.up.arrow.down.circle")
                }
            }
        }
        Section {
            Button {
                withAnimation(.smoothCompat(duration: 0.2)) {
                    settings.toggleFavorite(computer.id)
                }
            } label: {
                Label(
                    settings.isFavorite(computer.id) ? "Unpin" : "Pin to Top",
                    systemImage: settings.isFavorite(computer.id) ? "star.slash" : "star"
                )
            }
            Button {
                copyAddress(computer.addressDescription)
            } label: {
                Label("Copy Address", systemImage: "doc.on.doc")
            }
            if let mac = settings.wakeMAC(for: computer.id) {
                Button {
                    wake(computer, mac: mac)
                } label: {
                    Label("Wake Computer", systemImage: "power")
                }
            }
        }
        if computer.usesHighPerformance, computer.endpoints.contains(where: { $0.networkConfiguration.quality == .localNetwork }) {
            Section {
                Menu {
                    ForEach(StreamBandMode.allCases) { mode in
                        Toggle(
                            String(localized: mode.title, table: "LocalOptimizations"),
                            isOn: Binding(
                                get: { computerStreamBandMode(computer) == mode },
                                set: { _ in setStreamBandMode(mode, for: computer) }
                            )
                        )
                    }
                } label: {
                    Label(String(localized: "Stream Mode", table: "LocalOptimizations"), systemImage: SessionCommand.streamMode.systemImage)
                }
            }
        }
        Section {
            Button {
                edit(computer)
            } label: {
                #if os(iOS)
                Label("Edit", systemImage: "pencil")
                #else
                Label("Edit…", systemImage: "pencil")
                #endif
            }
        }
        Section {
            Button(role: .destructive) {
                computerToDelete = computer
            } label: { Label("Delete", systemImage: "trash") }
        }
    }

    private func wake(_ computer: Computer, mac: String) {
        let hosts = computer.endpoints.map(\.address.host)
        Task {
            do {
                try await WakeOnLAN.send(macAddress: mac, broadcastHosts: hosts)
                try await Task.sleep(seconds: 2)
                guard !Task.isCancelled else { return }
                availabilityMonitor.refreshNow()
            } catch is CancellationError {
                return
            } catch {
                alert = AlertState(String(localized: "Wake Failed"), error: error)
            }
        }
    }

    private func copyAddress(_ address: String) {
        #if os(iOS)
        UIPasteboard.general.string = address
        #else
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(address, forType: .string)
        #endif
    }

    private func computerStreamBandMode(_ computer: Computer) -> StreamBandMode? {
        let modes = Set(
            computer.endpoints
                .filter { $0.networkConfiguration.quality == .localNetwork }
                .map(\.networkConfiguration.resolvedStreamBandMode)
        )
        return modes.count == 1 ? modes.first : nil
    }

    private func setStreamBandMode(_ mode: StreamBandMode, for computer: Computer) {
        do {
            try ComputerStore.shared.setStreamBandMode(mode, for: computer.id)
        } catch {
            alert = AlertState(String(localized: "Save Failed"), error: error)
        }
    }

    private func delete(_ computer: Computer) {
        do {
            try ComputerStore.shared.delete(computer.id)
            settings.pruneComputerMetadata(for: computer.id)
            cardLabelHeights.removeValue(forKey: computer.id)
        } catch {
            alert = AlertState(String(localized: "Delete Failed"), error: error)
        }
    }
}

#if os(iOS)
private extension View {
    @ViewBuilder
    func listSectionSpacingCompat() -> some View {
        if #available(iOS 17, *) {
            listSectionSpacing(.compact)
        } else {
            self
        }
    }
}
#endif
