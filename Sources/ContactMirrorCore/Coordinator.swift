import Foundation

/// Lets several Macs run ContactMirror on the same Google account without fighting.
///
/// Each Mac reads iCloud through its own local copy, which can lag behind changes another Mac
/// just made. If two Macs synced at the same time they could both copy the same new item and
/// create duplicates. So exactly one Mac (the "leader") syncs; the others stand by and take
/// over only when the leader has been silent for a while and their iCloud copy has had time
/// to catch up.
///
/// The lease lives in a small JSON file in the app's private Google Drive "appDataFolder"
/// (invisible in Drive, only readable by this OAuth client).
public struct Coordination: Codable, Sendable {
    public var leaderID: String?
    public var leaderName: String?
    public var leaseUntil: Date?
    public var lastSync: Date?
    public var syncingSince: Date?
    /// A Mac that asked the leader to hand over (the preferred Mac, or a user's "sync from here").
    public var handoverTo: String?
    public var devices: [String: Device] = [:]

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
        case lead                 // we hold a valid lease: sync
        case claim                // nobody holds a valid lease: claim it (then verify)
        case yield(to: String)    // we lead, but another Mac asked to take over and it's a good moment
        case requestHandover      // ask the leader to hand over at its next check
        case standby
    }

    /// Pure decision logic (unit-tested). Only the current leader changes leadership while its
    /// lease is valid, so two Macs can never both believe they lead.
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

public final class Coordinator: @unchecked Sendable {
    let api: GoogleAPIClient
    let deviceID: String
    let deviceName: String
    static let fileName = "contactmirror-coordination.json"
    private var fileID: String?

    public init(api: GoogleAPIClient, deviceID: String, deviceName: String) {
        self.api = api
        self.deviceID = deviceID
        self.deviceName = deviceName
    }

    // MARK: Drive appDataFolder storage

    func locate() async throws -> String? {
        if let fileID { return fileID }
        let json = try await api.request("GET", "https://www.googleapis.com/drive/v3/files",
                                         query: ["spaces": "appDataFolder", "q": "name = '\(Self.fileName)'",
                                                 "fields": "files(id,name,modifiedTime)", "orderBy": "modifiedTime"])
        let files = json["files"] as? [[String: Any]] ?? []
        fileID = files.first?["id"] as? String
        return fileID
    }

    public func read() async throws -> Coordination {
        guard let id = try await locate() else { return Coordination() }
        let json = try await api.request("GET", "https://www.googleapis.com/drive/v3/files/\(id)", query: ["alt": "media"])
        let data = try JSONSerialization.data(withJSONObject: json)
        let dec = JSONDecoder(); dec.dateDecodingStrategy = .iso8601
        return (try? dec.decode(Coordination.self, from: data)) ?? Coordination()
    }

    func write(_ c: Coordination) async throws {
        let enc = JSONEncoder(); enc.dateEncodingStrategy = .iso8601
        let obj = try JSONSerialization.jsonObject(with: try enc.encode(c)) as? [String: Any] ?? [:]
        let id: String
        if let existing = try await locate() {
            id = existing
        } else {
            let meta = try await api.request("POST", "https://www.googleapis.com/drive/v3/files",
                                             body: ["name": Self.fileName, "parents": ["appDataFolder"], "mimeType": "application/json"],
                                             idempotent: false)
            guard let newID = meta["id"] as? String else { throw GoogleAPIError(status: 0, message: "couldn't create coordination file") }
            id = newID
            fileID = newID
        }
        _ = try await api.request("PATCH", "https://www.googleapis.com/upload/drive/v3/files/\(id)",
                                  query: ["uploadType": "media"], body: obj)
    }

    // MARK: Protocol

    /// Decide whether this Mac may sync now. Leaders renew their lease (and hand over when
    /// asked); followers check in and take over abandoned leases.
    public func acquire(preferred: Bool, runningSince: Date, version: String, force: Bool = false,
                        observedAt: Date? = nil) async throws -> Role {
        var c = try await read()
        let now = Date()
        c.devices[deviceID] = .init(name: deviceName, lastSeen: now, preferred: preferred, version: version)
        func standby(_ c: Coordination) -> Role { .standby(leaderName: c.leaderName ?? "another Mac", lastSync: c.lastSync) }
        switch CoordinatorPolicy.decide(c, me: deviceID, preferred: preferred, now: now, runningSince: runningSince,
                                        force: force, observedAt: observedAt) {
        case .lead:
            c.leaseUntil = now.addingTimeInterval(CoordinatorPolicy.lease)
            try await write(c)
            return .leader
        case .yield(let next):
            c.leaderID = next
            c.leaderName = c.devices[next]?.name ?? "another Mac"
            c.leaseUntil = now.addingTimeInterval(CoordinatorPolicy.lease)
            c.handoverTo = nil
            try await write(c)
            return standby(c)
        case .requestHandover:
            c.handoverTo = deviceID
            try? await write(c)
            return standby(c)
        case .standby:
            try? await write(c) // heartbeat so the leader knows we're alive
            return standby(c)
        case .claim:
            c.leaderID = deviceID
            c.leaderName = deviceName
            c.leaseUntil = now.addingTimeInterval(CoordinatorPolicy.lease)
            c.handoverTo = nil
            try await write(c)
            // Drive has no compare-and-swap: wait, re-read and make sure nobody else claimed it too.
            try await Task.sleep(nanoseconds: 4_000_000_000)
            fileID = nil
            let check = try await read()
            return check.leaderID == deviceID ? .leader : standby(check)
        }
    }

    public func markSyncing(_ syncing: Bool, finished: Date? = nil) async {
        guard var c = try? await read(), c.leaderID == deviceID else { return }
        c.syncingSince = syncing ? Date() : nil
        if let finished { c.lastSync = finished }
        c.leaseUntil = Date().addingTimeInterval(CoordinatorPolicy.lease)
        try? await write(c)
    }

    /// Hand the lead to whoever wants it (e.g. the user picked another Mac).
    public func release() async {
        guard var c = try? await read(), c.leaderID == deviceID else { return }
        c.leaseUntil = Date.distantPast
        try? await write(c)
    }
}
