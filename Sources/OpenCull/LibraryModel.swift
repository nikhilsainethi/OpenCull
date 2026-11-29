import AppKit
import CullCore
import ImageIO
import Observation
import SwiftUI
import UniformTypeIdentifiers

enum LibraryFilter: String, CaseIterable, Identifiable {
    case all, undecided, picks, rejects, suggestedPicks, flagged, review, edited
    var id: String { rawValue }
    var title: String {
        switch self {
        case .all: "All photos"; case .undecided: "Undecided"; case .picks: "Picks"
        case .rejects: "Rejects"; case .suggestedPicks: "Suggested picks"; case .flagged: "Has issues"
        case .review: "Needs review"; case .edited: "Edited"
        }
    }
    func matches(_ item: PhotoItem) -> Bool {
        switch self {
        case .all, .edited: true
        case .undecided: item.decision == .undecided
        case .picks: item.decision == .pick
        case .rejects: item.decision == .reject
        case .suggestedPicks: item.suggestion == .pick
        case .flagged: !item.issues.isEmpty
        case .review: item.needsReview
        }
    }
}

struct AlertMessage: Identifiable {
    let id = UUID()
    let title: String
    let message: String
}

struct GridSection: Identifiable {
    let id: String
    let title: String?
    let items: [PhotoItem]
}

/// A detached loader owns this immutable value snapshot until the MainActor
/// installs it. SessionStore is itself Sendable and all other payloads are values.
private struct LoadedAlbum: @unchecked Sendable {
    let store: SessionStore
    let items: [PhotoItem]
    let records: [String: PhotoWorkspaceRecord]
    let fingerprints: [String: String]
    let analysisCache: [String: PhotoAnalysis]
    let savedDecisions: [String: SessionStore.Entry]
    let savedRecords: [String: PhotoWorkspaceRecord]
    let messages: [String]
    let importManifest: PhotoImportManifest?
    let provenanceByID: [String: PhotoImportManifest.Item]
}

typealias DestinationPanelPresenter = @MainActor (String, @escaping @MainActor (URL?) -> Void) -> (@MainActor () -> Void)

@MainActor @Observable
final class LibraryModel {
    private(set) var folder: URL?
    private(set) var items: [PhotoItem] = []
    var selectedID: PhotoItem.ID?
    var selection: Set<String> = []
    var filter: LibraryFilter = .all { didSet { reconcileSelection() } }
    var searchText = "" { didSet { reconcileSelection() } }
    var mode: WorkspaceMode = .cull { didSet { if mode == .compare { prepareComparison() } } }
    var zoom: ZoomMode = .fit
    var showOriginal = false
    var showGroups = true
    var showFaceBoxes = false
    var recursive = false
    var autoAdvance = true { didSet { defaults.set(autoAdvance, forKey: "autoAdvance") } }
    var usePreferences = false { didSet { defaults.set(usePreferences, forKey: "usePreferences"); reevaluate() } }
    var targetCount = 50
    private(set) var shootPeople = ShootPeopleIndex()
    private(set) var isIndexingPeople = false
    private(set) var hasIndexedPeople = false
    private(set) var peopleProgress = ""
    private(set) var peopleRevision = 0
    @ObservationIgnored private var peopleRequest = UUID()
    @ObservationIgnored private var peopleCancellation: Progress?
    @ObservationIgnored private var peopleDirty = false
    @ObservationIgnored private let describeFaces: FaceEvidenceReader
    private(set) var isAnalyzing = false
    private(set) var analyzedCount = 0
    private(set) var isExporting = false
    private(set) var isChoosingDestination = false
    private(set) var exportProgress = ""
    private(set) var isFindingDuplicates = false
    private(set) var importManifest: PhotoImportManifest?
    private(set) var importProgress = ""
    private(set) var importCancellationID = UUID()
    private(set) var isImporting = false
    private(set) var isOpening = false
    private(set) var layoutVersion = 0
    private(set) var editRevision = 0
    private(set) var saveStatus = "Saved"
    private(set) var hasUnsavedChanges = false
    private(set) var recentAlbums: [RecentAlbum] = []
    private(set) var styles: [SavedStyle] = []
    private(set) var preference = PreferenceProfile()
    var alert: AlertMessage?
    var grouping: GroupingOptions { didSet { optionsChanged() } }
    var scoring: ScoringOptions { didSet { optionsChanged() } }
    @ObservationIgnored weak var window: NSWindow?
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let io: WorkspaceIO
    @ObservationIgnored private let analyzePhoto: @Sendable (URL, URL?) throws -> PhotoAnalysis
    @ObservationIgnored private let scanPhotos: @Sendable (URL, Bool) throws -> [PhotoItem]
    @ObservationIgnored private let presentDestination: DestinationPanelPresenter
    @ObservationIgnored private var destinationIntent = UUID()
    @ObservationIgnored private var destinationRequest: (id: UUID, continuation: CheckedContinuation<URL?, Never>)?
    @ObservationIgnored private var cancelDestinationPanel: (@MainActor () -> Void)?
    @ObservationIgnored private var store: SessionStore?
    @ObservationIgnored private var analysisCache: [String: PhotoAnalysis] = [:]
    @ObservationIgnored private var fingerprints: [String: String] = [:]
    // Keep entries outside the current scan (for example excluded subfolders).
    // They are validated against source fingerprints when rediscovered.
    @ObservationIgnored private var retainedDecisions: [String: SessionStore.Entry] = [:]
    @ObservationIgnored private var retainedRecords: [String: PhotoWorkspaceRecord] = [:]
    private(set) var records: [String: PhotoWorkspaceRecord] = [:]
    @ObservationIgnored private var examples: [String: PreferenceExample] = [:]
    @ObservationIgnored private var importTask: Task<PhotoImportResult, Error>?
    @ObservationIgnored private var importRequest = UUID()
    @ObservationIgnored private var dropReceiptID: UUID?
    @ObservationIgnored private var sourcePanel: NSOpenPanel?
    @ObservationIgnored private var sourcePanelRequest = UUID()
    @ObservationIgnored private var ownedPhotosScratch: Set<URL> = []
    @ObservationIgnored private var photosStaging: URL?
    @ObservationIgnored private var provenanceByID: [String: PhotoImportManifest.Item] = [:]
    @ObservationIgnored private var captureDateOverrides: [String: Date] = [:]
    @ObservationIgnored private var analysisTask: Task<Void, Never>?
    @ObservationIgnored private var saveTask: Task<Void, Never>?
    @ObservationIgnored private var generation = UUID()
    @ObservationIgnored private var openingRequest = UUID()
    @ObservationIgnored private var openingTask: Task<LoadedAlbum, Error>?
    @ObservationIgnored private var workspaceRevision = 0
    @ObservationIgnored private var indexByID: [String: Int] = [:]
    private var burstRecommendations: [Int: BurstRecommendation] = [:]
    @ObservationIgnored private var burstFirstIndex: [Int: Int] = [:]
    private var undoStack: [WorkspaceSnapshot] = []
    private var redoStack: [WorkspaceSnapshot] = []
    @ObservationIgnored private var lastEditKey: String?
    @ObservationIgnored private var lastEditDate = Date.distantPast
    var canUndo: Bool { !undoStack.isEmpty }
    var canRedo: Bool { !redoStack.isEmpty }
    var undoTitle: String { undoStack.last.map { "Undo \($0.name)" } ?? "Undo" }
    var redoTitle: String { redoStack.last.map { "Redo \($0.name)" } ?? "Redo" }

    init(appDataDirectory: URL? = nil, defaults: UserDefaults = .standard,
         analyze: @escaping @Sendable (URL, URL?) throws -> PhotoAnalysis = { try PhotoAnalyzer().analyze(url: $0, fallback: $1) },
         scan: @escaping @Sendable (URL, Bool) throws -> [PhotoItem] = { try PhotoScanner.scan(folder: $0, recursive: $1) },
         describeFaces: FaceDescriptorReader? = nil,
         presentDestination: @escaping DestinationPanelPresenter = LibraryModel.presentDestinationPanel) {
        self.defaults = defaults
        if let describeFaces {
            self.describeFaces = { item in ShootFaceEvidence(descriptors: try describeFaces(item)) }
        } else {
            self.describeFaces = { item in try ShootFaceMatcher.evidence(for: item) }
        }
        analyzePhoto = analyze
        scanPhotos = scan
        self.presentDestination = presentDestination
        let root = appDataDirectory ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("OpenCull", isDirectory: true)
        io = WorkspaceIO(root: root)
        Task.detached(priority: .utility) {
            ImportScratchRecovery.recover(in: root.appendingPathComponent("Imports"), prefixes: [".opencull-import-"])
            ImportScratchRecovery.recover(in: root.appendingPathComponent("Staging"), prefixes: ["Photos-"])
            ImportScratchRecovery.recover(in: FileManager.default.temporaryDirectory, prefixes: ["OpenCull-Drop-"])
        }
        grouping = defaults.data(forKey: "grouping").flatMap { try? JSONDecoder().decode(GroupingOptions.self, from: $0) } ?? GroupingOptions()
        scoring = defaults.data(forKey: "scoring").flatMap { try? JSONDecoder().decode(ScoringOptions.self, from: $0) } ?? ScoringOptions()
        autoAdvance = defaults.object(forKey: "autoAdvance") as? Bool ?? true
        usePreferences = defaults.bool(forKey: "usePreferences")
        do {
            if let global = try io.read(GlobalWorkspaceDocument.self, at: io.globalURL) {
                recentAlbums = global.recents
                styles = global.styles
                examples = global.examples
                rebuildPreference()
            }
        } catch { reportSaveError(error) }
    }

    var visibleItems: [PhotoItem] { items.filter(matches) }
    var selectedItem: PhotoItem? {
        guard let id = selectedID, let index = indexByID[id], matches(items[index]) else { return nil }
        return items[index]
    }
    var selectedItems: [PhotoItem] {
        let ids = selection.isEmpty ? Set([selectedID].compactMap { $0 }) : selection
        return visibleItems.filter { ids.contains($0.id) }
    }
    var comparisonItems: [PhotoItem] { Array(selectedItems.prefix(4)) }
    var selectedRecipe: EditRecipe { selectedItem.map { recipe(for: $0) } ?? .identity }
    var counts: (total: Int, picks: Int, rejects: Int, undecided: Int) {
        let picks = items.filter { $0.decision == .pick }.count
        let rejects = items.filter { $0.decision == .reject }.count
        return (items.count, picks, rejects, items.count - picks - rejects)
    }
    var sections: [GridSection] {
        guard showGroups else { return [GridSection(id: "all", title: nil, items: visibleItems)] }
        var result: [GridSection] = []
        for item in visibleItems {
            let id = item.groupSize > 1 ? "group-\(item.groupID ?? -1)" : "single-\(item.id)"
            if result.last?.id == id {
                let old = result.removeLast()
                result.append(GridSection(id: id, title: old.title, items: old.items + [item]))
            } else {
                result.append(GridSection(id: id, title: item.groupSize > 1 ? "Similar shots · \(item.groupSize)" : nil, items: [item]))
            }
        }
        return result
    }
    private func matches(_ item: PhotoItem) -> Bool {
        guard filter.matches(item) else { return false }
        if filter == .edited && recipe(for: item).isIdentity { return false }
        let words = searchText.lowercased().split(whereSeparator: \.isWhitespace)
        guard !words.isEmpty else { return true }
        let haystack = ([item.fileName] + (item.analysis?.labels ?? []) + item.issues.map(\.label)).joined(separator: " ").lowercased()
        return words.allSatisfy { haystack.contains($0) }
    }
    func recipe(for item: PhotoItem) -> EditRecipe { records[item.id]?.recipe ?? .identity }
    func keyFace(for item: PhotoItem) -> Int? { records[item.id]?.keyFace }
    func item(withID id: String) -> PhotoItem? {
        indexByID[id].map { items[$0] }
    }

    func burstRecommendation(for itemID: String) -> BurstRecommendation? {
        guard !isAnalyzing, let group = item(withID: itemID)?.groupID else { return nil }
        return burstRecommendations[group]
    }

    func burstShotNumber(for itemID: String) -> Int? {
        guard let index = indexByID[itemID], let group = items[index].groupID,
              let first = burstFirstIndex[group] else { return nil }
        return index - first + 1
    }

    func pickBurstPhoto(_ itemID: String, from anchorID: String) {
        guard !isOpening, let result = burstRecommendation(for: anchorID),
              itemID == result.winnerID || itemID == result.runnerUpID,
              let photo = item(withID: itemID), photo.decision != .pick else { return }
        setDecision(.pick, targets: [photo], advance: false)
    }

    func groupMaxSharpness(for item: PhotoItem) -> Float? {
        guard let group = item.groupID, item.groupSize > 1 else { return nil }
        return items.filter { $0.groupID == group }.compactMap { $0.analysis?.subjectSharpness }.max()
    }
    func select(_ id: String, extending: Bool = false) {
        guard let index = indexByID[id], matches(items[index]) else { return }
        if extending {
            if selection.contains(id), selection.count > 1 { selection.remove(id) } else { selection.insert(id) }
        } else { selection = [id] }
        selectedID = selection.contains(id) ? id : selectedItems.first?.id
        if mode == .compare { capComparisonSelection() }
    }
    func selectAllVisible() {
        selection = Set(visibleItems.map(\.id)); selectedID = visibleItems.first?.id
        if mode == .compare { capComparisonSelection() }
    }
    private func reconcileSelection() {
        let visible = visibleItems
        let ids = Set(visible.map(\.id))
        selection.formIntersection(ids)
        if selectedID.map({ !ids.contains($0) }) ?? true {
            selectedID = visible.first(where: { selection.contains($0.id) })?.id ?? visible.first?.id
        }
        if let selectedID { selection.insert(selectedID) }
        if selection.isEmpty, let selectedID { selection = [selectedID] }
        if mode == .compare { capComparisonSelection() }
    }

    var canImport: Bool { !isChoosingDestination && !isExporting && !isImporting && !isOpening }

    func provenance(for item: PhotoItem) -> PhotoImportManifest.Item? { provenanceByID[item.id] }

    func showImportPanel(source: ImportSourceKind = .files) {
        guard canImport else { return }
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true; panel.canChooseFiles = true; panel.allowsMultipleSelection = true
        panel.prompt = "Import copies"
        panel.message = source == .googlePhotos || source == .takeout
            ? "Choose downloaded photos, a Google Takeout ZIP, or an extracted folder. Photos are copied into a local OpenCull album."
            : "Choose photos, folders, or ZIP archives. Originals stay untouched."
        let request = UUID()
        sourcePanelRequest = request; sourcePanel = panel; isChoosingDestination = true
        panel.begin { [weak self] response in
            Task { @MainActor in
                guard let self, self.sourcePanelRequest == request else { return }
                self.sourcePanel = nil; self.isChoosingDestination = false
                guard response == .OK else { return }
                await self.importFiles(panel.urls, source: source)
            }
        }
    }

    func importFiles(_ urls: [URL], source: ImportSourceKind,
                     metadataByPath: [String: PhotoImportMetadata] = [:]) async {
        guard canImport, !urls.isEmpty, flushPendingSaves() else { return }
        let request = UUID()
        importRequest = request; isImporting = true; importProgress = "Copying and checking local photos…"
        let destination = io.root.appendingPathComponent("Imports/\(source.rawValue)-\(UUID().uuidString)")
        let reportProgress: @Sendable (PhotoImportProgress) -> Void = { [weak self] progress in
            guard progress.completed % 20 == 0 || progress.completed == progress.total else { return }
            Task { @MainActor in
                guard let self, self.importRequest == request, self.isImporting else { return }
                self.importProgress = "Importing \(progress.completed) / \(progress.total) · \(progress.currentFileName)"
            }
        }
        let task = Task.detached(priority: .userInitiated) {
            try PhotoImporter.importFiles(urls, to: destination, source: source, metadataByPath: metadataByPath, progress: reportProgress)
        }
        importTask = task
        defer { if importRequest == request { isImporting = false; importTask = nil; importProgress = "" } }
        do {
            let result = try await task.value
            guard importRequest == request, !Task.isCancelled else {
                await Self.removeImportScratch(result.albumURL); return
            }
            isImporting = false; importTask = nil
            recursive = true // Managed imports retain folder/RAW companion relationships.
            await open(result.albumURL)
            if importRequest == request, folder == result.albumURL, !result.warnings.isEmpty {
                let additional = result.warnings.count > 30 ? "\n… and \(result.warnings.count - 30) further notes." : ""
                alert = AlertMessage(title: "Import completed with notes", message: result.warnings.prefix(30).joined(separator: "\n") + additional)
            }
        } catch {
            guard importRequest == request, !Task.isCancelled, !(error is CancellationError) else { return }
            alert = AlertMessage(title: "Could not import photos", message: error.localizedDescription)
        }
    }

    func beginDropReceipt(_ id: UUID) -> Bool {
        guard canImport else { return false }
        dropReceiptID = id; isImporting = true; importProgress = "Receiving dropped photos from the source app…"
        return true
    }
    @discardableResult func finishDropReceipt(_ id: UUID) -> Bool {
        guard dropReceiptID == id else { return false }
        dropReceiptID = nil; isImporting = false; importProgress = ""
        return true
    }

    func cancelImport() {
        importCancellationID = UUID(); dropReceiptID = nil
        importRequest = UUID(); importTask?.cancel(); importTask = nil
        photosStaging = nil; isImporting = false; importProgress = ""
    }

    // MARK: Import and analysis
    func showOpenPanel() {
        guard !isChoosingDestination, !isExporting, !isImporting, !isOpening else { return }
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true; panel.canChooseFiles = false
        panel.prompt = "Open album"; panel.message = "Choose a folder of photos"
        if panel.runModal() == .OK, let url = panel.url { Task { await open(url) } }
    }
    func open(_ url: URL) async {
        guard !isChoosingDestination, !isExporting, !isImporting else { return }
        guard flushPendingSaves() else { return }
        openingTask?.cancel()
        let request = UUID(), recursive = recursive, scan = scanPhotos
        let sessions = io.root.appendingPathComponent("Sessions")
        openingRequest = request; isOpening = true
        let task = Task.detached(priority: .userInitiated) {
            try Self.loadAlbum(url, recursive: recursive, sessions: sessions, scan: scan)
        }
        openingTask = task
        defer {
            if openingRequest == request { isOpening = false; openingTask = nil }
        }
        var loaded: LoadedAlbum
        var readRevision = workspaceRevision
        do {
            loaded = try await task.value
            guard openingRequest == request, !Task.isCancelled else { return }
            guard flushPendingSaves() else { return }
            // A pending adjustment/undo can complete while this same album is
            // loading. Flush and reread its state rather than install stale work.
            while store?.directory == loaded.store.directory && readRevision != workspaceRevision {
                readRevision = workspaceRevision
                let scanned = loaded.items
                let retry = Task.detached(priority: .userInitiated) {
                    try Self.loadAlbum(url, recursive: recursive, sessions: sessions, scan: { _, _ in scanned })
                }
                openingTask = retry
                loaded = try await retry.value
                guard openingRequest == request, !Task.isCancelled else { return }
                guard flushPendingSaves() else { return }
            }
        }
        catch {
            guard openingRequest == request, !Task.isCancelled, !(error is CancellationError) else { return }
            alert = AlertMessage(title: "Could not open folder", message: error.localizedDescription)
            return
        }
        analysisTask?.cancel()
        generation = UUID()
        cancelPeopleIndex()
        shootPeople = ShootPeopleIndex()
        hasIndexedPeople = false
        peopleDirty = false
        peopleProgress = ""
        peopleRevision &+= 1
        isAnalyzing = false
        folder = url; store = loaded.store; items = loaded.items
        importManifest = loaded.importManifest; provenanceByID = loaded.provenanceByID
        captureDateOverrides = loaded.provenanceByID.compactMapValues(\.captureDateOverride)
        records = loaded.records; fingerprints = loaded.fingerprints; analysisCache = loaded.analysisCache
        retainedDecisions = loaded.savedDecisions; retainedRecords = loaded.savedRecords
        editRevision &+= 1
        undoStack = []; redoStack = []; lastEditKey = nil
        filter = .all; searchText = ""; selection = []; selectedID = nil
        reevaluate(); reconcileSelection()
        window?.title = "\(url.lastPathComponent) — OpenCull"
        recentAlbums.removeAll { $0.path == url.path }
        recentAlbums.insert(RecentAlbum(path: url.path, opened: Date(), recursive: recursive, count: items.count), at: 0)
        recentAlbums = Array(recentAlbums.prefix(12))
        if !loaded.messages.isEmpty { alert = AlertMessage(title: "Album opened with notes", message: loaded.messages.joined(separator: "\n\n")) }
        scheduleSave()
        startAnalysis()
    }
    func cancelOpening() {
        openingRequest = UUID(); openingTask?.cancel(); openingTask = nil; isOpening = false
    }

    private nonisolated static func importRelativePath(_ file: URL, album: URL) -> String {
        let base = album.resolvingSymlinksInPath().standardizedFileURL.pathComponents
        let path = file.resolvingSymlinksInPath().standardizedFileURL.pathComponents
        guard path.starts(with: base) else { return "" }
        return path.dropFirst(base.count).joined(separator: "/")
    }

    private nonisolated static func loadAlbum(_ url: URL, recursive: Bool, sessions: URL,
        scan: @Sendable (URL, Bool) throws -> [PhotoItem]) throws -> LoadedAlbum {
        try Task.checkCancellation()
        let scanned = try scan(url, recursive)
        try Task.checkCancellation()
        let newStore = SessionStore(folder: url, baseDirectory: sessions)
        var decisions: [String: SessionStore.Entry] = [:]
        var workspace = WorkspaceDocument()
        var messages: [String] = []
        var manifest: PhotoImportManifest?
        do { manifest = try PhotoImportManifest.read(from: url) }
        catch { messages.append("Import source information could not be read: " + error.localizedDescription) }
        var cache: [String: PhotoAnalysis] = [:]
        do { decisions = try newStore.readDecisions() }
        catch let error as SessionStore.ReadError where error.recoveryCopy == nil { throw error }
        catch { messages.append(error.localizedDescription) }
        do { cache = try newStore.readAnalysis() }
        catch let error as SessionStore.ReadError where error.recoveryCopy == nil { throw error }
        catch { messages.append(error.localizedDescription) }
        let workspaceURL = newStore.directory.appendingPathComponent("workspace.json")
        if FileManager.default.fileExists(atPath: workspaceURL.path) {
            do { workspace = try JSONDecoder().decode(WorkspaceDocument.self, from: Data(contentsOf: workspaceURL)) }
            catch {
                let backup = workspaceURL.appendingPathExtension("corrupt-\(UUID().uuidString)")
                let detail = error.localizedDescription
                do { try FileManager.default.copyItem(at: workspaceURL, to: backup) }
                catch { throw WorkspaceError.unreadable(workspaceURL.lastPathComponent, nil, detail) }
                messages.append(WorkspaceError.unreadable(workspaceURL.lastPathComponent, backup.lastPathComponent, detail).localizedDescription)
            }
        }
        var fingerprints: [String: String] = [:]
        for item in scanned {
            try Task.checkCancellation()
            fingerprints[item.id] = newStore.fingerprint(for: item)
        }
        var records: [String: PhotoWorkspaceRecord] = [:]
        let metadataByRelative = Dictionary((manifest?.items ?? []).map { ($0.relativePath, $0) }, uniquingKeysWith: { first, _ in first })
        var provenanceByID: [String: PhotoImportManifest.Item] = [:]
        // A consistency retry reuses a prior file list, never its old choices.
        var loaded = scanned.map { PhotoItem(url: $0.url, companions: $0.companions, fileSize: $0.fileSize, modificationDate: $0.modificationDate) }
        var legacy = 0, changed = 0
        for i in loaded.indices {
            try Task.checkCancellation()
            let id = loaded[i].id, key = newStore.key(for: loaded[i].url), fingerprint = fingerprints[id]!
            if let entry = decisions[key] {
                if entry.fingerprint == fingerprint || entry.fingerprint == nil {
                    loaded[i].decision = entry.decision; loaded[i].rating = entry.rating
                    if entry.fingerprint == nil { legacy += 1 }
                } else { changed += 1 }
            }
            if let record = workspace.records[key], record.fingerprint == fingerprint { records[id] = record }
            else { records[id] = PhotoWorkspaceRecord(fingerprint: fingerprint) }
            loaded[i].analysis = cache[newStore.analysisKey(for: loaded[i])]
            let relative = Self.importRelativePath(loaded[i].url, album: url)
            provenanceByID[id] = metadataByRelative[relative]
            if loaded[i].analysis?.captureDate == nil,
               let date = metadataByRelative[relative]?.captureDateOverride {
                loaded[i].analysis?.captureDate = date
            }
        }
        if legacy > 0 { messages.append("Restored \(legacy) legacy choices without file identity. Review them before export; future saves track identity.") }
        if changed > 0 { messages.append("\(changed) files changed since the saved choices. Their old choices were not applied.") }
        if loaded.isEmpty { messages.append("No supported photos were found. Enable Include subfolders to scan nested folders.") }
        return LoadedAlbum(store: newStore, items: loaded, records: records, fingerprints: fingerprints, analysisCache: cache,
                           savedDecisions: decisions, savedRecords: workspace.records, messages: messages, importManifest: manifest, provenanceByID: provenanceByID)
    }
    func openRecent(_ album: RecentAlbum) { recursive = album.recursive; Task { await open(URL(fileURLWithPath: album.path)) } }
    func beginPhotosImport() throws -> URL {
        guard canImport else { throw CocoaError(.userCancelled) }
        let staging = io.root.appendingPathComponent("Staging/Photos-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
        do { try ImportScratchRecovery.mark(staging) }
        catch { try? FileManager.default.removeItem(at: staging); throw error }
        ownedPhotosScratch.insert(staging)
        photosStaging = staging; isImporting = true; importProgress = "Receiving selected Apple Photos representations…"
        return staging
    }
    func finishPhotosImport(_ album: URL?, expectedStaging: URL? = nil, metadataByPath: [String: PhotoImportMetadata] = [:]) async {
        guard let expected = expectedStaging ?? album else { return }
        guard let staging = photosStaging, expected == staging, album == nil || album == staging else {
            if ownedPhotosScratch.remove(expected) != nil { await Self.removeImportScratch(expected) }
            return
        }
        ownedPhotosScratch.remove(staging)
        photosStaging = nil; isImporting = false; importProgress = ""
        if let album { await importFiles([album], source: .applePhotos, metadataByPath: metadataByPath) }
        await Self.removeImportScratch(staging)
    }
    private nonisolated static func removeImportScratch(_ url: URL) async {
        await Task.detached(priority: .utility) { try? FileManager.default.removeItem(at: url) }.value
    }
    @discardableResult nonisolated static func storeImportedImage(_ data: Data, index: Int, in album: URL) throws -> URL {
        guard (0..<5_000).contains(index), data.count <= 536_870_912,
              let source = CGImageSourceCreateWithData(data as CFData, nil), let type = CGImageSourceGetType(source),
              let ext = UTType(type as String)?.preferredFilenameExtension,
              ImageLoader.supportedExtensions.contains(ext.lowercased()) else { throw CocoaError(.fileReadCorruptFile) }
        let destination = album.appendingPathComponent(String(format: "Photo_%05d", index + 1)).appendingPathExtension(ext)
        guard !FileManager.default.fileExists(atPath: destination.path) else { throw CocoaError(.fileWriteFileExists) }
        try data.write(to: destination, options: .atomic)
        return destination
    }
    private func startAnalysis() {
        struct Job: Sendable { let id: String; let url: URL; let fallback: URL?; let fingerprint: String; let cacheKey: String }
        guard let store else { return }
        let jobs = items.filter { $0.analysis == nil }.map {
            Job(id: $0.id, url: $0.url, fallback: $0.companions.first { !ImageLoader.isRaw($0) },
                fingerprint: fingerprints[$0.id] ?? store.fingerprint(for: $0), cacheKey: store.analysisKey(for: $0))
        }
        analyzedCount = items.count - jobs.count
        guard !jobs.isEmpty else { return }
        isAnalyzing = true
        let token = generation, analyze = analyzePhoto
        let concurrency = max(1, min(4, ProcessInfo.processInfo.activeProcessorCount - 2))
        analysisTask = Task { [weak self] in
            await withTaskGroup(of: (Job, Result<PhotoAnalysis, Error>).self) { group in
                var next = 0
                func enqueue() {
                    guard next < jobs.count, !Task.isCancelled else { return }
                    let job = jobs[next]; next += 1
                    group.addTask(priority: .utility) {
                        let result = await PhotoAnalysisWorker.shared.run { try analyze(job.url, job.fallback) }
                        return (job, result)
                    }
                }
                for _ in 0..<concurrency { enqueue() }
                for await (job, result) in group {
                    guard !Task.isCancelled, self?.generation == token else { group.cancelAll(); break }
                    self?.receive(id: job.id, fingerprint: job.fingerprint, cacheKey: job.cacheKey, result: result)
                    if (self?.analyzedCount ?? 0) % 20 == 0 { self?.reevaluate() }
                    enqueue()
                }
            }
            guard !Task.isCancelled, self?.generation == token else { return }
            self?.isAnalyzing = false
            self?.reevaluate()
            self?.saveAnalysisCache()
        }
    }
    private func receive(id: String, fingerprint: String, cacheKey: String, result: Result<PhotoAnalysis, Error>) {
        guard let index = indexByID[id] else { return }
        guard let store, store.fingerprint(for: items[index]) == fingerprint else {
            items[index].analysis = nil
            items[index].analysisError = "This photo changed during analysis. Reopen the album to analyze its new version."
            analyzedCount += 1
            return
        }
        switch result {
        case .success(let analysis):
            var display = analysis
            if display.captureDate == nil { display.captureDate = captureDateOverrides[id] }
            items[index].analysis = display; items[index].analysisError = nil
            analysisCache[cacheKey] = analysis
        case .failure(let error): items[index].analysisError = error.localizedDescription
        }
        analyzedCount += 1
    }
    func retryAnalysis() {
        guard !isAnalyzing, let store else { return }
        cancelPeopleIndex()
        hasIndexedPeople = false
        for i in items.indices {
            if items[i].analysis?.faceDetectionFailed == true {
                analysisCache.removeValue(forKey: store.analysisKey(for: items[i]))
                items[i].analysis = nil
            }
            if items[i].analysisError != nil { items[i].analysisError = nil }
        }
        startAnalysis()
    }
    private func reevaluate() {
        for i in items.indices {
            guard var analysis = items[i].analysis else { continue }
            if let face = records[items[i].id]?.keyFace, analysis.faces.indices.contains(face), let sharpness = analysis.faces[face].sharpness {
                analysis.subjectSharpness = sharpness
            } else {
                analysis.subjectSharpness = analysis.significantFaces.compactMap(\.sharpness).min() ?? analysis.sharpness
            }
            items[i].analysis = analysis
        }
        Scorer.evaluate(&items, grouping: grouping, scoring: scoring, preference: usePreferences ? preference : nil,
                        groupOverrides: records.compactMapValues { $0.manualGroup })
        items.sort {
            let a = $0.groupID ?? Int.max, b = $1.groupID ?? Int.max
            if a != b { return a < b }
            let da = $0.analysis?.captureDate ?? .distantFuture, db = $1.analysis?.captureDate ?? .distantFuture
            if da != db { return da < db }
            return $0.url.path.localizedStandardCompare($1.url.path) == .orderedAscending
        }
        indexByID = Dictionary(uniqueKeysWithValues: items.enumerated().map { ($1.id, $0) })
        updateBurstRecommendations()
        layoutVersion &+= 1; reconcileSelection()
    }

    private func updateBurstRecommendations() {
        burstRecommendations = [:]
        burstFirstIndex = [:]
        guard scoring.shootingIntent == .groupPortrait, !isAnalyzing,
              !items.contains(where: { $0.analysis == nil && $0.analysisError == nil }) else { return }

        // reevaluate() sorts by group and capture order. Each group is ranked once,
        // so grid cells, filters and the comparison sheet share the same finalists.
        var start = 0
        while start < items.count {
            let end = start + items[start].groupSize
            defer { start = end }
            guard end > start + 1, let group = items[start].groupID,
                  let result = BurstRecommender.recommend(Array(items[start..<end]), options: scoring),
                  let winner = indexByID[result.winnerID], let runner = indexByID[result.runnerUpID] else { continue }
            burstRecommendations[group] = result
            burstFirstIndex[group] = start
            let oldBest = (start..<end).first { items[$0].isBestInGroup }
            if result.isCloseCall || oldBest != winner {
                // A fallback or disputed choice needs an explicit pick. Preserve both
                // finalists through bulk acceptance and subsequent target-count culls.
                for i in Set([winner, runner] + [oldBest].compactMap { $0 }) {
                    items[i].suggestion = .undecided
                    items[i].isBestInGroup = false
                    items[i].issues.removeAll { $0 == .duplicate }
                    items[i].reviewMessages.append("Compare the group portraits before choosing a pick.")
                }
            }
        }
    }
    private func optionsChanged() {
        defaults.set(try? JSONEncoder().encode(grouping), forKey: "grouping")
        defaults.set(try? JSONEncoder().encode(scoring), forKey: "scoring")
        let refresh = hasIndexedPeople || isIndexingPeople
        if refresh { cancelPeopleIndex(); hasIndexedPeople = false }
        reevaluate()
        if refresh { refreshPeople() }
    }
    func resetOptions() { grouping = GroupingOptions(); scoring = ScoringOptions() }

    // MARK: Choices, history and culling controls
    func setDecision(_ decision: Decision) {
        setDecision(decision, targets: selectedItems, advance: mode != .compare)
    }
    func setDecision(_ decision: Decision, for id: String) {
        guard let index = indexByID[id], matches(items[index]) else { return }
        setDecision(decision, targets: [items[index]], advance: false)
    }
    private func setDecision(_ decision: Decision, targets: [PhotoItem], advance: Bool) {
        guard !targets.isEmpty else { return }
        let oldVisible = visibleItems.map(\.id), current = selectedID
        remember("\(decision == .pick ? "Pick" : decision == .reject ? "Reject" : "Clear") \(targets.count == 1 ? "photo" : "photos")")
        for target in targets { if let i = indexByID[target.id] { items[i].decision = decision } }
        recordExamples(for: targets.map(\.id)); reevaluate()
        if advance, targets.count == 1, autoAdvance, decision != .undecided, let current, let position = oldVisible.firstIndex(of: current) {
            let visible = Set(visibleItems.map(\.id))
            selectedID = oldVisible.dropFirst(position + 1).first(where: visible.contains) ?? oldVisible.prefix(position).reversed().first(where: visible.contains) ?? visibleItems.first?.id
            selection = Set([selectedID].compactMap { $0 })
        }
        scheduleSave()
    }
    func setRating(_ rating: Int) {
        let targets = selectedItems; guard !targets.isEmpty else { return }
        remember("Rate photos")
        for target in targets { if let i = indexByID[target.id] { items[i].rating = max(0, min(5, rating)) } }
        recordExamples(for: targets.map(\.id)); reevaluate(); scheduleSave()
    }
    func acceptSuggestions() {
        guard !isAnalyzing, !isExporting, !isImporting, !isOpening, !isChoosingDestination else { return }
        let targets = items.indices.filter { items[$0].decision == .undecided && items[$0].suggestion != .undecided && !items[$0].needsReview }
        guard !targets.isEmpty else { alert = AlertMessage(title: "Nothing ready to accept", message: "Uncertain or incomplete photos stay undecided for your review."); return }
        remember("Accept suggestions")
        for i in targets { items[i].decision = items[i].suggestion }
        reconcileSelection(); scheduleSave()
        alert = AlertMessage(title: "Suggestions applied", message: "\(targets.count) choices applied. Undo restores all of them. Photos needing review remain undecided.")
    }
    func suggestTargetCount() {
        guard !isAnalyzing, !isImporting, !isOpening, !isChoosingDestination else { return }
        let proposed = Scorer.cullToTarget(&items, count: targetCount)
        reconcileSelection(); layoutVersion &+= 1
        alert = AlertMessage(title: "Target selection ready", message: "\(proposed) suggested picks. Review these suggestions, then accept them. Your existing choices were preserved.")
    }
    func setKeyFace(_ index: Int?) {
        guard let item = selectedItem else { return }
        remember("Change focus subject"); records[item.id]?.keyFace = index; reevaluate(); scheduleSave()
    }
    func splitSelectedGroup() {
        let targets = selectedItems; guard !targets.isEmpty else { return }
        remember("Split groups")
        for item in targets { records[item.id]?.manualGroup = "single-\(UUID().uuidString)" }
        reevaluate(); scheduleSave()
    }
    func mergeSelectedGroup() {
        let targets = selectedItems; guard targets.count > 1 else { return }
        remember("Merge group"); let token = UUID().uuidString
        for item in targets { records[item.id]?.manualGroup = token }
        reevaluate(); scheduleSave()
    }
    func resetGroups() {
        remember("Reset groups")
        for id in records.keys { records[id]?.manualGroup = nil }
        reevaluate(); scheduleSave()
    }
    func findExactDuplicates() {
        guard !isAnalyzing, !isFindingDuplicates else { return }
        isFindingDuplicates = true
        let snapshot = items, token = generation
        Task {
            let result = await Task.detached(priority: .utility) { Result { try ExactDuplicateFinder.groups(in: snapshot) } }.value
            isFindingDuplicates = false
            guard generation == token else { return }
            switch result {
            case .success(let groups):
                remember("Group exact duplicates")
                for group in groups { let id = UUID().uuidString; for member in group { records[member]?.manualGroup = id } }
                reevaluate(); scheduleSave()
                alert = AlertMessage(title: "Duplicate scan finished", message: "Found \(groups.count) byte-identical groups across the album. No files were removed.")
            case .failure(let error): alert = AlertMessage(title: "Duplicate scan failed", message: error.localizedDescription)
            }
        }
    }
    func prepareComparison() {
        guard let selected = selectedItem else { return }
        if selectedItems.count >= 2 { capComparisonSelection(); return }
        let group = visibleItems.filter { $0.groupID == selected.groupID }
        if group.count > 1 { selection = Set(group.prefix(4).map(\.id)) }
        else {
            let visible = visibleItems, index = visible.firstIndex { $0.id == selected.id } ?? 0
            selection = Set(visible.dropFirst(index).prefix(4).map(\.id))
        }
        if let selectedID { selection.insert(selectedID) }
        capComparisonSelection()
    }
    private func capComparisonSelection() {
        guard selection.count > 4 else { return }
        var keep = Array(visibleItems.filter { selection.contains($0.id) }.prefix(4).map(\.id))
        if let selectedID, !keep.contains(selectedID) { keep[keep.count - 1] = selectedID }
        selection = Set(keep)
    }
    private func snapshot(_ name: String) -> WorkspaceSnapshot {
        WorkspaceSnapshot(name: name, decisions: Dictionary(uniqueKeysWithValues: items.map { ($0.id, DecisionState(decision: $0.decision, rating: $0.rating)) }), records: records, selected: selectedID, selection: selection)
    }
    private func remember(_ name: String) {
        undoStack.append(snapshot(name)); if undoStack.count > 100 { undoStack.removeFirst() }
        redoStack = []; lastEditKey = nil
    }
    private func restore(_ state: WorkspaceSnapshot) {
        for i in items.indices { if let value = state.decisions[items[i].id] { items[i].decision = value.decision; items[i].rating = value.rating } }
        // Export is an external side effect, so its synchronization ledger must survive Undo.
        let previouslyExported = Set(records.filter { $0.value.exported }.map(\.key))
        records = state.records
        for id in previouslyExported { records[id]?.exported = true }
        selectedID = state.selected; selection = state.selection
        editRevision &+= 1
        recordExamples(for: items.map(\.id)); reevaluate(); scheduleSave()
    }
    func undo() { guard let state = undoStack.popLast() else { return }; redoStack.append(snapshot(state.name)); restore(state); lastEditKey = nil }
    func redo() { guard let state = redoStack.popLast() else { return }; undoStack.append(snapshot(state.name)); restore(state); lastEditKey = nil }

    // MARK: Editing
    func setRecipe(_ recipe: EditRecipe, name: String = "Edit photo", coalescing: String? = nil) {
        guard let item = selectedItem else { return }
        // Even a no-op Reset/Original is a new intent that cancels older async adjustments.
        editRevision &+= 1
        let edit = recipe.clamped()
        guard self.recipe(for: item) != edit else { return }
        let key = coalescing.map { item.id + "#" + $0 }
        if key == nil || key != lastEditKey || Date().timeIntervalSince(lastEditDate) > 0.8 { remember(name) }
        lastEditKey = key; lastEditDate = Date()
        records[item.id]?.recipe = edit; showOriginal = false; reconcileSelection(); scheduleSave()
    }
    func applyPreset(_ preset: EditingPreset) { setRecipe(preset.recipe, name: "Apply \(preset.title)") }
    func applyStyle(_ style: SavedStyle) {
        guard let item = selectedItem else { return }
        if let profile = style.profile {
            guard hasUsableStyleAnalysis(item), let analysis = item.analysis else { alert = AlertMessage(title: "Analysis needed", message: "Complete this photo's analysis before applying its adaptive profile."); return }
            var recipe = profile.recipe(for: analysis)
            recipe.crop = selectedRecipe.crop; recipe.rotation = selectedRecipe.rotation
            setRecipe(recipe, name: "Apply \(style.name)")
        } else { setRecipe(style.recipe, name: "Apply \(style.name)") }
    }
    private func hasUsableStyleAnalysis(_ item: PhotoItem) -> Bool {
        item.analysisError == nil && item.analysis.map { $0.analysisWarnings.isEmpty } == true
    }
    var adaptiveExampleCount: Int { selectedItems.filter { hasUsableStyleAnalysis($0) && !recipe(for: $0).isIdentity }.count }
    func saveAdaptiveStyle(name: String) {
        let title = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty else { return }
        let samples = selectedItems.compactMap { item -> AdaptiveStyleExample? in
            guard hasUsableStyleAnalysis(item), let analysis = item.analysis, !recipe(for: item).isIdentity else { return nil }
            return AdaptiveStyleExample(analysis: analysis, recipe: recipe(for: item))
        }
        do {
            let profile = try AdaptiveStyleProfile(examples: samples)
            styles.append(SavedStyle(name: String(title.prefix(60)), recipe: selectedRecipe, profile: profile))
            scheduleSave()
        } catch { alert = AlertMessage(title: "Could not learn this profile", message: error.localizedDescription) }
    }
    func applyAdaptiveStyle(_ style: SavedStyle, allPicks: Bool = false) {
        guard let profile = style.profile else { return }
        let requested = allPicks ? items.filter { $0.decision == .pick } : selectedItems
        let targets = requested.filter(hasUsableStyleAnalysis)
        guard !targets.isEmpty else { alert = AlertMessage(title: "No complete measurements", message: "Analyze the selected photos before applying an adaptive profile."); return }
        remember("Apply adaptive profile to \(targets.count) photos")
        for item in targets {
            var recipe = profile.recipe(for: item.analysis!)
            recipe.crop = self.recipe(for: item).crop; recipe.rotation = self.recipe(for: item).rotation
            records[item.id]?.recipe = recipe
        }
        editRevision &+= 1
        reconcileSelection(); scheduleSave()
        if requested.count != targets.count {
            alert = AlertMessage(title: "Adaptive profile applied", message: "Updated \(targets.count) photos; skipped \(requested.count - targets.count) with incomplete measurements.")
        }
    }
    func saveStyle(name: String) {
        let title = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty else { return }
        styles.append(SavedStyle(name: String(title.prefix(60)), recipe: selectedRecipe)); scheduleSave()
    }
    func deleteStyle(_ id: UUID) { styles.removeAll { $0.id == id }; scheduleSave() }
    func applyEditToSelection(allPicks: Bool = false) {
        let targets = allPicks ? items.filter { $0.decision == .pick } : selectedItems
        guard !targets.isEmpty else { return }
        let recipe = selectedRecipe
        remember("Apply edits to \(targets.count) photos")
        for item in targets { records[item.id]?.recipe = recipe }
        editRevision &+= 1
        reconcileSelection(); scheduleSave()
    }
    func autoAdjust() {
        guard let item = selectedItem else { return }
        let id = item.id, token = generation, originalRecipe = recipe(for: item), revision = editRevision
        Task {
            let image = await PreviewCache.shared.image(for: item, size: 1600)
            guard generation == token, editRevision == revision, selectedID == id, recipe(for: item) == originalRecipe, let image else { return }
            let tone = PhotoEditor.autoAdjust(image: image)
            var merged = originalRecipe
            merged.exposure = tone.exposure; merged.highlights = tone.highlights; merged.shadows = tone.shadows
            setRecipe(merged, name: "Auto tone")
        }
    }

    // MARK: People in this shoot

    private func cancelPeopleIndex() {
        peopleCancellation?.cancel()
        peopleCancellation = nil
        peopleRequest = UUID()
        isIndexingPeople = false
    }

    func retryOrRefreshPeople() {
        guard !isAnalyzing, !isIndexingPeople, !isOpening, !isExporting, !isImporting, !isChoosingDestination else { return }
        if items.contains(where: { $0.analysis == nil || $0.analysisError != nil || $0.analysis?.faceDetectionFailed == true }) {
            retryAnalysis()
        } else {
            refreshPeople()
        }
    }

    func refreshPeople() {
        guard !isAnalyzing, !isOpening, !isIndexingPeople, !isExporting, !isImporting, !isChoosingDestination,
              let store, flushPendingSaves() else { return }
        let request = UUID(), cancellation = Progress(totalUnitCount: -1)
        let snapshot = items, expected = fingerprints, options = scoring, extract = describeFaces
        peopleRequest = request; peopleCancellation = cancellation
        hasIndexedPeople = false; isIndexingPeople = true
        peopleProgress = "Grouping people on this Mac…"
        Task {
            defer {
                if peopleRequest == request { isIndexingPeople = false; peopleCancellation = nil }
            }
            do {
                let built = try await PeopleIndexing.build(items: snapshot, fingerprints: expected, store: store,
                    scoring: options, readFaces: extract, cancellation: cancellation) { done, total in
                    Task { @MainActor in
                        guard self.peopleRequest == request, self.isIndexingPeople else { return }
                        self.peopleProgress = "Checking photo \(done) of \(total)…"
                    }
                }
                guard peopleRequest == request else { return }
                shootPeople = built.index
                hasIndexedPeople = true
                var notes = [snapshot.count == 1 ? "1 photo checked" : "\(snapshot.count) photos checked"]
                if built.photosWithoutFaces > 0 { notes.append("\(built.photosWithoutFaces) without a detected face") }
                if built.failed > 0 { notes.append("\(built.failed) could not be fully analyzed") }
                peopleProgress = notes.joined(separator: " · ") + (built.firstFailure.map { "\n" + $0 } ?? "")
                peopleDidChange()
            } catch {
                guard peopleRequest == request else { return }
                peopleProgress = "People grouping could not finish. " + error.localizedDescription
                alert = AlertMessage(title: "Could not group people", message: peopleProgress)
            }
        }
    }

    private func peopleDidChange() {
        peopleRevision &+= 1
        peopleDirty = true
        scheduleSave()
    }

    private var canChangePeople: Bool {
        hasIndexedPeople && !isIndexingPeople && !isOpening && !isExporting && !isImporting && !isChoosingDestination
    }

    func assignRepeatedPeople(faceIDs: [String], to personID: Int?) -> Bool {
        guard canChangePeople, let first = faceIDs.first,
              shootPeople.repeatedMatches.contains(faceIDs),
              shootPeople.assignRepeated(faceID: first, to: personID) else { return false }
        peopleDidChange()
        return true
    }

    func assignPerson(faceID: String, to personID: Int?) {
        guard canChangePeople else { return }
        if shootPeople.assign(faceID: faceID, to: personID) { peopleDidChange() }
    }

    func addMissingPerson(photoID: String, to personID: Int?) {
        guard canChangePeople else { return }
        if shootPeople.addMissingPerson(photoID: photoID, to: personID) { peopleDidChange() }
    }

    func setPersonBucket(_ bucket: PersonBucket?, faceID: String) {
        guard canChangePeople else { return }
        if shootPeople.setBucket(bucket, for: faceID) { peopleDidChange() }
    }

    func setPersonIgnored(_ ignored: Bool, faceID: String) {
        guard canChangePeople else { return }
        if shootPeople.setIgnored(ignored, for: faceID) { peopleDidChange() }
    }

    func exportPeoplePicks() {
        guard canChangePeople, !shootPeople.goodPhotoIDsByPerson.isEmpty else { return }
        let session = generation, revision = peopleRevision
        Task {
            guard let destination = await chooseDestination(message: "Export each person’s Good original files into Finder folders"),
                  generation == session, revision == peopleRevision else { return }
            do {
                let folder = try await exportPeoplePicks(to: destination)
                alert = AlertMessage(title: "People folders exported", message: folder.path)
            } catch {
                alert = AlertMessage(title: "People export could not finish", message: error.localizedDescription)
            }
        }
    }

    func exportPeoplePicks(to destination: URL) async throws -> URL {
        guard canChangePeople, let store, let folder else { throw CocoaError(.userCancelled) }
        let groups = try shootPeople.goodPhotoIDsByPerson.mapValues { ids in
            try ids.map { id -> PhotoItem in
                guard let item = item(withID: id) else { throw CocoaError(.fileNoSuchFile) }
                return item
            }
        }
        let expected = fingerprints
        isExporting = true; exportProgress = "Copying each person’s Good originals…"
        defer { isExporting = false; exportProgress = "" }
        return try await Task.detached(priority: .userInitiated) {
            try ShootPeopleExporter.export(groups, from: folder, to: destination, validate: {
                expected[$0.id] == store.fingerprint(for: $0)
            })
        }.value
    }

    // MARK: Durable state and preference adaptation
    private func recordExamples(for ids: [String]) {
        for id in ids {
            guard let i = indexByID[id], var analysis = items[i].analysis, let fingerprint = fingerprints[id] else { continue }
            let key = id + "#" + fingerprint
            guard items[i].decision != .undecided else { examples.removeValue(forKey: key); continue }
            analysis.featurePrint = nil; analysis.layoutSignature = nil
            for face in analysis.faces.indices { analysis.faces[face].surroundingColor = nil }
            examples[key] = PreferenceExample(analysis: analysis, decision: items[i].decision, rating: items[i].rating, updated: Date())
        }
        if examples.count > 2000 {
            let retained = examples.sorted { $0.value.updated > $1.value.updated }.prefix(2000)
            examples = Dictionary(uniqueKeysWithValues: retained.map { ($0.key, $0.value) })
        }
        rebuildPreference()
    }
    private func rebuildPreference() {
        var profile = PreferenceProfile()
        let chronological = examples.sorted {
            if $0.value.updated != $1.value.updated { return $0.value.updated < $1.value.updated }
            return $0.key < $1.key
        }
        for (key, sample) in chronological.suffix(600) {
            profile.record(analysis: sample.analysis, decision: sample.decision, rating: sample.rating, sampleID: key)
        }
        preference = profile
    }
    func resetPreference() { examples = [:]; rebuildPreference(); reevaluate(); scheduleSave() }
    private func scheduleSave() {
        workspaceRevision &+= 1
        hasUnsavedChanges = true; saveStatus = "Saving…"
        saveTask?.cancel()
        saveTask = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(300)) } catch { return }
            self?.saveNow()
        }
    }
    @discardableResult func flushPendingSaves() -> Bool {
        saveTask?.cancel(); saveTask = nil
        guard hasUnsavedChanges else { return true }
        return saveNow()
    }
    @discardableResult private func saveNow() -> Bool {
        do {
            if let store {
                var entries = retainedDecisions, persistedRecords = retainedRecords
                for item in items {
                    let key = store.key(for: item.url)
                    entries.removeValue(forKey: key)
                    if item.decision != .undecided || item.rating > 0 {
                        entries[key] = SessionStore.Entry(decision: item.decision, rating: item.rating, fingerprint: fingerprints[item.id])
                    }
                    persistedRecords[key] = records[item.id]
                }
                try store.saveDecisions(entries)
                try io.write(WorkspaceDocument(records: persistedRecords), at: store.directory.appendingPathComponent("workspace.json"))
                if peopleDirty {
                    try io.write(shootPeople, at: store.directory.appendingPathComponent("people.json"))
                    peopleDirty = false
                }
                retainedDecisions = entries; retainedRecords = persistedRecords
            }
            try io.write(GlobalWorkspaceDocument(recents: recentAlbums, styles: styles, examples: examples), at: io.globalURL)
            hasUnsavedChanges = false; saveStatus = "Saved"; return true
        } catch { reportSaveError(error); return false }
    }
    private func reportSaveError(_ error: Error) {
        saveStatus = "Save failed"; hasUnsavedChanges = true
        alert = AlertMessage(title: "Changes could not be saved", message: error.localizedDescription + "\nYour current work is still in this window. Retry saving before closing.")
    }
    private func saveAnalysisCache() {
        guard let store else { return }
        do { try store.saveAnalysis(analysisCache) }
        catch { alert = AlertMessage(title: "Analysis cache could not be saved", message: error.localizedDescription + "\nYour decisions are saved separately.") }
    }

    // MARK: Navigation
    func selectNext() { move(by: 1) }
    func selectPrevious() { move(by: -1) }
    private func move(by offset: Int) {
        let visible = visibleItems; guard !visible.isEmpty else { return }
        let index = visible.firstIndex { $0.id == selectedID } ?? 0
        select(visible[max(0, min(visible.count - 1, index + offset))].id)
    }
    func selectNextSection() { moveGroup(by: 1) }
    func selectPreviousSection() { moveGroup(by: -1) }
    private func moveGroup(by offset: Int) {
        let visible = visibleItems
        var groups: [[PhotoItem]] = []
        for item in visible {
            if let last = groups.last?.last, item.groupID != nil, item.groupID == last.groupID { groups[groups.count - 1].append(item) }
            else { groups.append([item]) }
        }
        guard !groups.isEmpty else { return }
        let index = groups.firstIndex { $0.contains { $0.id == selectedID } } ?? 0
        select(groups[max(0, min(groups.count - 1, index + offset))][0].id)
    }

    // MARK: Export
    private func validateExportInputs(_ photos: [PhotoItem]) -> Bool {
        guard let store else { return false }
        let changed = photos.filter { fingerprints[$0.id] != store.fingerprint(for: $0) }
        guard changed.isEmpty else {
            alert = AlertMessage(title: "Photos changed since review", message: "Reopen the album and review these new file versions before exporting: " + changed.map(\.fileName).joined(separator: ", ") + ". Your original files were left untouched.")
            return false
        }
        return true
    }
    func writeSidecars() {
        guard !isChoosingDestination, !isExporting, !isAnalyzing, !isImporting, !isOpening else { return }
        let candidates = items.filter { $0.decision != .undecided || $0.rating > 0 || records[$0.id]?.exported == true }
        guard validateExportInputs(candidates), let store else { return }
        let expected = fingerprints
        let aliases = Dictionary(grouping: items) { XMPSidecar.sidecarURL(for: $0.url).standardizedFileURL.path }
        let ambiguous = candidates.filter { (aliases[XMPSidecar.sidecarURL(for: $0.url).standardizedFileURL.path]?.count ?? 0) > 1 }
        let ambiguousIDs = Set(ambiguous.map(\.id))
        let targets = candidates.filter { !ambiguousIDs.contains($0.id) }
        guard !targets.isEmpty else {
            alert = ambiguous.isEmpty
                ? AlertMessage(title: "Nothing to synchronize", message: "Pick, reject or rate photos first.")
                : AlertMessage(title: "Ambiguous sidecar names", message: ambiguous.map(\.fileName).joined(separator: ", ") + " share sidecar names with independent photos. Export rendered copies to preserve separate choices.")
            return
        }
        isExporting = true; exportProgress = "Writing metadata…"
        Task {
            let result = await Task.detached(priority: .userInitiated) { () -> ([String], [String]) in
                var done: [String] = [], errors: [String] = ambiguous.map { "\($0.fileName): multiple independent photos share this XMP name; export rendered copies instead." }
                for item in targets {
                    do {
                        guard expected[item.id] == store.fingerprint(for: item) else { throw CocoaError(.fileReadUnknown) }
                        let outcome = item.decision == .undecided && item.rating == 0
                            ? try XMPSidecar.clear(photo: item.url)
                            : try XMPSidecar.write(photo: item.url, decision: item.decision, rating: item.rating)
                        if outcome == .skippedUnsupportedExisting { errors.append("\(item.fileName): unsupported metadata layout") }
                        else { done.append(item.id) }
                    } catch { errors.append("\(item.fileName): \(error.localizedDescription)") }
                }
                return (done, errors)
            }.value
            for id in result.0 { records[id]?.exported = true }
            isExporting = false; exportProgress = ""; scheduleSave()
            alert = AlertMessage(title: result.1.isEmpty ? "Metadata synchronized" : "Metadata export needs attention", message: "Updated \(result.0.count) photos. Original image bytes were preserved." + (result.1.isEmpty ? "" : "\n\n" + result.1.joined(separator: "\n")))
        }
    }
    func copyPicks() {
        guard !isChoosingDestination, !isExporting, !isImporting, !isOpening else { return }
        let picks = items.filter { $0.decision == .pick }
        let token = generation, intent = destinationIntent
        guard !picks.isEmpty else { return }
        Task {
            guard let destination = await chooseDestination(message: "Copy \(picks.count) picked original photo bundles"),
                  generation == token, destinationIntent == intent, !Task.isCancelled else { return }
            copy(picks, to: destination)
        }
    }
    func copy(_ photos: [PhotoItem], to destination: URL) {
        guard !isChoosingDestination, !isExporting, !isImporting, !isOpening, !photos.isEmpty else { return }
        guard validateExportInputs(photos), let store else { return }
        let expected = fingerprints
        if let folder, destination.resolvingSymlinksInPath().standardizedFileURL == folder.resolvingSymlinksInPath().standardizedFileURL {
            alert = AlertMessage(title: "Choose another folder", message: "Export to a different folder from your originals."); return
        }
        isExporting = true; exportProgress = "Copying originals…"
        Task {
            let result = await Task.detached(priority: .userInitiated) {
                Exporter.copy(photos, to: destination, validator: { expected[$0.id] == store.fingerprint(for: $0) })
            }.value
            isExporting = false; exportProgress = ""
            alert = AlertMessage(title: result.failures.isEmpty && result.warnings.isEmpty ? "Originals copied" : "Copy needs attention", message: "Copied \(result.copiedPhotos) complete photo bundles. Skipped \(result.skippedExisting) existing files.\n" + (result.failures + result.warnings).joined(separator: "\n"))
        }
    }
    /// Uses AppKit's completion API rather than entering a nested modal run loop.
    /// The injected presenter keeps cancellation and rapid-action races testable.
    func chooseDestination(message: String) async -> URL? {
        guard !isChoosingDestination, !isExporting, !isImporting, !isOpening, !Task.isCancelled else { return nil }
        let requestID = UUID(), intent = destinationIntent
        isChoosingDestination = true
        let result: URL? = await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                guard !Task.isCancelled else {
                    isChoosingDestination = false
                    continuation.resume(returning: nil)
                    return
                }
                destinationRequest = (requestID, continuation)
                let cancel = presentDestination(message) { [weak self] url in
                    self?.finishDestinationSelection(requestID, url: url)
                }
                if destinationRequest?.id == requestID { cancelDestinationPanel = cancel }
            }
        } onCancel: { [weak self] in
            Task { @MainActor in self?.cancelDestinationSelection(requestID) }
        }
        return Task.isCancelled || destinationIntent != intent ? nil : result
    }
    private static func presentDestinationPanel(message: String, completion: @escaping @MainActor (URL?) -> Void) -> @MainActor () -> Void {
        let panel = NSOpenPanel(); panel.canChooseDirectories = true; panel.canChooseFiles = false
        panel.canCreateDirectories = true; panel.prompt = "Export here"; panel.message = message
        panel.begin { response in completion(response == .OK ? panel.url : nil) }
        return { panel.cancel(nil) }
    }
    private func finishDestinationSelection(_ requestID: UUID, url: URL?) {
        guard let request = destinationRequest, request.id == requestID else { return }
        destinationRequest = nil; cancelDestinationPanel = nil; isChoosingDestination = false
        request.continuation.resume(returning: url)
    }
    func cancelDestinationSelection() {
        if let panel = sourcePanel {
            sourcePanelRequest = UUID(); sourcePanel = nil; isChoosingDestination = false; panel.cancel(nil)
        }
        destinationIntent = UUID()
        guard let requestID = destinationRequest?.id else { return }
        cancelDestinationSelection(requestID)
    }
    private func cancelDestinationSelection(_ requestID: UUID) {
        guard destinationRequest?.id == requestID else { return }
        let cancel = cancelDestinationPanel
        finishDestinationSelection(requestID, url: nil)
        cancel?()
    }
    /// Captures export intent before showing UI, so a later selection/edit cannot
    /// silently change the requested photographs or their rendered appearance.
    func chooseAndExportEdited(format: ImageExportFormat, quality: Double, maxPixelSize: Int?, metadata: ExportMetadataPolicy, allPicks: Bool) async -> Bool {
        guard !isChoosingDestination, !isExporting, !isImporting, !isOpening else { return false }
        let photos = allPicks ? items.filter { $0.decision == .pick } : selectedItems
        guard !photos.isEmpty, validateExportInputs(photos), let store else { return false }
        let jobs = photos.map { ($0, recipe(for: $0)) }, expected = fingerprints, token = generation, intent = destinationIntent
        guard let destination = await chooseDestination(message: "Choose a folder for rendered copies"),
              generation == token, destinationIntent == intent, !Task.isCancelled else { return false }
        return startEditedExport(jobs: jobs, expected: expected, store: store, to: destination, format: format,
                                 quality: quality, maxPixelSize: maxPixelSize, metadata: metadata)
    }
    func exportEdited(to destination: URL, format: ImageExportFormat, quality: Double, maxPixelSize: Int?, metadata: ExportMetadataPolicy, allPicks: Bool) {
        guard !isChoosingDestination, !isExporting, !isImporting, !isOpening else { return }
        let photos = allPicks ? items.filter { $0.decision == .pick } : selectedItems
        guard !photos.isEmpty else { alert = AlertMessage(title: "No photos selected", message: "Select photos or mark picks before exporting."); return }
        guard let store else { return }
        _ = startEditedExport(jobs: photos.map { ($0, recipe(for: $0)) }, expected: fingerprints, store: store,
                              to: destination, format: format, quality: quality, maxPixelSize: maxPixelSize, metadata: metadata)
    }
    private func startEditedExport(jobs: [(PhotoItem, EditRecipe)], expected: [String: String], store: SessionStore,
                                  to destination: URL, format: ImageExportFormat, quality: Double, maxPixelSize: Int?, metadata: ExportMetadataPolicy) -> Bool {
        guard !isChoosingDestination, !isExporting, !isImporting, !isOpening,
              validateExportInputs(jobs.map { $0.0 }) else { return false }
        isExporting = true; exportProgress = "Rendering 0 of \(jobs.count)…"
        Task {
            var outputs: [URL] = [], failures: [String] = [], fallbackNames: [String] = []
            for (index, job) in jobs.enumerated() {
                let result = await Task.detached(priority: .userInitiated) {
                    Result { () -> (URL, Bool) in
                        guard expected[job.0.id] == store.fingerprint(for: job.0) else { throw CocoaError(.fileReadUnknown) }
                        var lastError: Error = CocoaError(.fileReadCorruptFile)
                        for source in job.0.allFiles {
                            do {
                                let output = try PhotoEditor.export(url: source, recipe: job.1, to: destination, format: format, quality: quality, maxPixelSize: maxPixelSize, metadata: metadata)
                                do { try XMPSidecar.writeEmbedded(photo: output, decision: job.0.decision, rating: job.0.rating) }
                                catch { try? FileManager.default.removeItem(at: output); throw error }
                                guard expected[job.0.id] == store.fingerprint(for: job.0) else {
                                    try? FileManager.default.removeItem(at: output)
                                    throw CocoaError(.fileReadUnknown)
                                }
                                return (output, source != job.0.url)
                            } catch { lastError = error }
                        }
                        throw lastError
                    }
                }.value
                switch result {
                case .success(let output):
                    outputs.append(output.0)
                    if output.1 { fallbackNames.append(job.0.fileName) }
                case .failure(let error): failures.append("\(job.0.fileName): \(error.localizedDescription)")
                }
                exportProgress = "Rendering \(index + 1) of \(jobs.count)…"
            }
            isExporting = false; exportProgress = ""
            let fallbackNote = fallbackNames.isEmpty ? "" : "\nUsed companion images because these RAW sources could not render: \(fallbackNames.joined(separator: ", ")). The copies use the companion's resolution.\n"
            alert = AlertMessage(title: failures.isEmpty ? "Edited photos exported" : "Export needs attention", message: "Rendered \(outputs.count) of \(jobs.count) photos to \(destination.path). Originals were preserved.\n" + fallbackNote + failures.joined(separator: "\n"))
        }
        return true
    }
}
