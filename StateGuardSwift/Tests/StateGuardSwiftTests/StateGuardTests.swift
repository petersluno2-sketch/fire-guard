import XCTest
import StateGuardCore

final class StateGuardTests: XCTestCase {
    private var tempDirectory: URL!

    override func setUpWithError() throws {
        try super.setUpWithError()
        tempDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("StateGuardTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDirectory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let tempDirectory {
            try? FileManager.default.removeItem(at: tempDirectory)
        }
        tempDirectory = nil
        try super.tearDownWithError()
    }

    // (1) Unique, strictly ordered versions under rapid toggles
    func testRapidTogglesProduceUniqueStrictlyOrderedVersions() throws {
        let storeURL = tempDirectory.appendingPathComponent("rapid-toggles.json")
        let store = try TaskStore(fileURL: storeURL, nodeID: "tab-1")
        let created = try store.createItem(title: "Toggle stress item", status: .todo)

        let iterations = 200
        var versions: [HybridTimestamp] = [created.version]
        versions.reserveCapacity(iterations + 1)

        var lastStatus = created.status
        for _ in 0..<iterations {
            let expectedNext = lastStatus.next()
            let updated = try store.toggleStatus(id: created.id)
            XCTAssertEqual(updated.status, expectedNext)
            XCTAssertGreaterThan(updated.version, versions[versions.count - 1])
            versions.append(updated.version)
            lastStatus = updated.status
        }

        XCTAssertEqual(Set(versions).count, versions.count, "Every toggle must receive a unique HLC version.")

        // Reload from disk to confirm persistence preserved the exact latest version and status.
        let reloaded = try TaskStore(fileURL: storeURL, nodeID: "tab-1-reload")
        let persisted = try XCTUnwrap(reloaded.item(id: created.id))
        XCTAssertEqual(persisted.status, lastStatus)
        XCTAssertEqual(persisted.version, versions.last)
    }

    // (2) Concurrent two-instance merge with zero lost updates and identical convergence
    func testConcurrentTwoInstanceMergeHasZeroLostUpdates() throws {
        let storeA = try TaskStore(
            fileURL: tempDirectory.appendingPathComponent("instance-a.json"),
            nodeID: "tab-a"
        )
        let storeB = try TaskStore(
            fileURL: tempDirectory.appendingPathComponent("instance-b.json"),
            nodeID: "tab-b"
        )

        let sharedConflictItem = try storeA.createItem(title: "Initial title", kind: .bug, status: .todo)
        let sharedOtherItem = try storeA.createItem(title: "Shared item", kind: .task, status: .todo)

        // Synchronize baseline state to Tab B before simulating offline/concurrent edits.
        try storeB.mergeSnapshot(storeA.snapshot())

        // Tab A edits
        let addedInA = try storeA.createItem(title: "Added in Tab A", kind: .task)
        let editInA = try storeA.setStatus(id: sharedConflictItem.id, status: .inProgress)

        // Tab B edits concurrently
        let addedInB = try storeB.createItem(title: "Added in Tab B", kind: .bug)
        let updatedOtherInB = try storeB.setStatus(id: sharedOtherItem.id, status: .done)
        let editInB = try storeB.updateItem(id: sharedConflictItem.id) { item in
            item.status = .inReview
            item.title = "Updated in Tab B"
        }

        // Compute the deterministic winner strictly from the HLC total order.
        XCTAssertNotEqual(editInA.version, editInB.version)
        let expectedConflictWinner = editInB.version > editInA.version ? editInB : editInA

        // Merge in both directions to verify zero lost updates and commutative convergence.
        let reportA = try storeA.merge(with: storeB)
        let reportB = try storeB.merge(with: storeA)

        XCTAssertEqual(reportA.insertedCount, 1)
        XCTAssertEqual(reportB.insertedCount, 1)

        XCTAssertEqual(storeA.itemCount, 4)
        XCTAssertEqual(storeB.itemCount, 4)
        XCTAssertEqual(storeA.allItems(), storeB.allItems(), "Both instances must converge to identical state.")

        XCTAssertNotNil(storeA.item(id: addedInA.id))
        XCTAssertNotNil(storeA.item(id: addedInB.id))
        XCTAssertEqual(storeA.item(id: sharedOtherItem.id), updatedOtherInB)
        XCTAssertEqual(storeA.item(id: sharedConflictItem.id), expectedConflictWinner)
        XCTAssertEqual(storeB.item(id: sharedConflictItem.id), expectedConflictWinner)
    }

    // (3) Corrupted JSON recovery
    func testCorruptedJSONRecoveryBacksUpFileAndResetsCleanly() throws {
        let corruptURL = tempDirectory.appendingPathComponent("corrupted.json")
        let corruptPayload = "{ \"schemaVersion\": 1, \"items\": [INVALID_JSON"
        try corruptPayload.write(to: corruptURL, atomically: true, encoding: .utf8)

        let store = try TaskStore(fileURL: corruptURL, nodeID: "recovery-test")
        let report = store.lastLoadReport

        XCTAssertTrue(report.loadedExistingFile)
        XCTAssertTrue(report.recoveredFromCorruption)
        XCTAssertEqual(report.itemCount, 0)

        let backupURL = try XCTUnwrap(report.backupURL, "Corrupted JSON must be quarantined to a backup file.")
        let backupContents = try String(contentsOf: backupURL, encoding: .utf8)
        XCTAssertEqual(backupContents, corruptPayload)

        // Store must now accept normal writes and reload cleanly without triggering recovery again.
        let savedItem = try store.createItem(title: "Healthy entry after recovery")
        let reopened = try TaskStore(fileURL: corruptURL, nodeID: "recovery-verify")
        XCTAssertFalse(reopened.lastLoadReport.recoveredFromCorruption)
        XCTAssertEqual(reopened.item(id: savedItem.id), savedItem)
    }

    // (4) 5,000-item filter benchmark under 50ms with guaranteed non-empty matches
    func testFiveThousandItemFilterUnderFiftyMilliseconds() throws {
        let storeURL = tempDirectory.appendingPathComponent("benchmark-5k.json")
        let store = try TaskStore(fileURL: storeURL, nodeID: "bench-test")

        let statuses = TaskStatus.allCases
        let kinds = TaskKind.allCases
        let priorities = TaskPriority.allCases
        let modules = ["sync", "storage", "auth", "render", "queue"]

        // Offset priority stride by statuses.count so every (status, priority) pair exists,
        // and use coprime moduli for tag (3) and module (5) so combined queries return matches.
        let seeds: [TaskSeed] = (0..<5_000).map { index in
            let module = modules[index % modules.count]
            return TaskSeed(
                title: "Task \(index) in \(module) pipeline",
                details: "Deterministic HLC conflict check for \(module) shard \(index % 13)",
                kind: kinds[index % kinds.count],
                status: statuses[index % statuses.count],
                priority: priorities[(index / statuses.count) % priorities.count],
                tags: [module, index % 3 == 0 ? "p0" : "normal"]
            )
        }
        try store.bulkCreate(seeds)
        XCTAssertEqual(store.itemCount, 5_000)

        let query = TaskQuery(
            status: .inProgress,
            kind: .bug,
            minPriority: .high,
            tag: "p0",
            searchText: "sync"
        )

        let clock = ContinuousClock()
        let start = clock.now
        let matches = store.filter(query)
        let elapsed = start.duration(to: clock.now)
        let elapsedMs = Double(elapsed.components.seconds) * 1_000.0
            + Double(elapsed.components.attoseconds) / 1_000_000_000_000_000.0

        XCTAssertFalse(matches.isEmpty, "Benchmark query must match seeded items.")
        XCTAssertLessThan(
            elapsedMs,
            50.0,
            "5,000-item filter exceeded 50ms budget (took \(String(format: "%.2f", elapsedMs))ms)."
        )
    }
}
