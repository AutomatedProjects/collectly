import CoreGraphics
import Foundation
import Testing
@testable import Collectly

struct GridReviewSessionTests {
    @Test func decideGroupAppliesAllAndUndoRevertsTheSet() {
        var session = ReviewSession(libraryIDs: ["a", "b", "c", "d", "e"])
        session.decide(.keep) // "a" alone
        let applied = session.decideGroup([
            .init(photoID: "b", decision: .keep),
            .init(photoID: "c", decision: .delete),
            .init(photoID: "d", decision: .keep),
        ])
        #expect(applied)
        #expect(session.current == "e")
        #expect(session.markedForDeletion == ["c"])

        let reverted = session.undoGroup()
        #expect(reverted.map(\.photoID) == ["d", "c", "b"])
        #expect(session.upcoming(4) == ["b", "c", "d", "e"])
        #expect(session.markedForDeletion.isEmpty)

        // The single decision before the set undoes on its own.
        #expect(session.undoGroup().map(\.photoID) == ["a"])
        #expect(session.current == "a")
    }

    @Test func decideGroupRefusesPhotosThatArentNextInOrder() {
        var session = ReviewSession(libraryIDs: ["a", "b", "c"])
        let outOfOrder = session.decideGroup([.init(photoID: "b", decision: .keep), .init(photoID: "a", decision: .keep)])
        let notNext = session.decideGroup([.init(photoID: "b", decision: .keep)])
        let empty = session.decideGroup([])
        #expect(!outOfOrder && !notNext && !empty)
        #expect(session.progress.reviewed == 0)
    }

    @Test func undoGroupSkipsStaleEntriesInsideTheSet() {
        var session = ReviewSession(libraryIDs: ["a", "b", "c"])
        session.decideGroup([
            .init(photoID: "a", decision: .delete),
            .init(photoID: "b", decision: .delete),
        ])
        session.restore("a") // makes the "a" entry stale
        let reverted = session.undoGroup()
        #expect(reverted.map(\.photoID) == ["b"])
        #expect(session.decisions["a"] == .keep)
        #expect(!session.canUndo)
    }

    @Test func tileThresholdsAreSmaller() {
        let drag = CGSize(width: 60, height: 0)
        #expect(SwipeDecider.outcome(translation: drag, predictedEndTranslation: drag, allowsFavorite: false) == nil)
        #expect(SwipeDecider.outcome(translation: drag, predictedEndTranslation: drag, allowsFavorite: false,
                                     distance: SwipeDecider.tileDistanceThreshold,
                                     flick: SwipeDecider.tileFlickThreshold) == .keep)
    }
}

@MainActor
struct GridReviewAppModelTests {
    private func makeModel(store: PersistenceStore = InMemoryPersistenceStore()) async -> AppModel {
        let model = AppModel(library: MockPhotoLibraryService(photoCount: 6), persistence: store)
        await model.reloadLibrary()
        return model
    }

    @Test func gridAppliesChoicesIncludingFavorite() async throws {
        let model = await makeModel()
        let album = try model.createAlbum(named: "Best")
        model.setFavoriteAlbum(album.id)
        let ids = model.session.upcoming(4)

        #expect(model.decideGroup([(ids[0], .keep), (ids[1], .delete), (ids[2], .favorite), (ids[3], .keep)]))
        #expect(model.session.decisions[ids[1]] == .delete)
        #expect(model.session.decisions[ids[2]] == .keep)
        #expect(model.favoriteAlbum?.photoIDs == [ids[2]])
        #expect(model.session.current == "mock-photo-5")

        let reverted = model.undo()
        #expect(reverted.count == 4)
        #expect(model.session.upcoming(4) == ids)
        #expect(model.favoriteAlbum?.photoIDs == [])
    }

    @Test func gridRefusesWhenPhotosChanged() async throws {
        let model = await makeModel()
        let stale = model.session.upcoming(4)
        model.decide(.keep, for: stale[0])
        #expect(!model.decideGroup(stale.map { ($0, .keep) }))
        #expect(model.alertMessage != nil)
        #expect(model.session.progress.reviewed == 1)
    }

    @Test func gridFavoriteWithoutFavoriteAlbumIsRefused() async {
        let model = await makeModel()
        let ids = model.session.upcoming(2)
        #expect(!model.decideGroup([(ids[0], .keep), (ids[1], .favorite)]))
        #expect(model.session.progress.reviewed == 0)
    }

    @Test func gridPreferencePersists() async {
        let store = InMemoryPersistenceStore()
        let model = await makeModel(store: store)
        model.setPrefersGridReview(true)
        let relaunched = await makeModel(store: store)
        #expect(relaunched.prefersGridReview)
    }
}

@MainActor
struct PhotosAlbumLinkTests {
    private func makeModel() async -> (AppModel, MockPhotoLibraryService) {
        let library = MockPhotoLibraryService(photoCount: 5)
        let model = AppModel(library: library, persistence: InMemoryPersistenceStore())
        await model.reloadLibrary()
        return (model, library)
    }

    private func photosAlbum(_ model: AppModel, _ library: MockPhotoLibraryService, _ albumID: UUID) async throws
        -> (name: String, photoIDs: [String]) {
        await model.photosSyncTask?.value
        let photosID = try #require(model.albumCollection.album(id: albumID)?.photosAlbumID)
        return try #require(library.photosAlbums[photosID])
    }

    @Test func linkingCreatesMatchingAlbumAndKeepsItInSync() async throws {
        let (model, library) = await makeModel()
        let album = try model.createAlbum(named: "Trips")
        model.keep("mock-photo-1", inAlbum: album.id)

        await model.linkAlbumToPhotos(album.id)
        var photos = try await photosAlbum(model, library, album.id)
        #expect(photos.name == "Trips")
        #expect(photos.photoIDs == ["mock-photo-1"])

        model.keep("mock-photo-2", inAlbum: album.id)
        try model.renameAlbum(album.id, to: "Road Trips")
        photos = try await photosAlbum(model, library, album.id)
        #expect(photos.name == "Road Trips")
        #expect(photos.photoIDs == ["mock-photo-1", "mock-photo-2"])

        model.undo()
        model.removePhoto("mock-photo-1", fromAlbum: album.id)
        photos = try await photosAlbum(model, library, album.id)
        #expect(photos.photoIDs == [])
        #expect(library.deletedIDs.isEmpty) // album edits never delete photos
    }

    @Test func launchFillsInPhotosMissingFromAnAlreadyLinkedAlbum() async throws {
        let library = MockPhotoLibraryService(photoCount: 5)
        library.photosAlbums["pa-1"] = (name: "Trips", photoIDs: [])
        let store = InMemoryPersistenceStore()
        try store.save(PersistedState(decisions: [:], deleteMarkedAt: [:],
                                      albums: [Album(name: "Trips", photoIDs: ["mock-photo-1", "mock-photo-2"],
                                                     photosAlbumID: "pa-1")]))
        let model = AppModel(library: library, persistence: store)
        await model.reloadLibrary()
        await model.photosSyncTask?.value
        #expect(library.photosAlbums["pa-1"]?.photoIDs == ["mock-photo-1", "mock-photo-2"])
        #expect(library.deletedIDs.isEmpty)
    }

    @Test func favoriteSwipeSyncsToLinkedAlbum() async throws {
        let (model, library) = await makeModel()
        let album = try model.createAlbum(named: "Best")
        model.setFavoriteAlbum(album.id)
        await model.linkAlbumToPhotos(album.id)
        let ids = model.session.upcoming(2)
        model.decideGroup([(ids[0], .favorite), (ids[1], .favorite)])
        #expect(try await photosAlbum(model, library, album.id).photoIDs == ids)
    }

    @Test func unlinkingLeavesPhotosAlbumAlone() async throws {
        let (model, library) = await makeModel()
        let album = try model.createAlbum(named: "Trips")
        await model.linkAlbumToPhotos(album.id)
        let photosID = try #require(model.albumCollection.album(id: album.id)?.photosAlbumID)
        model.unlinkAlbumFromPhotos(album.id)
        model.keep("mock-photo-1", inAlbum: album.id)
        await model.photosSyncTask?.value
        #expect(library.photosAlbums[photosID]?.photoIDs == [])
        #expect(model.albumCollection.album(id: album.id)?.isLinkedToPhotos == false)
    }

    @Test func albumDeletedInPhotosIsUnlinkedWithAMessage() async throws {
        let (model, library) = await makeModel()
        let album = try model.createAlbum(named: "Trips")
        await model.linkAlbumToPhotos(album.id)
        library.photosAlbums.removeAll()
        model.keep("mock-photo-1", inAlbum: album.id)
        await model.photosSyncTask?.value
        #expect(model.albumCollection.album(id: album.id)?.isLinkedToPhotos == false)
        #expect(model.alertMessage?.contains("deleted in Photos") == true)
        #expect(model.albumCollection.album(id: album.id)?.photoIDs == ["mock-photo-1"])
    }

    @Test func failedCreationLeavesAlbumUnlinked() async throws {
        let (model, library) = await makeModel()
        let album = try model.createAlbum(named: "Trips")
        library.photosAlbumError = PhotoLibraryError.notAuthorized
        await model.linkAlbumToPhotos(album.id)
        #expect(model.albumCollection.album(id: album.id)?.isLinkedToPhotos == false)
        #expect(model.alertMessage != nil)
    }

    @Test func linkSurvivesValidationAndOldFilesDecode() throws {
        let album = Album(name: "Trips", createdAt: Date(timeIntervalSince1970: 0), photosAlbumID: "x")
        let state = PersistedState(albums: [album])
        #expect(try PersistedStateValidator.validate(state).state.albums == [album])

        let json = #"{"version":1,"decisions":{},"albums":[{"id":"8D1E7B0A-1F7C-4C38-9D6B-6A1F0B1B2C3D","name":"Old","photoIDs":[],"createdAt":0}]}"#
        let decoded = try JSONDecoder().decode(PersistedState.self, from: Data(json.utf8))
        #expect(decoded.albums.first?.photosAlbumID == nil)
        #expect(decoded.prefersGridReview == false)
    }
}
