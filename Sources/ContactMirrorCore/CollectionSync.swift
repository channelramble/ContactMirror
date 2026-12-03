import Foundation
import CryptoKit
import EventKit

/// A Google calendar/task list linked to an iCloud calendar/reminder list.
public struct CollectionLink: Codable, Hashable, Sendable {
    public var googleID: String
    public var icloudID: String
    public var title: String
}

struct CollectionLinks: Codable {
    var links: [CollectionLink] = []

    static func load(_ url: URL) -> CollectionLinks {
        guard let d = try? Data(contentsOf: url), let l = try? JSONDecoder().decode(CollectionLinks.self, from: d) else { return CollectionLinks() }
        return l
    }

    func save(_ url: URL) throws {
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        try enc.encode(self).write(to: url, options: .atomic)
    }
}

public enum CollectionMapper {
    /// "College " and "college" are the same calendar.
    static func titleKey(_ s: String) -> String {
        s.trimmingCharacters(in: .whitespacesAndNewlines).folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
    }

    /// Pairs every Google collection with an iCloud one: existing links first, then the two
    /// default collections, then equal names; anything left is created on the other side.
    public static func map(google: [SyncCollection], icloud: [SyncCollection], saved: [CollectionLink],
                           createInGoogle: (String) async throws -> String,
                           createInICloud: (String) async throws -> String,
                           log: (String) -> Void) async throws -> [CollectionLink] {
        let gByID = Dictionary(google.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        let cByID = Dictionary(icloud.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        var links: [CollectionLink] = []
        var usedG = Set<String>(), usedC = Set<String>()
        for l in saved where !usedG.contains(l.googleID) && !usedC.contains(l.icloudID) {
            let g = gByID[l.googleID], c = cByID[l.icloudID]
            if g == nil && c == nil { continue } // gone on both sides: forget it
            if g == nil || c == nil {
                // Deleted (or temporarily hidden) on one side. Keep the link and don't recreate
                // anything: recreating would undo the user's deletion or duplicate a calendar
                // that's just not visible right now. The runner skips it.
                log("“\(l.title)” no longer exists in \(g == nil ? "Google" : "iCloud"); not syncing it. Delete it on the other side too to remove it everywhere.")
            }
            links.append(CollectionLink(googleID: l.googleID, icloudID: l.icloudID, title: g?.title ?? c?.title ?? l.title))
            usedG.insert(l.googleID); usedC.insert(l.icloudID)
        }
        var freeG = google.filter { !usedG.contains($0.id) }
        var freeC = icloud.filter { !usedC.contains($0.id) }

        if let gd = freeG.firstIndex(where: \.isDefault), let cd = freeC.firstIndex(where: \.isDefault) {
            links.append(CollectionLink(googleID: freeG[gd].id, icloudID: freeC[cd].id, title: freeG[gd].title))
            freeG.remove(at: gd); freeC.remove(at: cd)
        }
        for g in freeG {
            if let i = freeC.firstIndex(where: { titleKey($0.title) == titleKey(g.title) }) {
                links.append(CollectionLink(googleID: g.id, icloudID: freeC[i].id, title: g.title))
                freeC.remove(at: i)
            } else {
                log("Creating “\(g.title)” in iCloud")
                let id = try await createInICloud(g.title)
                links.append(CollectionLink(googleID: g.id, icloudID: id, title: g.title))
            }
        }
        for c in freeC {
            log("Creating “\(c.title)” in Google")
            let id = try await createInGoogle(c.title)
            links.append(CollectionLink(googleID: id, icloudID: c.id, title: c.title))
        }
        return links
    }
}

/// Saves a copy of both sides before a sync changes anything.
public final class BackupWriter: @unchecked Sendable {
    public let folder: URL
    private var created = false

    public init(root: URL, date: Date = Date()) {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd_HH-mm-ss"
        folder = root.appendingPathComponent(f.string(from: date), isDirectory: true)
    }

    public func write(_ data: Data, name: String) throws {
        if !created {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            created = true
        }
        let safe = name.replacingOccurrences(of: "/", with: "-").replacingOccurrences(of: ":", with: "-")
        try data.write(to: folder.appendingPathComponent(safe))
    }

    public func writeJSON<R: SyncableRecord>(_ name: String, google: [RemoteItem<R>], icloud: [RemoteItem<R>]) throws {
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        let both = BackupBoth(google: google.map { BackupEntry(id: $0.id, item: $0.record) },
                              icloud: icloud.map { BackupEntry(id: $0.id, item: $0.record) })
        try write(try enc.encode(both), name: name + ".json")
    }

    /// Keeps the `keep` most recent backup folders.
    public static func prune(root: URL, keep: Int = 15) {
        let all = (try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)) ?? []
        let sorted = all.filter { $0.hasDirectoryPath }.sorted { $0.lastPathComponent > $1.lastPathComponent }
        for old in sorted.dropFirst(keep) { try? FileManager.default.removeItem(at: old) }
    }
}

struct BackupEntry<T: Codable>: Codable { var id: String; var item: T }
struct BackupBoth<T: Codable>: Codable { var google: [BackupEntry<T>]; var icloud: [BackupEntry<T>] }

public struct PausedDeletion: Sendable {
    public var what: String
    public var google: Int
    public var icloud: Int
    public var adding = false
    public init(what: String, google: Int, icloud: Int, adding: Bool = false) {
        self.what = what; self.google = google; self.icloud = icloud; self.adding = adding
    }
}

/// Runs calendar and task syncs: maps collections, then one SyncEngine per linked pair.
public final class CollectionSyncRunner: @unchecked Sendable {
    let api: GoogleAPIClient
    let store: EKEventStore
    let stateDir: URL
    let accountKey: String
    public var log: (String) -> Void = { _ in }
    public var backup: BackupWriter?
    /// Leadership check (see Coordinator.stillLeader); nil = always allowed.
    public var shouldContinue: (() async -> Bool)?
    public private(set) var paused: [PausedDeletion] = []

    public init(api: GoogleAPIClient, store: EKEventStore, stateDir: URL, accountKey: String) {
        self.api = api
        self.store = store
        self.stateDir = stateDir
        self.accountKey = accountKey
    }

    func stateURL(_ kind: String, _ link: CollectionLink) -> URL {
        let h = SHA256.hash(data: Data("\(accountKey)|\(link.googleID)|\(link.icloudID)".utf8))
            .prefix(8).map { String(format: "%02x", $0) }.joined()
        return stateDir.appendingPathComponent("state-\(kind)-\(h).json")
    }

    func icloudCollections(_ type: EKEntityType) -> [SyncCollection] {
        let def = EventKitAccess.defaultCollection(store, type: type)?.calendarIdentifier
        return EventKitAccess.iCloudCollections(store, type: type).map {
            SyncCollection(id: $0.calendarIdentifier, title: $0.title, isDefault: $0.calendarIdentifier == def)
        }
    }

    /// Shared pairings resolved on this Mac without creating or changing anything (standby).
    func existingLinks(kind: String, google: [SyncCollection], icloud: [SyncCollection]) async throws -> [CollectionLink] {
        guard let shared = try await AppDataFile(api: api, name: "contactmirror-links-\(kind).json").read(SharedLinks.self) else { return [] }
        let gIDs = Set(google.map(\.id))
        return shared.links.compactMap { l in
            guard gIDs.contains(l.googleID),
                  let c = icloud.first(where: { CollectionMapper.titleKey($0.title) == CollectionMapper.titleKey(l.icloudTitle) }) else { return nil }
            return CollectionLink(googleID: l.googleID, icloudID: c.id, title: l.title)
        }
    }

    public func observeCalendars() async throws {
        guard EventKitAccess.isAuthorized(.event) else { return }
        let window = CalendarWindow.standard()
        for link in try await existingLinks(kind: "calendars", google: try await GoogleCalendarProvider.calendars(api: api), icloud: icloudCollections(.event)) {
            let e = SyncEngine<EventRecord>(google: GoogleCalendarProvider(api: api, calendarID: link.googleID, window: window),
                                            icloud: AppleCalendarProvider(store: store, calendarID: link.icloudID, window: window),
                                            stateURL: stateURL("calendar", link), what: "calendar “\(link.title)”")
            e.log = log
            do { try await e.observe() } catch { log("Standby check of \(e.what) failed: \(error.localizedDescription)") }
        }
    }

    public func observeTasks() async throws {
        guard EventKitAccess.isAuthorized(.reminder) else { return }
        for link in try await existingLinks(kind: "tasks", google: try await GoogleTasksProvider.lists(api: api), icloud: icloudCollections(.reminder)) {
            let e = SyncEngine<TaskRecord>(google: GoogleTasksProvider(api: api, listID: link.googleID),
                                           icloud: RemindersProvider(store: store, calendarID: link.icloudID),
                                           stateURL: stateURL("tasks", link), what: "task list “\(link.title)”")
            e.log = log
            do { try await e.observe() } catch { log("Standby check of \(e.what) failed: \(error.localizedDescription)") }
        }
    }

    func links(kind: String, google: [SyncCollection], icloud: [SyncCollection],
               createG: @escaping (String) async throws -> String, createC: @escaping (String) throws -> String) async throws -> [CollectionLink] {
        var createdIDs = Set<String>()
        var createdTitles: [String: String] = [:]
        let makeG: (String) async throws -> String = { let id = try await createG($0); createdIDs.insert(id); return id }
        let makeC: (String) throws -> String = { t in let id = try createC(t); createdIDs.insert(id); createdTitles[id] = t; return id }
        let legacyURL = stateDir.appendingPathComponent("links-\(kind)-\(accountKey.hashValueHex).json")
        let file = AppDataFile(api: api, name: "contactmirror-links-\(kind).json")
        let titleOf = Dictionary(icloud.map { ($0.id, $0.title) }, uniquingKeysWith: { a, _ in a })

        // Pairings are shared by all Macs (by iCloud title). The first time, adopt this Mac's
        // existing local pairings.
        var shared: SharedLinks
        if let existing = try await file.read(SharedLinks.self) {
            shared = existing
        } else {
            let legacy = CollectionLinks.load(legacyURL)
            shared = SharedLinks(links: legacy.links.compactMap { l in
                titleOf[l.icloudID].map { SharedLink(googleID: l.googleID, icloudTitle: $0, title: l.title) }
            })
        }
        func localID(_ title: String) -> String? {
            icloud.first { CollectionMapper.titleKey($0.title) == CollectionMapper.titleKey(title) }?.id
        }
        let missingPrefix = "missing-icloud:"
        let resolved = shared.links.map { l in
            CollectionLink(googleID: l.googleID, icloudID: localID(l.icloudTitle) ?? missingPrefix + l.icloudTitle, title: l.title)
        }
        let mapped = try await CollectionMapper.map(google: google, icloud: icloud, saved: resolved,
                                                    createInGoogle: makeG, createInICloud: { try makeC($0) }, log: log)
        shared.links = mapped.map { l in
            let t = titleOf[l.icloudID] ?? createdTitles[l.icloudID]
                ?? (l.icloudID.hasPrefix(missingPrefix) ? String(l.icloudID.dropFirst(missingPrefix.count)) : l.title)
            return SharedLink(googleID: l.googleID, icloudTitle: t, title: l.title)
        }
        try await file.write(shared)
        try? CollectionLinks(links: mapped).save(legacyURL)
        // Only sync pairs that exist on both sides right now.
        let gIDs = Set(google.map(\.id)), cIDs = Set(icloud.map(\.id))
        return mapped.filter { l in
            (gIDs.contains(l.googleID) || createdIDs.contains(l.googleID)) && (cIDs.contains(l.icloudID) || createdIDs.contains(l.icloudID))
        }
    }

    public func syncCalendars(options: SyncOptions) async throws -> SyncReport {
        guard EventKitAccess.isAuthorized(.event) else { throw EventKitError.notAuthorized("Calendars") }
        let window = CalendarWindow.standard()
        let gCals = try await GoogleCalendarProvider.calendars(api: api)
        let links = try await links(kind: "calendars", google: gCals, icloud: icloudCollections(.event),
                                    createG: { try await GoogleCalendarProvider.createCalendar(api: self.api, title: $0) },
                                    createC: { try EventKitAccess.createCollection(self.store, type: .event, title: $0) })
        var total = SyncReport()
        for link in links {
            let engine = SyncEngine<EventRecord>(
                google: GoogleCalendarProvider(api: api, calendarID: link.googleID, window: window),
                icloud: AppleCalendarProvider(store: store, calendarID: link.icloudID, window: window),
                stateURL: stateURL("calendar", link), what: "calendar “\(link.title)”")
            total = total + (try await run(engine, options: options, backupName: "calendar-\(link.title)"))
        }
        return total
    }

    public func syncTasks(options: SyncOptions) async throws -> SyncReport {
        guard EventKitAccess.isAuthorized(.reminder) else { throw EventKitError.notAuthorized("Reminders") }
        let gLists = try await GoogleTasksProvider.lists(api: api)
        let links = try await links(kind: "tasks", google: gLists, icloud: icloudCollections(.reminder),
                                    createG: { try await GoogleTasksProvider.createList(api: self.api, title: $0) },
                                    createC: { try EventKitAccess.createCollection(self.store, type: .reminder, title: $0) })
        var total = SyncReport()
        for link in links {
            let engine = SyncEngine<TaskRecord>(
                google: GoogleTasksProvider(api: api, listID: link.googleID),
                icloud: RemindersProvider(store: store, calendarID: link.icloudID),
                stateURL: stateURL("tasks", link), what: "task list “\(link.title)”")
            total = total + (try await run(engine, options: options, backupName: "tasks-\(link.title)"))
        }
        return total
    }

    private func run<R: SyncableRecord>(_ engine: SyncEngine<R>, options: SyncOptions, backupName: String) async throws -> SyncReport {
        if let shouldContinue, await !shouldContinue() {
            log("Another Mac has taken over syncing; skipping \(engine.what).")
            return SyncReport()
        }
        engine.shouldContinue = shouldContinue
        engine.log = log
        if let backup { engine.backup = { g, c in try backup.writeJSON(backupName, google: g, icloud: c) } }
        do {
            return try await engine.sync(options: options)
        } catch let SyncError.massCreation(what, g, c) {
            paused.append(PausedDeletion(what: what, google: g, icloud: c, adding: true))
            log("Paused \(what): first sync would copy \(g) into Google and \(c) into iCloud")
            return SyncReport()
        } catch let SyncError.massDeletion(what, g, c) {
            paused.append(PausedDeletion(what: what, google: g, icloud: c))
            log("Paused \(what): would delete \(g) from Google and \(c) from iCloud")
            return SyncReport()
        } catch let e as EventKitError {
            throw e
        } catch {
            // One collection failing (e.g. a calendar deleted mid-sync) shouldn't stop the others.
            var r = SyncReport()
            r.errors.append("\(engine.what): \(error.localizedDescription)")
            log("Error syncing \(engine.what): \(error.localizedDescription)")
            return r
        }
    }
}

extension String {
    var hashValueHex: String {
        SHA256.hash(data: Data(utf8)).prefix(6).map { String(format: "%02x", $0) }.joined()
    }
}
