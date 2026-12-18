import Foundation
import StateGuardCore

private func durationToMilliseconds(_ duration: Duration) -> Double {
    let components = duration.components
    return Double(components.seconds) * 1_000.0
        + Double(components.attoseconds) / 1_000_000_000_000_000.0
}

private func runDemo() throws -> Bool {
    let fileManager = FileManager.default
    let workspace = fileManager.temporaryDirectory
        .appendingPathComponent("StateGuardSwift-Demo-\(UUID().uuidString)")
    defer {
        try? fileManager.removeItem(at: workspace)
    }
    try fileManager.createDirectory(at: workspace, withIntermediateDirectories: true)

    var allPassed = true

    print("=== StateGuardSwift Verification Demo ===")

    // 1. Rapid status toggles with strictly ordered HLC versions and expected final status
    let toggleStore = try TaskStore(
        fileURL: workspace.appendingPathComponent("toggles.json"),
        nodeID: "tab-primary"
    )
    let target = try toggleStore.createItem(title: "Fix storage race", kind: .bug, priority: .critical)

    let toggleCount = 201
    var versions: [HybridTimestamp] = [target.version]
    versions.reserveCapacity(toggleCount + 1)

    var expectedStatus = target.status
    for _ in 0..<toggleCount {
        expectedStatus = expectedStatus.next()
        let updated = try toggleStore.toggleStatus(id: target.id)
        versions.append(updated.version)
    }

    let strictlyOrdered = zip(versions, versions.dropFirst()).allSatisfy { $0 < $1 }
    let uniqueVersions = Set(versions).count == versions.count
    let finalStatus = toggleStore.item(id: target.id)?.status
    let statusMatches = finalStatus == expectedStatus
    let togglePass = strictlyOrdered && uniqueVersions && statusMatches
    allPassed = allPassed && togglePass
    print("[1] Rapid toggles (\(toggleCount)x): unique=\(uniqueVersions), ordered=\(strictlyOrdered), statusMatches=\(statusMatches) (\(String(describing: finalStatus))) -> \(togglePass ? "PASS" : "FAIL")")

    // 2. Concurrent two-instance merge with zero lost updates
    let tabA = try TaskStore(
        fileURL: workspace.appendingPathComponent("tab-a.json"),
        nodeID: "tab-a"
    )
    let sharedA = try tabA.createItem(title: "Shared Task A", kind: .bug, priority: .high)
    let sharedB = try tabA.createItem(title: "Shared Task B", kind: .task, priority: .medium)

    let tabB = try TaskStore(
        fileURL: workspace.appendingPathComponent("tab-b.json"),
        nodeID: "tab-b"
    )
    try tabB.mergeSnapshot(tabA.snapshot())

    // Simulate concurrent edits on separate tabs
    let tabAOnly = try tabA.createItem(title: "Tab A new task")
    let editA = try tabA.setStatus(id: sharedA.id, status: .inProgress)

    let tabBOnly = try tabB.createItem(title: "Tab B new bug", kind: .bug)
    _ = try tabB.setStatus(id: sharedB.id, status: .done)
    let editB = try tabB.updateItem(id: sharedA.id) { item in
        item.status = .inReview
        item.title = "Shared Task A (Tab B edit)"
    }

    // Determine the expected LWW winner directly from the HLC total order
    let expectedWinner = editB.version > editA.version ? editB : editA

    let mergeReportA = try tabA.merge(with: tabB)
    let mergeReportB = try tabB.merge(with: tabA)

    let converged = tabA.allItems() == tabB.allItems()
    let hasAllFour = tabA.item(id: sharedA.id) != nil
        && tabA.item(id: sharedB.id) != nil
        && tabA.item(id: tabAOnly.id) != nil
        && tabA.item(id: tabBOnly.id) != nil
    let correctWinner = tabA.item(id: sharedA.id) == expectedWinner
        && tabB.item(id: sharedA.id) == expectedWinner
    let mergePass = converged && hasAllFour && correctWinner
    allPassed = allPassed && mergePass
    print("[2] Two-instance merge: converged=\(converged), items=\(tabA.itemCount), winnerVersion=\(expectedWinner.version), aReport(+\(mergeReportA.insertedCount)/~\(mergeReportA.updatedCount)), bReport(+\(mergeReportB.insertedCount)/~\(mergeReportB.updatedCount)) -> \(mergePass ? "PASS" : "FAIL")")

    // 3. Corrupted JSON recovery
    let corruptURL = workspace.appendingPathComponent("corrupt.json")
    try "{ \"items\": [broken json ".write(to: corruptURL, atomically: true, encoding: .utf8)

    let recoveredStore = try TaskStore(fileURL: corruptURL, nodeID: "recovery-node")
    let report = recoveredStore.lastLoadReport
    let backupExists = report.backupURL.map { fileManager.fileExists(atPath: $0.path) } ?? false
    _ = try recoveredStore.createItem(title: "Post-recovery item")
    let recoveryPass = report.recoveredFromCorruption && backupExists && recoveredStore.itemCount == 1
    allPassed = allPassed && recoveryPass
    print("[3] Corrupted JSON recovery: recovered=\(report.recoveredFromCorruption), backupSaved=\(backupExists) -> \(recoveryPass ? "PASS" : "FAIL")")

    // 4. 5,000-item filter benchmark (< 50ms) with non-empty verified matches
    let benchStore = try TaskStore(
        fileURL: workspace.appendingPathComponent("bench-5k.json"),
        nodeID: "bench-node"
    )
    let priorities = TaskPriority.allCases
    let statuses = TaskStatus.allCases
    let kinds = TaskKind.allCases
    let modules = ["sync", "storage", "auth", "render", "queue"]

    // Offset priority stride by statuses.count so every (status, priority) pair is represented.
    // Note: index % 4 == 1 gives .inProgress AND odd index (.bug); (index / 4) % 4 covers all priorities;
    // index % 3 == 0 gives "regression"; index % 5 == 0 gives "sync". (e.g., index 45 and 105 match.)
    let seeds: [TaskSeed] = (0..<5_000).map { index in
        let module = modules[index % modules.count]
        return TaskSeed(
            title: "Item #\(index) \(module) state mutation handler",
            details: "Verify deterministic merge behavior for \(module) worker \(index % 17)",
            kind: kinds[index % kinds.count],
            status: statuses[index % statuses.count],
            priority: priorities[(index / statuses.count) % priorities.count],
            tags: [module, index % 3 == 0 ? "regression" : "backlog"]
        )
    }
    try benchStore.bulkCreate(seeds)

    let query = TaskQuery(
        status: .inProgress,
        kind: .bug,
        minPriority: .high,
        tag: "regression",
        searchText: "sync"
    )

    let clock = ContinuousClock()
    let coldStart = clock.now
    let coldMatches = benchStore.filter(query)
    let coldMs = durationToMilliseconds(coldStart.duration(to: clock.now))

    let warmStart = clock.now
    let warmMatches = benchStore.filter(query)
    let warmMs = durationToMilliseconds(warmStart.duration(to: clock.now))

    let benchPass = !warmMatches.isEmpty
        && coldMatches.count == warmMatches.count
        && coldMs < 50.0
        && warmMs < 50.0
    allPassed = allPassed && benchPass
    print(String(format: "[4] 5,000-item filter: matches=%d, cold=%.2fms, warm=%.2fms (limit < 50.00ms) -> %@",
                 warmMatches.count, coldMs, warmMs, benchPass ? "PASS" : "FAIL"))

    print("=== Overall: \(allPassed ? "ALL CHECKS PASSED" : "FAILED") ===")
    return allPassed
}

do {
    let passed = try runDemo()
    exit(passed ? 0 : 1)
} catch {
    fputs("Error: \(error.localizedDescription)\n", stderr)
    exit(1)
}
