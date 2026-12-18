import Foundation

/// A totally ordered Hybrid Logical Clock (HLC) timestamp.
/// Ordering compares physical milliseconds, then logical counter, then node ID
/// so concurrent writes across separate instances never collide or lose order.
public struct HybridTimestamp: Codable, Equatable, Hashable, Comparable, Sendable, CustomStringConvertible {
    public let physicalMs: Int64
    public let logical: UInt32
    public let nodeID: String

    public init(physicalMs: Int64, logical: UInt32, nodeID: String) {
        self.physicalMs = physicalMs
        self.logical = logical
        self.nodeID = nodeID
    }

    public static let zero = HybridTimestamp(physicalMs: 0, logical: 0, nodeID: "")

    public static func < (lhs: HybridTimestamp, rhs: HybridTimestamp) -> Bool {
        if lhs.physicalMs != rhs.physicalMs {
            return lhs.physicalMs < rhs.physicalMs
        }
        if lhs.logical != rhs.logical {
            return lhs.logical < rhs.logical
        }
        return lhs.nodeID < rhs.nodeID
    }

    public var description: String {
        "\(physicalMs):\(logical)@\(nodeID)"
    }
}

/// Monotonic Hybrid Logical Clock generator scoped to a store instance/tab.
public struct HybridLogicalClock: Sendable {
    public let nodeID: String
    public private(set) var last: HybridTimestamp

    public init(nodeID: String, initialTimestamp: HybridTimestamp = .zero) {
        self.nodeID = nodeID
        self.last = initialTimestamp
    }

    /// Produces a timestamp strictly greater than `last` for a local mutation.
    public mutating func tick(nowMs: Int64 = HybridLogicalClock.currentTimeMs()) -> HybridTimestamp {
        let next: HybridTimestamp
        if nowMs > last.physicalMs {
            next = HybridTimestamp(physicalMs: nowMs, logical: 0, nodeID: nodeID)
        } else {
            let advanced = Self.advance(physicalMs: last.physicalMs, logical: last.logical)
            next = HybridTimestamp(physicalMs: advanced.0, logical: advanced.1, nodeID: nodeID)
        }
        last = next
        return next
    }

    /// Advances the local clock after observing a remote timestamp.
    @discardableResult
    public mutating func receive(
        _ remote: HybridTimestamp,
        nowMs: Int64 = HybridLogicalClock.currentTimeMs()
    ) -> HybridTimestamp {
        let maxPhysical = max(last.physicalMs, remote.physicalMs, nowMs)
        let next: HybridTimestamp

        if maxPhysical == last.physicalMs && maxPhysical == remote.physicalMs {
            let advanced = Self.advance(physicalMs: maxPhysical, logical: max(last.logical, remote.logical))
            next = HybridTimestamp(physicalMs: advanced.0, logical: advanced.1, nodeID: nodeID)
        } else if maxPhysical == last.physicalMs {
            let advanced = Self.advance(physicalMs: maxPhysical, logical: last.logical)
            next = HybridTimestamp(physicalMs: advanced.0, logical: advanced.1, nodeID: nodeID)
        } else if maxPhysical == remote.physicalMs {
            let advanced = Self.advance(physicalMs: maxPhysical, logical: remote.logical)
            next = HybridTimestamp(physicalMs: advanced.0, logical: advanced.1, nodeID: nodeID)
        } else {
            next = HybridTimestamp(physicalMs: maxPhysical, logical: 0, nodeID: nodeID)
        }

        last = next
        return next
    }

    public static func currentTimeMs() -> Int64 {
        Int64((Date().timeIntervalSince1970 * 1_000.0).rounded(.down))
    }

    private static func advance(physicalMs: Int64, logical: UInt32) -> (Int64, UInt32) {
        if logical == UInt32.max {
            return (physicalMs &+ 1, 0)
        }
        return (physicalMs, logical + 1)
    }
}

public enum TaskKind: String, Codable, CaseIterable, Sendable {
    case task
    case bug
}

public enum TaskStatus: String, Codable, CaseIterable, Sendable {
    case todo
    case inProgress
    case inReview
    case done

    public func next() -> TaskStatus {
        switch self {
        case .todo:
            return .inProgress
        case .inProgress:
            return .inReview
        case .inReview:
            return .done
        case .done:
            return .todo
        }
    }
}

public enum TaskPriority: Int, Codable, CaseIterable, Comparable, Sendable {
    case low = 0
    case medium = 1
    case high = 2
    case critical = 3

    public static func < (lhs: TaskPriority, rhs: TaskPriority) -> Bool {
        lhs.rawValue < rhs.rawValue
    }
}

/// Core task/bug record using tombstone deletion and an HLC version stamp.
public struct TaskItem: Codable, Equatable, Identifiable, Sendable {
    public let id: UUID
    public var title: String
    public var details: String
    public var kind: TaskKind
    public var status: TaskStatus
    public var priority: TaskPriority
    public var tags: [String]
    public var isDeleted: Bool
    public var version: HybridTimestamp

    public init(
        id: UUID = UUID(),
        title: String,
        details: String = "",
        kind: TaskKind = .task,
        status: TaskStatus = .todo,
        priority: TaskPriority = .medium,
        tags: [String] = [],
        isDeleted: Bool = false,
        version: HybridTimestamp = .zero
    ) {
        self.id = id
        self.title = title
        self.details = details
        self.kind = kind
        self.status = status
        self.priority = priority
        self.tags = tags
        self.isDeleted = isDeleted
        self.version = version
    }
}

/// Lightweight input value used when seeding or bulk-creating items.
public struct TaskSeed: Sendable {
    public let id: UUID
    public let title: String
    public let details: String
    public let kind: TaskKind
    public let status: TaskStatus
    public let priority: TaskPriority
    public let tags: [String]

    public init(
        id: UUID = UUID(),
        title: String,
        details: String = "",
        kind: TaskKind = .task,
        status: TaskStatus = .todo,
        priority: TaskPriority = .medium,
        tags: [String] = []
    ) {
        self.id = id
        self.title = title
        self.details = details
        self.kind = kind
        self.status = status
        self.priority = priority
        self.tags = tags
    }
}

/// Filter specification evaluated against the store's pre-normalized search index.
public struct TaskQuery: Equatable, Sendable {
    public var status: TaskStatus?
    public var kind: TaskKind?
    public var minPriority: TaskPriority?
    public var tag: String?
    public var searchText: String?
    public var includeDeleted: Bool

    public init(
        status: TaskStatus? = nil,
        kind: TaskKind? = nil,
        minPriority: TaskPriority? = nil,
        tag: String? = nil,
        searchText: String? = nil,
        includeDeleted: Bool = false
    ) {
        self.status = status
        self.kind = kind
        self.minPriority = minPriority
        self.tag = tag
        self.searchText = searchText
        self.includeDeleted = includeDeleted
    }
}

/// Serialized JSON envelope stored on disk.
public struct StoreSnapshot: Codable, Equatable, Sendable {
    public let schemaVersion: Int
    public var lastClock: HybridTimestamp
    public var items: [TaskItem]

    public init(schemaVersion: Int = 1, lastClock: HybridTimestamp, items: [TaskItem]) {
        self.schemaVersion = schemaVersion
        self.lastClock = lastClock
        self.items = items
    }
}

/// Metadata describing what happened when the store loaded its backing JSON file.
public struct StoreLoadReport: Equatable, Sendable {
    public let loadedExistingFile: Bool
    public let recoveredFromCorruption: Bool
    public let backupURL: URL?
    public let itemCount: Int
    public let errorDescription: String?

    public init(
        loadedExistingFile: Bool,
        recoveredFromCorruption: Bool,
        backupURL: URL?,
        itemCount: Int,
        errorDescription: String?
    ) {
        self.loadedExistingFile = loadedExistingFile
        self.recoveredFromCorruption = recoveredFromCorruption
        self.backupURL = backupURL
        self.itemCount = itemCount
        self.errorDescription = errorDescription
    }
}

/// Outcome summary returned after merging another snapshot or store instance.
public struct MergeReport: Equatable, Sendable {
    public let insertedCount: Int
    public let updatedCount: Int
    public let keptLocalCount: Int
    public let unchangedCount: Int

    public var totalItemsExamined: Int {
        insertedCount + updatedCount + keptLocalCount + unchangedCount
    }

    public init(
        insertedCount: Int,
        updatedCount: Int,
        keptLocalCount: Int,
        unchangedCount: Int
    ) {
        self.insertedCount = insertedCount
        self.updatedCount = updatedCount
        self.keptLocalCount = keptLocalCount
        self.unchangedCount = unchangedCount
    }
}

public enum TaskStoreError: LocalizedError, Sendable {
    case itemNotFound(UUID)
    case backupFailed(source: URL, destination: URL, reason: String)
    case fileLockFailed(url: URL, errorCode: Int32)

    public var errorDescription: String? {
        switch self {
        case .itemNotFound(let id):
            return "Task item not found for id: \(id.uuidString)"
        case .backupFailed(let source, let destination, let reason):
            return "Failed to back up corrupted store from \(source.path) to \(destination.path): \(reason)"
        case .fileLockFailed(let url, let errorCode):
            return "Failed to acquire file lock at \(url.path) (errno: \(errorCode))"
        }
    }
}
