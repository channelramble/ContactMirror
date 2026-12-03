import Foundation

/// Lets several Macs run ContactMirror on the same Google account without fighting.
///
/// Each Mac reads iCloud through its own local copy, which can lag behind changes another Mac
/// just made. If two Macs synced at the same time they could both copy the same new item and
/// create duplicates. So exactly one Mac (the "leader") syncs; the others stand by.
///
/// Mutual exclusion uses a primitive Google Drive guarantees: a file can be created with a
/// pre-reserved ID only once (a second create with the same ID fails with 409). Leadership is a
/// chain of small lock files in the app's private appDataFolder; each lock names its owner and
/// carries the reserved ID of the next lock. Whoever owns the last lock in the chain leads, and
/// changing leader means creating the next lock, which only one Mac can ever do.
public struct Coordination: Codable, Sendable {
    // Derived from the current lock (filled in by Coordinator; kept here for the decision logic).
    public var leaderID: String?
    public var leaderName: String?
    public var leaseUntil: Date?
    public var lastSync: Date?
    public var syncingSince: Date?
    // Stored in the shared note.
    public var devices: [String: Device] = [:]
    /// A Mac that asked the leader to hand over (the preferred Mac, or a user's "sync from here").
    public var handoverTo: String?
    /// First lock ID of the chain (fixed forever) and a recent lock ID to start walking from.
    public var genesisLockID: String?
    public var headHint: String?

    public struct Device: Codable, Sendable {
        public var name: String
        public var lastSeen: Date
        public var preferred: Bool
        public var version: String
    }
    public init() {}
}

public enum Role: Equatable, Sendable {
    case leader
    case standby(leaderName: String, lastSync: Date?)
}

public enum CoordinatorPolicy {
    /// How long a lease lasts without renewal (the leader renews every ~10 minutes).
    public static let lease: TimeInterval = 45 * 60
    /// A Mac must have been awake this long before taking over an abandoned lease, so its local
    /// iCloud copy has caught up with what the previous leader wrote.
    public static let settle: TimeInterval = 10 * 60
    /// The leader's last sync must be at least this old before the lead changes hands.
    public static let quiet: TimeInterval = 10 * 60

    public enum Decision: Equatable {
        case lead                 // we own the current lock: sync
        case claim                // nobody holds a valid lease: try to create the next lock
        case yield(to: String)    // we lead, another Mac asked, and it's a good moment
        case requestHandover      // ask the leader to hand over at its next check
        case standby
    }

    /// Pure decision logic (unit-tested). Whether a claim or hand-over actually happens is then
    /// settled by Drive's create-once guarantee, so two Macs can never both lead.
    /// - observedAt: when this Mac last finished a read-only standby pass. A Mac only asks to
    ///   take over once it has looked at everything since the leader's latest sync.
    public static func decide(_ c: Coordination, me: String, preferred: Bool, now: Date,
                              runningSince: Date, force: Bool, observedAt: Date? = nil) -> Decision {
        let lastSync = c.lastSync ?? .distantPast
        let busy = c.syncingSince.map { now.timeIntervalSince($0) < 10 * 60 } ?? false
        let quiet = now.timeIntervalSince(lastSync) >= Self.quiet && !busy
        guard let leader = c.leaderID else { return .claim }
        let expired = (c.leaseUntil ?? .distantPast) < now
        if leader == me {
            if let next = c.handoverTo, next != me, c.devices[next] != nil,
               now.timeIntervalSince(c.devices[next]!.lastSeen) < 30 * 60, quiet {
                return .yield(to: next)
            }
            return .lead
        }
        if expired {
            let settled = now.timeIntervalSince(runningSince) >= settle
            return (settled && quiet) ? .claim : .standby
        }
        let leaderPreferred = c.devices[leader]?.preferred ?? false
        let caughtUp = (observedAt ?? .distantPast) > lastSync
        if (force || (preferred && !leaderPreferred)) && caughtUp && c.handoverTo != me { return .requestHandover }
        return .standby
    }
}

/// One link of the leadership chain (stored as Drive appProperties, so creating the file and
/// recording its owner is a single atomic request).
public struct LockRecord: Equatable, Sendable {
    public var id: String
    public var owner: String
    public var ownerName: String
    public var next: String
    public var heartbeat: Date
    public var lastSync: Date?
    public var syncingSince: Date?

    var properties: [String: String] {
        var p = ["owner": owner, "ownerName": String(ownerName.prefix(100)), "next": next,
                 "heartbeat": Self.fmt(heartbeat)]
        p["lastSync"] = lastSync.map(Self.fmt) ?? ""
        p["syncingSince"] = syncingSince.map(Self.fmt) ?? ""
        return p
    }

    init(id: String, owner: String, ownerName: String, next: String, heartbeat: Date, lastSync: Date?, syncingSince: Date?) {
        self.id = id; self.owner = owner; self.ownerName = ownerName; self.next = next
        self.heartbeat = heartbeat; self.lastSync = lastSync; self.syncingSince = syncingSince
    }

    init?(id: String, properties p: [String: String]) {
        guard let owner = p["owner"], let next = p["next"], let hb = p["heartbeat"].flatMap(Self.parse) else { return nil }
        self.init(id: id, owner: owner, ownerName: p["ownerName"] ?? "another Mac", next: next, heartbeat: hb,
                  lastSync: p["lastSync"].flatMap(Self.parse), syncingSince: p["syncingSince"].flatMap(Self.parse))
    }

    static func fmt(_ d: Date) -> String { ISO8601DateFormatter().string(from: d) }
    static func parse(_ s: String) -> Date? { s.isEmpty ? nil : ISO8601DateFormatter().date(from: s) }
}

public enum CoordinatorError: Error, LocalizedError {
    case chainBroken
    public var errorDescription: String? { "The multi-Mac coordination data in Google Drive is damaged." }
}

public final class Coordinator: @unchecked Sendable {
    let api: GoogleAPIClient
    let deviceID: String
    let deviceName: String
    let noteName: String
    let lockName: String
    private var noteID: String?
    private var myLock: LockRecord?

    /// `namespace` keeps test runs apart from the real coordination files.
    public init(api: GoogleAPIClient, deviceID: String, deviceName: String, namespace: String = "contactmirror") {
        self.api = api
        self.deviceID = deviceID
        self.deviceName = deviceName
        self.noteName = namespace + "-coordination.json"
        self.lockName = namespace + "-lock"
    }

    // MARK: Drive helpers

    static let filesURL = "https://www.googleapis.com/drive/v3/files"

    func reserveID() async throws -> String {
        let json = try await api.request("GET", Self.filesURL + "/generateIds", query: ["count": "1", "space": "appDataFolder"])
        guard let id = (json["ids"] as? [String])?.first else { throw CoordinatorError.chainBroken }
        return id
    }

    /// The lock with this ID, or nil if no file has that ID yet.
    func lock(_ id: String) async throws -> LockRecord? {
        do {
            let json = try await api.request("GET", Self.filesURL + "/\(id)", query: ["fields": "id,appProperties,trashed"])
            if (json["trashed"] as? Bool) == true { return nil }
            guard let rec = LockRecord(id: id, properties: json["appProperties"] as? [String: String] ?? [:]) else {
                throw CoordinatorError.chainBroken
            }
            return rec
        } catch let e as GoogleAPIError where e.status == 404 {
            return nil
        }
    }

    /// Atomically creates the lock with a reserved ID. False if another Mac created it first.
    func createLock(_ rec: LockRecord) async throws -> Bool {
        do {
            _ = try await api.request("POST", Self.filesURL,
                                      body: ["id": rec.id, "name": lockName, "parents": ["appDataFolder"],
                                             "appProperties": rec.properties],
                                      mutation: true, idempotent: false)
            return true
        } catch let e as GoogleAPIError where e.status == 409 {
            return false
        } catch let e as URLError {
            // The request may or may not have reached Drive: look before concluding.
            if let existing = try? await lock(rec.id) { return existing.owner == rec.owner && existing.next == rec.next }
            throw e
        }
    }

    func updateLock(_ rec: LockRecord) async throws {
        _ = try await api.request("PATCH", Self.filesURL + "/\(rec.id)", body: ["appProperties": rec.properties], mutation: true)
    }

    /// Walks the chain from the hint to its end: (current lock, ID the next lock must use).
    func tail(_ note: Coordination) async throws -> (LockRecord?, String) {
        guard let genesis = note.genesisLockID else { throw CoordinatorError.chainBroken }
        var id = note.headHint ?? genesis
        var current: LockRecord?
        for _ in 0..<10_000 {
            guard let rec = try await lock(id) else {
                if current == nil && id != genesis {
                    // Hint points nowhere (shouldn't happen): start over from the beginning.
                    id = genesis; continue
                }
                return (current, id)
            }
            current = rec
            id = rec.next
        }
        throw CoordinatorError.chainBroken
    }

    // MARK: Shared note (devices, hand-over requests, chain start)

    func locateNote(refresh: Bool = false) async throws -> String? {
        if let noteID, !refresh { return noteID }
        // Oldest note wins, so Macs that both created one at the same time agree on the same.
        let json = try await api.request("GET", Self.filesURL,
                                         query: ["spaces": "appDataFolder", "q": "name = '\(noteName)' and trashed = false",
                                                 "fields": "files(id,createdTime)", "orderBy": "createdTime"])
        noteID = (json["files"] as? [[String: Any]] ?? []).first?["id"] as? String
        return noteID
    }

    public func readNote() async throws -> Coordination {
        guard let id = try await locateNote() else { return Coordination() }
        let json = try await api.request("GET", Self.filesURL + "/\(id)", query: ["alt": "media"])
        let data = try JSONSerialization.data(withJSONObject: json)
        let dec = JSONDecoder(); dec.dateDecodingStrategy = .iso8601
        return (try? dec.decode(Coordination.self, from: data)) ?? Coordination()
    }

    func writeNote(_ c: Coordination) async throws {
        var c = c
        // Lock-derived fields live in the lock, not the note.
        c.leaderID = nil; c.leaderName = nil; c.leaseUntil = nil; c.lastSync = nil; c.syncingSince = nil
        let enc = JSONEncoder(); enc.dateEncodingStrategy = .iso8601
        let obj = try JSONSerialization.jsonObject(with: try enc.encode(c)) as? [String: Any] ?? [:]
        let id: String
        if let existing = try await locateNote() {
            id = existing
        } else {
            let meta = try await api.request("POST", Self.filesURL,
                                             body: ["name": noteName, "parents": ["appDataFolder"], "mimeType": "application/json"],
                                             idempotent: false)
            guard let newID = meta["id"] as? String else { throw CoordinatorError.chainBroken }
            id = newID
        }
        _ = try await api.request("PATCH", "https://www.googleapis.com/upload/drive/v3/files/\(id)",
                                  query: ["uploadType": "media"], body: obj)
    }

    /// The shared note, created with a chain start if needed. Everyone ends up using the same.
    func note() async throws -> Coordination {
        var c = try await readNote()
        if c.genesisLockID == nil {
            c.genesisLockID = try await reserveID()
            try await writeNote(c)
            try await Task.sleep(nanoseconds: 3_000_000_000)
            noteID = nil
            c = try await readNote() // another Mac may have done the same at the same time
            guard c.genesisLockID != nil else { throw CoordinatorError.chainBroken }
        }
        return c
    }

    /// Note + current lock combined into the view the decision logic needs.
    public func read() async throws -> Coordination {
        var c = try await note()
        let (current, _) = try await tail(c)
        if let l = current {
            c.leaderID = l.owner; c.leaderName = l.ownerName
            c.leaseUntil = l.heartbeat.addingTimeInterval(CoordinatorPolicy.lease)
            c.lastSync = l.lastSync; c.syncingSince = l.syncingSince
        }
        return c
    }

    // MARK: Protocol

    /// Decide whether this Mac may sync now. Leaders renew their lease (and hand over when
    /// asked); followers check in and take over abandoned leases.
    public func acquire(preferred: Bool, runningSince: Date, version: String, force: Bool = false,
                        observedAt: Date? = nil) async throws -> Role {
        var c = try await note()
        let (current, freeID) = try await tail(c)
        let now = Date()
        if let l = current {
            c.leaderID = l.owner; c.leaderName = l.ownerName
            c.leaseUntil = l.heartbeat.addingTimeInterval(CoordinatorPolicy.lease)
            c.lastSync = l.lastSync; c.syncingSince = l.syncingSince
        }
        c.devices[deviceID] = .init(name: deviceName, lastSeen: now, preferred: preferred, version: version)
        func standby() -> Role { .standby(leaderName: c.leaderName ?? "another Mac", lastSync: c.lastSync) }

        switch CoordinatorPolicy.decide(c, me: deviceID, preferred: preferred, now: now, runningSince: runningSince,
                                        force: force, observedAt: observedAt) {
        case .lead:
            guard var l = current else { return standby() }
            l.heartbeat = now
            try await updateLock(l)
            myLock = l
            c.headHint = l.id
            try? await writeNote(c)
            return .leader

        case .claim:
            let rec = LockRecord(id: freeID, owner: deviceID, ownerName: deviceName, next: try await reserveID(),
                                 heartbeat: now, lastSync: current?.lastSync, syncingSince: nil)
            guard try await createLock(rec) else {
                try? await writeNote(c)
                return standby() // another Mac won the race
            }
            myLock = rec
            c.headHint = rec.id
            c.handoverTo = nil
            try? await writeNote(c)
            return .leader

        case .yield(let next):
            // Create the next lock on the other Mac's behalf; only one such create can succeed.
            let rec = LockRecord(id: freeID, owner: next, ownerName: c.devices[next]?.name ?? "another Mac",
                                 next: try await reserveID(), heartbeat: now, lastSync: current?.lastSync, syncingSince: nil)
            _ = try await createLock(rec)
            myLock = nil
            c.headHint = rec.id
            c.handoverTo = nil
            try? await writeNote(c)
            let latest = try await read()
            return .standby(leaderName: latest.leaderName ?? "another Mac", lastSync: latest.lastSync)

        case .requestHandover:
            c.handoverTo = deviceID
            try? await writeNote(c)
            return standby()

        case .standby:
            try? await writeNote(c) // heartbeat so the leader knows we're alive
            return standby()
        }
    }

    /// True while this Mac still owns the newest lock. Checked before and during syncing, so a
    /// Mac that slept through a takeover stops instead of writing alongside the new leader.
    public func stillLeader() async -> Bool {
        guard let l = myLock else { return false }
        do {
            return try await lock(l.next) == nil
        } catch {
            return false
        }
    }

    public func markSyncing(_ syncing: Bool, finished: Date? = nil) async {
        guard var l = myLock, await stillLeader() else { return }
        l.syncingSince = syncing ? Date() : nil
        if let finished { l.lastSync = finished }
        l.heartbeat = Date()
        if (try? await updateLock(l)) != nil { myLock = l }
    }
}
