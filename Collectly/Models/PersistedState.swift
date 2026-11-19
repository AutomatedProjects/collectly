import Foundation

/// Everything Collectly saves between launches. Stored as JSON on device.
struct PersistedState: Codable, Equatable, Sendable {
    static let currentVersion = 1

    var version: Int
    var decisions: [String: ReviewDecision]
    /// When each delete mark was made. Added after version 1 shipped, so it
    /// is optional in the file; missing dates are filled in on load.
    var deleteMarkedAt: [String: Date]
    var albums: [Album]
    /// The album an upward swipe files into. Optional in the file, so files
    /// written before favorites existed still load.
    var favoriteAlbumID: UUID?
    /// Review four photos at a time instead of one. Optional in the file.
    var prefersGridReview: Bool

    init(version: Int = PersistedState.currentVersion,
         decisions: [String: ReviewDecision] = [:],
         deleteMarkedAt: [String: Date] = [:],
         albums: [Album] = [],
         favoriteAlbumID: UUID? = nil,
         prefersGridReview: Bool = false) {
        self.version = version
        self.decisions = decisions
        self.deleteMarkedAt = deleteMarkedAt
        self.albums = albums
        self.favoriteAlbumID = favoriteAlbumID
        self.prefersGridReview = prefersGridReview
    }

    private enum CodingKeys: String, CodingKey {
        case version, decisions, deleteMarkedAt, albums, favoriteAlbumID, prefersGridReview
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        version = try container.decode(Int.self, forKey: .version)
        decisions = try container.decode([String: ReviewDecision].self, forKey: .decisions)
        deleteMarkedAt = try container.decodeIfPresent([String: Date].self, forKey: .deleteMarkedAt) ?? [:]
        albums = try container.decode([Album].self, forKey: .albums)
        favoriteAlbumID = try container.decodeIfPresent(UUID.self, forKey: .favoriteAlbumID)
        prefersGridReview = try container.decodeIfPresent(Bool.self, forKey: .prefersGridReview) ?? false
    }
}
