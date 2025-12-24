import CoreGraphics
import Foundation
import Photos
import UIKit

// Platform-agnostic wrapper for photos picker items
public struct PlatformPhotosPickerItem {
    public let filename: String?
    public let loadTempFileURL: () async throws -> URL?

    public init(filename: String? = nil, loadTempFileURL: @escaping () async throws -> URL?) {
        self.filename = filename
        self.loadTempFileURL = loadTempFileURL
    }
}

// Single façade for UI/Player/Camera
public protocol StorageProcessingManager {
    // ---- Query / Access ----
    func listItems() -> AsyncStream<[MediaItem]>
    func mediaURL(for id: UUID) async throws -> URL
    func thumbnail(for id: UUID, size: CGSize) async throws -> UIImage
    func json(for id: UUID) async throws -> MediaJson
    func listAnalyses(for id: UUID) async throws -> [Analysis]
    func availableDiskBytes() async throws -> Int64

    // ---- Import / Create ----
    func importFromPhotos(_ items: [PlatformPhotosPickerItem]) async throws -> [UUID]
    func importFromFiles(urls: [URL]) async throws -> [UUID]
    func ingestCaptured(tempURL: URL, meta: CaptureMeta) async throws -> UUID
    func ensureJsonExists(for id: UUID) async throws -> URL
    func reserveRecordingURL() async throws -> (URL)
    func finalizeRecording(url: URL, mode: RecordMode) async throws -> UUID

    // ---- Maintenance ----
    func delete(id: UUID) async throws
    func rename(id: UUID, title: String) async throws
    func purgeCachesIfNeeded() async

    // ---- Export ----
    func exportToPhotos(id: UUID) async throws

    // ---- Recent Videos ----
    func getRecentVideoIds() async throws -> [UUID]
    func addToRecentVideos(id: UUID) async throws

    // ---- JSON: tags (records) ----
    func getTagRecords(for id: UUID) async throws -> [TagRecord]
    @discardableResult func syncTagRecords(for id: UUID, _ records: [TagRecord]) async throws -> [TagRecord]

    // ---- JSON: tags (legacy names for compatibility) ----
    func getTags(for id: UUID) async throws -> [String]
    func syncTags(for id: UUID, _ tags: [String]) async throws -> [String]

    // ---- JSON: analysis (system-written; versioned) ----
    func saveAnalysis(id: UUID, kind: String, data: Data, suggestedFilename: String) async throws -> Analysis
    func removeAnalysis(id: UUID, kind: String, version: Int?) async throws

    // ---- Validation / Migration ----
    func migrateJsonIfNeeded(for id: UUID) async throws

    // ---- Import Events ----
    func observeImportEvents() -> AsyncStream<ImportEvent>

    // ---- Projects ----
    func readAllProjects() async throws -> [ProjectEntry]
    func writeAllProjects(_ projects: [ProjectEntry]) async throws
    func createProject(name: String) async throws -> ProjectEntry
    func renameProject(projectID: Int, newName: String) async throws
    func addVideo(_ id: UUID, to projectID: Int) async throws
    func removeVideo(_ id: UUID, from projectID: Int) async throws
    func deleteProject(_ projectID: Int) async throws
}

public final class DefaultStorageProcessingManager: StorageProcessingManager {
    private let storageController: StorageControllerService

    // Stream hub for gallery updates
    private var streams: [UUID: AsyncStream<[MediaItem]>.Continuation] = [:]
    private let streamsQueue = DispatchQueue(label: "spm.streams.queue")
    private var lastEmittedItems: [MediaItem] = []
    private var coalesceWorkItem: DispatchWorkItem?
    private let coalesceInterval: TimeInterval = 0.15

    // Cached display scale to avoid querying UIScreen off-main
    private var displayScale: CGFloat

    // Import events hub
    private var importEventContinuations: [UUID: AsyncStream<ImportEvent>.Continuation] = [:]
    private let importEventsQueue = DispatchQueue(label: "spm.import.events.queue")

    public init(storageController: StorageControllerService) {
        self.storageController = storageController
        self.displayScale = UIScreen.main.scale
    }

    // Timestamp formatter for naming: yyyyMMddHHmmss
    private static let tsFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone.current
        f.dateFormat = "yyyyMMddHHmmss"
        return f
    }()

    private static func formattedTimestamp(_ date: Date) -> String {
        tsFormatter.string(from: date)
    }

    public func observeImportEvents() -> AsyncStream<ImportEvent> {
        let token = UUID()
        return AsyncStream<ImportEvent> { continuation in
            importEventsQueue.sync { importEventContinuations[token] = continuation }
            continuation.onTermination = { [weak self] _ in
                self?.importEventsQueue.sync { self?.importEventContinuations.removeValue(forKey: token) }
            }
        }
    }

    private func emitImportEvent(_ event: ImportEvent) {
        importEventsQueue.sync {
            for (_, c) in importEventContinuations {
                c.yield(event)
            }
        }
    }

    // MARK: - Streaming Items

    public func listItems() -> AsyncStream<[MediaItem]> {
        let token = UUID()
        return AsyncStream<[MediaItem]> { continuation in
            streamsQueue.sync {
                streams[token] = continuation
            }

            // Emit immediately on subscribe
            Task {
                do {
                    let items = try await storageController.fetchAll()
                    self.emitIfChanged(items)
                    continuation.yield(items)
                } catch {
                    continuation.yield([])
                }
            }

            // Cleanup on termination
            continuation.onTermination = { [weak self] _ in
                self?.streamsQueue.sync {
                    self?.streams.removeValue(forKey: token)
                }
            }
        }
    }

    // Call this after successful index mutations to refresh subscribers
    private func notifyIndexDidChange() {
        coalesceWorkItem?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            Task {
                let items: [MediaItem]
                do {
                    items = try await self.storageController.fetchAll()
                } catch {
                    self.streamsQueue.sync { for (_, c) in self.streams {
                        c.yield([])
                    } }
                    return
                }
                self.emitIfChanged(items)
                self.streamsQueue.sync { for (_, c) in self.streams {
                    c.yield(items)
                } }
            }
        }
        coalesceWorkItem = work
        streamsQueue.asyncAfter(deadline: .now() + coalesceInterval, execute: work)
    }

    private func emitIfChanged(_ items: [MediaItem]) {
        if items == lastEmittedItems { return }
        lastEmittedItems = items
    }

    // MARK: - Resolve Media URL

    public func mediaURL(for id: UUID) async throws -> URL {
        try await storageController.resolvePlayableURL(for: id)
    }

    // MARK: - Thumbnail

    public func thumbnail(for id: UUID, size: CGSize) async throws -> UIImage {
        // Locate poster at <id>/poster.jpg using jsonURL(for:) as an anchor
        let jsonURL = try await storageController.jsonURL(for: id)
        let containerURL = jsonURL.deletingLastPathComponent()
        let posterURL = containerURL.appendingPathComponent("poster.jpg")
        guard FileManager.default.fileExists(atPath: posterURL.path) else {
            throw NSError(
                domain: "DefaultStorageProcessingManager",
                code: 10,
                userInfo: [NSLocalizedDescriptionKey: "Poster not found for id \(id.uuidString)"]
            )
        }
        let data = try Data(contentsOf: posterURL)
        guard let image = UIImage(data: data) else {
            throw NSError(
                domain: "DefaultStorageProcessingManager",
                code: 11,
                userInfo: [NSLocalizedDescriptionKey: "Failed to load poster image data"]
            )
        }
        if image.size == size || size == .zero { return image }
        let format = UIGraphicsImageRendererFormat.default()
        format.scale = displayScale
        let renderer = UIGraphicsImageRenderer(size: size, format: format)
        let scaled = renderer.image { _ in image.draw(in: CGRect(origin: .zero, size: size)) }
        return scaled
    }

    // MARK: - JSON / Read-only

    public func json(for id: UUID) async throws -> MediaJson {
        let url = try await storageController.jsonURL(for: id)
        let json = try await storageController.readJson(at: url)
        return json
    }

    public func availableDiskBytes() async throws -> Int64 {
        try await storageController.availableDiskBytes()
    }

    public func listAnalyses(for _: UUID) async throws -> [Analysis] {
        // No analyses index yet
        []
    }

    // MARK: - Imports

    public func importFromPhotos(_ items: [PlatformPhotosPickerItem]) async throws -> [UUID] {
        emitImportEvent(.batchStarted(total: items.count))
        var createdIds: [UUID] = []
        createdIds.reserveCapacity(items.count)

        let startedAt = Date()
        var perItemResults: [ImportItemResult] = []

        for item in items {
            let filename: String
            do {
                guard let tempURL = try await item.loadTempFileURL() else { continue }
                filename = tempURL.lastPathComponent
                emitImportEvent(.itemStarted(filename: filename))

                // Check duplicates by existing mediaURL filenames (best-effort)
                let existing = try await storageController.fetchAll()
                if existing.contains(where: { $0.mediaURL?.lastPathComponent == filename }) {
                    perItemResults.append(.failure(filename: filename, reason: .duplicate(existingId: nil)))
                    emitImportEvent(.itemFailed(filename: filename, reason: .duplicate(existingId: nil)))
                    continue
                }

                let id = UUID()
                do { _ = try await storageController.reserveContainer(for: id) } catch {
                    perItemResults.append(.failure(
                        filename: filename,
                        reason: .unknown(message: "Cannot reserve container")
                    ))
                    emitImportEvent(.itemFailed(
                        filename: filename,
                        reason: .unknown(message: "Cannot reserve container")
                    ))
                    continue
                }

                let mediaURL: URL
                do { mediaURL = try await storageController.copyToLibrary(from: tempURL, into: id) } catch {
                    // Map some common errors
                    if let ns = error as NSError?, ns.code == 12 {
                        perItemResults.append(.failure(
                            filename: filename,
                            reason: .noSpace(requiredBytes: 0, availableBytes: 0)
                        ))
                        emitImportEvent(.itemFailed(
                            filename: filename,
                            reason: .noSpace(requiredBytes: 0, availableBytes: 0)
                        ))
                    } else {
                        perItemResults.append(.failure(filename: filename, reason: .moveDenied))
                        emitImportEvent(.itemFailed(filename: filename, reason: .moveDenied))
                    }
                    // Cleanup best effort
                    try? await storageController.removeAll(for: id)
                    continue
                }

                let probed: ProbedMeta
                do { probed = try await storageController.probeMeta(for: mediaURL) } catch {
                    perItemResults.append(.failure(
                        filename: filename,
                        reason: .probeFailed(message: error.localizedDescription)
                    ))
                    emitImportEvent(.itemFailed(
                        filename: filename,
                        reason: .probeFailed(message: error.localizedDescription)
                    ))
                    try? await storageController.removeAll(for: id)
                    continue
                }

                let posterURL: URL
                do { posterURL = try await storageController.generatePoster(for: mediaURL, into: id) } catch {
                    perItemResults.append(.failure(
                        filename: filename,
                        reason: .posterFailed(message: error.localizedDescription)
                    ))
                    emitImportEvent(.itemFailed(
                        filename: filename,
                        reason: .posterFailed(message: error.localizedDescription)
                    ))
                    try? await storageController.removeAll(for: id)
                    continue
                }

                let createdAt = Date()
                let tsName = DefaultStorageProcessingManager.formattedTimestamp(createdAt)
                let meta = buildMeta(
                    from: probed,
                    source: .photosPicker,
                    createdAt: createdAt,
                    originalFilename: tsName
                )
                let mediaJson = MediaJson(schema: 3, mediaId: id, meta: meta, tags: [], analysis: [:])
                do {
                    let jsonURL = try await storageController.jsonURL(for: id)
                    try await storageController.writeInitialJson(mediaJson, to: jsonURL)
                    print("[SPM] wrote initial JSON schema=3 with empty tags at \(jsonURL.path)")
                } catch {
                    perItemResults.append(.failure(
                        filename: filename,
                        reason: .jsonWriteFailed(message: error.localizedDescription)
                    ))
                    emitImportEvent(.itemFailed(
                        filename: filename,
                        reason: .jsonWriteFailed(message: error.localizedDescription)
                    ))
                    try? await storageController.removeAll(for: id)
                    continue
                }

                let row = MediaItem(
                    id: id,
                    title: tsName,
                    status: .ready,
                    createdAt: createdAt,
                    posterURL: posterURL,
                    mediaURL: mediaURL
                )
                do {
                    try await storageController.insert(row)
                } catch {
                    perItemResults.append(.failure(
                        filename: filename,
                        reason: .indexWriteFailed(message: error.localizedDescription)
                    ))
                    emitImportEvent(.itemFailed(
                        filename: filename,
                        reason: .indexWriteFailed(message: error.localizedDescription)
                    ))
                    try? await storageController.removeAll(for: id)
                    continue
                }
                // firebase analytics
                
                createdIds.append(id)
                perItemResults.append(.success(id: id, filename: filename))
                emitImportEvent(.itemSucceeded(filename: filename, id: id))
            } catch {
                let name = "unknown.mov"
                perItemResults.append(.failure(filename: name, reason: .moveDenied))
                emitImportEvent(.itemFailed(filename: name, reason: .moveDenied))
            }
        }

        // Emit once at the end to reduce UI churn
        notifyIndexDidChange()

        let endedAt = Date()
        let summary = ImportBatchResult(results: perItemResults, startedAt: startedAt, endedAt: endedAt)
        emitImportEvent(.batchFinished(summary: summary))
        return createdIds
    }

    public func importFromFiles(urls _: [URL]) async throws -> [UUID] {
        // Minimal stub for now; implement full pipeline later
        []
    }

    public func ingestCaptured(tempURL: URL, meta: CaptureMeta) async throws -> UUID {
        // 1) Allocate id / reserve
        let id = UUID()
        _ = try await storageController.reserveContainer(for: id)
        // 2) Copy into library
        let mediaURL = try await storageController.copyToLibrary(from: tempURL, into: id)
        // 3) Probe meta (truth)
        let probed = try await storageController.probeMeta(for: mediaURL)
        // 4) Poster
        let posterURL = try await storageController.generatePoster(for: mediaURL, into: id)
        // 5) JSON
        let createdAt = meta.createdAt
        let tsName = DefaultStorageProcessingManager.formattedTimestamp(createdAt)
        let metaFinal = buildMeta(from: probed, source: meta.source, createdAt: createdAt, originalFilename: tsName)
        let mediaJson = MediaJson(schema: 3, mediaId: id, meta: metaFinal, tags: [], analysis: [:])
        let jsonURL = try await storageController.jsonURL(for: id)
        try await storageController.writeInitialJson(mediaJson, to: jsonURL)
        print("[SPM] wrote initial JSON schema=3 with empty tags at \(jsonURL.path)")
        // 6) Index insert
        let row = MediaItem(
            id: id,
            title: tsName,
            status: .ready,
            createdAt: createdAt,
            posterURL: posterURL,
            mediaURL: mediaURL
        )
        try await storageController.insert(row)
        notifyIndexDidChange()
        return id
    }

    public func ensureJsonExists(for id: UUID) async throws -> URL {
        // Return canonical JSON path; creation ensured by SPM pipeline elsewhere
        try await storageController.jsonURL(for: id)
    }

    public func reserveRecordingURL() async throws -> URL {
        // 1) Generate new ID
        let id = UUID()

        // 2) Reserve container for this ID
        let containerURL = try await storageController.reserveContainer(for: id)

        // 3) Create writable media URL inside the container
        let mediaURL = containerURL.appendingPathComponent("original.mov")

        return mediaURL
    }

    public func finalizeRecording(url: URL, mode: RecordMode) async throws -> UUID {
        // 1) Extract ID from the URL path (assumes structure: .../library/{uuid}/video.mov)
        let pathComponents = url.pathComponents
        guard let uuidString = pathComponents.dropLast().last,
              let id = UUID(uuidString: uuidString)
        else {
            throw NSError(
                domain: "StorageProcessingManager",
                code: 1,
                userInfo: [NSLocalizedDescriptionKey: "Could not extract UUID from URL path: \(url.path)"]
            )
        }

        // 2) Probe meta (truth from the actual video file)
        let probed = try await storageController.probeMeta(for: url)

        // 3) Generate poster/thumbnail
        let posterURL = try await storageController.generatePoster(for: url, into: id)

        // 4) Create JSON metadata
        let createdAt = Date()
        let tsName = DefaultStorageProcessingManager.formattedTimestamp(createdAt)
        let metaFinal = buildMeta(from: probed, source: .camera, createdAt: createdAt, originalFilename: tsName)
        let mediaJson = MediaJson(schema: 3, mediaId: id, meta: metaFinal, tags: [], analysis: [:])
        let jsonURL = try await storageController.jsonURL(for: id)
        try await storageController.writeInitialJson(mediaJson, to: jsonURL)
        print("[SPM] wrote initial JSON schema=3 with empty tags at \(jsonURL.path)")

        // 5) Insert into index
        let row = MediaItem(
            id: id,
            title: tsName,
            status: .ready,
            createdAt: createdAt,
            posterURL: posterURL,
            mediaURL: url
        )
        try await storageController.insert(row)
        notifyIndexDidChange()
        
        return id
    }

    // MARK: - Maintenance

    public func delete(id: UUID) async throws {
        do {
            try await storageController.removeAll(for: id)
        } catch {
            // If FS delete fails, rethrow
            throw error
        }
        // Attempt to remove index row as well (removeAll already does this defensively)
        do { try await storageController.delete(id: id) } catch { /* log if needed */ }
        notifyIndexDidChange()
    }

    public func rename(id: UUID, title: String) async throws {
        try await storageController.updateTitle(id: id, title)
        notifyIndexDidChange()
    }

    public func purgeCachesIfNeeded() async {
        // No in-SPM caches (UI pipeline covers memory cache)
    }

    // MARK: - Helpers

    private func loadTempFileURL(from item: PlatformPhotosPickerItem) async throws -> URL? {
        try await item.loadTempFileURL()
    }

    // MARK: - Projects persistence (Project.json in library root)

    private func projectsURL() async throws -> URL {
        // Reuse the library base from storageController by deriving from any known path.
        // Use recent.json location as a sibling, since it lives in Documents; for simplicity use Documents root.
        let documentsURL = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first!
        return documentsURL.appendingPathComponent("Project.json")
    }

    public func readAllProjects() async throws -> [ProjectEntry] {
        let url = try await projectsURL()
        guard FileManager.default.fileExists(atPath: url.path) else { return [] }
        let data = try Data(contentsOf: url)
        return try JSONDecoder().decode([ProjectEntry].self, from: data)
    }

    public func writeAllProjects(_ projects: [ProjectEntry]) async throws {
        let url = try await projectsURL()
        let data = try JSONEncoder().encode(projects)
        try data.write(to: url, options: .atomic)
    }

    public func createProject(name: String) async throws -> ProjectEntry {
        var projects = try await readAllProjects()
        let newID = (projects.map(\.projectID).max() ?? 0) + 1
        let entry = ProjectEntry(projectID: newID, idList: [], name: name)
        projects.append(entry)
        try await writeAllProjects(projects)
        return entry
    }

    public func renameProject(projectID: Int, newName: String) async throws {
        var projects = try await readAllProjects()
        guard let idx = projects.firstIndex(where: { $0.projectID == projectID }) else { return }
        projects[idx].name = newName
        try await writeAllProjects(projects)
    }

    public func addVideo(_ id: UUID, to projectID: Int) async throws {
        var projects = try await readAllProjects()
        if let idx = projects.firstIndex(where: { $0.projectID == projectID }) {
            if !projects[idx].idList.contains(id) { projects[idx].idList.append(id) }
        } else {
            let fallbackName = "Project #\(projectID)"
            projects.append(ProjectEntry(projectID: projectID, idList: [id], name: fallbackName))
        }
        try await writeAllProjects(projects)
    }

    public func removeVideo(_ id: UUID, from projectID: Int) async throws {
        var projects = try await readAllProjects()
        if let idx = projects.firstIndex(where: { $0.projectID == projectID }) {
            projects[idx].idList.removeAll { $0 == id }
            try await writeAllProjects(projects)
        }
    }

    public func deleteProject(_ projectID: Int) async throws {
        var projects = try await readAllProjects()
        projects.removeAll { $0.projectID == projectID }
        try await writeAllProjects(projects)
    }

    private func buildMeta(from probed: ProbedMeta, source: Source, createdAt: Date,
                           originalFilename: String?) -> Meta
    {
        Meta(
            duration: probed.duration,
            resolution: probed.resolution,
            fps: probed.fps,
            bytes: probed.bytes,
            codec: probed.codec,
            source: source,
            createdAt: createdAt,
            originalFilename: originalFilename,
            contentHash: nil
        )
    }

    // MARK: - Placeholder Implementations

    public func saveAnalysis(id _: UUID, kind _: String, data _: Data,
                             suggestedFilename _: String) async throws -> Analysis
    {
        fatalError("Not implemented")
    }

    public func removeAnalysis(id _: UUID, kind _: String, version _: Int?) async throws {
        fatalError("Not implemented")
    }

    public func getTags(for id: UUID) async throws -> [String] {
        // Legacy projection from records
        try await getTagRecords(for: id).map(\.name)
    }

    public func syncTags(for id: UUID, _ tags: [String]) async throws -> [String] {
        // Normalize names and map to records; time/notes default
        var seen = Set<String>()
        let names = tags.compactMap { raw -> String? in
            let t = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if t.isEmpty || seen.contains(t) { return nil }
            seen.insert(t)
            return t
        }
        let existing = try await getTagRecords(for: id)
        var dict = Dictionary(uniqueKeysWithValues: existing.map { ($0.name.lowercased(), $0) })
        var records: [TagRecord] = []
        for n in names {
            if let r = dict[n] { records.append(r) }
            else { records.append(TagRecord(id: 0, name: n, notes: "", time: 0)) }
        }
        _ = try await syncTagRecords(for: id, records)
        return records.map(\.name)
    }

    public func getTagRecords(for id: UUID) async throws -> [TagRecord] {
        let url = try await storageController.jsonURL(for: id)
        try await migrateJsonIfNeeded(for: id)
        let json = try await storageController.readJson(at: url)
        print("[SPM] getTagRecords id=\(id) count=\(json.tags.count)")
        return json.tags
    }

    @discardableResult
    public func syncTagRecords(for id: UUID, _ records: [TagRecord]) async throws -> [TagRecord] {
        // Normalize: trim names, clamp times, assign ids inside storage actor
        let normalized: [TagRecord] = records.compactMap { r in
            let name = r.name.trimmingCharacters(in: .whitespacesAndNewlines)
            if name.isEmpty { return nil }
            let t = max(0, r.time)
            return TagRecord(id: r.id, name: name, notes: r.notes, time: t)
        }
        let url = try await storageController.jsonURL(for: id)
        print("[SPM] syncTagRecords using storage=\(type(of: storageController)) url=\(url.path)")
        try await storageController.writeTagRecordsAtomically(records: normalized, to: url)
        notifyIndexDidChange()
        return normalized
    }

    public func migrateJsonIfNeeded(for id: UUID) async throws {
        let url = try await storageController.jsonURL(for: id)
        // Read raw data to detect legacy formats
        let data = try Data(contentsOf: url)
        // Try decode as current
        if let current = try? JSONDecoder().decode(MediaJson.self, from: data), current.schema >= 3 {
            return
        }
        // Legacy v1: tags as [String]
        struct LegacyMediaJsonV1: Codable {
            let schema: Int
            let mediaId: UUID
            let meta: Meta
            let tags: [String]
            let analysis: [String: [AnalysisRef]]
        }
        if let legacy = try? JSONDecoder().decode(LegacyMediaJsonV1.self, from: data) {
            let migrated = MediaJson(
                schema: 3,
                mediaId: legacy.mediaId,
                meta: legacy.meta,
                tags: legacy.tags.enumerated()
                    .map { TagRecord(id: $0.offset + 1, name: $0.element, notes: "", time: 0) },
                analysis: legacy.analysis
            )
            try await storageController.writeInitialJson(migrated, to: url)
            print("[SPM] migrated JSON to schema=3 with \(migrated.tags.count) tag records for id=\(id)")
            return
        }
        // If decode neither as current nor legacy, leave as-is but log
        print("[SPM] migrateJsonIfNeeded: unable to decode JSON for id=\(id); leaving unchanged")
    }

    // MARK: - Recent Videos

    public func getRecentVideoIds() async throws -> [UUID] {
        let recentURL = try await getRecentVideosURL()
        guard FileManager.default.fileExists(atPath: recentURL.path) else {
            return [] // Return empty array if file doesn't exist
        }

        let data = try Data(contentsOf: recentURL)
        let recentIds = try JSONDecoder().decode([UUID].self, from: data)
        return Array(recentIds.prefix(4)) // Ensure max 4 items
    }

    public func addToRecentVideos(id: UUID) async throws {
        var recentIds = try await getRecentVideoIds()

        // Remove if already exists to avoid duplicates
        recentIds.removeAll { $0 == id }

        // Add to front
        recentIds.insert(id, at: 0)

        // Keep only 4 most recent
        if recentIds.count > 4 {
            recentIds = Array(recentIds.prefix(4))
        }

        // Save to JSON
        let recentURL = try await getRecentVideosURL()
        let data = try JSONEncoder().encode(recentIds)
        try data.write(to: recentURL, options: .atomic)
        print("[SPM] Updated recent videos: \(recentIds.map(\.uuidString))")
    }

    private func getRecentVideosURL() async throws -> URL {
        let documentsURL = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first!
        return documentsURL.appendingPathComponent("recent.json")
    }

    // Expose grouping logic for VM layer
    public static func durationGroup(for duration: Double) -> Int {
        if duration <= 30 { return 1 } // 0–30s
        if duration <= 90 { return 2 } // 30–90s
        if duration <= 480 { return 3 } // 90–480s
        return 4 // >480s
    }

    public func exportToPhotos(id: UUID) async throws {
        // 1. Check/request permissions
        let status = PHPhotoLibrary.authorizationStatus(for: .addOnly)
        var newStatus = status
        if status == .notDetermined {
            newStatus = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
        }

        guard newStatus == .authorized || newStatus == .limited else {
            throw ExportError.permissionDenied
        }

        // 2. Check for sufficient storage
        let (fileSize, availableSpace) = try await storageController.checkExportability(id: id)
        guard availableSpace > fileSize else {
            throw ExportError.notEnoughSpace(requiredBytes: fileSize, availableBytes: availableSpace)
        }

        // 3. Get video URL
        let videoURL: URL
        do {
            videoURL = try await storageController.resolvePlayableURL(for: id)
        } catch {
            throw ExportError.fileNotFound
        }

        // 4. Save to Photo Library
        do {
            try await PHPhotoLibrary.shared().performChanges {
                PHAssetChangeRequest.creationRequestForAssetFromVideo(atFileURL: videoURL)
            }
        } catch {
            throw ExportError.saveFailed(error)
        }
    }
}
