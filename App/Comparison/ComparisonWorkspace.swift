import SwiftUI
import ImageIO
import CoreImage
import UniformTypeIdentifiers

struct ComparisonHome: View {
    @StateObject private var session = ComparisonSession()

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Label {
                    Text("Kingfisher-PhotoSelector")
                } icon: {
                    KingfisherMark().stroke(lineWidth: 1.4).frame(width: 21, height: 19)
                        .accessibilityHidden(true)
                }
                .font(.headline)
                Spacer()
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 9)
            .background(.bar)
            Divider()
            ComparisonWorkspace(session: session)
        }
    }
}

private enum ComparisonDecision: String {
    case reject = "已放弃"
    case keep = "已保留"
}

@MainActor
private final class ComparisonViewport: ObservableObject {
    struct Position: Codable {
        var zoom: CGFloat = 1
        var center = CGPoint(x: 0.5, y: 0.5)
    }
    @Published var positions = [Position(), Position()]
    var fittedCoverage = [CGSize(width: 1, height: 1), CGSize(width: 1, height: 1)]

    private var zoomTask: Task<Void, Never>?
    @Published private(set) var preparingZoom = false
    private(set) var zoomImages: [URL: CGImage] = [:]

    func cancelZoom() {
        zoomTask?.cancel()
        zoomTask = nil
        preparingZoom = false
    }

    func reset() {
        cancelZoom()
        zoomImages.removeAll()
        positions = [.init(), .init()]
    }

    func zoomTogether(to target: Position, urls: [URL], isCurrent: @escaping () -> Bool,
                      onFailure: @escaping () -> Void) {
        cancelZoom()
        let cached = urls.compactMap { url in
            ComparisonDecoder.original.cached(url).map { (url, $0) }
        }
        if cached.count == urls.count {
            zoomImages = Dictionary(uniqueKeysWithValues: cached)
            positions = [target, target]
            return
        }
        preparingZoom = true
        zoomTask = Task { [weak self] in
            defer {
                if !Task.isCancelled { self?.cancelZoom() }
            }
            var images = Dictionary(uniqueKeysWithValues: cached)
            for url in urls where images[url] == nil {
                guard !Task.isCancelled, isCurrent() else { return }
                guard let image = await ComparisonDecoder.original.decode(url) else {
                    if !Task.isCancelled, isCurrent() { onFailure() }
                    return
                }
                images[url] = image
            }
            guard !Task.isCancelled, isCurrent(), let self else { return }
            self.zoomImages = images
            self.positions = [target, target]
        }
    }

    func zoom(_ steps: Int, side: Int) {
        cancelZoom()
        let current = positions[side]
        let scale = steps == 0 ? 1 : min(8, max(1, current.zoom * (steps > 0 ? 1.25 : 0.8)))
        positions[side] = scale == 1 ? Position() : Position(zoom: scale, center: current.center)
    }

    func pan(side: Int, x: Int, y: Int) {
        var updated = positions
        for index in side == 2 ? [0, 1] : [side] where updated[index].zoom > 1 {
            let scale = updated[index].zoom
            let marginX = min(0.5, 0.5 / (max(0.001, fittedCoverage[index].width) * scale))
            let marginY = min(0.5, 0.5 / (max(0.001, fittedCoverage[index].height) * scale))
            let center = updated[index].center
            updated[index].center = CGPoint(
                x: min(1 - marginX, max(marginX, center.x - CGFloat(x) * 0.12 / scale)),
                y: min(1 - marginY, max(marginY, center.y - CGFloat(y) * 0.12 / scale))
            )
        }
        positions = updated
    }
}

private enum ComparisonDirectoryHistory {
    static let key = "Kingfisher-PhotoSelector.comparisonDirectoryHistory.v1"
    private static let limit = 5

    static func paths(from data: Data) -> [String] {
        Array(((try? JSONDecoder().decode([String].self, from: data)) ?? []).prefix(limit))
    }

    static func record(_ directory: URL) {
        let defaults = UserDefaults.standard
        let path = directory.resolvingSymlinksInPath().path
        let previous = paths(from: defaults.data(forKey: key) ?? Data())
        let recent = Array(([path] + previous.filter { $0 != path }).prefix(limit))
        if let data = try? JSONEncoder().encode(recent) { defaults.set(data, forKey: key) }
    }
}

@MainActor
private final class ComparisonSession: ObservableObject {
    @Published var directory: URL?
    @Published var groups: [ComparisonGroup] = []
    @Published var group: ComparisonGroup?
    @Published var base: Int?
    @Published var candidate: Int?
    let viewport = ComparisonViewport()
    @Published var showsDirectory = true
    @Published var scanning = false
    @Published private(set) var previewProgress: (done: Int, total: Int)?
    @Published var error: String?
    @Published var deleting = false
    @Published var operationError: String?
    @Published var showFocus = true { didSet { saveDirectoryState() } }
    @Published var decisions: [URL: ComparisonDecision] = [:] {
        didSet {
            for url in oldValue.keys where decisions[url] != .reject {
                rejectedFiles.removeValue(forKey: url)
            }
            for (url, decision) in decisions where decision == .reject && oldValue[url] != .reject {
                rejectedFiles[url] = ComparisonTrash.identity(at: url)
            }
            updatePendingSession()
        }
    }
    @Published private(set) var pendingJPEGs: [URL: ComparisonTrash.Companion] = [:] { didSet { updatePendingSession() } }

    private var rejectedFiles: [URL: ComparisonTrash.Identity] = [:]

    private func updatePendingSession() {
        if !pendingJPEGs.isEmpty || decisions.values.contains(.reject) {
            ComparisonQuitDelegate.pending[ObjectIdentifier(self)] = self
        } else {
            ComparisonQuitDelegate.pending[ObjectIdentifier(self)] = nil
        }
    }
    private struct UndoEntry {
        let id = UUID()
        var perform: () -> Void
    }
    @Published private var history: [UndoEntry] = []
    @Published private(set) var selection: Set<URL> = []
    private var selectionAnchor: URL?
    var hasExplicitSelection: Bool { selectionAnchor != nil }
    private var scanTask: Task<Void, Never>?
    enum GroupSort: String {
        case name = "基准文件名"
        case date = "基准日期"
    }
    @Published var groupSort: GroupSort = .date { didSet { saveDirectoryState() } }
    @Published private var groupBaselines: [String: URL] = [:]

    private struct CompletionMark: Codable, Equatable {
        let members: Set<URL>
        let completed: Bool
    }

    private struct DirectoryState: Codable {
        let sort: String
        let selectedPhoto: URL?
        let baselines: [String: URL]
        let marks: [String: CompletionMark]
        var version: Int? = nil
        var candidate: URL? = nil
        var selection: Set<URL>? = nil
        var anchor: URL? = nil
        var showsDirectory: Bool? = nil
        var showFocus: Bool? = nil
        var positions: [ComparisonViewport.Position]? = nil
        var snapshot: BurstIndex.Snapshot? = nil
        var manualGroups: [String: [URL]]? = nil
        var selectedGroupIDs: Set<String>? = nil
        var groupSelectionAnchor: String? = nil
        var explicitGroupSelection: Bool? = nil
        var savedAt: Date? = nil
        var keptPhotos: Set<URL>? = nil
    }

    @Published private(set) var selectedGroupIDs: Set<String> = []
    private var manualGroups: [String: [URL]] = [:]
    private var groupSelectionCursor: String?
    @Published private(set) var hasExplicitGroupSelection = false
    private var groupSelectionAnchor: String?
    @Published private var completionMarks: [String: CompletionMark] = [:]
    private var restoringDirectory = false

    private func stateKey(for directory: URL) -> String {
        "Kingfisher-PhotoSelector.comparisonDirectory.v1." + directory.resolvingSymlinksInPath().path
    }

    private var burstSnapshot: BurstIndex.Snapshot?
    private var sessionSaveTask: Task<Void, Never>?
    private static let sessionLog = "kingfisher-comparison-session.log"

    private func loadDirectoryState(_ directory: URL) -> DirectoryState? {
        let file = directory.appendingPathComponent(Self.sessionLog)
        let disk = (try? Data(contentsOf: file))
            .flatMap { try? JSONDecoder().decode(DirectoryState.self, from: $0) }
            .flatMap { $0.version == 1 ? $0 : nil }
        let fallback = UserDefaults.standard.data(forKey: stateKey(for: directory))
            .flatMap { try? JSONDecoder().decode(DirectoryState.self, from: $0) }
        guard let disk else { return fallback }
        if let fallback, let savedAt = fallback.savedAt, savedAt > (disk.savedAt ?? .distantPast) {
            return fallback
        }
        return disk
    }

    private func saveDirectoryState() {
        guard !scanning, !restoringDirectory, directory != nil, error == nil else { return }
        sessionSaveTask?.cancel()
        sessionSaveTask = Task { [weak self] in
            do { try await Task.sleep(nanoseconds: 300_000_000) } catch { return }
            self?.flushDirectoryState(wait: false)
        }
    }

    private static let sessionWriteQueue = DispatchQueue(label: "Kingfisher.Comparison.Session")

    fileprivate func flushDirectoryState(wait: Bool = true) {
        sessionSaveTask?.cancel()
        sessionSaveTask = nil
        guard !scanning, !restoringDirectory, let directory, error == nil else { return }
        let state = DirectoryState(sort: groupSort.rawValue, selectedPhoto: baseURL ?? group?.photos.first,
                                   baselines: groupBaselines, marks: completionMarks, version: 1,
                                   candidate: candidateURL, selection: selection, anchor: selectionAnchor,
                                   showsDirectory: showsDirectory, showFocus: showFocus,
                                   positions: viewport.positions, snapshot: burstSnapshot,
                                   manualGroups: manualGroups, selectedGroupIDs: selectedGroupIDs,
                                   groupSelectionAnchor: groupSelectionAnchor,
                                   explicitGroupSelection: hasExplicitGroupSelection, savedAt: Date(),
                                   keptPhotos: Set(groups.lazy.flatMap(\.photos).filter { self.decisions[$0] == .keep }))
        let file = directory.appendingPathComponent(Self.sessionLog)
        let key = stateKey(for: directory)
        let write = DispatchWorkItem {
            struct LogVersion: Decodable { let version: Int? }
            guard let data = try? JSONEncoder().encode(state) else { return }
            if let existing = try? Data(contentsOf: file),
               let header = try? JSONDecoder().decode(LogVersion.self, from: existing),
               let version = header.version, version > 1 {
                UserDefaults.standard.set(data, forKey: key)
                return
            }
            do {
                try data.write(to: file, options: .atomic)
                UserDefaults.standard.removeObject(forKey: key)
            } catch {
                UserDefaults.standard.set(data, forKey: key)
            }
        }
        if wait { Self.sessionWriteQueue.sync(execute: write) }
        else { Self.sessionWriteQueue.async(execute: write) }
    }

    func isCompleted(_ group: ComparisonGroup) -> Bool {
        completionMarks[group.id]?.completed == true
    }

    func groupActionTargets(clicked: ComparisonGroup? = nil) -> [ComparisonGroup] {
        if let clicked, !selectedGroupIDs.contains(clicked.id) { return [clicked] }
        if hasExplicitGroupSelection { return groups.filter { selectedGroupIDs.contains($0.id) } }
        return group.map { [$0] } ?? []
    }

    func toggleCompletion(clicked: ComparisonGroup? = nil) {
        let targets = groupActionTargets(clicked: clicked)
        guard !targets.isEmpty else { return }
        let completed = targets.contains { !isCompleted($0) }
        let ordered = sortedGroups
        let active = group.flatMap { current in targets.first { $0.id == current.id } }
        let anchor = active ?? clicked ?? ordered.first { selectedGroupIDs.contains($0.id) }
        let previous = targets.map { ($0.id, completionMarks[$0.id]) }
        var marks = completionMarks
        for target in targets {
            marks[target.id] = CompletionMark(members: Set(target.photos), completed: completed)
        }
        completionMarks = marks
        history.append(UndoEntry { [weak self] in
            guard let self else { return }
            var marks = self.completionMarks
            for (id, mark) in previous { marks[id] = mark }
            self.completionMarks = marks
            self.saveDirectoryState()
        })
        saveDirectoryState()
        if completed, let anchor { advanceAfterCompletion(of: anchor, in: ordered) }
    }

    private func advanceAfterCompletion(of completed: ComparisonGroup, in previousOrder: [ComparisonGroup]) {
        guard let index = previousOrder.firstIndex(where: { $0.id == completed.id }),
              let next = previousOrder.dropFirst(index + 1).first(where: { !isCompleted($0) }) else { return }
        openGroup(next)
    }

    private func applyingManualGroups(to automatic: [ComparisonGroup]) -> [ComparisonGroup] {
        let dates = Dictionary(automatic.flatMap { $0.dates.map { ($0.key, $0.value) } },
                               uniquingKeysWith: { first, _ in first })
        let available = Set(automatic.flatMap(\.photos))
        var assigned = Set<URL>()
        let merged = manualGroups.sorted { $0.key < $1.key }.compactMap { id, members -> ComparisonGroup? in
            let photos = members.filter { available.contains($0) && assigned.insert($0).inserted }.sorted {
                let first = dates[$0] ?? .distantPast
                let second = dates[$1] ?? .distantPast
                return first == second ? $0.path < $1.path : first < second
            }
            guard !photos.isEmpty else { return nil }
            return ComparisonGroup(id: id, photos: photos, dates: dates.filter { photos.contains($0.key) })
        }
        return automatic.compactMap { item in
            let photos = item.photos.filter { !assigned.contains($0) }
            guard !photos.isEmpty else { return nil }
            return ComparisonGroup(id: item.id, photos: photos, dates: item.dates)
        } + merged
    }

    func mergeGroups(clicked: ComparisonGroup? = nil) {
        guard !scanning, !deleting, ratingWrites == 0 else { return }
        let targets = groupActionTargets(clicked: clicked)
        guard targets.count >= 2 else { return }
        let previousGroup = group
        let previousBase = baseURL
        let previousCandidate = candidateURL
        let previousSelection = selection
        let previousPhotoAnchor = selectionAnchor
        let previousGroupSelection = selectedGroupIDs
        let wasExplicit = hasExplicitGroupSelection
        let previousGroupAnchor = groupSelectionAnchor
        let previousCursor = groupSelectionCursor
        let previousPositions = viewport.positions
        let previousManual = targets.compactMap { item in manualGroups[item.id].map { (item.id, $0) } }
        let previousMarks = targets.compactMap { item in completionMarks[item.id].map { (item.id, $0) } }
        let previousBaselines = targets.compactMap { item in groupBaselines[item.id].map { (item.id, $0) } }
        let id = "manual:" + UUID().uuidString
        let photos = targets.flatMap(\.photos)
        let dates = Dictionary(targets.flatMap { $0.dates.map { ($0.key, $0.value) } },
                               uniquingKeysWith: { first, _ in first })
        for target in targets {
            manualGroups.removeValue(forKey: target.id)
            completionMarks.removeValue(forKey: target.id)
            groupBaselines.removeValue(forKey: target.id)
        }
        let ordered = photos.sorted {
            let first = dates[$0] ?? .distantPast
            let second = dates[$1] ?? .distantPast
            return first == second ? $0.path < $1.path : first < second
        }
        manualGroups[id] = ordered
        let ids = Set(targets.map(\.id))
        let merged = ComparisonGroup(id: id, photos: ordered, dates: dates)
        groups.removeAll { ids.contains($0.id) }
        groups.append(merged)
        selectedGroupIDs = []
        hasExplicitGroupSelection = false
        groupSelectionAnchor = id
        groupSelectionCursor = id
        select(merged)
        history.append(UndoEntry { [weak self] in
            guard let self else { return }
            let liveMembers = Set(self.groups.first { $0.id == id }?.photos ?? [])
            self.manualGroups[id] = nil
            self.completionMarks[id] = nil
            self.groupBaselines[id] = nil
            for (id, photos) in previousManual { self.manualGroups[id] = photos }
            for (id, url) in previousBaselines where liveMembers.contains(url) { self.groupBaselines[id] = url }
            for (id, mark) in previousMarks where mark.members.isSubset(of: liveMembers) {
                self.completionMarks[id] = mark
            }
            self.groups.removeAll { $0.id == id }
            for item in targets {
                let photos = item.photos.filter(liveMembers.contains)
                if !photos.isEmpty {
                    self.groups.append(ComparisonGroup(id: item.id, photos: photos, dates: item.dates))
                }
            }
            if let restored = self.groups.first(where: { $0.id == previousGroup?.id }) {
                self.select(restored)
                self.restorePair(base: previousBase, candidate: previousCandidate)
                let members = Set(restored.photos)
                self.selection = previousSelection.intersection(members)
                self.selectionAnchor = previousPhotoAnchor.flatMap { members.contains($0) ? $0 : nil }
                self.viewport.positions = previousPositions
            } else {
                self.group = nil
                self.base = nil
                self.candidate = nil
                self.clearSelection()
                self.viewport.reset()
            }
            let groupIDs = Set(self.groups.map(\.id))
            self.selectedGroupIDs = previousGroupSelection.intersection(groupIDs)
            self.hasExplicitGroupSelection = wasExplicit
            self.groupSelectionAnchor = previousGroupAnchor.flatMap { groupIDs.contains($0) ? $0 : nil }
            self.groupSelectionCursor = previousCursor.flatMap { groupIDs.contains($0) ? $0 : nil }
            self.saveDirectoryState()
        })
    }

    private func restoreMarks(_ marks: [String: CompletionMark], in groups: [ComparisonGroup]) {
        let byMembers = Dictionary(marks.values.map { ($0.members, $0) }, uniquingKeysWith: { first, _ in first })
        completionMarks = Dictionary(uniqueKeysWithValues: groups.compactMap { group in
            byMembers[Set(group.photos)].map { (group.id, $0) }
        })
    }

    func baseline(for group: ComparisonGroup) -> URL? {
        if let saved = groupBaselines[group.id], decisions[saved] != .reject { return saved }
        return group.photos.first { decisions[$0] != .reject }
    }

    func groupName(_ group: ComparisonGroup) -> String {
        (baseline(for: group) ?? group.photos.first)?.deletingPathExtension().lastPathComponent ?? ""
    }

    var sortedGroups: [ComparisonGroup] {
        let entries = groups.map { group in
            let photo = baseline(for: group) ?? group.photos.first
            return (group: group, completed: isCompleted(group), name: photo?.deletingPathExtension().lastPathComponent ?? "",
                    date: photo.flatMap { group.dates[$0] } ?? .distantPast)
        }
        return entries.sorted { left, right in
            if left.completed != right.completed { return !left.completed }
            if groupSort == .date, left.date != right.date { return left.date < right.date }
            let order = left.name.localizedStandardCompare(right.name)
            return order == .orderedSame ? left.group.id < right.group.id : order == .orderedAscending
        }.map(\.group)
    }

    private func rememberBaseline() {
        if let group { groupBaselines[group.id] = baseURL }
        saveDirectoryState()
    }

    private static let shortcutKey = "Kingfisher-PhotoSelector.comparisonShortcuts.v1"
    @Published private var shortcuts: [ComparisonKeyAction: ComparisonKey] = [:]

    init() {
        if let data = UserDefaults.standard.data(forKey: Self.shortcutKey),
           let saved = try? JSONDecoder().decode([ComparisonKeyAction: ComparisonKey].self, from: data) {
            shortcuts = saved
        }
        ComparisonQuitDelegate.sessions.add(self)
    }

    func key(_ action: ComparisonKeyAction) -> ComparisonKey {
        shortcuts[action] ?? ComparisonKeyAction.defaults.first { $0.0 == action }!.2
    }

    func assign(_ action: ComparisonKeyAction, key proposed: ComparisonKey) -> String? {
        if proposed.reserved { return "方向键组合已保留用于导航。" }
        if let conflict = ComparisonKeyAction.defaults.first(where: { $0.0 != action && key($0.0) == proposed }) {
            return "该组合已用于「\(conflict.1)」。"
        }
        if proposed == ComparisonKeyAction.bridgeReject, action != .reject(false) {
            return "⌥⌫ 是废弃标记的备用快捷键。"
        }
        shortcuts[action] = proposed
        if let data = try? JSONEncoder().encode(shortcuts) {
            UserDefaults.standard.set(data, forKey: Self.shortcutKey)
        }
        return nil
    }

    func resetShortcuts() {
        shortcuts = [:]
        UserDefaults.standard.removeObject(forKey: Self.shortcutKey)
    }

    func handleKey(_ event: NSEvent) -> Bool {
        let modifiers = event.modifierFlags.intersection(ComparisonKey.modifierMask)
        if modifiers.isEmpty || modifiers == .shift {
            switch event.keyCode {
            case 123: move(-1, extend: modifiers == .shift); return true
            case 124: move(1, extend: modifiers == .shift); return true
            case 125, 126:
                if !event.isARepeat || modifiers == .shift {
                    moveGroup(event.keyCode == 125 ? 1 : -1, extend: modifiers == .shift)
                }
                return true
            default: break
            }
        }
        let configuredAction = ComparisonKeyAction.defaults.first { key($0.0).matches(event) }?.0
        let alternate: ComparisonKeyAction? = ComparisonKeyAction.bridgeReject.matches(event) ? .reject(false) : nil
        guard let action = configuredAction ?? alternate else { return false }
        switch action {
        case .group(let delta): if !event.isARepeat { moveGroup(delta) }
        case .undo: if !event.isARepeat { undo() }
        case .completeGroups: if !event.isARepeat { toggleCompletion() }
        case .mergeGroups: if !event.isARepeat { mergeGroups() }
        case .trashGroup:
            if !event.isARepeat {
                let targets = groupActionTargets()
                delete(targets.flatMap(\.photos), automatic: false, groupIDs: Set(targets.map(\.id)))
            }
        case .toggleFocus:
            if !event.isARepeat, group != nil { showFocus.toggle() }
        default:
            guard group != nil else { return false }
            switch action {
            case .candidate(let delta): move(delta)
            case .zoom(let steps, let baseline):
                if (baseline ? baseURL : candidateURL) != nil { viewport.zoom(steps, side: baseline ? 0 : 1) }
            case .pan(let side, let x, let y): viewport.pan(side: side, x: x, y: y)
            default:
                guard !event.isARepeat else { return true }
                switch action {
                case .rating(let stars, let baseline): rateSelection(stars, baseline: baseline)
                case .reject(let baseline): toggleDecision(.reject, baseline: baseline)
                case .trash(let baseline): delete(baseline ? [baseURL].compactMap { $0 } : operationURLs, automatic: false)
                case .selectAll: selectAll()
                case .clearSelection:
                    clearSelection()
                    viewport.reset()
                case .pin: pin()
                case .keep: toggleDecision(.keep)
                default: break
                }
            }
        }
        return true
    }

    @Published private(set) var ratings: [URL: Int] = [:]
    @Published private(set) var ratingWrites = 0
    private let ratingQueue = DispatchQueue(label: "Kingfisher.Comparison.Rating", qos: .userInitiated)
    private var ratingRevision: [URL: Int] = [:]
    private var pendingRatings: [URL: Int] = [:]

    var candidateURL: URL? { candidate.flatMap { group?.photos[$0] } }
    var baseURL: URL? { base.flatMap { group?.photos[$0] } }

    var operationURLs: [URL] {
        if hasExplicitSelection {
            return group?.photos.filter { selection.contains($0) } ?? []
        }
        return [candidateURL].compactMap { $0 }
    }

    func rateSelection(_ stars: Int, baseline: Bool, clicked: URL? = nil) {
        let urls = baseline ? [baseURL].compactMap { $0 }
            : hasExplicitSelection ? operationURLs : [clicked ?? candidateURL ?? (group?.photos.count == 1 ? baseURL : nil)].compactMap { $0 }
        writeRatings(urls.map { ($0, stars) })
    }

    func loadRating(_ url: URL) async {
        guard pendingRatings[url] == nil else { return }
        let revision = ratingRevision[url]
        let value = await Task.detached(priority: .utility) { Self.readRating(url) }.value
        guard !Task.isCancelled, ratingRevision[url] == revision else { return }
        ratings[url] = value
    }

    nonisolated private static func readRating(_ url: URL) -> Int {
        if let value = MetadataWriter.snapshot(url).rating { return value }
        guard url.pathExtension.lowercased() == "dng",
              let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let metadata = CGImageSourceCopyMetadataAtIndex(source, 0, nil),
              let rating = CGImageMetadataCopyStringValueWithPath(metadata, nil, "xmp:Rating" as CFString),
              let value = Int(rating as String), (-1...5).contains(value) else { return 0 }
        return value
    }

    private func writeRatings(_ changes: [(URL, Int)], recordUndo: Bool = true) {
        guard !deleting, !changes.isEmpty else { return }
        for (url, _) in changes {
            ratingRevision[url, default: 0] += 1
            pendingRatings[url, default: 0] += 1
        }
        ratingWrites += changes.count
        let entry = UndoEntry(perform: {})
        let ratedGroup = group
        if recordUndo { history.append(entry) }
        ratingQueue.async {
            var applied: [(URL, Int, Int)] = []
            var errors: [String] = []
            for (url, stars) in changes {
                guard FileManager.default.fileExists(atPath: url.path) else {
                    errors.append("\(url.lastPathComponent)：照片已不存在")
                    continue
                }
                let previous = Self.readRating(url)
                guard previous != stars else {
                    applied.append((url, previous, stars))
                    continue
                }
                do {
                    _ = try MetadataWriter.setRating(to: url, rating: stars, backupDir: url.deletingLastPathComponent())
                    applied.append((url, previous, stars))
                } catch {
                    errors.append("\(url.lastPathComponent)：\(error.localizedDescription)")
                }
            }
            let results = applied
            let failures = errors
            DispatchQueue.main.async {
                self.ratingWrites -= changes.count
                for (url, _) in changes {
                    self.pendingRatings[url, default: 1] -= 1
                    if self.pendingRatings[url] == 0 { self.pendingRatings[url] = nil }
                }
                for (url, _, stars) in results { self.ratings[url] = stars }
                if !failures.isEmpty { self.operationError = failures.joined(separator: "\n") }
                let previousRatings = results.filter { $0.1 != $0.2 }.map { ($0.0, $0.1) }
                if let index = self.history.firstIndex(where: { $0.id == entry.id }) {
                    var previousMark: CompletionMark?
                    var addedMark: CompletionMark?
                    var previousOrder: [ComparisonGroup]?
                    if let ratedGroup, ratedGroup.photos.count == 1,
                       results.contains(where: { $0.0 == ratedGroup.photos[0] && $0.2 > 0 }) {
                        if self.group?.id == ratedGroup.id, !self.isCompleted(ratedGroup) {
                            previousOrder = self.sortedGroups
                        }
                        previousMark = self.completionMarks[ratedGroup.id]
                        let mark = CompletionMark(members: Set(ratedGroup.photos), completed: true)
                        self.completionMarks[ratedGroup.id] = mark
                        addedMark = mark
                        self.saveDirectoryState()
                    }
                    guard !previousRatings.isEmpty || previousMark != addedMark else {
                        self.history.remove(at: index)
                        return
                    }
                    self.history[index].perform = { [weak self] in
                        guard let self else { return }
                        if let ratedGroup, let addedMark, self.completionMarks[ratedGroup.id] == addedMark {
                            self.completionMarks[ratedGroup.id] = previousMark
                            self.saveDirectoryState()
                        }
                        self.writeRatings(previousRatings, recordUndo: false)
                    }
                    if let ratedGroup, let previousOrder {
                        self.advanceAfterCompletion(of: ratedGroup, in: previousOrder)
                    }
                }
            }
        }
    }

    func open(_ url: URL) {
        flushDirectoryState()
        scanTask?.cancel()
        if directory != url { history.removeAll() }
        restoringDirectory = true
        groupBaselines.removeAll()
        completionMarks.removeAll()
        selectedGroupIDs.removeAll()
        hasExplicitGroupSelection = false
        groupSelectionAnchor = nil
        let saved = loadDirectoryState(url)
        manualGroups = saved?.manualGroups ?? [:]
        groupSelectionCursor = nil
        burstSnapshot = nil
        directory = url
        showsDirectory = saved?.showsDirectory ?? true
        showFocus = saved?.showFocus ?? true
        groups = []
        group = nil
        clearSelection()
        error = nil
        previewProgress = nil
        scanning = true
        let worker = Task.detached(priority: .utility) { try BurstIndex.scanSnapshot(url, cached: saved?.snapshot) }
        scanTask = Task { [weak self] in
            let result = await withTaskCancellationHandler {
                await worker.result
            } onCancel: {
                worker.cancel()
            }
            guard let self, !Task.isCancelled else { return }
            switch result {
            case .success(let snapshot):
                let groups = self.applyingManualGroups(to: snapshot.groups)
                self.burstSnapshot = snapshot
                self.groups = groups
                let members = Set(groups.flatMap(\.photos))
                var restoredDecisions = self.decisions.filter { $0.value == .reject || !members.contains($0.key) }
                for photo in (saved?.keptPhotos ?? []).intersection(members) where restoredDecisions[photo] == nil {
                    restoredDecisions[photo] = .keep
                }
                self.decisions = restoredDecisions
                self.groupSort = saved.flatMap { GroupSort(rawValue: $0.sort) } ?? .date
                if let saved {
                    let baselines = Set(saved.baselines.values)
                    self.groupBaselines = Dictionary(uniqueKeysWithValues: groups.compactMap { group in
                        group.photos.first(where: baselines.contains).map { (group.id, $0) }
                    })
                    self.restoreMarks(saved.marks, in: groups)
                    if let selected = saved.selectedPhoto,
                       let group = groups.first(where: { $0.photos.contains(selected) }) {
                        self.select(group)
                        if let candidate = saved.candidate,
                           let index = group.photos.firstIndex(of: candidate), index != self.base {
                            self.candidate = index
                        }
                        let members = Set(group.photos)
                        if let anchor = saved.anchor, members.contains(anchor) {
                            self.selection = (saved.selection ?? []).intersection(members)
                            self.selectionAnchor = anchor
                        }
                        if let positions = saved.positions, positions.count == 2,
                           self.previewPair == [saved.selectedPhoto, saved.candidate].compactMap({ $0 }),
                           positions.allSatisfy({ (1...8).contains($0.zoom)
                               && (0...1).contains($0.center.x) && (0...1).contains($0.center.y) }) {
                            self.viewport.positions = positions
                        }
                    }
                }
                if let saved {
                    let groupIDs = Set(groups.map(\.id))
                    self.selectedGroupIDs = (saved.selectedGroupIDs ?? []).intersection(groupIDs)
                    self.hasExplicitGroupSelection = saved.explicitGroupSelection ?? !self.selectedGroupIDs.isEmpty
                    self.groupSelectionAnchor = saved.groupSelectionAnchor.flatMap { groupIDs.contains($0) ? $0 : nil }
                }
                let pair = self.previewPair
                var seen = Set<URL>()
                let photos = (pair + self.nearbyPreviews() + groups.flatMap(\.photos)).filter {
                    seen.insert($0).inserted
                }
                if !photos.isEmpty {
                    self.previewProgress = (0, photos.count)
                    for (index, photo) in photos.enumerated() {
                        guard !Task.isCancelled else { return }
                        await ComparisonDecoder.fitted.prepare(photo)
                        guard !Task.isCancelled else { return }
                        self.previewProgress = (index + 1, photos.count)
                    }
                    for photo in pair {
                        _ = await ComparisonDecoder.original.decode(photo)
                        guard !Task.isCancelled else { return }
                    }
                }
            case .failure(let error): self.error = error.localizedDescription
            }
            self.previewProgress = nil
            self.scanning = false
            self.restoringDirectory = false
            if !self.groups.isEmpty { ComparisonDirectoryHistory.record(url) }
            self.saveDirectoryState()
        }
    }

    private func initialPair(in group: ComparisonGroup) -> (base: Int?, candidate: Int?) {
        let base = baseline(for: group).flatMap { group.photos.firstIndex(of: $0) }
        return (base, group.photos.indices.first { $0 != base })
    }

    private func select(_ group: ComparisonGroup) {
        let pair = initialPair(in: group)
        clearSelection()
        base = pair.base
        candidate = pair.candidate
        viewport.reset()
        self.group = group
        saveDirectoryState()
    }

    var previewPair: [URL] { [baseURL, candidateURL].compactMap { $0 } }

    func nearbyPreviews() -> [URL] {
        guard let group else { return [] }
        var urls: [URL] = []
        if let candidate {
            let indices = group.photos.indices.filter { $0 != base }
            if let index = indices.firstIndex(of: candidate), indices.count > 1 {
                for delta in [1, -1] {
                    urls.append(group.photos[indices[(index + delta + indices.count) % indices.count]])
                }
            }
        }
        let ordered = sortedGroups
        if let index = ordered.firstIndex(where: { $0.id == group.id }) {
            for nearby in [index + 1, index - 1] where ordered.indices.contains(nearby) {
                let item = ordered[nearby]
                let pair = initialPair(in: item)
                urls += [pair.base, pair.candidate].compactMap { $0 }.map { item.photos[$0] }
            }
        }
        return urls
    }

    func clickGroup(_ target: ComparisonGroup, modifiers: NSEvent.ModifierFlags) {
        groupSelectionCursor = target.id
        if modifiers.contains(.shift) {
            let ordered = sortedGroups
            if let anchor = groupSelectionAnchor ?? group?.id,
               let start = ordered.firstIndex(where: { $0.id == anchor }),
               let end = ordered.firstIndex(where: { $0.id == target.id }) {
                selectedGroupIDs = Set(ordered[min(start, end)...max(start, end)].map(\.id))
                groupSelectionAnchor = anchor
            } else {
                selectedGroupIDs = [target.id]
                groupSelectionAnchor = target.id
            }
        } else if modifiers.contains(.command) {
            if !hasExplicitGroupSelection, let group { selectedGroupIDs = [group.id] }
            if !selectedGroupIDs.insert(target.id).inserted { selectedGroupIDs.remove(target.id) }
            groupSelectionAnchor = target.id
        } else {
            openGroup(target)
            return
        }
        hasExplicitGroupSelection = true
        saveDirectoryState()
    }

    func openGroup(_ target: ComparisonGroup) {
        let departing = group.flatMap { current -> ComparisonGroup? in
            guard current.id != target.id,
                  completionMarks[current.id] == nil, let baseURL,
                  current.photos.count > 1 || decisions[baseURL] == .keep,
                  decisions[baseURL] != .reject,
                  current.photos.allSatisfy({ $0 == baseURL || decisions[$0] != nil }) else { return nil }
            return current
        }
        let choose = {
            if let departing, let remaining = self.groups.first(where: { $0.id == departing.id }) {
                self.completionMarks[remaining.id] = CompletionMark(members: Set(remaining.photos), completed: true)
            }
            self.selectedGroupIDs = []
            self.hasExplicitGroupSelection = false
            self.groupSelectionAnchor = target.id
            self.groupSelectionCursor = target.id
            if self.group?.id == target.id {
                self.saveDirectoryState()
            } else {
                self.select(target)
            }
        }
        if group?.id == target.id { choose() }
        else { leaveGroup(keepingPreview: true, choose) }
    }

    func clearSelection() {
        selection.removeAll()
        selectionAnchor = nil
    }

    func selectAll() {
        guard let group else { return }
        let baseline = baseURL
        selection = Set(group.photos.filter { $0 != baseline && decisions[$0] != .keep })
        selectionAnchor = group.photos.first { selection.contains($0) } ?? candidateURL ?? baseline
        saveDirectoryState()
    }

    func selectPhoto(_ index: Int, modifiers: NSEvent.ModifierFlags) {
        guard let group, group.photos.indices.contains(index) else { return }
        let url = group.photos[index]
        defer { saveDirectoryState() }
        if modifiers.contains(.shift) {
            let anchor = selectionAnchor ?? candidateURL ?? url
            let start = group.photos.firstIndex(of: anchor) ?? index
            selectionAnchor = anchor
            selection = Set(group.photos[min(start, index)...max(start, index)])
        } else if modifiers.contains(.command) {
            if !hasExplicitSelection, let candidateURL {
                selection.insert(candidateURL)
            }
            if !selection.insert(url).inserted { selection.remove(url) }
            selectionAnchor = url
            return
        } else {
            selection = [url]
            selectionAnchor = url
        }
        if index != base { candidate = index }
    }

    func moveGroup(_ delta: Int, extend: Bool = false) {
        let groups = sortedGroups
        guard !groups.isEmpty else { return }
        let cursor = extend ? groupSelectionCursor ?? group?.id : group?.id
        let index = groups.firstIndex { $0.id == cursor }.map { $0 + delta }
            ?? (delta > 0 ? 0 : groups.count - 1)
        guard groups.indices.contains(index) else { return }
        let target = groups[index]
        if extend { clickGroup(target, modifiers: .shift) }
        else { openGroup(target) }
    }

    func leaveGroup(keepingPreview: Bool = false, _ finish: @escaping () -> Void) {
        guard !deleting, ratingWrites == 0 else { return }
        flushDirectoryState()
        let rejects = (group?.photos.filter { decisions[$0] == .reject } ?? []) + Array(pendingJPEGs.keys)
        let finishLeaving = {
            if !keepingPreview {
                self.group = nil
                self.flushDirectoryState()
            }
            finish()
        }
        if rejects.isEmpty {
            finishLeaving()
        } else {
            delete(rejects, automatic: true) { success in
                if success { finishLeaving() }
            }
        }
    }

    func confirmDeletion(_ urls: [URL], automatic: Bool, groupCount: Int? = nil) -> Bool {
        if automatic && ComparisonQuitDelegate.skipAutomaticPrompt { return true }
        let alert = NSAlert()
        alert.alertStyle = .warning
        if automatic {
            alert.messageText = "清理已放弃的照片？"
        } else if let groupCount {
            alert.messageText = "删除 \(groupCount) 个分组中的 \(urls.count) 张照片？"
        } else if urls.count > 1 {
            alert.messageText = "删除选中的 \(urls.count) 张照片？"
        } else {
            alert.messageText = urls.first == baseURL ? "删除基准照片？" : "删除候选照片？"
        }
        if urls.contains(where: MetadataWriter.isJPEG) {
            alert.informativeText = "将本次待清理的 RAW 及其同名 JPEG、此前失败的 JPEG 移到废纸篓。待重试 JPEG：\(urls.filter(MetadataWriter.isJPEG).count) 张。"
        } else {
            let target = !automatic && urls.count == 1 ? (urls.first?.lastPathComponent ?? "") : "\(urls.count) 张 RAW"
            alert.informativeText = "将 \(target) 和同目录同名的 JPG（如有）移到废纸篓。"
        }
        alert.addButton(withTitle: "移到废纸篓").keyEquivalent = "\r"
        alert.addButton(withTitle: "取消").keyEquivalent = "\u{1b}"
        alert.showsSuppressionButton = automatic
        alert.suppressionButton?.title = "在退出软件前不再提醒"
        alert.suppressionButton?.state = .off
        guard alert.runModal() == .alertFirstButtonReturn else { return false }
        if automatic && alert.suppressionButton?.state == .on { ComparisonQuitDelegate.skipAutomaticPrompt = true }
        return true
    }

    func delete(_ urls: [URL], automatic: Bool, confirmed: Bool = false, groupIDs: Set<String>? = nil,
                completion: @escaping (Bool) -> Void = { _ in }) {
        guard !deleting, ratingWrites == 0 else { completion(false); return }
        guard !urls.isEmpty else { completion(true); return }
        let requested = Set(urls)
        let retries = pendingJPEGs.filter { requested.contains($0.key) }
        let raws = urls.filter(MetadataWriter.isRAW).map { url in
            ComparisonTrash.Target(url: url, identity: automatic ? rejectedFiles[url] : ComparisonTrash.identity(at: url))
        }
        guard confirmed || confirmDeletion(urls, automatic: automatic, groupCount: groupIDs?.count) else { completion(false); return }
        deleting = true
        let previousDirectory = directory
        let previousGroup = group
        let previousBase = baseURL
        let previousCandidate = candidateURL
        Task {
            let result = await Task.detached(priority: .userInitiated) { ComparisonTrash.move(raws, retries: retries) }.value
            for jpeg in retries.keys { pendingJPEGs.removeValue(forKey: jpeg) }
            pendingJPEGs.merge(result.failedJPEGs) { _, latest in latest }
            applyDeletion(result.removed, groupIDs: groupIDs)
            if !result.moves.isEmpty {
                history.append(UndoEntry { [weak self] in
                    self?.restore(result.moves, directory: previousDirectory,
                                  group: previousGroup, base: previousBase, candidate: previousCandidate)
                })
            }
            deleting = false
            if !result.errors.isEmpty { operationError = result.errors.joined(separator: "\n") }
            completion(result.errors.isEmpty)
        }
    }

    private func applyDeletion(_ removed: Set<URL>, groupIDs: Set<String>? = nil) {
        guard !removed.isEmpty else { return }
        let oldGroup = group
        let ordered = sortedGroups
        let fullyRemoved: (ComparisonGroup) -> Bool = { $0.photos.allSatisfy(removed.contains) }
        let lastDeletedIndex = groupIDs.flatMap { ids in
            ordered.lastIndex { ids.contains($0.id) && fullyRemoved($0) }
        }
        let oldIndex = ordered.firstIndex { $0.id == oldGroup?.id && fullyRemoved($0) }
        let replacement = (lastDeletedIndex ?? oldIndex).flatMap { index in
            ordered.dropFirst(index + 1).first { !fullyRemoved($0) }
                ?? ordered.prefix(index).reversed().first { !fullyRemoved($0) }
        }
        let baseURL = base.flatMap { oldGroup?.photos[$0] }
        for item in groups where item.photos.contains(where: removed.contains) {
            let remaining = Set(item.photos).subtracting(removed)
            if let mark = completionMarks[item.id] {
                completionMarks[item.id] = remaining.isEmpty ? nil
                    : CompletionMark(members: remaining, completed: mark.completed)
            }
        }
        decisions = decisions.filter { !removed.contains($0.key) }
        clearSelection()
        groupBaselines = groupBaselines.filter { !removed.contains($0.value) }
        groups = groups.compactMap {
            let photos = $0.photos.filter { !removed.contains($0) }
            return photos.isEmpty ? nil : ComparisonGroup(id: $0.id, photos: photos, dates: $0.dates)
        }
        selectedGroupIDs.formIntersection(groups.map(\.id))
        if let snapshot = burstSnapshot {
            burstSnapshot = BurstIndex.Snapshot(files: snapshot.files.filter { !removed.contains($0.key) },
                groups: snapshot.groups.compactMap { item in
                    let photos = item.photos.filter { !removed.contains($0) }
                    return photos.isEmpty ? nil : ComparisonGroup(id: item.id, photos: photos, dates: item.dates)
                })
        }
        if let replacement, let updated = groups.first(where: { $0.id == replacement.id }) {
            selectedGroupIDs = []
            hasExplicitGroupSelection = false
            groupSelectionAnchor = updated.id
            groupSelectionCursor = updated.id
            select(updated)
        } else if let updated = groups.first(where: { $0.id == oldGroup?.id }) {
            base = baseURL.flatMap { updated.photos.firstIndex(of: $0) }
                ?? initialPair(in: updated).base
            let start = candidate ?? 0
            let oldPhotos = oldGroup?.photos ?? []
            let ordered = Array(oldPhotos.dropFirst(start)) + Array(oldPhotos.prefix(start).reversed())
            candidate = ordered.lazy.compactMap { updated.photos.firstIndex(of: $0) }
                .first { $0 != base }
            group = updated
            rememberBaseline()
        } else {
            group = nil
        }
        saveDirectoryState()
    }

    private func restore(_ moves: [ComparisonTrash.Move], directory oldDirectory: URL?,
                         group oldGroup: ComparisonGroup?,
                         base oldBase: URL?, candidate oldCandidate: URL?) {
        deleting = true
        Task {
            let result = await Task.detached(priority: .userInitiated) { ComparisonTrash.restore(moves) }.value
            defer { deleting = false }
            if !result.errors.isEmpty {
                operationError = result.errors.joined(separator: "\n")
                let failed = moves.filter { !result.removed.contains($0.original) }
                history.append(UndoEntry { [weak self] in
                    self?.restore(failed, directory: oldDirectory, group: oldGroup,
                                  base: oldBase, candidate: oldCandidate)
                })
            }
            pendingJPEGs = pendingJPEGs.filter { !result.removed.contains($0.value.raw) }
            guard let directory, directory == oldDirectory,
                  result.removed.contains(where: MetadataWriter.isRAW) else { return }
            let currentBase = baseURL
            let currentCandidate = candidateURL
            let preferred = [currentBase, currentCandidate, group?.photos.first, oldBase, oldCandidate].compactMap { $0 }
            do {
                let snapshot = try await Task.detached(priority: .userInitiated) { try BurstIndex.scanSnapshot(directory) }.value
                let scanned = applyingManualGroups(to: snapshot.groups)
                burstSnapshot = snapshot
                let savedByPhoto = Set(groupBaselines.values)
                groupBaselines = Dictionary(uniqueKeysWithValues: scanned.compactMap { item in
                    item.photos.first(where: savedByPhoto.contains).map { (item.id, $0) }
                })
                restoreMarks(completionMarks, in: scanned)
                groups = scanned
                clearSelection()
                if let updated = preferred.lazy.compactMap({ url in scanned.first { $0.photos.contains(url) } }).first {
                    let oldMembers = Set(oldGroup?.photos ?? [])
                    let sameGroup = group == nil || group?.photos.contains(where: oldMembers.contains) == true
                    select(updated)
                    let preferredBase = sameGroup ? oldBase : currentBase
                    let preferredCandidate = sameGroup ? oldCandidate : currentCandidate
                    base = preferredBase.flatMap { updated.photos.firstIndex(of: $0) } ?? base
                    candidate = preferredCandidate.flatMap { updated.photos.firstIndex(of: $0) }
                    if candidate == nil || candidate == base {
                        candidate = updated.photos.indices.first { $0 != base }
                    }
                    rememberBaseline()
                } else { group = nil }
                saveDirectoryState()
            } catch { operationError = "照片已尝试恢复，刷新目录失败：\(error.localizedDescription)" }
        }
    }

    func move(_ delta: Int, extend: Bool = false) {
        defer { saveDirectoryState() }
        if !extend { clearSelection() }
        guard let group, !group.photos.isEmpty else { return }
        let count = group.photos.count
        let start = candidate ?? (delta > 0 ? count - 1 : 0)
        for step in 1...count {
            let next = (start + delta * step + count) % count
            if next != base {
                if extend {
                    selectPhoto(next, modifiers: .shift)
                } else {
                    candidate = next
                }
                return
            }
        }
        candidate = nil
    }

    private var pinIndex: Int? {
        let targets = operationURLs
        guard targets.count == 1, let url = targets.first,
              let index = group?.photos.firstIndex(of: url), index != base else { return nil }
        return index
    }

    var canPin: Bool { pinIndex != nil }

    func pin() {
        guard let index = pinIndex, let group else { return }
        let priorBase = baseURL
        let priorCandidate = candidateURL
        let oldURL = baseURL
        let newURL = group.photos[index]
        let previousCompletion = completionMarks.removeValue(forKey: group.id)
        let previousMarks = [oldURL, newURL].compactMap { $0 }.map { ($0, decisions[$0], rejectedFiles[$0]) }
        var updated = decisions
        if let oldURL { updated[oldURL] = .reject }
        updated[newURL] = nil
        decisions = updated
        history.append(UndoEntry { [weak self] in
            guard let self else { return }
            var restored = self.decisions
            for (url, mark, _) in previousMarks { restored[url] = mark }
            self.decisions = restored
            for (url, _, identity) in previousMarks { self.rejectedFiles[url] = identity }
            self.completionMarks[group.id] = previousCompletion
            self.restorePair(base: priorBase, candidate: priorCandidate)
            self.saveDirectoryState()
        })
        base = index
        rememberBaseline()
        candidate = index
        move(1)
    }

    func toggleDecision(_ decision: ComparisonDecision, baseline: Bool = false) {
        let urls = baseline || (decision == .keep && group?.photos.count == 1 && !hasExplicitSelection)
            ? [baseURL].compactMap { $0 } : operationURLs
        guard !urls.isEmpty else { return }
        let marking = urls.contains { decisions[$0] != decision }
        let currentGroupID = group?.id
        let previousCompletion = currentGroupID.flatMap { completionMarks.removeValue(forKey: $0) }
        let prior = urls.map { ($0, decisions[$0], rejectedFiles[$0]) }
        let previousBase = baseURL
        let previousCandidate = candidateURL
        var updated = decisions
        for url in urls { updated[url] = marking ? decision : nil }
        decisions = updated
        if marking, decision == .reject, let group, let base, urls.contains(group.photos[base]) {
            let indices = Array(group.photos.indices.dropFirst(base + 1)) + Array(group.photos.indices.prefix(base))
            self.base = indices.first { decisions[group.photos[$0]] != .reject }
            rememberBaseline()
            if candidate == self.base || candidate == nil {
                candidate = group.photos.indices.first { $0 != self.base && decisions[group.photos[$0]] != .reject }
                    ?? group.photos.indices.first { $0 != self.base }
            }
            if self.base == nil { operationError = "本组没有未标记放弃的照片可设为基准。" }
        }
        saveDirectoryState()
        history.append(UndoEntry { [weak self] in
            guard let self else { return }
            var restored = self.decisions
            for (url, previous, _) in prior { restored[url] = previous }
            self.decisions = restored
            for (url, _, identity) in prior { self.rejectedFiles[url] = identity }
            if let currentGroupID { self.completionMarks[currentGroupID] = previousCompletion }
            self.restorePair(base: previousBase, candidate: previousCandidate)
            self.saveDirectoryState()
        })
    }

    private func restorePair(base previousBase: URL?, candidate previousCandidate: URL?) {
        guard let photos = group?.photos else { return }
        let b = previousBase.flatMap { photos.firstIndex(of: $0) }
        let c = previousCandidate.flatMap { photos.firstIndex(of: $0) }
        guard b != nil || c != nil else { return }
        if previousBase == nil || b != nil { base = b }
        if previousCandidate == nil || c != nil { candidate = c }
        if candidate == base { candidate = photos.indices.first { $0 != base } }
        rememberBaseline()
    }

    func undo() {
        guard canUndo else { return }
        history.popLast()?.perform()
    }

    var canUndo: Bool { !history.isEmpty && !scanning && !deleting && ratingWrites == 0 }
}

@MainActor
private struct ComparisonWorkspace: View {
    @ObservedObject var session: ComparisonSession
    @State private var monitor: Any?
    @State private var windowAnchor = NSView()
    @AppStorage(ComparisonDirectoryHistory.key) private var directoryHistory = Data()
    @State private var menuGroupID: String?
    @State private var menuIndex = 0

    private struct GroupRowBounds: PreferenceKey {
        static var defaultValue: [String: Anchor<CGRect>] { [:] }

        static func reduce(value: inout [String: Anchor<CGRect>],
                           nextValue: () -> [String: Anchor<CGRect>]) {
            value.merge(nextValue(), uniquingKeysWith: { _, latest in latest })
        }
    }

    private struct GroupMenuItem {
        let title: String
        let action: () -> Void
    }

    private var menuGroup: ComparisonGroup? {
        session.groups.first { $0.id == menuGroupID }
    }

    private func groupMenuItems(for group: ComparisonGroup) -> [GroupMenuItem] {
        let targets = session.groupActionTargets(clicked: group)
        var items: [GroupMenuItem] = []
        if targets.count >= 2 {
            items.append(.init(title: "合并为对比分组") { session.mergeGroups(clicked: group) })
        }
        let markTitle = targets.allSatisfy(session.isCompleted) ? "取消已筛选标记" : "标记为已筛选"
        items.append(.init(title: markTitle) { session.toggleCompletion(clicked: group) })
        if let baseline = session.baseline(for: group) {
            items.append(.init(title: "在访达中显示") {
                NSWorkspace.shared.activateFileViewerSelecting([baseline])
            })
        }
        return items
    }

    private func handleGroupMenuKey(_ event: NSEvent) -> Bool {
        if session.key(.groupMenu).matches(event) {
            guard !event.isARepeat else { return true }
            if menuGroupID != nil {
                menuGroupID = nil
            } else {
                let selected = session.sortedGroups.filter { session.selectedGroupIDs.contains($0.id) }
                menuGroupID = selected.first(where: { $0.id == session.group?.id })?.id
                    ?? selected.first?.id ?? session.group?.id
                if menuGroupID != nil { session.showsDirectory = true }
                menuIndex = 0
            }
            return true
        }
        guard let menuGroup else { return false }
        let items = groupMenuItems(for: menuGroup)
        let modifiers = event.modifierFlags.intersection(ComparisonKey.modifierMask)
        switch (event.keyCode, modifiers) {
        case (126, []), (35, .control): menuIndex = (menuIndex + items.count - 1) % items.count
        case (125, []), (45, .control): menuIndex = (menuIndex + 1) % items.count
        case (36, []), (76, []):
            guard !event.isARepeat else { return true }
            menuGroupID = nil
            items[min(menuIndex, items.count - 1)].action()
        case (53, []): menuGroupID = nil
        default: break
        }
        return true
    }
    @State private var showsShortcuts = false
    @State private var isDropTarget = false
    @State private var dropRequest: UUID?

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                Button {
                    session.showsDirectory.toggle()
                } label: {
                    Label(session.showsDirectory ? "隐藏目录" : "显示目录", systemImage: "sidebar.left")
                }
                .disabled(session.groups.isEmpty)
                Text(session.group.map(session.groupName) ?? session.directory?.lastPathComponent ?? "对比筛选")
                    .font(.headline)
                Spacer()
                if session.group != nil {
                    Toggle(isOn: $session.showFocus) {
                        HStack(spacing: 4) {
                            Text("对焦点")
                            Text(session.key(.toggleFocus).display).font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    .help("显示或隐藏对焦点（\(session.key(.toggleFocus).display)）")
                    Button("退出分组") { session.leaveGroup {} }
                }
                Button("快捷键") { showsShortcuts.toggle() }
                    .help("查看对比筛选的快捷键和鼠标手势")
                    .popover(isPresented: $showsShortcuts) { shortcutHelp }
                Button("添加目录", action: pickDirectory)
            }
            .padding(12)
            Divider()
            if session.scanning {
                if let progress = session.previewProgress {
                    VStack(spacing: 10) {
                        ProgressView(value: Double(progress.done), total: Double(progress.total)) {
                            Text(progress.done == progress.total && !session.previewPair.isEmpty
                                 ? "正在准备当前组的原尺寸预览…" : "正在准备适屏预览…")
                        } currentValueLabel: {
                            Text("\(progress.done) / \(progress.total) 张").monospacedDigit()
                        }
                    }
                    .frame(width: 300)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    ProgressView("正在识别连拍…").frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            } else if let error = session.error {
                Text("读取目录失败：\(error)").frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if session.groups.isEmpty {
                directoryPlaceholder
            } else {
                HStack(spacing: 0) {
                    if session.showsDirectory {
                        directorySidebar
                        Divider()
                    }
                    if let group = session.group {
                        comparison(group)
                    } else {
                        Text("从连拍目录选择一组照片")
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
                }
            }
        }
        .background(Color.clear.contentShape(Rectangle()))
        .overlay {
            if isDropTarget {
                RoundedRectangle(cornerRadius: 8)
                    .strokeBorder(Color.accentColor, lineWidth: 2)
                    .padding(5)
                    .allowsHitTesting(false)
            }
        }
        .overlayPreferenceValue(GroupRowBounds.self) { bounds in
            GeometryReader { geometry in
                if let menuGroup, let anchor = bounds[menuGroup.id] {
                    let row = geometry[anchor]
                    let menuHeight = CGFloat(groupMenuItems(for: menuGroup).count * 28 + 8)
                    let x = min(row.maxX + 2, max(0, geometry.size.width - 196))
                    let y = min(max(0, row.minY), max(0, geometry.size.height - menuHeight - 6))
                    ZStack(alignment: .topLeading) {
                        Color.clear.contentShape(Rectangle()).onTapGesture { menuGroupID = nil }
                        VStack(alignment: .leading, spacing: 2) {
                            ForEach(Array(groupMenuItems(for: menuGroup).enumerated()), id: \.offset) { index, item in
                                Button {
                                    menuGroupID = nil
                                    item.action()
                                } label: {
                                    Text(item.title)
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                        .padding(.horizontal, 10)
                                        .frame(height: 26)
                                        .foregroundStyle(index == menuIndex ? Color.white : Color.primary)
                                        .background(index == menuIndex ? Color.accentColor : Color.clear,
                                                    in: RoundedRectangle(cornerRadius: 4))
                                }
                                .buttonStyle(.plain)
                                .accessibilityAddTraits(index == menuIndex ? [.isSelected] : [])
                            }
                        }
                        .padding(5)
                        .frame(width: 190)
                        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 8))
                        .shadow(radius: 8)
                        .offset(x: x, y: y)
                    }
                }
            }
        }
        .background(ComparisonWindowAnchor(view: windowAnchor).allowsHitTesting(false))
        .onDrop(of: [.fileURL], isTargeted: $isDropTarget, perform: receiveDirectory)
        .disabled(session.deleting)
        .alert("操作未完成", isPresented: Binding(
            get: { session.operationError != nil }, set: { if !$0 { session.operationError = nil } }
        )) {
            if !session.pendingJPEGs.isEmpty {
                Button("重试失败的 JPEG") { session.delete(Array(session.pendingJPEGs.keys), automatic: false, confirmed: true) }
            }
            Button("好") { session.operationError = nil }
        } message: {
            Text(session.operationError ?? "")
        }
        .onAppear {
            guard monitor == nil else { return }
            monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
                guard !session.deleting, !session.scanning, NSApp.modalWindow == nil,
                      let window = event.window, window === windowAnchor.window, window.isKeyWindow,
                      window.attachedSheet == nil, !showsShortcuts, !(window.firstResponder is NSText) else { return event }
                if handleGroupMenuKey(event) { return nil }
                return session.handleKey(event) ? nil : event
            }
        }
        .onDisappear {
            session.flushDirectoryState()
            if let monitor { NSEvent.removeMonitor(monitor) }
            monitor = nil
            dropRequest = nil
            menuGroupID = nil
        }
    }

    private var directoryPlaceholder: some View {
        let recent = ComparisonDirectoryHistory.paths(from: directoryHistory)
        return GeometryReader { geometry in
            ZStack(alignment: .top) {
            Button(action: pickDirectory) {
                VStack(spacing: 8) {
                    Image(systemName: "folder.badge.plus")
                        .font(.system(size: 32))
                        .accessibilityHidden(true)
                    Text(session.directory == nil ? "添加要筛选的 RAW 照片目录" : "目录中没有可筛选的 RAW 照片")
                        .font(.headline)
                    Text("点击选择目录，或拖入文件夹").font(.callout)
                }
                .foregroundStyle(isDropTarget ? Color.accentColor : Color.secondary)
                .frame(maxWidth: .infinity)
                .padding(12)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
                .frame(maxWidth: 440)
                .frame(maxWidth: .infinity, maxHeight: .infinity)

                if !recent.isEmpty {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 4) {
                            Text("历史筛查记录").font(.headline).padding(.bottom, 4)
                            ForEach(recent, id: \.self) { path in
                                let url = URL(fileURLWithPath: path, isDirectory: true)
                                Button {
                                    var isDirectory: ObjCBool = false
                                    guard FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory),
                                          isDirectory.boolValue else {
                                        session.operationError = "无法访问目录：\(path)"
                                        return
                                    }
                                    importDirectory(url)
                                } label: {
                                    HStack(spacing: 10) {
                                        Image(systemName: "folder")
                                            .foregroundStyle(.secondary)
                                        VStack(alignment: .leading, spacing: 2) {
                                            Text(url.lastPathComponent).lineLimit(1)
                                            Text(path).font(.caption).foregroundStyle(.secondary)
                                                .lineLimit(1).truncationMode(.middle)
                                        }
                                        Spacer()
                                        Image(systemName: "chevron.right")
                                            .font(.caption).foregroundStyle(.secondary)
                                    }
                                    .padding(8)
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                                .help(path)
                                Divider()
                            }
                        }
                    }
                    .frame(maxWidth: 440)
                    .frame(maxHeight: max(0, geometry.size.height / 2 - 76))
                    .padding(.horizontal, 24)
                    .padding(.top, 12)
                }
            }
        }
    }

    private var shortcutHelp: some View {
        ComparisonKeyEditor(binding: session.key, assign: { session.assign($0, key: $1) },
                            reset: session.resetShortcuts)
    }

    private var directorySidebar: some View {
        VStack(alignment: .leading, spacing: 0) {
            Picker("分组排序", selection: $session.groupSort) {
                Text(ComparisonSession.GroupSort.date.rawValue).tag(ComparisonSession.GroupSort.date)
                Text(ComparisonSession.GroupSort.name.rawValue).tag(ComparisonSession.GroupSort.name)
            }
            .padding(8)
            ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(spacing: 4) {
                    ForEach(session.sortedGroups) { group in
                        let active = session.group?.id == group.id
                        let selected = session.hasExplicitGroupSelection ? session.selectedGroupIDs.contains(group.id) : active
                        Button {
                            session.clickGroup(group, modifiers: NSApp.currentEvent?.modifierFlags ?? [])
                        } label: {
                            HStack(spacing: 8) {
                                if let first = session.baseline(for: group) ?? group.photos.first {
                                    ComparisonThumbnail(url: first).frame(width: 56, height: 42)
                                }
                                Text(session.groupName(group)).lineLimit(1)
                                Spacer(minLength: 0)
                                if session.isCompleted(group) {
                                    Image(systemName: "checkmark")
                                        .foregroundStyle(.secondary)
                                        .accessibilityLabel("已筛选")
                                }
                            }
                            .padding(6)
                            .background(selected ? Color.accentColor.opacity(0.20) : .clear,
                                        in: RoundedRectangle(cornerRadius: 6))
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityAddTraits(selected ? [.isSelected] : [])
                        .contextMenu {
                            ForEach(Array(groupMenuItems(for: group).enumerated()), id: \.offset) { _, item in
                                Button(item.title, action: item.action)
                            }
                        }
                        .anchorPreference(key: GroupRowBounds.self, value: .bounds) { [group.id: $0] }
                        .id(group.id)
                    }
                }
                .padding(.horizontal, 6)
            }
            .onAppear { if let id = menuGroupID ?? session.group?.id { proxy.scrollTo(id) } }
            .onChange(of: menuGroupID) { if let id = $0 { proxy.scrollTo(id) } }
            .onChange(of: session.group?.id) { if let id = $0 { proxy.scrollTo(id) } }
            }
        }
        .frame(width: 184)
        .background(.bar)
    }

    private func filmstrip(_ group: ComparisonGroup) -> some View {
        ScrollViewReader { proxy in
            ScrollView(.horizontal) {
                LazyHStack(spacing: 6) {
                    ForEach(group.photos.indices, id: \.self) { index in
                        let url = group.photos[index]
                        let isBase = index == session.base
                        let selected = session.selection.contains(url) || (!session.hasExplicitSelection && index == session.candidate)
                        let decision = session.decisions[url]
                        Button {
                            session.selectPhoto(index, modifiers: NSApp.currentEvent?.modifierFlags ?? [])
                        } label: {
                            VStack(spacing: 3) {
                                ComparisonThumbnail(url: url).frame(width: 72, height: 46)
                                    .overlay(alignment: .topLeading) {
                                        if let decision { ComparisonDecisionBadge(decision: decision, compact: true).padding(3) }
                                    }
                                HStack(spacing: 3) {
                                    Text(isBase ? "基准" : "\(index + 1)").monospacedDigit()
                                }
                                .font(.caption2)
                            }
                            .padding(4)
                            .background(selected ? Color.accentColor.opacity(0.24) : .clear,
                                        in: RoundedRectangle(cornerRadius: 6))
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .contextMenu { revealInFinder(session.selection.contains(url) ? session.operationURLs : [url]) }
                        .accessibilityLabel([url.lastPathComponent, isBase ? "基准" : nil, decision?.rawValue]
                            .compactMap { $0 }.joined(separator: "，"))
                        .accessibilityAddTraits(selected ? [.isSelected] : [])
                        .id(index)
                    }
                }
            }
            .frame(height: 78)
            .onAppear { if let candidate = session.candidate { proxy.scrollTo(candidate) } }
            .onChange(of: session.candidate) { if let candidate = $0 { proxy.scrollTo(candidate) } }
        }
        .id(group.id)
    }

    private func comparison(_ group: ComparisonGroup) -> some View {
        VStack(spacing: 10) {
            HStack(spacing: 10) {
                pane("基准", side: 0, url: session.baseURL)
                pane("候选", side: 1, url: session.candidateURL)
            }
            filmstrip(group)
            HStack {
                Button("←") { session.move(-1) }.accessibilityLabel("上一张候选")
                Button("→") { session.move(1) }.accessibilityLabel("下一张候选")
                Text(session.hasExplicitSelection ? "已选 \(session.selection.count) 张" : session.candidate.map { "\($0 + 1) / \(group.photos.count)" } ?? "无候选")
                    .monospacedDigit().foregroundStyle(.secondary)
                Spacer()
                Button("撤销") { session.undo() }.disabled(!session.canUndo).help(session.key(.undo).display)
                Button("设为基准  \(session.key(.pin).display)") { session.pin() }
                    .disabled(!session.canPin)
                    .help("将目标设为基准，原基准标为放弃")
                let targets = session.operationURLs
                let marked = !targets.isEmpty && targets.allSatisfy { session.decisions[$0] == .reject }
                Button("\(marked ? "取消放弃" : "放弃")  \(session.key(.reject(false)).display)") { session.toggleDecision(.reject) }
                    .disabled(targets.isEmpty)
                    .help("切换选区或当前候选的放弃标记")
            }
            HStack(spacing: 14) {
                Text("↑↓ / \(session.key(.group(-1)).display) \(session.key(.group(1)).display) 切组")
                Text("←→ / \(session.key(.candidate(-1)).display) \(session.key(.candidate(1)).display) 切候选")
                Text("\(session.key(.completeGroups).display) 标记分组")
                Text("\(session.key(.keep).display) 保留")
                Text("\(session.key(.clearSelection).display) 双图复位")
                Text("\(session.key(.reject(true)).display) 放弃基准")
                Text("\(panKeys(side: 1)) 平移")
                Spacer(minLength: 0)
            }
            .font(.caption)
            .foregroundStyle(.secondary)
        }
        .padding(12)
        .onChange(of: session.previewPair) { _ in session.viewport.cancelZoom() }
        .task(id: session.previewPair, priority: .utility) {
            do { try await Task.sleep(nanoseconds: 240_000_000) } catch { return }
            for url in session.nearbyPreviews() {
                guard !Task.isCancelled else { return }
                _ = await ComparisonDecoder.fitted.decode(url)
            }
        }
        .task(id: session.previewPair, priority: .utility) {
            let pair = session.previewPair
            do { try await Task.sleep(nanoseconds: 550_000_000) } catch { return }
            for url in pair {
                guard !Task.isCancelled else { return }
                _ = await ComparisonDecoder.original.decode(url)
            }
        }
        .onDisappear { session.viewport.cancelZoom() }
    }

    private func revealInFinder(_ urls: [URL]) -> some View {
        Button("在访达中显示") { NSWorkspace.shared.activateFileViewerSelecting(urls) }
            .disabled(urls.isEmpty)
    }

    private func pane(_ title: String, side: Int, url: URL?) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(title).font(.headline)
                if let url {
                    Text(url.lastPathComponent).lineLimit(1).truncationMode(.middle)
                        .foregroundStyle(.secondary)
                    Spacer(minLength: 4)
                }
            }
            if let url {
                HStack(spacing: 5) {
                    let rating = session.ratings[url]
                    ForEach(1...5, id: \.self) { stars in
                        Button { session.rateSelection(stars, baseline: false, clicked: url) } label: {
                            Image(systemName: stars <= (rating ?? 0) ? "star.fill" : "star")
                        }
                        .buttonStyle(.plain)
                        .help(session.key(.rating(stars, side == 0)).display)
                        .accessibilityLabel("设为 \(stars) 星")
                    }
                    if rating == -1 { Text("已拒绝").font(.caption) }
                    Spacer(minLength: 8)
                    previewKeyHints(side: side)
                }
                .foregroundStyle(Color.accentColor)
                .task(id: url) { await session.loadRating(url) }
                ComparisonPreview(url: url, side: side, showFocus: session.showFocus, decision: session.decisions[url], viewport: session.viewport) { target in
                    let pair = session.previewPair
                    session.viewport.zoomTogether(to: target, urls: pair, isCurrent: { session.previewPair == pair }) {
                        session.operationError = "无法加载原尺寸预览。"
                    }
                }
                    .contextMenu { revealInFinder(session.hasExplicitSelection ? session.operationURLs : [url]) }
                    .id(session.group?.id)
            } else {
                Text(side == 0 ? "按 \(session.key(.pin).display) 将候选设为基准" : "本组没有候选照片").foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(.quaternary)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func previewKeyHints(side: Int) -> some View {
        let baseline = side == 0
        let zoom = session.key(.zoom(1, baseline)).display
        let zoomOut = session.key(.zoom(-1, baseline)).display
        let reset = session.key(.zoom(0, baseline)).display
        return Text("缩放 \(zoom) / \(zoomOut) / \(reset)")
            .font(.caption)
            .foregroundStyle(.secondary)
            .multilineTextAlignment(.trailing)
            .help("放大 / 缩小 / 复位。")
    }

    private func panKeys(side: Int) -> String {
        [(0, 1), (0, -1), (1, 0), (-1, 0)]
            .map { session.key(.pan(side, $0.0, $0.1)).display }
            .joined(separator: " ")
    }

    private func pickDirectory() {
        dropRequest = nil
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        if panel.runModal() == .OK, let url = panel.url { importDirectory(url) }
    }

    private func receiveDirectory(_ providers: [NSItemProvider]) -> Bool {
        guard !session.deleting else { return false }
        dropRequest = nil
        guard providers.count == 1, let provider = providers.first,
              provider.canLoadObject(ofClass: URL.self) else {
            session.operationError = "请一次拖入一个照片文件夹。"
            return false
        }
        let request = UUID()
        dropRequest = request
        _ = provider.loadObject(ofClass: URL.self) { url, _ in
            DispatchQueue.main.async {
                guard dropRequest == request else { return }
                dropRequest = nil
                guard let url, url.isFileURL,
                      (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true else {
                    session.operationError = "请拖入包含 RAW 照片的文件夹。"
                    return
                }
                importDirectory(url)
            }
        }
        return true
    }

    private func importDirectory(_ url: URL) {
        session.leaveGroup(keepingPreview: true) { session.open(url) }
    }
}

private struct ComparisonDecisionBadge: View {
    let decision: ComparisonDecision
    let compact: Bool

    var body: some View {
        VStack(spacing: 4) {
            Image(systemName: decision == .keep ? "checkmark" : "trash")
                .font(.system(size: compact ? 11 : 22))
            if !compact { Text(decision == .keep ? decision.rawValue : "待移到废纸篓").font(.caption) }
        }
        .padding(compact ? 4 : 8)
        .foregroundStyle(.white)
        .background(.black.opacity(0.73), in: RoundedRectangle(cornerRadius: 6))
        .accessibilityLabel(decision.rawValue)
        .allowsHitTesting(false)
    }
}

private struct ComparisonThumbnail: View {
    let url: URL
    @State private var loaded: (URL, CGImage)?

    var body: some View {
        ZStack {
            Color(nsColor: NSColor(white: 0.12, alpha: 1))
            if let loaded, loaded.0 == url {
                Image(decorative: loaded.1, scale: 1).resizable().scaledToFit()
            } else {
                Image(systemName: "photo").foregroundStyle(.secondary)
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 4))
        .accessibilityHidden(true)
        .task(id: url) {
            let image = await ComparisonDecoder.thumbnail.decode(url)
            guard !Task.isCancelled else { return }
            loaded = image.map { (url, $0) }
        }
    }
}

private enum ComparisonEmbeddedPreview {
    private final class Entry {
        let data: Data
        let orientation: Int32

        init(data: Data, orientation: Int32) {
            self.data = data
            self.orientation = orientation
        }
    }

    private static let cache: NSCache<NSString, Entry> = {
        let cache = NSCache<NSString, Entry>()
        cache.totalCostLimit = 64 * 1024 * 1024
        return cache
    }()

    static func render(_ url: URL, stamp: String, maxSide: Int?) -> CGImage? {
        guard url.pathExtension.lowercased() == "cr3" else { return nil }
        let key = "\(url.path)\u{0}\(stamp)" as NSString
        func renderEntry(_ entry: Entry) -> CGImage? {
            guard let image = CIImage(data: entry.data, options: [.applyOrientationProperty: false]) else { return nil }
            return ComparisonRAWPreview.render(image.oriented(forExifOrientation: entry.orientation), maxSide: maxSide)
        }
        if let cached = cache.object(forKey: key), let image = renderEntry(cached) { return image }
        cache.removeObject(forKey: key)

        let diskFile = ComparisonFittedCache.file(for: url, stamp: stamp).deletingPathExtension()
            .appendingPathExtension("jpg")
        let source = CGImageSourceCreateWithURL(url as CFURL, nil)
        let properties = source.flatMap { CGImageSourceCopyPropertiesAtIndex($0, 0, nil) } as? [CFString: Any]
        let orientation = (properties?[kCGImagePropertyOrientation] as? NSNumber)?.int32Value ?? 1

        func pixelCount(_ data: Data) -> Int? {
            guard let source = CGImageSourceCreateWithData(data as CFData, nil),
                  CGImageSourceGetType(source) as String? == UTType.jpeg.identifier,
                  CGImageSourceGetStatusAtIndex(source, 0) == .statusComplete,
                  let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
                  let width = props[kCGImagePropertyPixelWidth] as? Int,
                  let height = props[kCGImagePropertyPixelHeight] as? Int,
                  (1...30_000).contains(width), (1...30_000).contains(height) else { return nil }
            return width * height
        }

        if let diskData = try? Data(contentsOf: diskFile), pixelCount(diskData) != nil {
            let entry = Entry(data: diskData, orientation: orientation)
            if let image = renderEntry(entry) {
                cache.setObject(entry, forKey: key, cost: diskData.count)
                return image
            }
        }
        guard !Task.isCancelled else { return nil }
        let previews = AFReader.embeddedJPEGPreviews(url).compactMap { data in
            pixelCount(data).map { (data, $0) }
        }.sorted { $0.1 > $1.1 }
        for (data, _) in previews {
            let entry = Entry(data: data, orientation: orientation)
            guard let image = renderEntry(entry) else { continue }
            if !Task.isCancelled {
                try? FileManager.default.createDirectory(at: diskFile.deletingLastPathComponent(),
                                                         withIntermediateDirectories: true)
                try? data.write(to: diskFile, options: .atomic)
                cache.setObject(entry, forKey: key, cost: data.count)
            }
            return image
        }
        return nil
    }
}

private enum ComparisonRAWPreview {
    private static let context = CIContext(options: [.cacheIntermediates: false])
    private static let colorSpace = CGColorSpace(name: CGColorSpace.sRGB)!

    static func render(_ url: URL, maxSide: Int?) -> CGImage? {
        if let raw = CIRAWFilter(imageURL: url), let image = raw.outputImage,
           let rendered = render(image, maxSide: maxSide) {
            return rendered
        }
        // Keep the same fallback source at both display sizes.
        guard let decoded = ComparisonImageIO.loadFullPreview(url, decodeImmediately: true) else { return nil }
        return render(CIImage(cgImage: decoded), maxSide: maxSide)
    }

    static func render(_ image: CIImage, maxSide: Int?) -> CGImage? {
        let extent = image.extent
        guard !extent.isInfinite, !extent.isEmpty else { return nil }
        let scale = maxSide.map { min(1, CGFloat($0) / max(extent.width, extent.height)) } ?? 1
        let scaled = image.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        return context.createCGImage(scaled, from: scaled.extent.integral, format: .RGBA8, colorSpace: colorSpace)
    }
}

private enum ComparisonImageIO {
    static func loadFullPreview(_ url: URL, decodeImmediately: Bool = false) -> CGImage? {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any]
        let pw = (props?[kCGImagePropertyPixelWidth] as? Int) ?? 0
        let ph = (props?[kCGImagePropertyPixelHeight] as? Int) ?? 0
        let maxSide = max(pw, ph, 1200)
        var opts: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceThumbnailMaxPixelSize: maxSide,
            kCGImageSourceCreateThumbnailWithTransform: true
        ]
        if decodeImmediately { opts[kCGImageSourceShouldCacheImmediately] = true }
        return CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary)
    }

    static func thumbnail(_ source: CGImageSource, maxSide: Int) -> CGImage? {
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceThumbnailMaxPixelSize: maxSide,
            kCGImageSourceCreateThumbnailWithTransform: true
        ]
        return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
    }
}

private enum ComparisonFittedCache {
    // The version isolates this color pipeline from older previews.
    private static var root: URL {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Kingfisher-PhotoSelector/ComparisonEmbedded-v2", isDirectory: true)
    }

    static func folderHash(_ folder: URL) -> String {
        var h: UInt64 = 1469598103934665603
        for b in folder.standardizedFileURL.path.utf8 { h = (h ^ UInt64(b)) &* 1099511628211 }
        return String(h, radix: 36)
    }

    static func file(for url: URL, stamp: String) -> URL {
        let folder = root.appendingPathComponent(ComparisonFittedCache.folderHash(url.deletingLastPathComponent()),
                                                 isDirectory: true)
        return folder.appendingPathComponent("\(url.lastPathComponent)-\(stamp.replacingOccurrences(of: "\u{0}", with: "-")).png")
    }

    static func load(_ file: URL) -> CGImage? {
        guard let source = CGImageSourceCreateWithURL(file as CFURL, nil) else { return nil }
        return CGImageSourceCreateImageAtIndex(source, 0,
            [kCGImageSourceShouldCacheImmediately: true] as CFDictionary)
    }

    static func store(_ image: CGImage, at file: URL) {
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil)
        else { return }
        CGImageDestinationAddImage(destination, image, nil)
        guard CGImageDestinationFinalize(destination) else { return }
        try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? (data as Data).write(to: file, options: .atomic)
    }
}

private actor ComparisonDecoder {
    static let thumbnail = ComparisonDecoder(limit: 24 * 1024 * 1024, maxSide: 176)
    static let fitted = ComparisonDecoder(limit: 96 * 1024 * 1024, maxSide: 1600)
    static let original = ComparisonDecoder(limit: 256 * 1024 * 1024, maxSide: nil)

    private final class Entry {
        let stamp: String
        let image: CGImage

        init(stamp: String, image: CGImage) {
            self.stamp = stamp
            self.image = image
        }
    }

    // NSCache protects concurrent reads and writes. Entries are immutable.
    private final class Memory: @unchecked Sendable {
        let entries = NSCache<NSURL, Entry>()
    }

    private nonisolated let memory = Memory()
    private let maxSide: Int?

    init(limit: Int, maxSide: Int?) {
        memory.entries.totalCostLimit = limit
        self.maxSide = maxSide
    }

    nonisolated func cached(_ url: URL) -> CGImage? {
        memory.entries.object(forKey: url as NSURL)?.image
    }

    private nonisolated func stamp(for url: URL) -> String? {
        guard let values = try? url.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey]),
              let modified = values.contentModificationDate, let size = values.fileSize else { return nil }
        return "\(modified.timeIntervalSinceReferenceDate)\u{0}\(size)"
    }

    nonisolated func decodeInteractive(_ url: URL) async -> CGImage? {
        let worker = Task.detached(priority: .userInitiated) { () -> CGImage? in
            guard !Task.isCancelled, let stamp = self.stamp(for: url) else { return nil }
            let key = url as NSURL
            if let entry = self.memory.entries.object(forKey: key), entry.stamp == stamp { return entry.image }
            let file = ComparisonFittedCache.file(for: url, stamp: stamp)
            guard let image = ComparisonFittedCache.load(file), !Task.isCancelled else { return nil }
            self.memory.entries.setObject(Entry(stamp: stamp, image: image), forKey: key,
                                          cost: image.bytesPerRow * image.height)
            return image
        }
        let image = await withTaskCancellationHandler {
            await worker.value
        } onCancel: {
            worker.cancel()
        }
        guard !Task.isCancelled else { return nil }
        if let image { return image }
        return await decode(url)
    }

    func prepare(_ url: URL) {
        guard !Task.isCancelled else { return }
        if let stamp = stamp(for: url),
           FileManager.default.fileExists(atPath: ComparisonFittedCache.file(for: url, stamp: stamp).path) {
            return
        }
        _ = decode(url)
    }

    func decode(_ url: URL) -> CGImage? {
        guard !Task.isCancelled else { return nil }
        let key = url as NSURL
        let fileStamp = stamp(for: url)
        let stamp = fileStamp ?? "unknown"
        if let entry = memory.entries.object(forKey: key) {
            if entry.stamp == stamp { return entry.image }
            memory.entries.removeObject(forKey: key)
        }
        let diskFile = maxSide == 1600 ? fileStamp.map { ComparisonFittedCache.file(for: url, stamp: $0) } : nil
        let image: CGImage?
        if let diskFile, let cached = ComparisonFittedCache.load(diskFile) {
            image = cached
        } else if let maxSide, maxSide == 176, let source = CGImageSourceCreateWithURL(url as CFURL, nil) {
            let options: [CFString: Any] = [
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceShouldCacheImmediately: true,
                kCGImageSourceThumbnailMaxPixelSize: maxSide
            ]
            image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
                ?? ComparisonImageIO.thumbnail(source, maxSide: maxSide)
        } else {
            let embedded = ComparisonEmbeddedPreview.render(url, stamp: stamp, maxSide: maxSide)
            image = embedded ?? ComparisonRAWPreview.render(url, maxSide: maxSide)
            if let diskFile, let image, !Task.isCancelled {
                ComparisonFittedCache.store(image, at: diskFile)
            }
        }
        if let image, !Task.isCancelled {
            memory.entries.setObject(Entry(stamp: stamp, image: image), forKey: key, cost: image.bytesPerRow * image.height)
        }
        return image
    }
}

private struct ComparisonInspection {
    let points: [FocusPoint]
}

private actor ComparisonInspector {
    static let shared = ComparisonInspector()
    private var cache: [URL: ComparisonInspection] = [:]

    func inspect(_ url: URL) -> ComparisonInspection? {
        guard !Task.isCancelled else { return nil }
        if let cached = cache[url] { return cached }
        let source = CGImageSourceCreateWithURL(url as CFURL, nil)
        let properties = source.flatMap { CGImageSourceCopyPropertiesAtIndex($0, 0, nil) } as? [String: Any]
        let orientation = properties?[kCGImagePropertyOrientation as String] as? Int ?? 1
        let points = (AFReader.read(url)?.points ?? []).map { displayPoint($0, orientation: orientation) }
        let result = ComparisonInspection(points: points)
        if cache.count >= 256 { cache.removeAll(keepingCapacity: true) }
        if !Task.isCancelled { cache[url] = result }
        return result
    }

    private func displayPoint(_ point: FocusPoint, orientation: Int) -> FocusPoint {
        let x = point.cx, y = point.cy
        let center: (Double, Double)
        switch orientation {
        case 2: center = (1 - x, y)
        case 3: center = (1 - x, 1 - y)
        case 4: center = (x, 1 - y)
        case 5: center = (y, x)
        case 6: center = (1 - y, x)
        case 7: center = (1 - y, 1 - x)
        case 8: center = (y, 1 - x)
        default: return point
        }
        let swapped = (5...8).contains(orientation)
        return FocusPoint(cx: center.0, cy: center.1,
                          w: swapped ? point.h : point.w, h: swapped ? point.w : point.h)
    }
}

private struct ComparisonPreview: View {
    let url: URL
    let side: Int
    let showFocus: Bool
    let decision: ComparisonDecision?
    @ObservedObject var viewport: ComparisonViewport
    let zoomTogether: (ComparisonViewport.Position) -> Void
    @State private var fitted: (URL, CGImage)?
    @State private var failedPreviewURL: URL?
    @State private var original: (URL, CGImage)?
    @State private var loadingIndicatorURL: URL?
    @State private var inspection: (URL, ComparisonInspection)?
    @GestureState private var isDragging = false
    @State private var previousTranslation: CGSize?
    @State private var dragMode: NSEvent.ModifierFlags?
    @State private var box: CGRect?

    private var position: ComparisonViewport.Position { viewport.positions[side] }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            GeometryReader { geometry in
                let fit = fitted?.0 == url ? fitted?.1 : ComparisonDecoder.fitted.cached(url)
                let full = position.zoom > 1
                    ? (viewport.zoomImages[url] ?? (original?.0 == url ? original?.1 : ComparisonDecoder.original.cached(url))) : nil
                let image = full ?? fit
                ZStack {
                    Color(nsColor: NSColor(white: 0.09, alpha: 1))
                    if let image {
                        preview(image, in: geometry.size)
                    } else if failedPreviewURL == url {
                        Text("无法解码").foregroundStyle(.white.opacity(0.8))
                    } else if let previous = fitted?.1 {
                        let rect = imageRect(previous, in: geometry.size, position: position)
                        Image(decorative: previous, scale: 1).resizable()
                            .frame(width: rect.width, height: rect.height)
                            .position(x: rect.midX, y: rect.midY)
                            .accessibilityHidden(true)
                        if loadingIndicatorURL == url {
                            Text("正在切换…")
                                .font(.caption).padding(6)
                                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 5))
                        }
                    } else if loadingIndicatorURL == url {
                        ProgressView().tint(.white)
                    }
                }
                .overlay(alignment: .topLeading) {
                    if image != nil, let decision { ComparisonDecisionBadge(decision: decision, compact: false).padding(10) }
                }
                .overlay(alignment: .topTrailing) {
                    if viewport.preparingZoom {
                        ProgressView().controlSize(.small).padding(10)
                            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 6))
                            .padding(8)
                            .accessibilityLabel("正在准备原尺寸预览")
                            .allowsHitTesting(false)
                    }
                }
                .clipped()
            }
            .clipShape(RoundedRectangle(cornerRadius: 6))
        }
        .onChange(of: isDragging) { dragging in
            if !dragging { resetDrag() }
        }
        .onChange(of: url) { _ in resetDrag(); loadingIndicatorURL = nil }
        .task(id: url) {
            do { try await Task.sleep(nanoseconds: 180_000_000) } catch { return }
            loadingIndicatorURL = url
        }
        .task(id: url, priority: .userInitiated) {
            let image = await ComparisonDecoder.fitted.decodeInteractive(url)
            guard !Task.isCancelled else { return }
            if let image {
                fitted = (url, image)
                failedPreviewURL = nil
            } else {
                failedPreviewURL = url
            }
        }
        .task(id: position.zoom > 1 ? url : nil) {
            guard position.zoom > 1, original?.0 != url, viewport.zoomImages[url] == nil else { return }
            let image = await ComparisonDecoder.original.decode(url)
            guard !Task.isCancelled, let image else { return }
            original = (url, image)
        }
        .task(id: url, priority: .utility) {
            do { try await Task.sleep(nanoseconds: 220_000_000) } catch { return }
            let result = await ComparisonInspector.shared.inspect(url)
            guard !Task.isCancelled, let result else { return }
            inspection = (url, result)
        }
    }

    private func preview(_ image: CGImage, in bounds: CGSize) -> some View {
        let rect = imageRect(image, in: bounds, position: position)
        return ZStack {
            Image(decorative: image, scale: 1).resizable()
                .allowsHitTesting(false)
                .frame(width: rect.width, height: rect.height)
                .position(x: rect.midX, y: rect.midY)
            if showFocus, let inspection, inspection.0 == url {
                ForEach(Array(inspection.1.points.enumerated()), id: \.offset) { _, point in
                    Rectangle().stroke(.red, lineWidth: 1.5)
                        .frame(width: max(8, point.w * rect.width), height: max(8, point.h * rect.height))
                        .position(x: rect.minX + point.cx * rect.width, y: rect.minY + point.cy * rect.height)
                }
            }
            if let box {
                Rectangle().stroke(.white, style: StrokeStyle(lineWidth: 1, dash: [4]))
                    .frame(width: box.width, height: box.height)
                    .position(x: box.midX, y: box.midY)
            }
            ScrollWheelBridge { delta, point in
                guard rect.contains(point), delta != 0 else { return }
                viewport.cancelZoom()
                let factor: CGFloat = delta > 0 ? 1.18 : 1 / 1.18
                let zoom = min(8, max(1, position.zoom * factor))
                let fraction = unit(point, in: rect)
                let fit = imageRect(image, in: bounds, position: .init())
                let center = CGPoint(x: fraction.x + (bounds.width / 2 - point.x) / (fit.width * zoom),
                                     y: fraction.y + (bounds.height / 2 - point.y) / (fit.height * zoom))
                viewport.positions[side] = zoom == 1 ? .init() : .init(zoom: zoom, center: center)
            }
            Color.clear.frame(width: bounds.width, height: bounds.height)
                .contentShape(Rectangle())
                .onTapGesture(count: position.zoom > 1 ? 1 : 2, coordinateSpace: .local) { point in
                    if position.zoom > 1 {
                        viewport.reset()
                    } else if rect.contains(point), rect.width > 0, rect.height > 0 {
                        let target = ComparisonViewport.Position(zoom: 3, center: unit(point, in: rect))
                        zoomTogether(target)
                    }
                }
                .simultaneousGesture(panGesture(for: image, in: bounds))
        }
        .frame(width: bounds.width, height: bounds.height)
        .contentShape(Rectangle())
        .clipped()
        .task(id: CGRect(x: bounds.width, y: bounds.height, width: CGFloat(image.width), height: CGFloat(image.height))) {
            guard bounds.width > 0, bounds.height > 0 else { return }
            let fitted = imageRect(image, in: bounds, position: .init())
            viewport.fittedCoverage[side] = CGSize(width: fitted.width / bounds.width,
                                                    height: fitted.height / bounds.height)
        }
    }

    private func resetDrag() {
        previousTranslation = nil
        dragMode = nil
        box = nil
    }

    private func unit(_ point: CGPoint, in rect: CGRect) -> CGPoint {
        CGPoint(x: (point.x - rect.minX) / rect.width, y: (point.y - rect.minY) / rect.height)
    }

    private func panGesture(for image: CGImage, in bounds: CGSize) -> some Gesture {
        DragGesture(minimumDistance: 4)
            .updating($isDragging) { _, active, _ in active = true }
            .onChanged { drag in
                let rect = imageRect(image, in: bounds, position: position)
                guard rect.width > 0, rect.height > 0 else { return }
                if dragMode == nil {
                    guard rect.contains(drag.startLocation) else { return }
                    dragMode = NSApp.currentEvent?.modifierFlags.intersection([.command, .option]) ?? []
                }
                if dragMode?.contains(.command) == true {
                    let a = drag.startLocation, b = drag.location
                    box = CGRect(x: min(a.x, b.x), y: min(a.y, b.y),
                                 width: abs(a.x - b.x), height: abs(a.y - b.y))
                        .intersection(rect).intersection(CGRect(origin: .zero, size: bounds))
                    return
                }
                guard position.zoom > 1 else { return }
                let previous = previousTranslation ?? .zero
                previousTranslation = drag.translation
                let current = unit(CGPoint(x: bounds.width / 2, y: bounds.height / 2), in: rect)
                let dx = rect.width > bounds.width ? (drag.translation.width - previous.width) / rect.width : 0
                let dy = rect.height > bounds.height ? (drag.translation.height - previous.height) / rect.height : 0
                let marginX = min(0.5, bounds.width / (2 * rect.width))
                let marginY = min(0.5, bounds.height / (2 * rect.height))
                let center = CGPoint(x: min(1 - marginX, max(marginX, current.x - dx)),
                                     y: min(1 - marginY, max(marginY, current.y - dy)))
                var positions = viewport.positions
                positions[side].center = center
                if dragMode?.contains(.option) == true {
                    if positions[1 - side].zoom == 1 {
                        positions[1 - side] = positions[side]
                    } else {
                        let other = positions[1 - side].center
                        positions[1 - side].center = CGPoint(
                            x: min(1, max(0, other.x + center.x - current.x)),
                            y: min(1, max(0, other.y + center.y - current.y))
                        )
                    }
                }
                viewport.positions = positions
            }
            .onEnded { _ in
                defer { resetDrag() }
                guard let box, !box.isNull, box.width >= 8, box.height >= 8 else { return }
                viewport.cancelZoom()
                let rect = imageRect(image, in: bounds, position: position)
                let scale = min(bounds.width / box.width, bounds.height / box.height)
                let zoom = min(8, max(1, position.zoom * scale))
                viewport.positions[side] = .init(zoom: zoom,
                    center: unit(CGPoint(x: box.midX, y: box.midY), in: rect))
            }
    }

    private func imageRect(_ image: CGImage, in viewport: CGSize, position: ComparisonViewport.Position) -> CGRect {
        let width = CGFloat(image.width), height = CGFloat(image.height)
        let scale = min(viewport.width / width, viewport.height / height) * position.zoom
        let size = CGSize(width: width * scale, height: height * scale)
        func origin(_ space: CGFloat, _ extent: CGFloat, _ fraction: CGFloat) -> CGFloat {
            guard extent > space else { return (space - extent) / 2 }
            return min(0, max(space - extent, space / 2 - fraction * extent))
        }
        return CGRect(x: origin(viewport.width, size.width, position.center.x),
                      y: origin(viewport.height, size.height, position.center.y),
                      width: size.width, height: size.height)
    }
}

private struct ComparisonWindowAnchor: NSViewRepresentable {
    let view: NSView

    func makeNSView(context: Context) -> NSView { view }
    func updateNSView(_ nsView: NSView, context: Context) {}
}

private enum ComparisonTrash {
    struct Identity: Equatable {
        let device: UInt64
        let inode: UInt64
        let birth: Date
        let modified: Date
        let size: UInt64
    }

    struct Target {
        let url: URL
        let identity: Identity?
    }

    struct Companion {
        let raw: URL
        let identity: Identity
    }

    static func identity(at url: URL) -> Identity? {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
              attrs[.type] as? FileAttributeType == .typeRegular,
              let device = attrs[.systemNumber] as? NSNumber,
              let inode = attrs[.systemFileNumber] as? NSNumber,
              let birth = attrs[.creationDate] as? Date,
              let modified = attrs[.modificationDate] as? Date,
              let size = attrs[.size] as? NSNumber else { return nil }
        return Identity(device: device.uint64Value, inode: inode.uint64Value, birth: birth,
                        modified: modified, size: size.uint64Value)
    }

    struct Move {
        let original: URL
        let trash: URL
    }
    struct Result {
        var moves: [Move] = []
        var removed: Set<URL> = []
        var errors: [String] = []
        var failedJPEGs: [URL: Companion] = [:]
    }

    static func move(_ targets: [Target], retries: [URL: Companion]) -> Result {
        var result = Result()
        let fm = FileManager.default
        func trash(_ url: URL) throws {
            var target: NSURL?
            try fm.trashItem(at: url, resultingItemURL: &target)
            if let target { result.moves.append(Move(original: url, trash: target as URL)) }
        }
        var companions = retries
        for (folder, raws) in Dictionary(grouping: targets, by: { $0.url.deletingLastPathComponent() }) {
            do {
                let siblings = try fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.isRegularFileKey])
                let byStem = Dictionary(grouping: siblings.filter(MetadataWriter.isJPEG)) {
                    $0.deletingPathExtension().lastPathComponent
                }
                for target in raws {
                    let raw = target.url
                    let matches = (byStem[raw.deletingPathExtension().lastPathComponent] ?? []).compactMap {
                        jpeg in identity(at: jpeg).map { (jpeg, Companion(raw: raw, identity: $0)) }
                    }
                    guard let expected = target.identity, identity(at: raw) == expected else {
                        result.errors.append("\(raw.lastPathComponent)：文件已变更或无法核对，已跳过。")
                        continue
                    }
                    do {
                        try trash(raw)
                        result.removed.insert(raw)
                        for (jpeg, companion) in matches where companions[jpeg] == nil {
                            companions[jpeg] = companion
                        }
                    } catch { result.errors.append("\(raw.lastPathComponent)：\(error.localizedDescription)") }
                }
            } catch { result.errors.append("\(folder.path)：\(error.localizedDescription)") }
        }
        for (jpeg, companion) in companions {
            guard identity(at: jpeg) == companion.identity else {
                result.errors.append("\(jpeg.lastPathComponent)：文件已变更或无法核对，已跳过。")
                continue
            }
            do {
                try trash(jpeg)
            } catch let error as CocoaError where error.code == .fileNoSuchFile || error.code == .fileReadNoSuchFile {
                continue
            } catch {
                result.failedJPEGs[jpeg] = companion
                result.errors.append("\(jpeg.lastPathComponent)：\(error.localizedDescription)")
            }
        }
        return result
    }

    static func restore(_ moves: [Move]) -> Result {
        var result = Result()
        for move in moves {
            do {
                try FileManager.default.moveItem(at: move.trash, to: move.original)
                result.removed.insert(move.original)
            } catch {
                result.errors.append("\(move.original.lastPathComponent)：\(error.localizedDescription)")
            }
        }
        return result
    }

}

@MainActor
final class ComparisonQuitDelegate: NSObject, NSApplicationDelegate {
    fileprivate static let sessions = NSHashTable<ComparisonSession>.weakObjects()
    fileprivate static var pending: [ObjectIdentifier: ComparisonSession] = [:]
    fileprivate static var skipAutomaticPrompt = false

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        let live = Self.sessions.allObjects
        let liveIDs = Set(live.map(ObjectIdentifier.init))
        let sessions = live + Self.pending.filter { !liveIDs.contains($0.key) }.map(\.value)
        guard !sessions.contains(where: { $0.deleting || $0.ratingWrites > 0 }) else { return .terminateCancel }
        sessions.forEach { $0.flushDirectoryState() }
        let jobs = sessions.compactMap { session -> (ComparisonSession, [URL])? in
            let urls = session.decisions.compactMap { $0.value == .reject ? $0.key : nil } + Array(session.pendingJPEGs.keys)
            return urls.isEmpty ? nil : (session, urls)
        }
        guard !jobs.isEmpty else { return .terminateNow }
        for (session, urls) in jobs {
            guard session.confirmDeletion(urls, automatic: true) else { return .terminateCancel }
        }
        Task {
            for (session, urls) in jobs {
                let success = await withCheckedContinuation { continuation in
                    session.delete(urls, automatic: true, confirmed: true) { continuation.resume(returning: $0) }
                }
                if !success {
                    if let error = session.operationError {
                        let alert = NSAlert()
                        alert.messageText = "部分照片未能移到废纸篓"
                        alert.informativeText = error
                        alert.runModal()
                        session.operationError = nil
                    }
                    sender.reply(toApplicationShouldTerminate: false)
                    return
                }
            }
            sessions.forEach { $0.flushDirectoryState() }
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }
}

private struct KingfisherMark: Shape {
    func path(in rect: CGRect) -> Path {
        // 取应用图标里向右下俯冲的剪影，省略水面、网格和对焦框。
        let points: [(CGFloat, CGFloat)] = [
            (0.16, 0.27), (0.32, 0.31), (0.23, 0.08), (0.36, 0.19),
            (0.35, 0.02), (0.49, 0.27), (0.58, 0.31), (0.67, 0.12),
            (0.88, 0.06), (0.77, 0.39), (0.68, 0.48), (0.71, 0.55),
            (0.76, 0.71), (0.73, 0.77), (0.79, 0.97), (0.65, 0.75),
            (0.55, 0.66), (0.40, 0.57), (0.07, 0.37), (0.32, 0.39),
            (0.16, 0.27)
        ]
        func point(_ x: CGFloat, _ y: CGFloat) -> CGPoint {
            CGPoint(x: rect.minX + rect.width * x, y: rect.minY + rect.height * y)
        }
        var path = Path()
        path.addLines(points.map { point($0.0, $0.1) })
        path.move(to: point(0.34, 0.39))
        path.addQuadCurve(to: point(0.54, 0.57), control: point(0.49, 0.38))
        let eye = point(0.65, 0.65)
        path.addEllipse(in: CGRect(x: eye.x, y: eye.y, width: 1.5, height: 1.5))
        return path
    }
}

struct ScrollWheelBridge: NSViewRepresentable {
    /// 回调传滚动量与鼠标位置（容器左上原点坐标，和 DragGesture 的 location 一致）。
    var onScroll: (CGFloat, CGPoint) -> Void

    func makeCoordinator() -> Coordinator { Coordinator() }
    func makeNSView(context: Context) -> NSView {
        let v = ScrollWheelNSView()
        v.coordinator = context.coordinator
        return v
    }
    func updateNSView(_ nsView: NSView, context: Context) {
        guard let v = nsView as? ScrollWheelNSView else { return }
        v.coordinator?.onScroll = onScroll
    }
    final class Coordinator { var onScroll: ((CGFloat, CGPoint) -> Void)? }

    final class ScrollWheelNSView: NSView {
        weak var coordinator: Coordinator?
        private var monitor: Any?
        override func viewDidMoveToWindow() { super.viewDidMoveToWindow(); install() }
        override func viewWillMove(toWindow newWindow: NSWindow?) {
            if newWindow == nil { remove() }
            super.viewWillMove(toWindow: newWindow)
        }
        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        private func install() {
            guard monitor == nil, window != nil else { return }
            monitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { [weak self] e in
                guard let self, let win = self.window, e.window === win else { return e }
                // 用桥接视图自身的 bounds 判断：它铺满预览区，范围严格等于 GeometryReader，
                // 不会误吞分隔条/信息区的事件；坐标转成左上原点后与 fitW/fitH 同一基准。
                let p = self.convert(e.locationInWindow, from: nil)
                guard self.bounds.width > 0, self.bounds.contains(p) else { return e }
                let topLeft = CGPoint(x: p.x, y: self.bounds.height - p.y)
                self.coordinator?.onScroll?(e.scrollingDeltaY, topLeft)
                return nil
            }
        }
        private func remove() {
            if let monitor { NSEvent.removeMonitor(monitor) }
            monitor = nil
        }
        deinit { remove() }
    }
}
