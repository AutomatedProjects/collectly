import CoreGraphics

/// What a finished drag on the review card means.
enum SwipeOutcome: Equatable, Sendable {
    /// Right: keep.
    case keep
    /// Left: mark for deletion.
    case delete
    /// Up: keep and file into the favorite album.
    case favorite
}

/// Turns a drag into a review decision.
enum SwipeDecider {
    /// How far the card must be dragged to count as a decision.
    static let distanceThreshold: CGFloat = 120
    /// How far a quick flick must be projected to travel to count.
    static let flickThreshold: CGFloat = 300

    /// Right = keep, left = delete, `nil` = snap back.
    static func decision(translation: CGFloat, predictedEndTranslation: CGFloat,
                         distance: CGFloat = distanceThreshold, flick: CGFloat = flickThreshold) -> ReviewDecision? {
        if translation >= distance || (translation > 0 && predictedEndTranslation >= flick) {
            return .keep
        }
        if translation <= -distance || (translation < 0 && predictedEndTranslation <= -flick) {
            return .delete
        }
        return nil
    }

    /// Right = keep, left = delete, up = favorite (only when `allowsFavorite`),
    /// `nil` = snap back. A mostly-vertical drag never counts as left or right,
    /// so an upward swipe can't be read as a delete by accident.
    /// Smaller thresholds for the grid's tiles.
    static let tileDistanceThreshold: CGFloat = 50
    static let tileFlickThreshold: CGFloat = 150

    static func outcome(translation: CGSize, predictedEndTranslation: CGSize, allowsFavorite: Bool,
                        distance: CGFloat = distanceThreshold, flick: CGFloat = flickThreshold) -> SwipeOutcome? {
        if isVertical(translation) {
            guard allowsFavorite else { return nil }
            let up = -translation.height
            let predictedUp = -predictedEndTranslation.height
            if up >= distance || (up > 0 && predictedUp >= flick) {
                return .favorite
            }
            return nil
        }
        switch decision(translation: translation.width, predictedEndTranslation: predictedEndTranslation.width,
                        distance: distance, flick: flick) {
        case .keep: return .keep
        case .delete: return .delete
        case nil: return nil
        }
    }

    /// `true` when the drag is mostly upward or downward.
    static func isVertical(_ translation: CGSize) -> Bool {
        abs(translation.height) > abs(translation.width)
    }

    /// 0...1 strength of the on-card KEEP/DELETE/FAVORITE hint while dragging.
    static func hintStrength(translation: CGFloat) -> Double {
        min(Double(abs(translation) / distanceThreshold), 1)
    }
}
