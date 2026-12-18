import SwiftUI

/// The preview and inspector share the detail column, so toggling the inspector can resize the
/// preview without moving the workspace window or sidebar.
struct WorkspaceDetail: View {
    let model: AppModel
    let inspectorSourceID: String?
    let showsInspector: Bool
    @AppStorage("InspectorWidth") private var preferredWidth = 300.0
    @GestureState private var dragOffset: CGFloat = 0
    @Environment(\.layoutDirection) private var layoutDirection

    private let minimumDetailWidth: CGFloat = 360
    private let minimumInspectorWidth: CGFloat = 250

    var body: some View {
        GeometryReader { geometry in
            let maximumWidth = min(400, max(minimumInspectorWidth, geometry.size.width - minimumDetailWidth - 1))
            let restingWidth = clampedWidth(CGFloat(preferredWidth), maximum: maximumWidth)
            let width = clampedWidth(restingWidth + dragOffset, maximum: maximumWidth)
            HStack(spacing: 0) {
                DetailView(model: model)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                if let inspectorSourceID {
                    HStack(spacing: 0) {
                        divider(restingWidth: restingWidth, maximumWidth: maximumWidth)
                        InspectorView(model: model, sourceID: inspectorSourceID)
                            .frame(width: width)
                            .frame(maxHeight: .infinity)
                            .background(Color(nsColor: .windowBackgroundColor))
                    }
                    // Reveal the pane at its full width while the preview changes size.
                    .frame(width: showsInspector ? width + 1 : 0, alignment: .leading)
                    .clipped()
                    // A focused text field can still receive keys while the pane is clipped.
                    .disabled(!showsInspector)
                    .allowsHitTesting(showsInspector)
                    .accessibilityHidden(!showsInspector)
                }
            }
        }
        .frame(minWidth: minimumDetailWidth)
    }

    private func clampedWidth(_ width: CGFloat, maximum: CGFloat) -> CGFloat {
        min(max(width, minimumInspectorWidth), maximum)
    }

    private func divider(restingWidth: CGFloat, maximumWidth: CGFloat) -> some View {
        let direction: CGFloat = layoutDirection == .leftToRight ? -1 : 1
        return Divider()
            .frame(width: 1)
            .overlay {
                Color.clear
                    .frame(width: 9)
                    .contentShape(Rectangle())
                    .pointerStyle(.columnResize)
                    .gesture(DragGesture(minimumDistance: 1, coordinateSpace: .global)
                        .updating($dragOffset) { value, offset, _ in
                            offset = direction * value.translation.width
                        }
                        .onEnded { value in
                            preferredWidth = Double(clampedWidth(restingWidth + direction * value.translation.width,
                                                                 maximum: maximumWidth))
                        })
                    .accessibilityElement()
                    .accessibilityLabel("Inspector width")
                    .accessibilityValue(Text("\(Int(restingWidth)) points"))
                    .accessibilityAdjustableAction { adjustment in
                        switch adjustment {
                        case .increment:
                            preferredWidth = Double(clampedWidth(restingWidth + 10, maximum: maximumWidth))
                        case .decrement:
                            preferredWidth = Double(clampedWidth(restingWidth - 10, maximum: maximumWidth))
                        @unknown default: break
                        }
                    }
            }
    }
}

extension FocusedValues {
    @Entry var inspectorPresentation: Binding<Bool>?
}

struct WorkspaceInspectorCommands: Commands {
    @FocusedValue(\.inspectorPresentation) private var inspector

    var body: some Commands {
        CommandGroup(after: .sidebar) {
            Button(inspector?.wrappedValue == true ? "Hide Inspector" : "Show Inspector") {
                inspector?.wrappedValue.toggle()
            }
            .keyboardShortcut("i", modifiers: [.control, .command])
            .disabled(inspector == nil)
        }
    }
}
