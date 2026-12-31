import SwiftUI

/// Places in the window, in points from its upper left corner. Measured in the macOS installer.
enum Metrics {
    static let window = CGSize(width: 800, height: 632)
    /// A part of the window's height. SwiftUI adds it to the size of the content.
    static let titleBar: CGFloat = 32
    static let middle: CGFloat = 400
    static let title: CGFloat = 275
    static let welcomeTitle: CGFloat = 451
    static let subtitle: CGFloat = 325
    static let welcomeSubtitle: CGFloat = 500
    static let buttons: CGFloat = 585
    /// Between the subtitle and the footer
    static let content = CGRect(x: 20, y: 347, width: 760, height: 190)
    /// One line below the content. Its place is kept also when it is empty, so that nothing moves when a warning comes.
    static let footer: CGFloat = 551
    static let boxWidth: CGFloat = 580
    /// Every row with a control. The box ends in the middle of the fourth, which shows that there are more.
    static let row: CGFloat = 52
    /// Every control in a row, whatever is chosen in it
    static let control: CGFloat = 200
    static let card = CGSize(width: 148, height: 171)
}

extension View {
    func installerTitle() -> some View {
        font(.system(size: 26, weight: .bold)).accessibilityAddTraits(.isHeader)
    }
}

/// A page: a sentence, what belongs to it, and the buttons at the bottom.
struct PageLayout<Content: View, Footer: View, Buttons: View>: View {
    var subtitle: String
    var subtitlePosition = Metrics.subtitle
    @ViewBuilder var content: Content
    @ViewBuilder var footer: Footer
    @ViewBuilder var buttons: Buttons

    var body: some View {
        ZStack {
            Text(subtitle)
                .font(.system(size: 14))
                .lineLimit(1)
                .minimumScaleFactor(0.8)
                // For VoiceOver this sentence is what the page is about
                .accessibilityAddTraits(.isHeader)
                .frame(maxWidth: 700)
                .position(x: Metrics.middle, y: subtitlePosition)
            content
                .frame(width: Metrics.content.width, height: Metrics.content.height)
                .position(x: Metrics.content.midX, y: Metrics.content.midY)
            HStack(spacing: 8) { footer }
                .font(.system(size: 11))
                .frame(width: Metrics.boxWidth, height: 20)
                .position(x: Metrics.middle, y: Metrics.footer)
            EqualWidths(spacing: 7) { buttons }
                .buttonStyle(InstallerButtonStyle())
                .position(x: Metrics.middle, y: Metrics.buttons)
        }
    }
}

extension PageLayout where Footer == EmptyView {
    init(subtitle: String, subtitlePosition: CGFloat = Metrics.subtitle, @ViewBuilder content: () -> Content, @ViewBuilder buttons: () -> Buttons) {
        self.init(subtitle: subtitle, subtitlePosition: subtitlePosition, content: content, footer: { EmptyView() }, buttons: buttons)
    }
}

/// Buttons beside each other, all as wide as the widest: a different size would look like a different meaning.
struct EqualWidths: Layout {
    var spacing: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let size = largest(subviews)
        return CGSize(width: size.width * CGFloat(subviews.count) + spacing * CGFloat(max(subviews.count - 1, 0)), height: size.height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let size = largest(subviews)
        for (index, subview) in subviews.enumerated() {
            subview.place(at: CGPoint(x: bounds.minX + (size.width + spacing) * CGFloat(index), y: bounds.minY), proposal: ProposedViewSize(size))
        }
    }

    private func largest(_ subviews: Subviews) -> CGSize {
        subviews.map { $0.sizeThatFits(.unspecified) }.reduce(.zero) { CGSize(width: max($0.width, $1.width), height: max($0.height, $1.height)) }
    }
}

/// A row in a box: what it is about at the left, and its control in a column of its own at the right. All rows have the same height.
struct ControlRow<Picture: View, Control: View>: View {
    let title: String
    let detail: String
    var isProblem = false
    @ViewBuilder var picture: Picture
    @ViewBuilder var control: Control

    var body: some View {
        HStack(spacing: 12) {
            picture
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.system(size: 13, weight: .medium))
                Text(detail)
                    .font(.system(size: 11))
                    .foregroundStyle(isProblem ? AnyShapeStyle(.red) : AnyShapeStyle(.secondary))
                    .minimumScaleFactor(0.91)
                    .help(detail)
            }
            .lineLimit(1)
            Spacer(minLength: 0)
            control
        }
        .frame(height: Metrics.row)
    }
}

/// Back and Continue, as nearly every page has them.
struct NavigationButtons: View {
    let model: InstallerModel

    var body: some View {
        Button("Back") { model.goBack() }
            .keyboardShortcut(.cancelAction)
        Button("Continue") { model.goForward() }
            .keyboardShortcut(.return, modifiers: [])
            .disabled(!model.canContinue)
    }
}

struct InstallerButtonStyle: ButtonStyle {
    var isProminent = false

    func makeBody(configuration: Configuration) -> some View {
        Face(configuration: configuration, isProminent: isProminent)
    }

    private struct Face: View {
        let configuration: Configuration
        let isProminent: Bool
        @Environment(\.isEnabled) private var isEnabled

        var body: some View {
            configuration.label
                .font(.system(size: 13))
                .lineLimit(1)
                .foregroundStyle(isProminent ? AnyShapeStyle(.white) : AnyShapeStyle(.primary))
                .opacity(isEnabled ? 1 : 0.35)
                .padding(.horizontal, 12)
                .frame(minWidth: 83, maxWidth: .infinity, minHeight: 28)
                .background(isProminent ? AnyShapeStyle(.tint) : AnyShapeStyle(Color.installerButton.opacity(isEnabled ? 1 : 0.5)), in: .capsule)
                .overlay(Capsule().fill(.primary.opacity(configuration.isPressed ? 0.12 : 0)))
                .contentShape(.capsule)
        }
    }
}

/// The frame of the licence in the macOS installer. Scrolls if there is more in it than fits.
struct ScrollBox<Content: View>: View {
    @ViewBuilder var content: Content

    var body: some View {
        ScrollView {
            VStack(spacing: 0) { content }
                .padding(.horizontal, 16)
        }
        .scrollBounceBehavior(.basedOnSize)
        .scrollIndicatorsFlash(onAppear: true)
        .background(Color.installerBox)
        .border(Color.installerBoxBorder)
        .frame(width: Metrics.boxWidth, height: Metrics.content.height)
    }
}

/// Something to select: a picture with a name and small lines below it.
struct SelectionCard<Picture: View>: View {
    let title: String
    let lines: [String]
    let isSelected: Bool
    var isAvailable = true
    let action: () -> Void
    @ViewBuilder var picture: Picture
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.accessibilityDifferentiateWithoutColor) private var needsShape

    var body: some View {
        Button(action: action) {
            VStack(spacing: 2) {
                picture
                    .frame(width: 92, height: 92)
                    .accessibilityHidden(true) // the title says the same
                    .padding(.bottom, 4)
                Group {
                    Text(title).font(.system(size: 13)).minimumScaleFactor(0.85).foregroundStyle(isAvailable ? .primary : .secondary)
                    // 10 points are the least on a Mac, and why something can't be chosen has to be readable
                    ForEach(lines, id: \.self) { Text($0).font(.system(size: 10)).foregroundStyle(isAvailable ? .primary : .secondary) }
                }
                .lineLimit(1)
                .truncationMode(.middle)
            }
            .padding(.horizontal, 4)
            .padding(.top, 16)
            .frame(width: Metrics.card.width, height: Metrics.card.height, alignment: .top)
            .background(isSelected ? Color.installerSelection : .clear, in: .rect(cornerRadius: 12))
            .overlay { if isSelected, contrast == .increased || needsShape { RoundedRectangle(cornerRadius: 12).strokeBorder(.primary, lineWidth: 2) } }
            .contentShape(.rect)
        }
        .buttonStyle(CardButtonStyle())
        .disabled(!isAvailable)
        .help(([title] + lines).joined(separator: "\n"))
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}

/// The system's plain style would dim an unavailable card once more, until nobody can read why it is unavailable.
private struct CardButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View { configuration.label.opacity(configuration.isPressed ? 0.7 : 1) }
}

/// Cards beside each other, in the middle while they fit.
struct CardRow<Content: View>: View {
    @ViewBuilder var content: Content

    var body: some View {
        ScrollView(.horizontal) {
            HStack(spacing: 5) { content }
                .frame(minWidth: Metrics.content.width, minHeight: Metrics.content.height)
        }
        .scrollBounceBehavior(.basedOnSize)
        .scrollIndicators(.automatic)
        .scrollIndicatorsFlash(onAppear: true)
    }
}
