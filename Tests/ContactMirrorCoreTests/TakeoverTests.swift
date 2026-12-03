import XCTest
@testable import ContactMirrorCore

/// Two Macs: each has its own iCloud *view* (here the same mock, with Mac-specific IDs being
/// irrelevant for tasks) and its own state file. Mac A syncs; Mac B only observes; then A goes
/// away, the user edits things, and B takes over.
final class TakeoverTests: XCTestCase {
    func tmp() -> URL { FileManager.default.temporaryDirectory.appendingPathComponent("to-\(UUID()).json") }

    func testTakeoverAfterObservingHasNoDuplicates() async throws {
        let g = GenericMock<TaskRecord>("g"), c = GenericMock<TaskRecord>("c")
        let a = SyncEngine<TaskRecord>(google: g, icloud: c, stateURL: tmp(), what: "tasks")
        let b = SyncEngine<TaskRecord>(google: g, icloud: c, stateURL: tmp(), what: "tasks")
        for i in 0..<20 { g.add(TaskRecord(title: "task \(i)")) }
        try await a.sync()          // leader copies everything to iCloud
        try await b.observe()       // standby learns the links
        // Leader is gone; meanwhile the user edits on the iPhone (iCloud):
        let cid = c.order.first { c.items[$0]?.title == "task 3" }!
        c.items[cid]!.completed = true
        let rid = c.order.first { c.items[$0]?.title == "task 5" }!
        c.items[rid]!.title = "task 5 (renamed)"
        let r = try await b.sync()  // standby takes over
        XCTAssertEqual(r.createdInGoogle + r.createdInICloud, 0, "duplicates created: \(r)")
        XCTAssertEqual(g.records.count, 20)
        XCTAssertTrue(g.records.contains { $0.title == "task 3" && $0.completed })
        XCTAssertTrue(g.records.contains { $0.title == "task 5 (renamed)" })
    }

    func testWithoutObservingTheSameScenarioDuplicates() async throws {
        // Documents why observe() exists: a cold Mac can't tell edits from new items.
        let g = GenericMock<TaskRecord>("g"), c = GenericMock<TaskRecord>("c")
        let a = SyncEngine<TaskRecord>(google: g, icloud: c, stateURL: tmp(), what: "tasks")
        let b = SyncEngine<TaskRecord>(google: g, icloud: c, stateURL: tmp(), what: "tasks")
        for i in 0..<20 { g.add(TaskRecord(title: "task \(i)")) }
        try await a.sync()
        let cid = c.order.first { c.items[$0]?.title == "task 3" }!
        c.items[cid]!.completed = true
        var o = SyncOptions(); o.allowMassDeletionFor = ["tasks"]
        let r = try await b.sync(options: o)
        XCTAssertGreaterThan(r.createdInGoogle + r.createdInICloud, 0)
    }

    func testObserveDoesNotAbsorbUnsyncedChanges() async throws {
        let g = GenericMock<TaskRecord>("g"), c = GenericMock<TaskRecord>("c")
        let a = SyncEngine<TaskRecord>(google: g, icloud: c, stateURL: tmp(), what: "tasks")
        let b = SyncEngine<TaskRecord>(google: g, icloud: c, stateURL: tmp(), what: "tasks")
        let gid = g.add(TaskRecord(title: "buy milk"))
        try await a.sync()
        try await b.observe()
        g.items[gid]!.notes = "2%"          // edited in Google, leader hasn't synced yet
        try await b.observe()                // standby must NOT treat this as synced
        let r = try await b.sync()           // takeover
        XCTAssertEqual(r.updatedICloud, 1)
        XCTAssertEqual(c.records.first?.notes, "2%")
    }

    func testObserveNeverWrites() async throws {
        let g = GenericMock<TaskRecord>("g"), c = GenericMock<TaskRecord>("c")
        g.add(TaskRecord(title: "only in google"))
        c.add(TaskRecord(title: "only in icloud"))
        let b = SyncEngine<TaskRecord>(google: g, icloud: c, stateURL: tmp(), what: "tasks")
        try await b.observe()
        XCTAssertEqual(g.records.count, 1)
        XCTAssertEqual(c.records.count, 1)
    }

    func testDeletionWhileLeaderAwayPropagatesAfterTakeover() async throws {
        let g = GenericMock<TaskRecord>("g"), c = GenericMock<TaskRecord>("c")
        let st = tmp()
        let a = SyncEngine<TaskRecord>(google: g, icloud: c, stateURL: tmp(), what: "tasks")
        let b = SyncEngine<TaskRecord>(google: g, icloud: c, stateURL: st, what: "tasks")
        for i in 0..<10 { g.add(TaskRecord(title: "t\(i)")) }
        try await a.sync()
        try await b.observe()
        let cid = c.order.first { c.items[$0]?.title == "t4" }!
        c.items[cid] = nil                   // deleted on the iPhone
        let r = try await b.sync()
        XCTAssertEqual(r.deletedFromGoogle, 1)
        XCTAssertEqual(r.createdInICloud, 0, "deleted item came back")
    }
}
