import Foundation

/// A small JSON file in the app's private Google Drive "appDataFolder" (invisible in Drive,
/// readable only by this OAuth client). Used for data every Mac must agree on.
public final class AppDataFile: @unchecked Sendable {
    let api: GoogleAPIClient
    let name: String
    private var fileID: String?

    public init(api: GoogleAPIClient, name: String) {
        self.api = api
        self.name = name
    }

    func locate(refresh: Bool = false) async throws -> String? {
        if let fileID, !refresh { return fileID }
        let json = try await api.request("GET", "https://www.googleapis.com/drive/v3/files",
                                         query: ["spaces": "appDataFolder", "q": "name = '\(name)'",
                                                 "fields": "files(id,name,modifiedTime)", "orderBy": "modifiedTime"])
        fileID = (json["files"] as? [[String: Any]] ?? []).first?["id"] as? String
        return fileID
    }

    /// nil when the file doesn't exist yet.
    public func read<T: Decodable>(_ type: T.Type, refresh: Bool = false) async throws -> T? {
        guard let id = try await locate(refresh: refresh) else { return nil }
        let json = try await api.request("GET", "https://www.googleapis.com/drive/v3/files/\(id)", query: ["alt": "media"])
        let data = try JSONSerialization.data(withJSONObject: json)
        let dec = JSONDecoder(); dec.dateDecodingStrategy = .iso8601
        return try dec.decode(T.self, from: data)
    }

    public func write<T: Encodable>(_ value: T) async throws {
        let enc = JSONEncoder(); enc.dateEncodingStrategy = .iso8601
        let obj = try JSONSerialization.jsonObject(with: try enc.encode(value)) as? [String: Any] ?? [:]
        let id: String
        if let existing = try await locate() {
            id = existing
        } else {
            let meta = try await api.request("POST", "https://www.googleapis.com/drive/v3/files",
                                             body: ["name": name, "parents": ["appDataFolder"], "mimeType": "application/json"],
                                             idempotent: false)
            guard let newID = meta["id"] as? String else { throw GoogleAPIError(status: 0, message: "couldn't create \(name)") }
            id = newID
            fileID = newID
        }
        _ = try await api.request("PATCH", "https://www.googleapis.com/upload/drive/v3/files/\(id)",
                                  query: ["uploadType": "media"], body: obj)
    }

    public func delete() async throws {
        guard let id = try await locate(refresh: true) else { return }
        _ = try await api.request("DELETE", "https://www.googleapis.com/drive/v3/files/\(id)")
        fileID = nil
    }
}

/// Calendar / list pairings shared by every Mac. iCloud collections are identified by title,
/// because EventKit identifiers differ from Mac to Mac.
public struct SharedLink: Codable, Hashable, Sendable {
    public var googleID: String
    public var icloudTitle: String
    public var title: String
    public init(googleID: String, icloudTitle: String, title: String) {
        self.googleID = googleID; self.icloudTitle = icloudTitle; self.title = title
    }
}

public struct SharedLinks: Codable, Sendable {
    public var links: [SharedLink] = []
    public init(links: [SharedLink] = []) { self.links = links }
}
