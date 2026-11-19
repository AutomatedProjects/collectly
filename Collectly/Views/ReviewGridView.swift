import SwiftUI
import UIKit

/// Four photos at a time. Every tile starts as Keep; swipe a tile right
/// (keep), left (delete), or up (favorite album), or tap it to flip between
/// Keep and Delete. Nothing is recorded until Done, which applies all of them
/// at once. Undo reverses the whole set.
struct ReviewGridView: View {
    static let pageSize = 4

    /// Choices for the photos on screen, keyed by photo ID. Owned by the
    /// review screen so an undo can put the previous choices back.
    @Binding var choices: [String: SwipeOutcome]

    @Environment(AppModel.self) private var model

    private var photoIDs: [String] { model.session.upcoming(Self.pageSize) }

    private func choice(for photoID: String) -> SwipeOutcome {
        // A favorite choice falls back to Keep if the favorite was cleared.
        let outcome = choices[photoID] ?? .keep
        return outcome == .favorite && model.favoriteAlbum == nil ? .keep : outcome
    }

    var body: some View {
        let ids = photoIDs
        VStack(spacing: 12) {
            Grid(horizontalSpacing: 10, verticalSpacing: 10) {
                ForEach(0..<2, id: \.self) { row in
                    GridRow {
                        ForEach(0..<2, id: \.self) { column in
                            let index = row * 2 + column
                            if index < ids.count {
                                GridTile(photoID: ids[index], outcome: choice(for: ids[index])) { outcome in
                                    choices[ids[index]] = outcome
                                }
                            } else {
                                Color.clear
                            }
                        }
                    }
                }
            }
            .frame(maxHeight: .infinity)

            Button(action: applyChoices) {
                Text(summary(for: ids))
                    .font(.headline)
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
            .disabled(ids.isEmpty)

            Text(model.favoriteAlbum.map { "Swipe a photo right to keep, left to delete, or up for \($0.name). Tap to flip." }
                 ?? "Swipe a photo right to keep or left to delete. Tap to flip.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
        }
    }

    private func summary(for ids: [String]) -> String {
        let outcomes = ids.map(choice(for:))
        let deletes = outcomes.filter { $0 == .delete }.count
        let kept = outcomes.count - deletes
        return deletes == 0 ? "Done · Keep \(kept)" : "Done · Keep \(kept), Delete \(deletes)"
    }

    private func applyChoices() {
        let ids = photoIDs
        let applied = model.decideGroup(ids.map { (photoID: $0, outcome: choice(for: $0)) })
        guard applied else { return }
        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
        withAnimation {
            for id in ids { choices[id] = nil }
        }
    }
}

/// One photo in the grid. Swipes and taps only change its mark.
private struct GridTile: View {
    let photoID: String
    let outcome: SwipeOutcome
    let onChange: (SwipeOutcome) -> Void

    @Environment(AppModel.self) private var model
    @State private var offset: CGSize = .zero

    private var favoriteName: String? { model.favoriteAlbum?.name }

    var body: some View {
        GeometryReader { proxy in
            PhotoImageView(photoID: photoID, pointSize: proxy.size, contentMode: .fill)
                .frame(width: proxy.size.width, height: proxy.size.height)
                .clipped()
        }
        .background(Color(.secondarySystemBackground))
        .overlay {
            if outcome == .delete {
                Color.red.opacity(0.35)
            }
        }
        .overlay(alignment: .bottomLeading) {
            Badge(outcome: outcome, favoriteName: favoriteName)
                .padding(8)
        }
        .clipShape(RoundedRectangle(cornerRadius: 16))
        .overlay(RoundedRectangle(cornerRadius: 16).strokeBorder(borderColor, lineWidth: outcome == .keep ? 0 : 4))
        .contentShape(RoundedRectangle(cornerRadius: 16))
        .offset(x: offset.width * 0.4, y: offset.height * 0.4)
        .onTapGesture {
            UISelectionFeedbackGenerator().selectionChanged()
            withAnimation(.snappy) { onChange(outcome == .delete ? .keep : .delete) }
        }
        .gesture(dragGesture)
        .animation(.snappy, value: outcome)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Photo")
        .accessibilityValue(accessibilityValue)
        .accessibilityHint("Double-tap to switch between keep and delete.")
        .accessibilityAddTraits(.isButton)
        .accessibilityAction { onChange(outcome == .delete ? .keep : .delete) }
        .accessibilityAction(named: "Keep") { onChange(.keep) }
        .accessibilityAction(named: "Mark for Deletion") { onChange(.delete) }
        .accessibilityActions {
            if let favoriteName {
                Button("Keep in \(favoriteName)") { onChange(.favorite) }
            }
        }
    }

    private var borderColor: Color {
        switch outcome {
        case .keep: .clear
        case .delete: .red
        case .favorite: .yellow
        }
    }

    private var accessibilityValue: String {
        switch outcome {
        case .keep: "Keep"
        case .delete: "Delete"
        case .favorite: "Keep in \(favoriteName ?? "favorite album")"
        }
    }

    private var dragGesture: some Gesture {
        DragGesture(minimumDistance: 12)
            .onChanged { offset = $0.translation }
            .onEnded { value in
                let result = SwipeDecider.outcome(translation: value.translation,
                                                  predictedEndTranslation: value.predictedEndTranslation,
                                                  allowsFavorite: favoriteName != nil,
                                                  distance: SwipeDecider.tileDistanceThreshold,
                                                  flick: SwipeDecider.tileFlickThreshold)
                if let result {
                    UIImpactFeedbackGenerator(style: .light).impactOccurred()
                    onChange(result)
                }
                withAnimation(.spring(response: 0.3, dampingFraction: 0.7)) { offset = .zero }
            }
    }
}

private struct Badge: View {
    let outcome: SwipeOutcome
    let favoriteName: String?

    var body: some View {
        Label(text, systemImage: symbol)
            .font(.caption.weight(.bold))
            .lineLimit(1)
            .foregroundStyle(.white)
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(color, in: Capsule())
    }

    private var text: String {
        switch outcome {
        case .keep: "Keep"
        case .delete: "Delete"
        case .favorite: favoriteName ?? "Favorite"
        }
    }

    private var symbol: String {
        switch outcome {
        case .keep: "heart.fill"
        case .delete: "trash.fill"
        case .favorite: "star.fill"
        }
    }

    private var color: Color {
        switch outcome {
        case .keep: .green
        case .delete: .red
        case .favorite: .orange
        }
    }
}

#Preview {
    @Previewable @State var choices: [String: SwipeOutcome] = [:]
    ReviewGridView(choices: $choices)
        .padding()
        .environment(AppModel(library: MockPhotoLibraryService(), persistence: InMemoryPersistenceStore()))
}
