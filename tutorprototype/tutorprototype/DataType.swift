import CoreGraphics
import Foundation

// for app operation, it need to be a class to keep a stable reference)
public class Tag: Identifiable, Equatable {
    public let id: UUID
    public var time: TimeInterval
    public var name: String
    public var notes: String

    public init(id: UUID = UUID(), time: TimeInterval, name: String, notes: String) {
        self.id = id
        self.time = time
        self.name = name
        self.notes = notes
    }

    public static func == (lhs: Tag, rhs: Tag) -> Bool {
        lhs.id == rhs.id &&
            lhs.time == rhs.time &&
            lhs.name == rhs.name &&
            lhs.notes == rhs.notes
    }
}

// for storing tag in json file
public struct TagRecord: Codable, Equatable {
    public var id: Int
    public var name: String
    public var notes: String
    public var time: TimeInterval

    public init(id: Int, name: String, notes: String, time: TimeInterval) {
        self.id = id
        self.name = name
        self.notes = notes
        self.time = time
    }
}

// for storing resolution(metadata) in json file
public struct CGSizeCodable: Codable, Equatable {
    public var width: CGFloat
    public var height: CGFloat

    public init(width: CGFloat, height: CGFloat) {
        self.width = width
        self.height = height
    }

    public init(_ size: CGSize) {
        self.width = size.width
        self.height = size.height
    }

    public var cgSize: CGSize { CGSize(width: width, height: height) }
}

public struct OnboardFlags: Codable, Equatable {
    public var gallery: Bool
    public var videoPlayer: Bool
    public var camera: Bool

    public init(gallery: Bool = false, videoPlayer: Bool = false, camera: Bool = false) {
        self.gallery = gallery
        self.videoPlayer = videoPlayer
        self.camera = camera
    }

    public static let `default` = OnboardFlags()
}

// MARK: - Core Domain Types

public struct AnalysisRef: Codable, Equatable {
    public let version: Int
    public let filename: String
    public let createdAt: Date

    public init(version: Int, filename: String, createdAt: Date) {
        self.version = version
        self.filename = filename
        self.createdAt = createdAt
    }
}

public enum Source: String, Codable {
    case imported
    case camera
    case photosPicker
    case files
    case other
}

public enum Status: String, Codable {
    case importing
    case ready
    case processing
    case error
}

public struct Meta: Codable, Equatable {
    public let duration: Double
    public let resolution: CGSizeCodable
    public let fps: Double
    public let bytes: Int64
    public let codec: String?
    public let source: Source
    public let createdAt: Date
    public let originalFilename: String?
    public let contentHash: String?

    public init(
        duration: Double,
        resolution: CGSizeCodable,
        fps: Double,
        bytes: Int64,
        codec: String?,
        source: Source,
        createdAt: Date,
        originalFilename: String?,
        contentHash: String?
    ) {
        self.duration = duration
        self.resolution = resolution
        self.fps = fps
        self.bytes = bytes
        self.codec = codec
        self.source = source
        self.createdAt = createdAt
        self.originalFilename = originalFilename
        self.contentHash = contentHash
    }
}

public struct MediaJson: Codable, Equatable {
    public let schema: Int
    public let mediaId: UUID
    public let meta: Meta
    public var tags: [TagRecord]
    public var analysis: [String: [AnalysisRef]]

    public init(
        schema: Int,
        mediaId: UUID,
        meta: Meta,
        tags: [TagRecord] = [],
        analysis: [String: [AnalysisRef]] = [:]
    ) {
        self.schema = schema
        self.mediaId = mediaId
        self.meta = meta
        self.tags = tags
        self.analysis = analysis
    }
}

// Represents a realized analysis entry (index-friendly)
public struct Analysis: Codable, Equatable {
    public let kind: String
    public let version: Int
    public let filename: String
    public let createdAt: Date

    public init(kind: String, version: Int, filename: String, createdAt: Date) {
        self.kind = kind
        self.version = version
        self.filename = filename
        self.createdAt = createdAt
    }
}

//

// MARK: - Projects

public struct ProjectEntry: Codable, Equatable, Identifiable {
    public var id: Int { projectID }
    public let projectID: Int
    public var idList: [UUID]
    public var name: String

    public init(projectID: Int, idList: [UUID], name: String) {
        self.projectID = projectID
        self.idList = idList
        self.name = name
    }
}

public struct MediaItem: Codable, Equatable, Identifiable {
    public let id: UUID
    public var title: String
    public var status: Status
    public var createdAt: Date
    public var posterURL: URL?
    public var mediaURL: URL?
    // Categorization fields for index.json

    public init(
        id: UUID,
        title: String,
        status: Status,
        createdAt: Date,
        posterURL: URL?,
        mediaURL: URL?

    ) {
        self.id = id
        self.title = title
        self.status = status
        self.createdAt = createdAt
        self.posterURL = posterURL
        self.mediaURL = mediaURL
    }

    private enum CodingKeys: String, CodingKey {
        case id, title, status, createdAt, posterURL, mediaURL
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.id = try container.decode(UUID.self, forKey: .id)
        self.title = try container.decode(String.self, forKey: .title)
        self.status = try container.decode(Status.self, forKey: .status)
        self.createdAt = try container.decode(Date.self, forKey: .createdAt)
        self.posterURL = try container.decodeIfPresent(URL.self, forKey: .posterURL)
        self.mediaURL = try container.decodeIfPresent(URL.self, forKey: .mediaURL)
        // New fields with safe defaults when missing (for backward compatibility)
    }
}

// Derived during initial ingest to construct immutable Meta
public struct ProbedMeta: Codable, Equatable {
    public let duration: Double
    public let resolution: CGSizeCodable
    public let fps: Double
    public let bytes: Int64
    public let codec: String?

    public init(duration: Double, resolution: CGSizeCodable, fps: Double, bytes: Int64, codec: String?) {
        self.duration = duration
        self.resolution = resolution
        self.fps = fps
        self.bytes = bytes
        self.codec = codec
    }
}

// Camera-provided capture metadata
public struct CaptureMeta: Codable, Equatable {
    public let createdAt: Date
    public let originalFilename: String?
    public let source: Source

    public init(createdAt: Date, originalFilename: String?, source: Source) {
        self.createdAt = createdAt
        self.originalFilename = originalFilename
        self.source = source
    }
}

// MARK: - JSON Policy Helpers

public enum JsonPolicy {
    public static func normalize(tags: [String]) -> [String] {
        // Prototype: identity normalization; full implementation later
        tags
    }

    public static func assertMetaUnchanged(old _: Meta, newProbe _: ProbedMeta) throws {
        // Prototype: no-op; full validation to be implemented later
    }
}

// MARK: - Import Results and Events

public enum ImportFailureReason: Equatable {
    case noSpace(requiredBytes: Int64, availableBytes: Int64)
    case moveDenied
    case unsupportedFormat(codec: String?)
    case probeFailed(message: String?)
    case posterFailed(message: String?)
    case jsonWriteFailed(message: String?)
    case indexWriteFailed(message: String?)
    case duplicate(existingId: UUID?)
    case unknown(message: String?)
}

public enum ImportItemResult: Equatable {
    case success(id: UUID, filename: String)
    case failure(filename: String, reason: ImportFailureReason)
}

public struct ImportBatchResult: Equatable {
    public let results: [ImportItemResult]
    public let startedAt: Date
    public let endedAt: Date

    public var importedCount: Int { results.compactMap { if case .success = $0 { 1 } else { nil } }.count }
    public var failedCount: Int { results.count - importedCount }
}

public enum ImportEvent {
    case batchStarted(total: Int)
    case itemStarted(filename: String)
    case itemProgress(filename: String, step: String)
    case itemSucceeded(filename: String, id: UUID)
    case itemFailed(filename: String, reason: ImportFailureReason)
    case batchFinished(summary: ImportBatchResult)
}

public enum ExportError: Error {
    case permissionDenied
    case fileNotFound
    case saveFailed(Error)
    case notEnoughSpace(requiredBytes: Int64, availableBytes: Int64)
}
