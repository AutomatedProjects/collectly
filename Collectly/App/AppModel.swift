import Foundation
import Observation

/// Observable app state shared by all screens. Coordinates the photo library,
/// the pure `ReviewSession` / `AlbumCollection` logic, and persistence.
@MainActor
@Observable
final class AppModel {
    enum LoadState: Equatable {
        case idle
        case loading
        case loaded
    }

    private(set) var authorization: PhotoLibraryAuthorization
    private(set) var loadState: LoadState = .idle
    private(set) var session: ReviewSession
    private(set) var albumCollection: AlbumCollection
    private(set) var isDeleting = false
    /// The photo whose swipe-away animation is running. While set, other
    /// decisions and undo are refused so they can't land on the wrong photo.
    private(set) var committingPhotoID: String?
    /// Review four photos at a time instead of one card.
    private(set) var prefersGridReview = false
    /// User-facing error message; the root view shows it as an alert.
    var alertMessage: String?

    @ObservationIgnored let library: PhotoLibraryService
    @ObservationIgnored private let persistence: PersistenceStore
    /// `false` after a load failure that left the saved file as the only good
    /// copy. Changes then stay in memory so the file is never overwritten.
    @ObservationIgnored private(set) var isSavingEnabled = true
    /// The saved file couldn't be read (e.g. the device was locked during a
    /// prewarmed launch). Loading is retried before the next library reload.
    @ObservationIgnored private var needsLoadRetry = false
    @ObservationIgnored private var hasUnsavedChanges = false
    @ObservationIgnored private var reloadGeneration = 0
    @ObservationIgnored private var hasReconciledLinkedAlbums = false
    @ObservationIgnored private(set) var libraryChangeTask: Task<Void, Never>?
    /// Albums whose Photos album is being created.
    private(set) var linkingAlbumIDs: Set<UUID> = []
    /// The latest queued Photos-album change. Changes run one at a time, in
    /// the order they were made.
    @ObservationIgnored private(set) var photosSyncTask: Task<Void, Never>?
    /// Coalesces bursts of PhotoKit change notifications.
    @ObservationIgnored var libraryChangeDelay: Duration = .milliseconds(300)

    init(library: PhotoLibraryService, persistence: PersistenceStore) {
        self.library = library
        self.persistence = persistence
        self.authorization = library.authorizationStatus()
        session = ReviewSession()
        albumCollection = AlbumCollection()
        loadPersistedState(isRetry: false)
        library.onLibraryChange = { [weak self] in self?.libraryDidChange() }
        persistence.saveFailureHandler = { [weak self] error in
            self?.alertMessage = "Couldn't save your progress. \(error.localizedDescription)"
        }
    }

    static func makeDefault(arguments: [String] = ProcessInfo.processInfo.arguments) -> AppModel {
        #if DEBUG
        if arguments.contains("-CollectlyDemoMode") {
            return AppModel(library: MockPhotoLibraryService(photoCount: 30), persistence: InMemoryPersistenceStore())
        }
        #endif
        return AppModel(library: SystemPhotoLibraryService(), persistence: FilePersistenceStore.makeDefault())
    }

    // MARK: Library access

    func requestAccess() async {
        authorization = await library.requestAuthorization()
        await reloadLibrary()
    }

    /// Re-checks permission and refreshes photos, e.g. when returning from Settings.
    func refresh() async {
        authorization = library.authorizationStatus()
        await reloadLibrary()
    }

    /// Fetches the library and reconciles the session with it. When reloads
    /// overlap, only the most recently started one is applied.
    func reloadLibrary() async {
        if needsLoadRetry { loadPersistedState(isRetry: true) }
        guard authorization.canReadLibrary else { return }
        reloadGeneration += 1
        let generation = reloadGeneration
        if loadState != .loaded { loadState = .loading }
        let ids = await library.fetchPhotoIdentifiers()
        guard generation == reloadGeneration else { return }
        // Access may have been revoked while the fetch was running.
        authorization = library.authorizationStatus()
        guard authorization.canReadLibrary else { return }
        session.reconcile(with: ids)
        if !session.pruneStaleDeleteMarks(libraryIsComplete: authorization == .authorized).isEmpty {
            persist()
        }
        loadState = .loaded
        reconcileLinkedAlbumsOnce()
    }

    /// Once per launch, re-adds each linked album's photos to its Photos
    /// album. Fixes albums linked before photos were being added, or whose
    /// Photos album is out of step. Only adds; never removes anything.
    private func reconcileLinkedAlbumsOnce() {
        guard !hasReconciledLinkedAlbums else { return }
        hasReconciledLinkedAlbums = true
        for album in albumCollection.albums where album.isLinkedToPhotos {
            syncAdd(visiblePhotoIDs(in: album), to: album.id)
        }
    }

    private func libraryDidChange() {
        libraryChangeTask?.cancel()
        let delay = libraryChangeDelay
        libraryChangeTask = Task { [weak self] in
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled else { return }
            await self?.reloadLibrary()
        }
    }

    // MARK: Review

    var isCommittingSwipe: Bool { committingPhotoID != nil }

    func keepCurrent() {
        guard let photoID = session.current else { return }
        decide(.keep, for: photoID)
    }

    func deleteCurrent() {
        guard let photoID = session.current else { return }
        decide(.delete, for: photoID)
    }

    /// Records a decision for `photoID` only if it is still the photo on
    /// screen and no swipe is being committed.
    func decide(_ decision: ReviewDecision, for photoID: String) {
        guard committingPhotoID == nil, session.decide(decision, for: photoID) else { return }
        persist()
    }

    /// Starts committing a swipe on `photoID`. Returns `false` if the photo
    /// isn't on screen any more or another swipe is in flight.
    func beginSwipe(on photoID: String) -> Bool {
        guard committingPhotoID == nil, session.current == photoID else { return false }
        committingPhotoID = photoID
        return true
    }

    /// Finishes a swipe started with `beginSwipe(on:)`.
    func finishSwipe(_ decision: ReviewDecision, on photoID: String) {
        guard committingPhotoID == photoID else { return }
        committingPhotoID = nil
        decide(decision, for: photoID)
    }

    /// Finishes a swipe started with `beginSwipe(on:)`. An upward swipe keeps
    /// the photo and files it into the favorite album.
    func finishSwipe(outcome: SwipeOutcome, on photoID: String) {
        switch outcome {
        case .keep: finishSwipe(ReviewDecision.keep, on: photoID)
        case .delete: finishSwipe(ReviewDecision.delete, on: photoID)
        case .favorite:
            guard committingPhotoID == photoID else { return }
            committingPhotoID = nil
            keepInFavorite(photoID)
        }
    }

    /// Keeps `photoID` and files it into the favorite album. Does nothing
    /// (and says why) if no favorite is set.
    func keepInFavorite(_ photoID: String) {
        guard let albumID = albumCollection.favoriteAlbumID else {
            alertMessage = "Choose a favorite album in the Albums tab to swipe up."
            return
        }
        keep(photoID, inAlbum: albumID)
    }

    /// Keeps `photoID` and files it into an album in one step, as long as it
    /// is still the photo on screen.
    func keep(_ photoID: String, inAlbum albumID: UUID) {
        guard committingPhotoID == nil else { return }
        guard session.current == photoID else {
            alertMessage = "That photo is no longer up for review, so it wasn't added to the album."
            return
        }
        let added: Bool
        do {
            added = try albumCollection.add(photoID, to: albumID)
        } catch {
            alertMessage = error.localizedDescription
            return
        }
        // Only record a filing this action made, so undo can't remove a
        // photo that was already in the album.
        session.decide(.keep, for: photoID, filedIn: added ? albumID : nil)
        persist()
        if added { syncAdd([photoID], to: albumID) }
    }

    /// Applies the grid's choices to the next photos in the queue in one step.
    /// Applies nothing (and says why) if those photos changed meanwhile.
    @discardableResult
    func decideGroup(_ choices: [(photoID: String, outcome: SwipeOutcome)]) -> Bool {
        guard committingPhotoID == nil, !choices.isEmpty else { return false }
        guard choices.map(\.photoID) == session.upcoming(choices.count) else {
            alertMessage = "The photos changed while you were deciding, so nothing was applied. Please check them again."
            return false
        }
        let favoriteID = albumCollection.favoriteAlbumID
        if choices.contains(where: { $0.outcome == .favorite }) && favoriteID == nil {
            alertMessage = "Choose a favorite album in the Albums tab to swipe up."
            return false
        }
        var items: [ReviewSession.GroupItem] = []
        var filed: [String] = []
        for choice in choices {
            switch choice.outcome {
            case .keep:
                items.append(.init(photoID: choice.photoID, decision: .keep))
            case .delete:
                items.append(.init(photoID: choice.photoID, decision: .delete))
            case .favorite:
                let added = favoriteID.flatMap { try? albumCollection.add(choice.photoID, to: $0) } ?? false
                if added { filed.append(choice.photoID) }
                items.append(.init(photoID: choice.photoID, decision: .keep, filedAlbumID: added ? favoriteID : nil))
            }
        }
        session.decideGroup(items)
        persist()
        if let favoriteID, !filed.isEmpty { syncAdd(filed, to: favoriteID) }
        return true
    }

    /// Reverts the latest decision, or the latest grid set as a whole.
    /// Returns the reverted entries, newest first.
    @discardableResult
    func undo() -> [ReviewSession.UndoEntry] {
        guard committingPhotoID == nil else { return [] }
        let entries = session.undoGroup()
        guard !entries.isEmpty else { return [] }
        var unfiled: [UUID: [String]] = [:]
        for entry in entries {
            if let albumID = entry.filedAlbumID {
                albumCollection.remove(entry.photoID, from: albumID)
                unfiled[albumID, default: []].append(entry.photoID)
            }
        }
        persist()
        for (albumID, photoIDs) in unfiled { syncRemove(photoIDs, from: albumID) }
        return entries
    }

    func resetKeptDecisions() {
        guard committingPhotoID == nil else { return }
        session.resetKept()
        persist()
    }

    func setPrefersGridReview(_ prefersGrid: Bool) {
        guard prefersGridReview != prefersGrid else { return }
        prefersGridReview = prefersGrid
        persist()
    }

    // MARK: Deletion

    func restore(_ photoID: String) {
        guard !isDeleting else { return }
        session.restore(photoID)
        persist()
    }

    /// Keeps the photos the user saw when they confirmed "Keep All". Photos
    /// marked after that stay marked.
    func restoreAll(_ photoIDs: [String]) {
        guard !isDeleting else { return }
        session.restoreAll(photoIDs)
        persist()
    }

    /// Deletes the photos the user confirmed, limited to those still marked
    /// for deletion. Call only after the user confirmed in the app; iOS then
    /// shows its own confirmation too.
    func confirmDeletion(of confirmedIDs: [String]) async {
        guard !isDeleting else { return }
        let marked = Set(session.markedForDeletion)
        var seen = Set<String>()
        let ids = confirmedIDs.filter { marked.contains($0) && seen.insert($0).inserted }
        guard !ids.isEmpty else { return }
        isDeleting = true
        defer { isDeleting = false }
        let result: PhotoDeletionResult
        do {
            result = try await library.deletePhotos(withIdentifiers: ids)
        } catch PhotoLibraryError.userCancelled {
            // The user backed out of the system prompt; keep everything marked.
            return
        } catch {
            alertMessage = "Couldn't delete photos. \(error.localizedDescription)"
            return
        }
        if !result.deleted.isEmpty {
            session.removeDeleted(result.deleted)
            albumCollection.removePhotosEverywhere(Set(result.deleted))
            persist()
        }
        if !result.notDeletable.isEmpty {
            let count = result.notDeletable.count
            let deleted = result.deleted.count
            alertMessage = (deleted > 0 ? "Deleted \(deleted) \(deleted == 1 ? "photo" : "photos"). " : "")
                + "\(count) \(count == 1 ? "photo" : "photos") can't be deleted by Collectly, for example because "
                + "\(count == 1 ? "it was" : "they were") synced from a computer. \(count == 1 ? "It stays" : "They stay") in To Delete."
        }
        if !result.missing.isEmpty {
            // Already gone from the library; a reload drops them from view.
            await reloadLibrary()
        }
    }

    // MARK: Albums

    var albums: [Album] { albumCollection.albums }
    var favoriteAlbum: Album? { albumCollection.favoriteAlbum }

    /// Makes an album the swipe-up favorite, or clears it with `nil`.
    func setFavoriteAlbum(_ albumID: UUID?) {
        do {
            try albumCollection.setFavorite(albumID)
        } catch {
            alertMessage = error.localizedDescription
            return
        }
        persist()
    }

    /// Photos in the album that are currently visible in the library.
    func visiblePhotoIDs(in album: Album) -> [String] {
        album.photoIDs.filter { session.contains($0) }
    }

    @discardableResult
    func createAlbum(named name: String) throws -> Album {
        let album = try albumCollection.create(named: name)
        persist()
        return album
    }

    func renameAlbum(_ albumID: UUID, to name: String) throws {
        try albumCollection.rename(albumID, to: name)
        persist()
        if let newName = albumCollection.album(id: albumID)?.name {
            enqueuePhotosChange(for: albumID) { library, photosID in
                try await library.renamePhotosAlbum(photosID, to: newName)
            }
        }
    }

    func deleteAlbum(_ albumID: UUID) {
        albumCollection.delete(albumID)
        persist()
    }

    func removePhoto(_ photoID: String, fromAlbum albumID: UUID) {
        albumCollection.remove(photoID, from: albumID)
        persist()
        syncRemove([photoID], from: albumID)
    }

    // MARK: Photos albums

    /// Creates a Photos album with the same name and photos, and keeps it in
    /// sync from then on: filing, removing, undo, and renaming carry over.
    func linkAlbumToPhotos(_ albumID: UUID) async {
        guard let album = albumCollection.album(id: albumID), !album.isLinkedToPhotos,
              !linkingAlbumIDs.contains(albumID) else { return }
        linkingAlbumIDs.insert(albumID)
        defer { linkingAlbumIDs.remove(albumID) }
        let photosID: String
        do {
            photosID = try await library.createPhotosAlbum(named: album.name)
        } catch {
            alertMessage = "Couldn't create “\(album.name)” in Photos. \(error.localizedDescription)"
            return
        }
        // The album may have been deleted while Photos was working.
        guard (try? albumCollection.setPhotosAlbumID(photosID, for: albumID)) != nil,
              let current = albumCollection.album(id: albumID) else { return }
        persist()
        syncAdd(current.photoIDs, to: albumID)
        if current.name != album.name {
            let name = current.name
            enqueuePhotosChange(for: albumID) { library, photosID in
                try await library.renamePhotosAlbum(photosID, to: name)
            }
        }
    }

    /// Stops syncing. The Photos album and its photos stay in Photos.
    func unlinkAlbumFromPhotos(_ albumID: UUID) {
        guard albumCollection.album(id: albumID)?.isLinkedToPhotos == true else { return }
        try? albumCollection.setPhotosAlbumID(nil, for: albumID)
        persist()
    }

    private func syncAdd(_ photoIDs: [String], to albumID: UUID) {
        guard !photoIDs.isEmpty else { return }
        enqueuePhotosChange(for: albumID) { library, photosID in
            try await library.addPhotos(photoIDs, toPhotosAlbum: photosID)
        }
    }

    private func syncRemove(_ photoIDs: [String], from albumID: UUID) {
        guard !photoIDs.isEmpty else { return }
        enqueuePhotosChange(for: albumID) { library, photosID in
            try await library.removePhotos(photoIDs, fromPhotosAlbum: photosID)
        }
    }

    /// Queues a change to the album's linked Photos album, if it has one.
    private func enqueuePhotosChange(
        for albumID: UUID,
        _ change: @escaping @MainActor (PhotoLibraryService, String) async throws -> Void
    ) {
        guard let photosID = albumCollection.album(id: albumID)?.photosAlbumID else { return }
        let previous = photosSyncTask
        let library = library
        photosSyncTask = Task { [weak self] in
            await previous?.value
            do {
                try await change(library, photosID)
            } catch {
                self?.photosChangeFailed(error, albumID: albumID, photosID: photosID)
            }
        }
    }

    private func photosChangeFailed(_ error: Error, albumID: UUID, photosID: String) {
        guard let album = albumCollection.album(id: albumID) else { return }
        if error as? PhotoLibraryError == .photosAlbumMissing {
            // Deleted in the Photos app. Unlink instead of retrying forever.
            guard album.photosAlbumID == photosID else { return }
            try? albumCollection.setPhotosAlbumID(nil, for: albumID)
            persist()
            alertMessage = "“\(album.name)” was deleted in Photos, so it's no longer linked. "
                + "Turn on Also in Photos to make a new one."
        } else {
            alertMessage = "Couldn't update “\(album.name)” in Photos. \(error.localizedDescription)"
        }
    }

    // MARK: Persistence

    /// Writes any queued saves, e.g. before the app is suspended.
    func flushPersistence() {
        persistence.flush()
    }

    private func loadPersistedState(isRetry: Bool) {
        // Don't replace changes made in memory while saving was disabled.
        if isRetry && hasUnsavedChanges {
            needsLoadRetry = false
            alertMessage = PersistenceError.unreadable.localizedDescription
            return
        }
        do {
            let state = try persistence.load()
            session = ReviewSession(libraryIDs: session.libraryIDs,
                                    decisions: state.decisions,
                                    deleteMarkedAt: state.deleteMarkedAt)
            albumCollection = AlbumCollection(albums: state.albums, favoriteAlbumID: state.favoriteAlbumID)
            prefersGridReview = state.prefersGridReview
            isSavingEnabled = true
            needsLoadRetry = false
        } catch {
            let persistenceError = error as? PersistenceError
            isSavingEnabled = !(persistenceError?.blocksSaving ?? true)
            if persistenceError == .unreadable && !isRetry {
                // Likely a prewarmed launch while the device was locked. Retry
                // once the app is in use before telling the user.
                needsLoadRetry = true
            } else {
                needsLoadRetry = false
                alertMessage = error.localizedDescription
            }
        }
    }

    private func persist() {
        guard isSavingEnabled else {
            hasUnsavedChanges = true
            return
        }
        let state = PersistedState(decisions: session.decisions,
                                   deleteMarkedAt: session.deleteMarkedAt,
                                   albums: albumCollection.albums,
                                   favoriteAlbumID: albumCollection.favoriteAlbumID,
                                   prefersGridReview: prefersGridReview)
        do {
            try persistence.save(state)
        } catch {
            alertMessage = "Couldn't save your progress. \(error.localizedDescription)"
        }
    }
}
