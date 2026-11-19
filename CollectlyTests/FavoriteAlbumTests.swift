import CoreGraphics
import Foundation
import Testing
@testable import Collectly

struct FavoriteSwipeDeciderTests {
    @Test(arguments: [
        (CGSize(width: 0, height: -130), CGSize(width: 0, height: -130), true, SwipeOutcome?.some(.favorite)),
        (CGSize(width: 10, height: -40), CGSize(width: 10, height: -400), true, SwipeOutcome?.some(.favorite)), // flick up
        (CGSize(width: 0, height: -130), CGSize(width: 0, height: -130), false, SwipeOutcome?.none),        // no favorite set
        (CGSize(width: 0, height: 200), CGSize(width: 0, height: 400), true, SwipeOutcome?.none),           // down does nothing
        (CGSize(width: -100, height: -150), CGSize(width: -400, height: -150), true, SwipeOutcome?.some(.favorite)), // mostly up is never delete
        (CGSize(width: -130, height: -50), CGSize(width: -130, height: -50), true, SwipeOutcome?.some(.delete)),
        (CGSize(width: 130, height: 20), CGSize(width: 130, height: 20), false, SwipeOutcome?.some(.keep)),
        (CGSize(width: 0, height: -60), CGSize(width: 0, height: -90), true, SwipeOutcome?.none),           // small drag snaps back
    ])
    func outcome(translation: CGSize, predicted: CGSize, allowsFavorite: Bool, expected: SwipeOutcome?) {
        #expect(SwipeDecider.outcome(translation: translation, predictedEndTranslation: predicted,
                                     allowsFavorite: allowsFavorite) == expected)
    }
}

struct FavoriteAlbumCollectionTests {
    @Test func setAndClearFavorite() throws {
        var collection = AlbumCollection()
        let album = try collection.create(named: "Best")
        try collection.setFavorite(album.id)
        #expect(collection.favoriteAlbum == album)
        try collection.setFavorite(nil)
        #expect(collection.favoriteAlbumID == nil)
    }

    @Test func favoriteMustExist() {
        var collection = AlbumCollection()
        #expect(throws: AlbumError.notFound) { try collection.setFavorite(UUID()) }
        #expect(AlbumCollection(albums: [], favoriteAlbumID: UUID()).favoriteAlbumID == nil)
    }

    @Test func deletingFavoriteClearsIt() throws {
        var collection = AlbumCollection()
        let album = try collection.create(named: "Best")
        try collection.setFavorite(album.id)
        collection.delete(album.id)
        #expect(collection.favoriteAlbumID == nil)
    }
}

struct FavoritePersistedStateTests {
    private let now = Date(timeIntervalSince1970: 10_000)

    @Test func validFavoriteSurvivesValidation() throws {
        let album = Album(name: "Best", createdAt: now)
        let state = PersistedState(albums: [album], favoriteAlbumID: album.id)
        let outcome = try PersistedStateValidator.validate(state, now: now)
        #expect(outcome == .init(state: state, repaired: false))
    }

    @Test func danglingFavoriteIsDropped() throws {
        let state = PersistedState(albums: [Album(name: "Best", createdAt: now)], favoriteAlbumID: UUID())
        let outcome = try PersistedStateValidator.validate(state, now: now)
        #expect(outcome.repaired)
        #expect(outcome.state.favoriteAlbumID == nil)
    }

    @Test func filesWithoutFavoriteStillDecode() throws {
        let json = #"{"version":1,"decisions":{},"albums":[]}"#
        let state = try JSONDecoder().decode(PersistedState.self, from: Data(json.utf8))
        #expect(state.favoriteAlbumID == nil)
    }
}

@MainActor
struct FavoriteAppModelTests {
    private func makeModel(store: PersistenceStore = InMemoryPersistenceStore()) async -> AppModel {
        let model = AppModel(library: MockPhotoLibraryService(photoCount: 5), persistence: store)
        await model.reloadLibrary()
        return model
    }

    @Test func swipeUpKeepsAndFilesIntoFavorite() async throws {
        let model = await makeModel()
        let album = try model.createAlbum(named: "Best")
        model.setFavoriteAlbum(album.id)
        let photoID = try #require(model.session.current)

        #expect(model.beginSwipe(on: photoID))
        model.finishSwipe(outcome: .favorite, on: photoID)

        #expect(model.session.decisions[photoID] == .keep)
        #expect(model.favoriteAlbum?.photoIDs == [photoID])
        #expect(!model.isCommittingSwipe)
        #expect(model.session.current != photoID)

        model.undo()
        #expect(model.session.decisions[photoID] == nil)
        #expect(model.favoriteAlbum?.photoIDs == [])
    }

    @Test func swipeUpWithoutFavoriteDoesNotDecide() async throws {
        let model = await makeModel()
        let photoID = try #require(model.session.current)
        #expect(model.beginSwipe(on: photoID))
        model.finishSwipe(outcome: .favorite, on: photoID)
        #expect(model.session.decisions[photoID] == nil)
        #expect(model.session.current == photoID)
        #expect(model.alertMessage != nil)
    }

    @Test func favoritePersistsAcrossLaunches() async throws {
        let store = InMemoryPersistenceStore()
        let model = await makeModel(store: store)
        let album = try model.createAlbum(named: "Best")
        model.setFavoriteAlbum(album.id)

        let relaunched = await makeModel(store: store)
        #expect(relaunched.favoriteAlbum?.id == album.id)
    }
}
