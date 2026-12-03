import XCTest
@testable import ContactMirrorCore

final class CoordinatorTests: XCTestCase {
    let now = Date()
    func dev(_ name: String, preferred: Bool, seen: TimeInterval = 0) -> Coordination.Device {
        .init(name: name, lastSeen: now.addingTimeInterval(-seen), preferred: preferred, version: "1")
    }
    func state(leader: String?, leaseIn: TimeInterval = 1800, lastSyncAgo: TimeInterval = 3600, syncing: Bool = false,
               handover: String? = nil) -> Coordination {
        var c = Coordination()
        c.leaderID = leader; c.leaderName = leader
        c.leaseUntil = now.addingTimeInterval(leaseIn)
        c.lastSync = now.addingTimeInterval(-lastSyncAgo)
        c.syncingSince = syncing ? now.addingTimeInterval(-30) : nil
        c.handoverTo = handover
        c.devices = ["mini": dev("mini", preferred: true), "laptop": dev("laptop", preferred: false)]
        return c
    }
    func d(_ c: Coordination, _ me: String, preferred: Bool, running: TimeInterval = 3600, force: Bool = false,
           observed: TimeInterval? = 0) -> CoordinatorPolicy.Decision {
        CoordinatorPolicy.decide(c, me: me, preferred: preferred, now: now, runningSince: now.addingTimeInterval(-running), force: force,
                                 observedAt: observed.map { now.addingTimeInterval(-$0) })
    }

    func testNoHandoverRequestUntilCaughtUpWithLeader() {
        // Leader synced an hour ago; we last looked two hours ago → look again first.
        XCTAssertEqual(d(state(leader: "laptop"), "mini", preferred: true, observed: 7200), .standby)
        XCTAssertEqual(d(state(leader: "laptop"), "mini", preferred: true, observed: nil), .standby)
    }

    func testFirstMacClaims() { XCTAssertEqual(d(state(leader: nil), "laptop", preferred: false), .claim) }
    func testLeaderKeepsLeading() { XCTAssertEqual(d(state(leader: "laptop"), "laptop", preferred: false), .lead) }
    func testFollowerWaitsWhileLeaseValid() { XCTAssertEqual(d(state(leader: "mini"), "laptop", preferred: false), .standby) }
    func testFollowerTakesOverAbandonedLease() {
        XCTAssertEqual(d(state(leader: "mini", leaseIn: -60), "laptop", preferred: false), .claim)
    }
    func testJustWokenMacWaitsForICloudToSettle() {
        XCTAssertEqual(d(state(leader: "mini", leaseIn: -60), "laptop", preferred: false, running: 60), .standby)
    }
    func testNoTakeoverRightAfterLeaderSynced() {
        XCTAssertEqual(d(state(leader: "mini", leaseIn: -60, lastSyncAgo: 120), "laptop", preferred: false), .standby)
    }
    func testPreferredMacAsksInsteadOfGrabbing() {
        XCTAssertEqual(d(state(leader: "laptop"), "mini", preferred: true), .requestHandover)
        XCTAssertEqual(d(state(leader: "laptop", handover: "mini"), "mini", preferred: true), .standby)
    }
    func testLeaderHandsOverWhenQuiet() {
        XCTAssertEqual(d(state(leader: "laptop", handover: "mini"), "laptop", preferred: false), .yield(to: "mini"))
    }
    func testLeaderDoesNotHandOverMidSyncOrRightAfterSync() {
        XCTAssertEqual(d(state(leader: "laptop", syncing: true, handover: "mini"), "laptop", preferred: false), .lead)
        XCTAssertEqual(d(state(leader: "laptop", lastSyncAgo: 60, handover: "mini"), "laptop", preferred: false), .lead)
    }
    func testNonPreferredNeverTakesLiveLeaseFromPreferred() {
        XCTAssertEqual(d(state(leader: "mini"), "laptop", preferred: false), .standby)
    }
    func testUserForceRequestsHandover() {
        XCTAssertEqual(d(state(leader: "mini"), "laptop", preferred: false, force: true), .requestHandover)
    }
    func testHandoverToVanishedMacIsIgnored() {
        var c = state(leader: "laptop", handover: "mini")
        c.devices["mini"] = dev("mini", preferred: true, seen: 3 * 3600)
        XCTAssertEqual(d(c, "laptop", preferred: false), .lead)
    }
}

final class LockRecordTests: XCTestCase {
    func testPropertiesRoundTrip() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let r = LockRecord(id: "abc", owner: "mini", ownerName: "Mac mini", next: "def", heartbeat: now, lastSync: now, syncingSince: nil)
        let back = LockRecord(id: "abc", properties: r.properties)
        XCTAssertEqual(back, r)
        XCTAssertNil(LockRecord(id: "x", properties: ["owner": "a"]), "incomplete lock must not parse")
    }
}
