import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// Thread-safe, JSON-backed task/bug store featuring:
/// - Hybrid Logical Clock (HLC) versioning for strictly ordered rapid updates
/// - Deterministic per-item LWW merging across concurrent instances
/// - Advisory `flock` sidecar locking for multi-instance shared-file safety
/// - Automatic quarantine-and-reset recovery for corrupted JSON files (never clobbers if backup fails)
/// - Pre-indexed byte-level filtering tuned for 5,000+ items well under 50ms
public final class TaskStore: @unchecked Sendable {
    private struct SearchEntry {
        let item: TaskItem
        let searchBlobUTF8: [UInt8]
        let tagsLowerUTF8: [[UInt8]]
    }

    public let fileURL: URL
    public let nodeID: String
    public let mergeOnWrite: Bool

    private let lockFileURL: URL
    private let lock = NSLock()
    private let encoder: JSONEncoder
    private let decoder = JSONDecoder()

    private var clock: HybridLogicalClock
    private var itemsByID: [UUID: TaskItem] = [:]
    private var cacheDirty = true
    private var cachedActiveAll: [SearchEntry] = []
    private var cachedActiveByStatus: [TaskStatus: [SearchEntry]] = [:]
    private var cachedDeleted: [SearchEntry] = []
    private var internalLoadReport = StoreLoadReport(
        loadedExistingFile: false,
        recoveredFromCorruption: false,
        backupURL: nil,
        itemCount: 0,
        errorDescription: nil
    )

    public init(
        fileURL: URL,
        nodeID: String = "node-\(UUID().uuidString.prefix(8))",
        mergeOnWrite: Bool = true,
        prettyPrint: Bool = false
    ) throws {
        self.fileURL = fileURL
        self.lockFileURL = fileURL.deletingLastPathComponent()
            .appendingPathComponent(".\(fileURL.lastPathComponent).lock")
        self.nodeID = nodeID
        self.mergeOnWrite = mergeOnWrite
        self.clock = HybridLogicalClock(nodeID: nodeID)

        let configuredEncoder = JSONEncoder()
        if prettyPrint {
            configuredEncoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        } else {
            configuredEncoder.outputFormatting = [.sortedKeys]
        }
        self.encoder = configuredEncoder

        let directoryURL = fileURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directoryURL, withIntermediateDirectories: true)

        try loadOrRecoverUnlocked()
    }

    public var lastLoadReport: StoreLoadReport {
        withLock { internalLoadReport }
    }

    public var lastTimestamp: HybridTimestamp {
        withLock { clock.last }
    }

    public var itemCount: Int {
        withLock {
            rebuildCacheIfNeededUnlocked()
            return cachedActiveAll.count
        }
    }

    public func item(id: UUID) -> TaskItem? {
        withLock { itemsByID[id] }
    }

    public func allItems(includeDeleted: Bool = false) -> [TaskItem] {
        withLock {
            rebuildCacheIfNeededUnlocked()
            if includeDeleted {
                return (cachedActiveAll + cachedDeleted)
                    .sorted(by: Self.entrySortComparator)
                    .map(\.item)
            }
            return cachedActiveAll.map(\.item)
        }
    }

    public func snapshot() -> StoreSnapshot {
        withLock { makeSnapshotUnlocked() }
    }

    @discardableResult
    public func createItem(
        id: UUID = UUID(),
        title: String,
        details: String = "",
        kind: TaskKind = .task,
        status: TaskStatus = .todo,
        priority: TaskPriority = .medium,
        tags: [String] = []
    ) throws -> TaskItem {
        try withLock {
            let version = clock.tick()
            let item = TaskItem(
                id: id,
                title: title,
                details: details,
                kind: kind,
                status: status,
                priority: priority,
                tags: tags,
                isDeleted: false,
                version: version
            )
            itemsByID[id] = item
            cacheDirty = true
            try persistUnlocked()
            return item
        }
    }

    @discardableResult
    public func bulkCreate(_ seeds: [TaskSeed]) throws -> [TaskItem] {
        try withLock {
            var created: [TaskItem] = []
            created.reserveCapacity(seeds.count)

            for seed in seeds {
                let version = clock.tick()
                let item = TaskItem(
                    id: seed.id,
                    title: seed.title,
                    details: seed.details,
                    kind: seed.kind,
                    status: seed.status,
                    priority: seed.priority,
                    tags: seed.tags,
                    isDeleted: false,
                    version: version
                )
                itemsByID[seed.id] = item
                created.append(item)
            }

            cacheDirty = true
            try persistUnlocked()
            return created
        }
    }

    @discardableResult
    public func updateItem(
        id: UUID,
        mutate: (inout TaskItem) -> Void
    ) throws -> TaskItem {
        try withLock {
            guard var current = itemsByID[id] else {
                throw TaskStoreError.itemNotFound(id)
            }
            mutate(&current)
            current.version = clock.tick()
            itemsByID[id] = current
            cacheDirty = true
            try persistUnlocked()
            return current
        }
    }

    @discardableResult
    public func toggleStatus(id: UUID) throws -> TaskItem {
        try updateItem(id: id) { item in
            item.status = item.status.next()
        }
    }

    @discardableResult
    public func setStatus(id: UUID, status: TaskStatus) throws -> TaskItem {
        try updateItem(id: id) { item in
            item.status = status
        }
    }

    @discardableResult
    public func deleteItem(id: UUID) throws -> TaskItem {
        try updateItem(id: id) { item in
            item.isDeleted = true
        }
    }

    /// Deterministically merges another store instance into this store without lock-order deadlock.
    @discardableResult
    public func merge(with other: TaskStore) throws -> MergeReport {
        let remoteSnapshot = other.snapshot()
        return try mergeSnapshot(remoteSnapshot)
    }

    /// Deterministically merges an external snapshot into this store and persists atomically.
    @discardableResult
    public func mergeSnapshot(_ remoteSnapshot: StoreSnapshot) throws -> MergeReport {
        try withLock {
            let report = mergeSnapshotUnlocked(remoteSnapshot)
            cacheDirty = true
            try persistUnlocked()
            return report
        }
    }

    /// Re-reads the backing JSON file from disk under the sidecar file lock and merges updates into memory.
    @discardableResult
    public func reloadAndMergeFromDisk() throws -> MergeReport {
        try withLock {
            let diskSnapshot: StoreSnapshot? = try withFileLock {
                guard FileManager.default.fileExists(atPath: fileURL.path) else {
                    return nil
                }
                let data = try Data(contentsOf: fileURL)
                return try decoder.decode(StoreSnapshot.self, from: data)
            }

            guard let diskSnapshot else {
                return MergeReport(insertedCount: 0, updatedCount: 0, keptLocalCount: 0, unchangedCount: 0)
            }

            let report = mergeSnapshotUnlocked(diskSnapshot)
            cacheDirty = true
            return report
        }
    }

    /// Evaluates a compound query using pre-indexed, pre-lowercased UTF-8 search entries.
    public func filter(_ query: TaskQuery = TaskQuery()) -> [TaskItem] {
        withLock {
            rebuildCacheIfNeededUnlocked()

            let candidates: [SearchEntry]
            if query.includeDeleted {
                candidates = (cachedActiveAll + cachedDeleted).sorted(by: Self.entrySortComparator)
            } else if let status = query.status {
                candidates = cachedActiveByStatus[status] ?? []
            } else {
                candidates = cachedActiveAll
            }

            let tagNeedle = query.tag.flatMap { raw -> [UInt8]? in
                let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty else { return nil }
                var bytes: [UInt8] = []
                Self.appendLowercasedUTF8(trimmed, to: &bytes)
                return bytes
            }

            let searchNeedle = query.searchText.flatMap { raw -> [UInt8]? in
                let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty else { return nil }
                var bytes: [UInt8] = []
                Self.appendLowercasedUTF8(trimmed, to: &bytes)
                return bytes
            }

            let hasStatusFilter = query.includeDeleted && query.status != nil
            var matches: [TaskItem] = []
            matches.reserveCapacity(min(candidates.count, 256))

            for entry in candidates {
                let item = entry.item

                if hasStatusFilter && item.status != query.status {
                    continue
                }
                if let kind = query.kind, item.kind != kind {
                    continue
                }
                if let minPriority = query.minPriority, item.priority < minPriority {
                    continue
                }
                if let tagNeedle, !entry.tagsLowerUTF8.contains(tagNeedle) {
                    continue
                }
                if let searchNeedle, !Self.bytes(entry.searchBlobUTF8, contain: searchNeedle) {
                    continue
                }

                matches.append(item)
            }

            return matches
        }
    }

    // MARK: - Persistence, Locking & Recovery

    private func loadOrRecoverUnlocked() throws {
        try withFileLock {
            guard FileManager.default.fileExists(atPath: fileURL.path) else {
                itemsByID = [:]
                cacheDirty = true
                internalLoadReport = StoreLoadReport(
                    loadedExistingFile: false,
                    recoveredFromCorruption: false,
                    backupURL: nil,
                    itemCount: 0,
                    errorDescription: nil
                )
                return
            }

            do {
                let data = try Data(contentsOf: fileURL)
                let snapshot = try decoder.decode(StoreSnapshot.self, from: data)
                itemsByID = [:]
                _ = mergeSnapshotUnlocked(snapshot)
                cacheDirty = true
                internalLoadReport = StoreLoadReport(
                    loadedExistingFile: true,
                    recoveredFromCorruption: false,
                    backupURL: nil,
                    itemCount: itemsByID.count,
                    errorDescription: nil
                )
            } catch {
                // Propagates backup failure so the original corrupt file is never overwritten.
                let backupURL = try quarantineCorruptFileUnlocked()
                itemsByID = [:]
                clock = HybridLogicalClock(nodeID: nodeID)
                cacheDirty = true
                try writeSnapshotAtomicallyUnlocked(makeSnapshotUnlocked())
                internalLoadReport = StoreLoadReport(
                    loadedExistingFile: true,
                    recoveredFromCorruption: true,
                    backupURL: backupURL,
                    itemCount: 0,
                    errorDescription: error.localizedDescription
                )
            }
        }
    }

    private func persistUnlocked() throws {
        try withFileLock {
            if mergeOnWrite && FileManager.default.fileExists(atPath: fileURL.path) {
                do {
                    let data = try Data(contentsOf: fileURL)
                    let diskSnapshot = try decoder.decode(StoreSnapshot.self, from: data)
                    _ = mergeSnapshotUnlocked(diskSnapshot)
                    cacheDirty = true
                } catch {
                    // Propagates backup failure so the original corrupt file is never overwritten.
                    let backupURL = try quarantineCorruptFileUnlocked()
                    internalLoadReport = StoreLoadReport(
                        loadedExistingFile: true,
                        recoveredFromCorruption: true,
                        backupURL: backupURL,
                        itemCount: itemsByID.count,
                        errorDescription: error.localizedDescription
                    )
                }
            }

            try writeSnapshotAtomicallyUnlocked(makeSnapshotUnlocked())
        }
    }

    private func writeSnapshotAtomicallyUnlocked(_ snapshot: StoreSnapshot) throws {
        let data = try encoder.encode(snapshot)
        try data.write(to: fileURL, options: .atomic)
    }

    private func quarantineCorruptFileUnlocked() throws -> URL {
        let fileManager = FileManager.default
        let timestamp = HybridLogicalClock.currentTimeMs()
        let suffix = UUID().uuidString.prefix(8)
        let backupName = "\(fileURL.lastPathComponent).corrupt-\(timestamp)-\(suffix).bak"
        let backupURL = fileURL.deletingLastPathComponent().appendingPathComponent(backupName)

        guard fileManager.fileExists(atPath: fileURL.path) else {
            throw TaskStoreError.backupFailed(
                source: fileURL,
                destination: backupURL,
                reason: "Corrupted file disappeared before backup."
            )
        }

        do {
            try fileManager.moveItem(at: fileURL, to: backupURL)
            return backupURL
        } catch {
            throw TaskStoreError.backupFailed(
                source: fileURL,
                destination: backupURL,
                reason: error.localizedDescription
            )
        }
    }

    private func makeSnapshotUnlocked() -> StoreSnapshot {
        let sortedItems = itemsByID.values.sorted { lhs, rhs in
            lhs.id.uuidString < rhs.id.uuidString
        }
        return StoreSnapshot(schemaVersion: 1, lastClock: clock.last, items: sortedItems)
    }

    /// Acquires an exclusive advisory lock on a persistent sidecar file so atomic renames
    /// on `fileURL` never split concurrent `TaskStore` instances onto different inodes.
    private func withFileLock<T>(_ body: () throws -> T) throws -> T {
        let fd = open(lockFileURL.path, O_CREAT | O_RDWR, mode_t(S_IRUSR | S_IWUSR))
        guard fd >= 0 else {
            throw TaskStoreError.fileLockFailed(url: lockFileURL, errorCode: errno)
        }

        var locked = false
        defer {
            if locked {
                _ = flock(fd, LOCK_UN)
            }
            close(fd)
        }

        while flock(fd, LOCK_EX) != 0 {
            if errno == EINTR {
                continue
            }
            throw TaskStoreError.fileLockFailed(url: lockFileURL, errorCode: errno)
        }
        locked = true

        return try body()
    }

    // MARK: - Deterministic Merge

    private func mergeSnapshotUnlocked(_ remoteSnapshot: StoreSnapshot) -> MergeReport {
        var inserted = 0
        var updated = 0
        var keptLocal = 0
        var unchanged = 0
        var maxRemoteTimestamp = remoteSnapshot.lastClock

        for remoteItem in remoteSnapshot.items {
            if remoteItem.version > maxRemoteTimestamp {
                maxRemoteTimestamp = remoteItem.version
            }

            guard let localItem = itemsByID[remoteItem.id] else {
                itemsByID[remoteItem.id] = remoteItem
                inserted += 1
                continue
            }

            if remoteItem.version > localItem.version {
                itemsByID[remoteItem.id] = remoteItem
                updated += 1
            } else if remoteItem.version < localItem.version {
                keptLocal += 1
            } else if remoteItem == localItem {
                unchanged += 1
            } else if Self.tieBreakRemoteWins(local: localItem, remote: remoteItem) {
                itemsByID[remoteItem.id] = remoteItem
                updated += 1
            } else {
                keptLocal += 1
            }
        }

        // Advance the local HLC at most once, and only when the merged state is strictly newer
        // than what this instance has already produced or observed (avoids inflating logical counters
        // during self-writes or re-reading older snapshots).
        if maxRemoteTimestamp > clock.last {
            clock.receive(maxRemoteTimestamp)
        }

        return MergeReport(
            insertedCount: inserted,
            updatedCount: updated,
            keptLocalCount: keptLocal,
            unchangedCount: unchanged
        )
    }

    /// Commutative, deterministic tie-breaker if two synthetic items share an identical HLC timestamp.
    private static func tieBreakRemoteWins(local: TaskItem, remote: TaskItem) -> Bool {
        if local.isDeleted != remote.isDeleted {
            return remote.isDeleted
        }
        if local.status.rawValue != remote.status.rawValue {
            return remote.status.rawValue > local.status.rawValue
        }
        if local.priority != remote.priority {
            return remote.priority > local.priority
        }
        if local.title != remote.title {
            return remote.title > local.title
        }
        return remote.details > local.details
    }

    // MARK: - Search Index Cache

    private func rebuildCacheIfNeededUnlocked() {
        guard cacheDirty else { return }

        var activeAll: [SearchEntry] = []
        activeAll.reserveCapacity(itemsByID.count)

        var deleted: [SearchEntry] = []
        var byStatus: [TaskStatus: [SearchEntry]] = [:]
        for status in TaskStatus.allCases {
            byStatus[status] = []
        }

        for item in itemsByID.values {
            let entry = Self.buildSearchEntry(for: item)
            if item.isDeleted {
                deleted.append(entry)
            } else {
                activeAll.append(entry)
            }
        }

        activeAll.sort(by: Self.entrySortComparator)
        deleted.sort(by: Self.entrySortComparator)

        for entry in activeAll {
            byStatus[entry.item.status, default: []].append(entry)
        }

        cachedActiveAll = activeAll
        cachedActiveByStatus = byStatus
        cachedDeleted = deleted
        cacheDirty = false
    }

    private static func buildSearchEntry(for item: TaskItem) -> SearchEntry {
        var blob: [UInt8] = []
        blob.reserveCapacity(item.title.utf8.count + item.details.utf8.count + 32)

        appendLowercasedUTF8(item.title, to: &blob)
        blob.append(0x00)
        appendLowercasedUTF8(item.details, to: &blob)

        var tagsLower: [[UInt8]] = []
        tagsLower.reserveCapacity(item.tags.count)

        for tag in item.tags {
            var tagBytes: [UInt8] = []
            tagBytes.reserveCapacity(tag.utf8.count)
            appendLowercasedUTF8(tag, to: &tagBytes)
            tagsLower.append(tagBytes)

            blob.append(0x00)
            blob.append(contentsOf: tagBytes)
        }

        return SearchEntry(item: item, searchBlobUTF8: blob, tagsLowerUTF8: tagsLower)
    }

    private static func entrySortComparator(_ lhs: SearchEntry, _ rhs: SearchEntry) -> Bool {
        if lhs.item.version != rhs.item.version {
            return lhs.item.version > rhs.item.version
        }
        return lhs.item.id.uuidString < rhs.item.id.uuidString
    }

    private static func appendLowercasedUTF8(_ string: String, to buffer: inout [UInt8]) {
        let utf8 = string.utf8
        if utf8.allSatisfy({ $0 < 0x80 }) {
            for byte in utf8 {
                buffer.append((byte >= 0x41 && byte <= 0x5A) ? (byte + 0x20) : byte)
            }
        } else {
            buffer.append(contentsOf: string.lowercased().utf8)
        }
    }

    private static func bytes(_ haystack: [UInt8], contain needle: [UInt8]) -> Bool {
        let needleCount = needle.count
        if needleCount == 0 { return true }
        let haystackCount = haystack.count
        if needleCount > haystackCount { return false }

        let first = needle[0]
        let limit = haystackCount - needleCount
        var index = 0

        while index <= limit {
            if haystack[index] == first {
                var matched = true
                var offset = 1
                while offset < needleCount {
                    if haystack[index + offset] != needle[offset] {
                        matched = false
                        break
                    }
                    offset += 1
                }
                if matched {
                    return true
                }
            }
            index += 1
        }

        return false
    }

    private func withLock<T>(_ body: () throws -> T) rethrows -> T {
        lock.lock()
        defer { lock.unlock() }
        return try body()
    }
}
