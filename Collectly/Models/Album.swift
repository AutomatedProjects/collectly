import Foundation

/// A Collectly album. Albums are stored locally by Collectly and reference
/// photos by their `PHAsset.localIdentifier`. An album can optionally be
/// linked to a Photos-app album, which Collectly then keeps in sync.
struct Album: Identifiable, Codable, Hashable, Sendable {
    let id: UUID
    var name: String
    var photoIDs: [String]
    let createdAt: Date
    /// `PHAssetCollection.localIdentifier` of the linked Photos album, if any.
    /// Optional in the file, so albums saved before linking existed still load.
    var photosAlbumID: String?

    init(id: UUID = UUID(), name: String, photoIDs: [String] = [], createdAt: Date = Date(),
         photosAlbumID: String? = nil) {
        self.id = id
        self.name = name
        self.photoIDs = photoIDs
        self.createdAt = createdAt
        self.photosAlbumID = photosAlbumID
    }

    var isLinkedToPhotos: Bool { photosAlbumID != nil }
}
