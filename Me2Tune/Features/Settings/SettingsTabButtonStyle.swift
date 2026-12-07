import SwiftUI

struct SettingsTabButtonStyle: ButtonStyle {
    enum Kind {
        case navigation
        case period
    }

    @Environment(\.colorScheme) private var colorScheme

    let kind: Kind
    let isSelected: Bool
    let namespace: Namespace.ID

    static func select<Value: Equatable>(_ value: Value, in selection: Binding<Value>) {
        guard selection.wrappedValue != value else { return }
        let event = NSApp.currentEvent?.type
        withTransaction(\.disablesAnimations, event == .keyDown || event == .keyUp) {
            selection.wrappedValue = value
        }
    }

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .foregroundStyle(isSelected ? Color.accentColor : Color(nsColor: .secondaryLabelColor))
            .animation(.easeInOut(duration: 0.15), value: isSelected)
            .background {
                shape.fill(Color.primary.opacity(configuration.isPressed ? 0.04 : 0))
                    .animation(.easeOut(duration: configuration.isPressed ? 0.08 : 0.10), value: configuration.isPressed)
            }
            .background {
                if isSelected {
                    selectionBackground
                        .matchedGeometryEffect(id: "selection", in: namespace)
                }
            }
            .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    private var shape: RoundedRectangle {
        RoundedRectangle(cornerRadius: kind == .navigation ? 6 : 8, style: .continuous)
    }

    @ViewBuilder
    private var selectionBackground: some View {
        switch kind {
        case .navigation:
            shape.fill(Color.accentColor.opacity(0.1))
        case .period:
            let dark = colorScheme == .dark
            shape.fill(Color(nsColor: .controlBackgroundColor).opacity(dark ? 0.72 : 0.68))
                .overlay {
                    shape.stroke(Color.accentColor.opacity(dark ? 0.26 : 0.16), lineWidth: 1)
                }
                .shadow(color: .black.opacity(dark ? 0.14 : 0.05), radius: dark ? 8 : 4, x: 0, y: 1)
        }
    }
}

struct SettingsTabAnimation<Selection: Equatable>: ViewModifier {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let selection: Selection

    func body(content: Content) -> some View {
        content.animation(reduceMotion ? nil : .smooth(duration: 0.2, extraBounce: 0), value: selection)
    }
}
