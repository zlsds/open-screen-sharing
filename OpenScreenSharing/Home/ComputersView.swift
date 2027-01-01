import Perception
import SwiftUI
#if os(iOS)
import PhotosUI
import UIKit
#else
import AppKit
#endif

nonisolated fileprivate enum ConnectionFilter: String, CaseIterable, Identifiable, Sendable {
    case all
    case online
    case pinned
    case nearby

    var id: String { rawValue }
}

struct ComputersView: View {
    let connect: (SessionRoute) -> Void
    let openInNewWindow: ((SessionRoute) -> Void)?
    let edit: (Computer) -> Void
    let newConnection: () -> Void
    var connectNearby: ((NearbyComputer) -> Void)? = nil
    var openFileTransfer: ((SessionRoute) -> Void)? = nil
    var prepareConnect: ((SessionRoute) -> Void)? = nil
    var presentPreparedConnect: ((SessionRoute) -> Void)? = nil

    @Environment(AvailabilityMonitor.self) private var availabilityMonitor
    @Environment(NearbyBrowser.self) private var nearby
    private let store = ComputerStore.shared
    private let settings = AppSettings.shared
    private let activity = SessionActivity.shared
    @State private var computerToDelete: Computer?
    @State private var alert: AlertState?
    @State private var searchText = ""
    @State private var filter: ConnectionFilter = .all
    #if os(iOS)
    @State private var isPickingWallpaperPhoto = false
    @State private var selectedWallpaperPhoto: PhotosPickerItem?
    #endif
    @AppStorage("galleryUsesThumbnails") private var usesThumbnails = false
    @AppStorage(GalleryWallpaper.storageKey) private var galleryWallpaperRaw = GalleryWallpaper.defaultWallpaper.rawValue
    private let wallpaperStore = GalleryWallpaperStore.shared
    @State private var details: Computer?
    @State private var pendingAction: GalleryAction?

    private enum GalleryAction {
        case connect(SessionRoute)
        case presentPreparedConnect(SessionRoute)
        case transfer(SessionRoute)
        case edit(Computer)
    }

    var body: some View {
        ComputersGalleryContent(
            searchText: $searchText,
            filter: $filter,
            details: $details,
            computerToDelete: $computerToDelete,
            alert: $alert,
            usesThumbnails: usesThumbnails,
            connect: connect,
            openInNewWindow: openInNewWindow,
            edit: edit,
            newConnection: newConnection,
            connectNearby: connectNearby,
            openFileTransfer: openFileTransfer,
            refreshDiscovery: refreshDiscovery
        )
        .background {
            GalleryScenery()
                .ignoresSafeArea()
                .allowsHitTesting(false)
        }
        .background {
            MonitoredServersSync(availabilityMonitor: availabilityMonitor)
        }
        .sheet(item: $details, onDismiss: performPendingAction) { computer in
            WithPerceptionTracking {
                let current = store.computers.first { $0.id == computer.id } ?? computer
                DeviceConnectionSheet(
                    computer: current,
                    isLive: activity.activeComputerIDs.contains(current.id),
                    resolvedDevice: ComputerDeviceResolver.resolvedDevice(for: current, nearby: nearby),
                    onConnect: { endpoint in
                        let route = ComputerDeviceResolver.sessionRoute(for: current, endpoint: endpoint, nearby: nearby)
                        if let prepareConnect {
                            prepareConnect(route)
                            finish(.presentPreparedConnect(route))
                        } else {
                            finish(.connect(route))
                        }
                    },
                    onTransfer: openFileTransfer == nil ? nil : { endpoint in
                        finish(.transfer(ComputerDeviceResolver.sessionRoute(for: current, endpoint: endpoint, nearby: nearby)))
                    },
                    onEdit: { finish(.edit(current)) }
                )
            }
        }
        .navigationTitle("Connections")
        .searchable(text: $searchText, prompt: Text("Search Connections", tableName: "DeviceGallery"))
        .primaryActionsCompat {
            Button(action: newConnection) { Label("New Connection", systemImage: "plus") }
        } trailing: {
            ComputersViewToolbarMenu(
                usesThumbnails: $usesThumbnails,
                galleryWallpaperRaw: $galleryWallpaperRaw,
                refreshDiscovery: refreshDiscovery,
                clearCustomWallpaper: clearCustomWallpaper,
                choosePhoto: choosePhotoAction
            )
        }
        #if os(iOS)
        .photosPicker(isPresented: $isPickingWallpaperPhoto, selection: $selectedWallpaperPhoto, matching: .images)
        .onChangeCompat(of: selectedWallpaperPhoto) { item in
            guard let item else { return }
            selectedWallpaperPhoto = nil
            Task {
                await importCustomWallpaper(from: item)
            }
        }
        #endif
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
    }

    private var choosePhotoAction: (() -> Void)? {
        #if os(iOS)
        { isPickingWallpaperPhoto = true }
        #else
        nil
        #endif
    }

    private func refreshDiscovery() {
        availabilityMonitor.refreshNow()
        nearby.refreshNow()
    }

    private func finish(_ action: GalleryAction) {
        pendingAction = action
        details = nil
    }

    // Let the sheet finish dismissing before presenting another sheet or cover.
    private func performPendingAction() {
        guard let action = pendingAction else { return }
        pendingAction = nil
        switch action {
        case .connect(let route):
            connect(route)
        case .presentPreparedConnect(let route):
            if let presentPreparedConnect {
                presentPreparedConnect(route)
            } else {
                connect(route)
            }
        case .transfer(let route):
            openFileTransfer?(route)
        case .edit(let computer):
            edit(computer)
        }
    }

    #if os(iOS)
    private func importCustomWallpaper(from item: PhotosPickerItem) async {
        do {
            guard let data = try await item.loadTransferable(type: Data.self) else {
                throw GalleryWallpaperStore.WallpaperError.invalidImage
            }
            try await wallpaperStore.saveCustomPhoto(from: data)
            galleryWallpaperRaw = GalleryWallpaper.customPhoto.rawValue
        } catch {
            alert = AlertState(String(localized: "Couldn’t Load Photo", table: "DeviceGallery"), error: error)
        }
    }
    #endif

    private func clearCustomWallpaper() {
        do {
            try wallpaperStore.clearCustomPhoto()
            if galleryWallpaperRaw == GalleryWallpaper.customPhoto.rawValue {
                galleryWallpaperRaw = GalleryWallpaper.defaultWallpaper.rawValue
            }
        } catch {
            alert = AlertState(String(localized: "Delete Failed"), error: error)
        }
    }

    private func delete(_ computer: Computer) {
        do {
            try ComputerStore.shared.delete(computer.id)
            settings.pruneComputerMetadata(for: computer.id)
        } catch {
            alert = AlertState(String(localized: "Delete Failed"), error: error)
        }
    }
}

private struct ComputersViewToolbarMenu: View {
    @Binding var usesThumbnails: Bool
    @Binding var galleryWallpaperRaw: String
    let refreshDiscovery: () -> Void
    let clearCustomWallpaper: () -> Void
    let choosePhoto: (() -> Void)?

    private let settings = AppSettings.shared
    private let wallpaperStore = GalleryWallpaperStore.shared

    private var galleryWallpaperBinding: Binding<GalleryWallpaper> {
        Binding(
            get: {
                let resolved = GalleryWallpaper(rawValue: galleryWallpaperRaw) ?? .defaultWallpaper
                if resolved == .customPhoto, !wallpaperStore.hasCustomPhoto {
                    return .defaultWallpaper
                }
                return resolved
            },
            set: { galleryWallpaperRaw = $0.rawValue }
        )
    }

    var body: some View {
        WithPerceptionTracking {
            Menu {
                Picker(selection: Binding(get: { settings.computerLayout }, set: { settings.computerLayout = $0 })) {
                    Label("Icons", systemImage: "square.grid.2x2").tag(ComputerLayout.grid)
                    Label("List", systemImage: "list.bullet").tag(ComputerLayout.list)
                } label: {
                    Text("View As")
                }
                .pickerStyle(.inline)
                if settings.computerLayout == .grid {
                    Toggle(isOn: $usesThumbnails) {
                        Label(String(localized: "Screen Previews", table: "DeviceGallery"), systemImage: "photo")
                    }
                }
                Section {
                    Menu {
                        Picker(selection: galleryWallpaperBinding) {
                            ForEach(GalleryWallpaper.presets) { preset in
                                Label(preset.title, systemImage: preset.systemImage).tag(preset)
                            }
                            if wallpaperStore.hasCustomPhoto {
                                Label(GalleryWallpaper.customPhoto.title, systemImage: GalleryWallpaper.customPhoto.systemImage)
                                    .tag(GalleryWallpaper.customPhoto)
                            }
                        } label: {
                            Text("Wallpaper", tableName: "DeviceGallery")
                        }
                        .pickerStyle(.inline)
                        if let choosePhoto {
                            Section {
                                Button(action: choosePhoto) {
                                    Label(String(localized: "Choose Photo…", table: "DeviceGallery"), systemImage: "photo.badge.plus")
                                }
                                if wallpaperStore.hasCustomPhoto {
                                    Button(role: .destructive, action: clearCustomWallpaper) {
                                        Label(String(localized: "Clear Custom Photo", table: "DeviceGallery"), systemImage: "trash")
                                    }
                                }
                            }
                        } else if wallpaperStore.hasCustomPhoto {
                            Section {
                                Button(role: .destructive, action: clearCustomWallpaper) {
                                    Label(String(localized: "Clear Custom Photo", table: "DeviceGallery"), systemImage: "trash")
                                }
                            }
                        }
                    } label: {
                        Label(String(localized: "Wallpaper", table: "DeviceGallery"), systemImage: "photo.on.rectangle.angled")
                    }
                }
                Section {
                    Button(action: refreshDiscovery) {
                        Label("Refresh Status", systemImage: "arrow.clockwise")
                    }
                }
            } label: {
                Label("View As", systemImage: settings.computerLayout == .grid ? "square.grid.2x2" : "list.bullet")
            }
        }
    }
}

private struct MonitoredServersSync: View {
    let availabilityMonitor: AvailabilityMonitor
    @Environment(NearbyBrowser.self) private var nearby
    private let store = ComputerStore.shared

    var body: some View {
        WithPerceptionTracking {
            let servers = monitoredServers
            Color.clear
                .frame(width: 0, height: 0)
                .allowsHitTesting(false)
                .onChangeCompat(of: servers, initial: true) { updated in
                    availabilityMonitor.update(servers: updated)
                }
        }
    }

    private var monitoredServers: [ComputerAddress: RemoteProtocol] {
        var result = Dictionary(
            store.computers.flatMap { computer in computer.endpoints.map { ($0.address, computer.remoteProtocol) } },
            uniquingKeysWith: { first, _ in first }
        )
        for found in nearby.computers where found.remoteProtocol == .vnc {
            guard let address = found.address, result[address] == nil else { continue }
            let isSaved = store.computers.contains { saved in
                saved.remoteProtocol == found.remoteProtocol
                    && saved.endpoints.contains { endpoint in
                        endpoint.address.matches(address)
                            || nearby.computer(matching: endpoint.address, remoteProtocol: saved.remoteProtocol)?.id == found.id
                    }
            }
            if !isSaved {
                result[address] = .vnc
            }
        }
        return result
    }
}

private struct ConnectionFilterBar: View {
    @Binding var filter: ConnectionFilter
    let trimmedSearch: String
    let horizontalPadding: CGFloat
    let filterMotion: Namespace.ID

    @Environment(AvailabilityMonitor.self) private var availabilityMonitor
    @Environment(NearbyBrowser.self) private var nearby
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast
    @Environment(\.accessibilityReduceMotion) private var reduced
    private let store = ComputerStore.shared
    private let settings = AppSettings.shared
    private let activity = SessionActivity.shared

    private var usesOpaqueSurfaces: Bool {
        reduceTransparency || colorSchemeContrast == .increased
    }

    private var nearbyUnaddedCount: Int {
        ComputerDeviceResolver.nearbyUnadded(
            nearby: nearby,
            savedComputers: store.computers,
            trimmedSearch: trimmedSearch
        ).count
    }

    private var onlineSavedCount: Int {
        store.orderedComputers.count(where: { computer in
            availabilityMonitor.availability(of: computer) == .available
                || activity.activeComputerIDs.contains(computer.id)
        })
    }

    private var pinnedSavedCount: Int {
        store.orderedComputers.count(where: { settings.isFavorite($0.id) })
    }

    var body: some View {
        WithPerceptionTracking {
            let nearbyCount = nearbyUnaddedCount
            let pinnedCount = pinnedSavedCount
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 4) {
                    filterPill(.all, title: String(localized: "All"), count: store.orderedComputers.count + nearbyCount)
                    filterPill(.online, title: String(localized: "Online"), count: onlineSavedCount)
                    if pinnedCount > 0 || filter == .pinned {
                        filterPill(.pinned, title: String(localized: "Pinned"), count: pinnedCount)
                    }
                    if nearbyCount > 0 || filter == .nearby {
                        filterPill(.nearby, title: String(localized: "Nearby"), count: nearbyCount)
                    }
                }
                .padding(4)
                .filterTrackSurface(opaque: usesOpaqueSurfaces)
                .padding(.horizontal, horizontalPadding)
                .padding(.vertical, 6)
            }
        }
    }

    private func filterPill(_ item: ConnectionFilter, title: String, count: Int) -> some View {
        let selected = filter == item
        return Button {
            withAnimation(reduced ? nil : .spring(duration: 0.28, bounce: 0.12)) { filter = item }
        } label: {
            HStack(spacing: 5) {
                Text(title)
                if count > 0 {
                    Text(verbatim: "\(count)")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(selected ? Color.white.opacity(0.88) : .secondary)
                }
            }
            .font(.subheadline.weight(selected ? .semibold : .regular))
            .foregroundStyle(selected ? .white : .primary)
            .padding(.horizontal, 13)
            .frame(minHeight: 38)
            .background {
                if selected {
                    Capsule()
                        .fill(Color.accentColor)
                        .matchedGeometryEffect(id: "activeFilter", in: filterMotion)
                }
            }
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

private struct ComputersGalleryContent: View {
    @Binding var searchText: String
    @Binding var filter: ConnectionFilter
    @Binding var details: Computer?
    @Binding var computerToDelete: Computer?
    @Binding var alert: AlertState?
    let usesThumbnails: Bool
    let connect: (SessionRoute) -> Void
    let openInNewWindow: ((SessionRoute) -> Void)?
    let edit: (Computer) -> Void
    let newConnection: () -> Void
    let connectNearby: ((NearbyComputer) -> Void)?
    let openFileTransfer: ((SessionRoute) -> Void)?
    let refreshDiscovery: () -> Void

    @Environment(AvailabilityMonitor.self) private var availabilityMonitor
    @Environment(NearbyBrowser.self) private var nearby
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.accessibilityReduceMotion) private var reduced
    #if os(iOS)
    @Environment(\.horizontalSizeClass) private var sizeClass
    @Environment(\.locale) private var locale
    #else
    @State private var selection: Set<Computer.ID> = []
    @FocusState private var focusedLayout: ComputerLayout?
    #endif
    @State private var visibleSize: CGSize = .zero
    @Namespace private var filterMotion

    private let store = ComputerStore.shared
    private let settings = AppSettings.shared
    private let activity = SessionActivity.shared
    private static let gridPadding: CGFloat = 12

    private var margin: CGFloat {
        #if os(iOS)
        sizeClass == .compact ? 16 : 20
        #else
        20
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
        ComputerDeviceResolver.nearbyUnadded(
            nearby: nearby,
            savedComputers: store.computers,
            trimmedSearch: trimmedSearch
        )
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

    private var canReorder: Bool {
        trimmedSearch.isEmpty && filter == .all && pinnedComputers.isEmpty
    }

    private func isComputerOnline(_ computer: Computer) -> Bool {
        availabilityMonitor.availability(of: computer) == .available || activity.activeComputerIDs.contains(computer.id)
    }

    var body: some View {
        WithPerceptionTracking {
            #if os(iOS)
            content
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .onGeometryChangeCompat(for: CGSize.self, of: { $0.size }) { visibleSize = $0 }
            #else
            VStack(spacing: 0) {
                if showsFilterBar {
                    filterBarView(horizontalPadding: margin)
                }
                content
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .onGeometryChangeCompat(for: CGSize.self, of: { $0.size }) { visibleSize = $0 }
            }
            #endif
        }
    }

    private func filterBarView(horizontalPadding: CGFloat) -> some View {
        ConnectionFilterBar(
            filter: $filter,
            trimmedSearch: trimmedSearch,
            horizontalPadding: horizontalPadding,
            filterMotion: filterMotion
        )
    }

    @ViewBuilder
    private var content: some View {
        let pinned = pinnedComputers
        let unpinned = unpinnedComputers
        let shown = filteredComputers
        let discovered = visibleNearby
        let isInitialEmpty = store.orderedComputers.isEmpty && nearbyUnadded.isEmpty && filter == .all && trimmedSearch.isEmpty
        let isFilteredEmpty = !isInitialEmpty && shown.isEmpty && discovered.isEmpty

        if settings.computerLayout == .list {
            listContent(
                pinned: pinned,
                unpinned: unpinned,
                discovered: discovered,
                isInitialEmpty: isInitialEmpty,
                isFilteredEmpty: isFilteredEmpty
            )
        } else if #available(iOS 27, macOS 27, *) {
            gridScrollView(
                pinned: pinned,
                unpinned: unpinned,
                nearby: discovered,
                isInitialEmpty: isInitialEmpty,
                isFilteredEmpty: isFilteredEmpty
            ) {
                ForEach(unpinned) { computer in card(computer) }
                    .reorderable()
            }
            .reorderContainer(for: Computer.self, isEnabled: canReorder) { difference in
                guard canReorder else { return }
                move(difference)
            }
        } else {
            gridScrollView(
                pinned: pinned,
                unpinned: unpinned,
                nearby: discovered,
                isInitialEmpty: isInitialEmpty,
                isFilteredEmpty: isFilteredEmpty
            ) {
                ForEach(unpinned) { computer in card(computer) }
            }
        }
    }

    @ViewBuilder
    private func listContent(
        pinned: [Computer],
        unpinned: [Computer],
        discovered: [NearbyComputer],
        isInitialEmpty: Bool,
        isFilteredEmpty: Bool
    ) -> some View {
        if isInitialEmpty {
            #if os(iOS)
            ScrollView {
                initialEmptyContent
                    .frame(maxWidth: .infinity, minHeight: max(240, visibleSize.height - 48))
            }
            .scrollEdgeEffectStyle(.soft, for: .all)
            .refreshable {
                refreshDiscovery()
                try? await Task.sleep(seconds: 0.4)
            }
            #else
            initialEmptyContent
            #endif
        } else {
            #if os(iOS)
            List {
                if showsFilterBar {
                    Section {
                        filterBarView(horizontalPadding: 0)
                            .listRowInsets(EdgeInsets())
                            .listRowBackground(Color.clear)
                            .listRowSeparator(.hidden)
                    }
                }
                if isFilteredEmpty {
                    Section {
                        emptyFilteredContent
                            .frame(maxWidth: .infinity, minHeight: max(200, visibleSize.height - 140))
                            .listRowInsets(EdgeInsets())
                            .listRowBackground(Color.clear)
                            .listRowSeparator(.hidden)
                    }
                } else {
                    if !pinned.isEmpty {
                        Section("Pinned") {
                            ForEach(pinned) { computer in row(computer) }
                        }
                    }
                    if !unpinned.isEmpty {
                        Section {
                            ForEach(unpinned) { computer in row(computer) }
                                .onMove(perform: canReorder ? { move(from: $0, to: $1) } : nil)
                        } header: {
                            if !pinned.isEmpty {
                                Text("Connections")
                            }
                        }
                    }
                    nearbyListSection(discovered)
                }
            }
            .listStyle(.insetGrouped)
            .scrollContentBackground(.hidden)
            .scrollEdgeEffectStyle(.soft, for: .all)
            .listSectionSpacing(.compact)
            .refreshable {
                refreshDiscovery()
                try? await Task.sleep(seconds: 0.4)
            }
            #else
            if isFilteredEmpty {
                emptyFilteredContent
            } else {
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
                .scrollContentBackground(.hidden)
                .focused($focusedLayout, equals: .list)
                .onAppear { focusedLayout = .list }
                .contextMenu(forSelectionType: Computer.ID.self) { ids in
                    if let computer = selectedComputer(in: ids) {
                        menu(computer)
                    }
                } primaryAction: { ids in
                    ids.compactMap { id in store.computers.first { $0.id == id } }.forEach {
                        connect(ComputerDeviceResolver.sessionRoute(for: $0, nearby: nearby))
                    }
                }
                .onDeleteCommand(perform: deleteSelection)
            }
            #endif
        }
    }

    private func gridScrollView(
        pinned: [Computer],
        unpinned: [Computer],
        nearby discovered: [NearbyComputer],
        isInitialEmpty: Bool,
        isFilteredEmpty: Bool,
        @ViewBuilder unpinnedCards: () -> some View
    ) -> some View {
        let layout = gridLayout
        let sectionHeaderSpacing: CGFloat = layout.isCompactTwoColumn ? 8 : 12
        #if os(iOS)
        return ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                if showsFilterBar {
                    filterBarView(horizontalPadding: margin)
                }
                if isInitialEmpty {
                    initialEmptyContent
                        .frame(maxWidth: .infinity, minHeight: max(240, visibleSize.height - 48))
                } else if isFilteredEmpty {
                    emptyFilteredContent
                        .frame(maxWidth: .infinity, minHeight: max(200, visibleSize.height - 72))
                } else {
                    VStack(alignment: .leading, spacing: layout.rowSpacing) {
                        if !pinned.isEmpty {
                            VStack(alignment: .leading, spacing: sectionHeaderSpacing) {
                                Text("Pinned")
                                    .font(.headline)
                                    .foregroundStyle(.secondary)
                                LazyVGrid(columns: gridColumns, alignment: .leading, spacing: layout.rowSpacing) {
                                    ForEach(pinned) { computer in card(computer) }
                                }
                            }
                        }
                        if !unpinned.isEmpty {
                            VStack(alignment: .leading, spacing: sectionHeaderSpacing) {
                                if !pinned.isEmpty {
                                    Text("Connections")
                                        .font(.headline)
                                        .foregroundStyle(.secondary)
                                }
                                LazyVGrid(columns: gridColumns, alignment: .leading, spacing: layout.rowSpacing, content: unpinnedCards)
                            }
                        }
                        nearbyGridSection(discovered)
                    }
                    .padding(.horizontal, margin)
                    .padding(.vertical, Self.gridPadding)
                }
            }
            .frame(maxWidth: .infinity, alignment: .topLeading)
        }
        .scrollEdgeEffectStyle(.soft, for: .all)
        .refreshable {
            refreshDiscovery()
            try? await Task.sleep(seconds: 0.4)
        }
        #else
        let unpinnedCardsView = unpinnedCards()
        return ScrollViewReader { proxy in
            ScrollView {
                if isInitialEmpty {
                    initialEmptyContent
                        .frame(maxWidth: .infinity, minHeight: max(240, visibleSize.height))
                } else if isFilteredEmpty {
                    emptyFilteredContent
                        .frame(maxWidth: .infinity, minHeight: max(200, visibleSize.height))
                } else {
                    VStack(alignment: .leading, spacing: layout.rowSpacing) {
                        if !pinned.isEmpty {
                            VStack(alignment: .leading, spacing: sectionHeaderSpacing) {
                                Text("Pinned")
                                    .font(.headline)
                                    .foregroundStyle(.secondary)
                                LazyVGrid(columns: gridColumns, alignment: .leading, spacing: layout.rowSpacing) {
                                    ForEach(pinned) { computer in card(computer) }
                                }
                            }
                        }
                        if !unpinned.isEmpty {
                            VStack(alignment: .leading, spacing: sectionHeaderSpacing) {
                                if !pinned.isEmpty {
                                    Text("Connections")
                                        .font(.headline)
                                        .foregroundStyle(.secondary)
                                }
                                LazyVGrid(columns: gridColumns, alignment: .leading, spacing: layout.rowSpacing) { unpinnedCardsView }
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
            connect(ComputerDeviceResolver.sessionRoute(for: computer, nearby: nearby))
            return .handled
        }
        .onMoveCommand(perform: moveSelection)
        .onDeleteCommand(perform: deleteSelection)
        #endif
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
            .buttonStyle(.glassProminent)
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
                        withAnimation(reduced ? nil : .spring(duration: 0.28, bounce: 0.12)) {
                            filter = .all
                        }
                    }
                    .buttonStyle(.glass)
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
                        NearbyComputerRow(computer: computer)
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
        let layout = gridLayout
        if !discovered.isEmpty {
            VStack(alignment: .leading, spacing: layout.isCompactTwoColumn ? 8 : 12) {
                Text("Nearby")
                    .font(.headline)
                    .foregroundStyle(.secondary)
                LazyVGrid(columns: gridColumns, alignment: .leading, spacing: layout.rowSpacing) {
                    ForEach(discovered) { computer in
                        NearbyComputerTile(computer: computer) {
                            if let connectNearby { connectNearby(computer) } else { newConnection() }
                        }
                        .disabled(computer.address == nil)
                    }
                }
            }
        }
    }

    private func card(_ computer: Computer) -> some View {
        SavedComputerTile(
            computer: computer,
            usesThumbnail: usesThumbnails,
            open: { details = computer },
            quickConnect: { connect(ComputerDeviceResolver.sessionRoute(for: computer, nearby: nearby)) }
        )
        #if os(iOS)
        .hoverEffectDisabledCompat()
        #else
        .overlay {
            if selection.contains(computer.id) {
                RoundedRectangle(cornerRadius: 26).strokeBorder(Color.accentColor, lineWidth: 2)
                    .allowsHitTesting(false)
            }
        }
        .simultaneousGesture(TapGesture().onEnded {
            selection = [computer.id]
            focusedLayout = .grid
        })
        #endif
        .contextMenu { menu(computer) }
    }

    #if os(iOS)
    private func row(_ computer: Computer) -> some View {
        Button {
            connect(ComputerDeviceResolver.sessionRoute(for: computer, nearby: nearby))
        } label: {
            SavedComputerRow(computer: computer, locale: locale)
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
    private func row(_ computer: Computer) -> some View {
        SavedComputerRow(computer: computer, locale: .current)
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
        let layout = gridLayout
        return Array(
            repeating: GridItem(
                layout.cardWidth.map { .fixed($0) } ?? .flexible(),
                spacing: layout.cardSpacing,
                alignment: .top
            ),
            count: layout.columns
        )
    }

    private var gridLayout: ComputersGridConfiguration {
        let count = max(1, max(pinnedComputers.count, max(unpinnedComputers.count, visibleNearby.count)))
        #if os(iOS)
        let isCompact = sizeClass == .compact
        let isMacOS = false
        #else
        let isCompact = false
        let isMacOS = true
        #endif
        return ComputersGridLayout.resolve(
            availableContainerWidth: visibleSize.width,
            isCompactHorizontalSizeClass: isCompact,
            isAccessibilityDynamicType: dynamicTypeSize.isAccessibilitySize,
            isMacOS: isMacOS,
            itemCount: count,
            horizontalMargin: margin
        )
    }

    @ViewBuilder
    private func menu(_ computer: Computer) -> some View {
        Button {
            details = computer
        } label: {
            Label(String(localized: "Connection Details", table: "DeviceGallery"), systemImage: "info.circle")
        }
        #if os(macOS)
        Section {
            Button("Connect") {
                connect(ComputerDeviceResolver.sessionRoute(for: computer, nearby: nearby))
            }
        }
        #endif
        if let openInNewWindow {
            Section {
                Button {
                    openInNewWindow(ComputerDeviceResolver.sessionRoute(for: computer, nearby: nearby))
                } label: { Label("Open in New Window", systemImage: "macwindow.badge.plus") }
            }
        }
        if let openFileTransfer {
            Section {
                Button {
                    openFileTransfer(ComputerDeviceResolver.sessionRoute(for: computer, nearby: nearby))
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
}

private struct SavedComputerTile: View {
    let computer: Computer
    let usesThumbnail: Bool
    let open: () -> Void
    let quickConnect: () -> Void

    @Environment(AvailabilityMonitor.self) private var availabilityMonitor
    @Environment(NearbyBrowser.self) private var nearby
    private let settings = AppSettings.shared
    private let activity = SessionActivity.shared

    var body: some View {
        WithPerceptionTracking {
            let group = settings.group(for: computer.id)
            let subtitle = [group, computer.endpoints.count > 1 ? nil : computer.linkBadge, computer.protocolBadge]
                .compactMap { $0 }.joined(separator: " · ")
            DeviceTile(
                name: computer.displayName,
                device: ComputerDeviceResolver.resolvedDevice(for: computer, nearby: nearby),
                subtitle: subtitle,
                availability: availabilityMonitor.availability(of: computer),
                latency: availabilityMonitor.latencyDisplay(of: computer),
                thumbnail: usesThumbnail ? computer.thumbnail : nil,
                pinned: settings.isFavorite(computer.id),
                live: activity.activeComputerIDs.contains(computer.id),
                open: open,
                quickConnect: quickConnect
            )
        }
    }
}

private struct NearbyComputerTile: View {
    let computer: NearbyComputer
    let open: () -> Void

    @Environment(AvailabilityMonitor.self) private var availabilityMonitor

    private var latency: LatencyDisplay? {
        guard computer.remoteProtocol == .vnc else { return .unmeasured }
        guard let address = computer.address else { return nil }
        return availabilityMonitor.latencyDisplay(of: address, remoteProtocol: .vnc)
    }

    var body: some View {
        WithPerceptionTracking {
            DeviceTile(
                name: computer.name,
                device: DeviceAppearance(model: computer.model ?? ""),
                subtitle: computer.remoteProtocol == .rdp ? "RDP · LAN" : "VNC · LAN",
                availability: .available,
                latency: latency,
                resolving: computer.address == nil,
                open: open
            )
        }
    }
}

private struct SavedComputerRow: View {
    let computer: Computer
    let locale: Locale

    @Environment(AvailabilityMonitor.self) private var availabilityMonitor
    @Environment(NearbyBrowser.self) private var nearby
    private let settings = AppSettings.shared
    private let activity = SessionActivity.shared

    var body: some View {
        WithPerceptionTracking {
            ComputerRow(
                name: computer.displayName,
                detail: computer.secondaryAddressDetail,
                device: ComputerDeviceResolver.resolvedDevice(for: computer, nearby: nearby),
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
    }
}

private struct NearbyComputerRow: View {
    let computer: NearbyComputer

    @Environment(AvailabilityMonitor.self) private var availabilityMonitor

    private var latency: LatencyDisplay? {
        guard computer.remoteProtocol == .vnc else { return .unmeasured }
        guard let address = computer.address else { return nil }
        return availabilityMonitor.latencyDisplay(of: address, remoteProtocol: .vnc)
    }

    var body: some View {
        WithPerceptionTracking {
            ComputerRow(
                name: computer.name,
                detail: computer.secondaryAddressDetail,
                device: DeviceAppearance(model: computer.model ?? ""),
                availability: .available,
                latencyDisplay: latency,
                protocolBadge: computer.remoteProtocol == .rdp ? "RDP" : "VNC",
                linkBadge: "LAN",
                isResolving: computer.address == nil
            )
        }
    }
}

@MainActor
private enum ComputerDeviceResolver {
    static func nearbyUnadded(
        nearby: NearbyBrowser,
        savedComputers: [Computer],
        trimmedSearch: String
    ) -> [NearbyComputer] {
        nearby.computers.filter { found in
            guard found.address != nil else { return false }
            let isSaved = savedComputers.contains { saved in
                saved.remoteProtocol == found.remoteProtocol
                    && saved.endpoints.contains { endpoint in
                        found.address.map(endpoint.address.matches) == true
                            || nearby.computer(matching: endpoint.address, remoteProtocol: saved.remoteProtocol)?.id == found.id
                    }
            }
            guard !isSaved else { return false }
            guard !trimmedSearch.isEmpty else { return true }
            let addressText = found.address?.description(defaultPort: found.remoteProtocol.defaultPort) ?? ""
            return found.name.localizedCaseInsensitiveContains(trimmedSearch)
                || addressText.localizedCaseInsensitiveContains(trimmedSearch)
        }
    }

    private static func hasRecognizedModel(_ nearbyComputer: NearbyComputer) -> Bool {
        guard let model = nearbyComputer.model, !model.isEmpty else { return false }
        return DeviceAppearance(model: model).kind != .generic
    }

    private static func matchingNearbyComputer(for computer: Computer, nearby: NearbyBrowser) -> NearbyComputer? {
        for endpoint in computer.endpoints {
            if let found = nearby.computer(matching: endpoint.address, remoteProtocol: computer.remoteProtocol),
               hasRecognizedModel(found)
            {
                return found
            }
            if let found = nearby.computers.first(where: {
                $0.remoteProtocol == computer.remoteProtocol
                    && $0.address.map(endpoint.address.matches) == true
                    && hasRecognizedModel($0)
            }) {
                return found
            }
        }
        for endpoint in computer.endpoints {
            if let found = nearby.host(matching: endpoint.address),
               found.remoteProtocol == computer.remoteProtocol,
               hasRecognizedModel(found)
            {
                return found
            }
        }
        let trimmedName = computer.name.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedName.isEmpty {
            if let found = nearby.computers.first(where: {
                $0.remoteProtocol == computer.remoteProtocol
                    && $0.name.localizedCaseInsensitiveCompare(trimmedName) == .orderedSame
                    && hasRecognizedModel($0)
            }) {
                return found
            }
        }
        return nil
    }

    static func resolvedModel(for computer: Computer, nearby: NearbyBrowser) -> String? {
        let savedDevice = computer.device
        if savedDevice.kind != .generic {
            return computer.model.isEmpty ? nil : computer.model
        }
        guard let matched = matchingNearbyComputer(for: computer, nearby: nearby),
              let model = matched.model?.trimmingCharacters(in: .whitespacesAndNewlines),
              !model.isEmpty
        else {
            return computer.model.isEmpty ? nil : computer.model
        }
        return model
    }

    static func resolvedDevice(for computer: Computer, nearby: NearbyBrowser) -> DeviceAppearance {
        let savedDevice = computer.device
        if savedDevice.kind != .generic {
            return savedDevice
        }
        if let model = resolvedModel(for: computer, nearby: nearby) {
            let fallback = DeviceAppearance(model: model, enclosureColor: computer.enclosureColor)
            if fallback.kind != .generic {
                return fallback
            }
        }
        return savedDevice
    }

    static func sessionRoute(for computer: Computer, endpoint: ComputerEndpoint? = nil, nearby: NearbyBrowser) -> SessionRoute {
        var route = SessionRoute(computer: computer, endpoint: endpoint)
        if route.model == nil || DeviceAppearance(model: route.model ?? "").kind == .generic,
           let resolved = resolvedModel(for: computer, nearby: nearby)
        {
            route.model = resolved
        }
        return route
    }
}

private extension View {
    @ViewBuilder
    func filterTrackSurface(opaque: Bool) -> some View {
        if opaque {
            background(Self.opaqueFilterTrackFill, in: Capsule())
                .overlay(Capsule().strokeBorder(Color.primary.opacity(0.18), lineWidth: 1))
        } else {
            glassEffect(.regular, in: Capsule())
        }
    }

    private static var opaqueFilterTrackFill: Color {
        #if os(iOS)
        Color(uiColor: .secondarySystemGroupedBackground)
        #else
        Color(nsColor: .controlBackgroundColor)
        #endif
    }
}
