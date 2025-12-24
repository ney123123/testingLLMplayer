import AVFoundation
import CoreGraphics
import CoreMedia
import Foundation
import UIKit

public struct ImportedFile {
    public let fileURL: URL
    public let probed: ProbedMeta

    public init(fileURL: URL, probed: ProbedMeta) {
        self.fileURL = fileURL
        self.probed = probed
    }
}

public protocol StorageControllerService {
    // Directories & Files
    func reserveContainer(for id: UUID) async throws -> URL
    func copyToLibrary(from tempURL: URL, into id: UUID) async throws -> URL
    func resolvePlayableURL(for id: UUID) async throws -> URL
    func removeAll(for id: UUID) async throws
    func availableDiskBytes() async throws -> Int64

    // Thumbnails
    func generatePoster(for mediaURL: URL, into id: UUID) async throws -> URL

    // JSON (single source of truth)
    func jsonURL(for id: UUID) async throws -> URL
    func readJson(at url: URL) async throws -> MediaJson
    func writeInitialJson(_ json: MediaJson, to url: URL) async throws
    func writeTagsAtomically(tags: [String], to url: URL) async throws
    func writeTagRecordsAtomically(records: [TagRecord], to url: URL) async throws

    // Probe media source
    func probeMeta(for mediaURL: URL) async throws -> ProbedMeta

    // Index operations
    func insert(_ item: MediaItem) async throws
    func delete(id: UUID) async throws
    func fetchAll() async throws -> [MediaItem]
    func fetch(id: UUID) async throws -> MediaItem?

    // Status update
    func updateStatus(id: UUID, _ status: Status) async throws
    func updateTitle(id: UUID, _ title: String) async throws

    // Pre-flight checks
    func checkExportability(id: UUID) async throws -> (fileSize: Int64, availableSpace: Int64)

    // Onboarding flags
    func readOnboardFlags() async throws -> OnboardFlags
    func writeOnboardFlags(_ flags: OnboardFlags) async throws
}

public actor LocalStorageController: StorageControllerService {
    private let fileManager: FileManager
    private let libraryDirectory: URL

    public init(fileManager: FileManager = .default) throws {
        self.fileManager = fileManager
        // A common pattern is to create a dedicated "Library" subdirectory in Documents
        self.libraryDirectory = fileManager.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("MediaLibrary", isDirectory: true)

        // Ensure the root library directory exists, fail fast if not.
        try self.fileManager.createDirectory(
            at: self.libraryDirectory,
            withIntermediateDirectories: true,
            attributes: nil
        )
        // Ensure onboard.json exists with default values
        try ensureOnboardFileExists()
    }

    // MARK: - Disk & File Management

    public func availableDiskBytes() async throws -> Int64 {
        let values = try libraryDirectory.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
        guard let capacity = values.volumeAvailableCapacityForImportantUsage else {
            throw NSError(
                domain: "LocalStorageController",
                code: 1,
                userInfo: [NSLocalizedDescriptionKey: "Could not determine available disk space."]
            )
        }
        return capacity
    }

    public func reserveContainer(for id: UUID) async throws -> URL {
        let containerURL = libraryDirectory.appendingPathComponent(id.uuidString, isDirectory: true)
        try fileManager.createDirectory(at: containerURL, withIntermediateDirectories: true, attributes: nil)
        return containerURL
    }

    public func copyToLibrary(from tempURL: URL, into id: UUID) async throws -> URL {
        let containerURL = try await reserveContainer(for: id)
        let destinationURL = containerURL.appendingPathComponent("original.mov") // A consistent name

        // Prevent overwriting existing media.
        guard !fileManager.fileExists(atPath: destinationURL.path) else {
            throw NSError(
                domain: "LocalStorageController",
                code: 8,
                userInfo: [NSLocalizedDescriptionKey: "Media file already exists for id \(id.uuidString)."]
            )
        }

        // Disk preflight: ensure there is enough space for the move/copy
        let attrs = try fileManager.attributesOfItem(atPath: tempURL.path)
        let bytes = (attrs[.size] as? NSNumber)?.int64Value ?? 0
        let available = try await availableDiskBytes()
        guard available > bytes else {
            throw NSError(
                domain: "LocalStorageController",
                code: 12,
                userInfo: [
                    NSLocalizedDescriptionKey: "Insufficient disk space to import media (required: \(bytes), available: \(available)).",
                ]
            )
        }

        do {
            try fileManager.moveItem(at: tempURL, to: destinationURL)
        } catch {
            // Fallback: some provider URLs are not movable; try copy then remove
            do {
                try fileManager.copyItem(at: tempURL, to: destinationURL)
                try? fileManager.removeItem(at: tempURL)
            } catch {
                // Cleanup partial destination on failure
                if fileManager.fileExists(atPath: destinationURL.path) {
                    try? fileManager.removeItem(at: destinationURL)
                }
                throw error
            }
        }

        return destinationURL
    }

    public func resolvePlayableURL(for id: UUID) async throws -> URL {
        let containerURL = libraryDirectory.appendingPathComponent(id.uuidString, isDirectory: true)
        let mediaURL = containerURL.appendingPathComponent("original.mov")

        guard fileManager.fileExists(atPath: mediaURL.path) else {
            throw NSError(
                domain: "LocalStorageController",
                code: 2,
                userInfo: [NSLocalizedDescriptionKey: "Playable media not found for id \(id.uuidString)"]
            )
        }
        return mediaURL
    }

    public func removeAll(for id: UUID) async throws {
        let containerURL = libraryDirectory.appendingPathComponent(id.uuidString, isDirectory: true)
        if fileManager.fileExists(atPath: containerURL.path) {
            try fileManager.removeItem(at: containerURL)
        }
        // Remove index entry after filesystem cleanup
        try await delete(id: id)
    }

    // MARK: - Thumbnails

    public func generatePoster(for mediaURL: URL, into id: UUID) async throws -> URL {
        let asset = AVURLAsset(url: mediaURL)
        let imageGenerator = AVAssetImageGenerator(asset: asset)
        imageGenerator.appliesPreferredTrackTransform = true
        // Remove maximumSize constraint to get full resolution for cropping
        // Relax time tolerance to avoid failures on some videos.
        imageGenerator.requestedTimeToleranceBefore = CMTime(seconds: 0.5, preferredTimescale: 600)
        imageGenerator.requestedTimeToleranceAfter = CMTime(seconds: 0.5, preferredTimescale: 600)

        // Seek to 25% of the video duration
        let duration = try await asset.load(.duration)
        let time = CMTimeMultiplyByFloat64(duration, multiplier: 0.25)

        let (cgImage, _) = try await imageGenerator.image(at: time)
        let originalImage = UIImage(cgImage: cgImage)

        // Crop to centered square and resize to 300x300
        let croppedAndResizedImage = cropToSquareAndResize(originalImage, targetSize: CGSize(width: 300, height: 300))

        guard let imageData = croppedAndResizedImage.jpegData(compressionQuality: 0.8) else {
            throw NSError(
                domain: "LocalStorageController",
                code: 3,
                userInfo: [NSLocalizedDescriptionKey: "Failed to generate JPEG data for poster."]
            )
        }

        let containerURL = try await reserveContainer(for: id)
        let posterURL = containerURL.appendingPathComponent("poster.jpg")

        try imageData.write(to: posterURL, options: .atomic)
        return posterURL
    }

    // Helper method to crop image to centered square and resize
    private func cropToSquareAndResize(_ image: UIImage, targetSize: CGSize) -> UIImage {
        let originalSize = image.size
        let minDimension = min(originalSize.width, originalSize.height)

        // Calculate the crop rect for centered square
        let cropRect = CGRect(
            x: (originalSize.width - minDimension) / 2,
            y: (originalSize.height - minDimension) / 2,
            width: minDimension,
            height: minDimension
        )

        // Crop to square
        guard let cgImage = image.cgImage?.cropping(to: cropRect) else {
            return image // Fallback to original if cropping fails
        }

        let croppedImage = UIImage(cgImage: cgImage)

        // Resize to target size (300x300)
        let format = UIGraphicsImageRendererFormat.default()
        format.scale = 1.0 // Use 1.0 scale for exact pixel dimensions
        let renderer = UIGraphicsImageRenderer(size: targetSize, format: format)

        return renderer.image { _ in
            croppedImage.draw(in: CGRect(origin: .zero, size: targetSize))
        }
    }

    // MARK: - Probe

    public func probeMeta(for mediaURL: URL) async throws -> ProbedMeta {
        let asset = AVURLAsset(url: mediaURL)

        let duration = asset.duration.seconds

        guard let track = asset.tracks(withMediaType: .video).first else {
            throw NSError(
                domain: "LocalStorageController",
                code: 4,
                userInfo: [NSLocalizedDescriptionKey: "No video track found."]
            )
        }

        let size = track.naturalSize.applying(track.preferredTransform)
        let resolution = CGSizeCodable(width: abs(size.width), height: abs(size.height))

        var frameRate = try await track.load(.nominalFrameRate)
        if frameRate == 0 {
            let frameDuration = try await track.load(.minFrameDuration)
            if frameDuration.isValid, frameDuration.seconds > 0 {
                frameRate = Float(1.0 / frameDuration.seconds)
            } else {
                frameRate = 30.0 // Sane fallback for VFR or unknown.
            }
        }

        let fileAttributes = try fileManager.attributesOfItem(atPath: mediaURL.path)
        let bytes = (fileAttributes[.size] as? NSNumber)?.int64Value ?? 0

        var codecString: String?
        let descs = try await track.load(.formatDescriptions)
        if let anyDesc = descs.first {
            // Validate CoreFoundation type before bridging to CMFormatDescription
            if CFGetTypeID(anyDesc as CFTypeRef) == CMFormatDescriptionGetTypeID() {
                let desc: CMFormatDescription = unsafeBitCast(anyDesc, to: CMFormatDescription.self)
                let mediaSubType = CMFormatDescriptionGetMediaSubType(desc)
                codecString = fourCharCodeToString(mediaSubType)
            }
        }

        return ProbedMeta(
            duration: duration,
            resolution: resolution,
            fps: Double(frameRate),
            bytes: bytes,
            codec: codecString
        )
    }

    // MARK: - Database (Index File)

    private var indexURL: URL {
        libraryDirectory.appendingPathComponent("index.json")
    }

    private func readIndex() throws -> [MediaItem] {
        guard fileManager.fileExists(atPath: indexURL.path) else {
            return []
        }
        let data = try Data(contentsOf: indexURL)
        return try JSONDecoder().decode([MediaItem].self, from: data)
    }

    private func writeIndex(_ items: [MediaItem]) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .prettyPrinted
        let data = try JSONEncoder().encode(items)
        try data.write(to: indexURL, options: .atomic)
    }

    public func fetchAll() async throws -> [MediaItem] {
        let items = try readIndex()
        return items.sorted { $0.createdAt > $1.createdAt } // Newest first (recent to old)
    }

    public func fetch(id: UUID) async throws -> MediaItem? {
        let items = try readIndex()
        return items.first { $0.id == id }
    }

    public func insert(_ item: MediaItem) async throws {
        var items = try readIndex()
        guard !items.contains(where: { $0.id == item.id }) else {
            throw NSError(
                domain: "LocalStorageController",
                code: 7,
                userInfo: [NSLocalizedDescriptionKey: "Item with id \(item.id.uuidString) already exists."]
            )
        }
        items.append(item)
        try writeIndex(items)
    }

    public func delete(id: UUID) async throws {
        var items = try readIndex()
        let filtered = items.filter { $0.id != id }
        if filtered.count != items.count {
            try writeIndex(filtered)
        }
    }

    public func updateStatus(id: UUID, _ status: Status) async throws {
        var items = try readIndex()
        guard let index = items.firstIndex(where: { $0.id == id }) else {
            throw NSError(
                domain: "LocalStorageController",
                code: 5,
                userInfo: [NSLocalizedDescriptionKey: "Item with id \(id.uuidString) not found for status update."]
            )
        }
        items[index].status = status
        try writeIndex(items)
    }

    public func updateTitle(id: UUID, _ title: String) async throws {
        // 1) Update global index title
        var items = try readIndex()
        guard let index = items.firstIndex(where: { $0.id == id }) else {
            throw NSError(
                domain: "LocalStorageController",
                code: 9,
                userInfo: [NSLocalizedDescriptionKey: "Item with id \(id.uuidString) not found for title update."]
            )
        }
        items[index].title = title
        try writeIndex(items)

        // 2) Update per-item JSON meta.originalFilename to keep VideoPlayer in sync
        let url = try await jsonURL(for: id)
        var json = try await readJson(at: url)
        let old = json.meta
        let updatedMeta = Meta(
            duration: old.duration,
            resolution: old.resolution,
            fps: old.fps,
            bytes: old.bytes,
            codec: old.codec,
            source: old.source,
            createdAt: old.createdAt,
            originalFilename: title,
            contentHash: old.contentHash
        )
        let updatedJson = MediaJson(
            schema: json.schema,
            mediaId: json.mediaId,
            meta: updatedMeta,
            tags: json.tags,
            analysis: json.analysis
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = .prettyPrinted
        let data = try encoder.encode(updatedJson)
        try data.write(to: url, options: .atomic)
    }

    // check if there is enough space in disk to export the video
    public func checkExportability(id: UUID) async throws -> (fileSize: Int64, availableSpace: Int64) {
        let mediaURL = try await resolvePlayableURL(for: id)
        let attrs = try fileManager.attributesOfItem(atPath: mediaURL.path)
        let fileSize = (attrs[.size] as? NSNumber)?.int64Value ?? 0
        let availableSpace = try await availableDiskBytes()
        return (fileSize, availableSpace)
    }

    // MARK: - JSON Management

    public func jsonURL(for id: UUID) async throws -> URL {
        let containerURL = libraryDirectory.appendingPathComponent(id.uuidString, isDirectory: true)
        return containerURL.appendingPathComponent("index.json")
    }

    public func readJson(at url: URL) async throws -> MediaJson {
        let data = try Data(contentsOf: url)
        let json = try JSONDecoder().decode(MediaJson.self, from: data)
        // Basic validation
        guard json.mediaId.uuidString == url.deletingLastPathComponent().lastPathComponent else {
            throw NSError(
                domain: "LocalStorageController",
                code: 6,
                userInfo: [NSLocalizedDescriptionKey: "Mismatched mediaId in JSON."]
            )
        }
        return json
    }

    public func writeInitialJson(_ json: MediaJson, to url: URL) async throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .prettyPrinted
        let data = try encoder.encode(json)
        try data.write(to: url, options: .atomic)
        if let pretty = String(data: data, encoding: .utf8) {
            print("[Storage] Wrote initial JSON for id=\(json.mediaId.uuidString) at \(url.path):\n\(pretty)")
        }
    }

    public func writeTagsAtomically(tags: [String], to url: URL) async throws {
        // Back-compat bridge: map names -> TagRecord with generated ids and zero time
        var json = try await readJson(at: url)
        var nextId = (json.tags.map(\.id).max() ?? 0) + 1
        let existingByName = Dictionary(uniqueKeysWithValues: json.tags.map { ($0.name.lowercased(), $0) })
        var newRecords: [TagRecord] = []
        for name in tags {
            let key = name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if key.isEmpty { continue }
            if let exist = existingByName[key] {
                newRecords.append(exist)
            } else {
                newRecords.append(TagRecord(id: nextId, name: key, notes: "", time: 0))
                nextId += 1
            }
        }
        try await writeTagRecordsAtomically(records: newRecords, to: url)
    }

    public func writeTagRecordsAtomically(records: [TagRecord], to url: URL) async throws {
        // Read the existing JSON
        var json = try await readJson(at: url)
        // Assign ids to any new records (id <= 0)
        var nextId = (json.tags.map(\.id).max() ?? 0) + 1
        let canonical: [TagRecord] = records.map { r in
            if r.id > 0 { return r }
            let assigned = TagRecord(id: nextId, name: r.name, notes: r.notes, time: r.time)
            nextId += 1
            return assigned
        }
        // Replace tags
        json.tags = canonical
        // Write the entire object back
        let encoder = JSONEncoder()
        encoder.outputFormatting = .prettyPrinted
        let data = try encoder.encode(json)
        try data.write(to: url, options: .atomic)
        print("[Storage] writeTagRecordsAtomically id=\(json.mediaId) wrote tagCount=\(json.tags.count) -> \(url.path)")
        if let s = String(data: data, encoding: .utf8) { print("[Storage] JSON snapshot after tag write:\n\(s)") }
    }

    // MARK: - Onboarding Flags

    private var onboardURL: URL {
        libraryDirectory.appendingPathComponent("onboard.json")
    }

    private func ensureOnboardFileExists() throws {
        if !fileManager.fileExists(atPath: onboardURL.path) {
            let flags = OnboardFlags()
            let encoder = JSONEncoder()
            encoder.outputFormatting = .prettyPrinted
            let data = try encoder.encode(flags)
            try data.write(to: onboardURL, options: .atomic)
        }
    }

    public func readOnboardFlags() async throws -> OnboardFlags {
        try ensureOnboardFileExists()
        let data = try Data(contentsOf: onboardURL)
        return try JSONDecoder().decode(OnboardFlags.self, from: data)
    }

    public func writeOnboardFlags(_ flags: OnboardFlags) async throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .prettyPrinted
        let data = try encoder.encode(flags)
        try data.write(to: onboardURL, options: .atomic)
    }

    private func fourCharCodeToString(_ code: FourCharCode) -> String {
        let str = String(cString: [
            CChar((code >> 24) & 0xFF),
            CChar((code >> 16) & 0xFF),
            CChar((code >> 8) & 0xFF),
            CChar(code & 0xFF),
            0,
        ])
        return str.trimmingCharacters(in: .whitespaces)
    }
}
