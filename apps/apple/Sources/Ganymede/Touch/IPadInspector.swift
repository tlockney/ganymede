#if os(iOS)
import SwiftUI
import UIKit

/// The iPad's right inspector as a resizable trailing column in wide landscape
/// (#276, #123): Variables and Agent, sharing `InspectorController`,
/// `VariablesInspector`, and `AgentInspectorView`.
struct IPadInspectorColumn: View {
    @Bindable var inspector: InspectorController
    var page: PageModel
    /// The width of the detail area shared by the notebook and inspector.
    let available: Double
    /// Whether the inspector fills the entire screen.
    var fills = false
    var onToggleFill: () -> Void
    var onClose: () -> Void
    /// The width when a drag of the leading resize edge began.
    @State private var dragStart: Double?

    var body: some View {
        HStack(spacing: 0) {
            if !fills { resizeEdge }
            IPadInspectorBody(
                inspector: inspector,
                page: page,
                fills: fills,
                isSheet: false,
                onToggleFill: onToggleFill,
                onClose: onClose,
                onJump: fills ? onToggleFill : {}
            )
        }
        .frame(width: fills ? nil : CGFloat(InspectorController.clamp(inspector.width, available: available)))
        .frame(maxWidth: fills ? .infinity : nil, maxHeight: .infinity)
        .background(Color(uiColor: .secondarySystemBackground).ignoresSafeArea(.container, edges: [.top, .bottom]))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("inspector-panel")
    }

    /// Leading resize edge: subtle separator and vertical grabber handle for
    /// touch and pointer dragging.
    private var resizeEdge: some View {
        ZStack {
            Rectangle()
                .fill(Color(uiColor: .separator))
                .frame(width: 1)
                .frame(maxHeight: .infinity)
            Capsule()
                .fill(Color.secondary.opacity(0.45))
                .frame(width: 4, height: 36)
        }
        .frame(width: 14)
        .frame(maxHeight: .infinity)
        .contentShape(Rectangle())
        .gesture(
            DragGesture(minimumDistance: 1, coordinateSpace: .global)
                .onChanged { drag in
                    let start = dragStart ?? InspectorController.clamp(inspector.width, available: available)
                    dragStart = start
                    inspector.resize(to: start - drag.translation.width, available: available)
                }
                .onEnded { _ in dragStart = nil }
        )
        .accessibilityElement()
        .accessibilityLabel("Resize the inspector")
        .accessibilityIdentifier("inspector-resize-edge")
    }
}

/// The iPad's right inspector presented as a sheet in portrait or narrow Split
/// View (#276, #123): segmented Variables | Agent picker, expand/restore detent
/// control, Done button, and shared inspector content.
struct IPadInspectorSheet: View {
    @Bindable var inspector: InspectorController
    var page: PageModel
    var onClose: () -> Void
    @State private var detent: PresentationDetent = .medium

    private var isExpanded: Bool { detent == .large }

    var body: some View {
        IPadInspectorBody(
            inspector: inspector,
            page: page,
            fills: isExpanded,
            isSheet: true,
            onToggleFill: {
                detent = isExpanded ? .medium : .large
            },
            onClose: onClose,
            onJump: onClose
        )
        .background(Color(uiColor: .secondarySystemBackground).ignoresSafeArea())
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("inspector-panel")
        .presentationDetents([.medium, .large], selection: $detent)
        .presentationDragIndicator(.visible)
    }
}

/// Shared interior for both the iPad trailing column and portrait sheet.
private struct IPadInspectorBody: View {
    @Bindable var inspector: InspectorController
    var page: PageModel
    let fills: Bool
    let isSheet: Bool
    let onToggleFill: () -> Void
    let onClose: () -> Void
    let onJump: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            switch inspector.tab {
            case .variables:
                VariablesInspector(page: page, onExpandModal: {
                    switch InspectorController.expandModalLayoutAction(fills: fills, isSheet: isSheet) {
                    case .dismissSheet: onClose()
                    case .exitFill: onToggleFill()
                    case .none: break
                    }
                })
            case .agent:
                AgentInspectorView(page: page, agent: page.agent, onJump: onJump)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var header: some View {
        HStack(spacing: 6) {
            Picker("Inspector", selection: $inspector.tab) {
                ForEach(InspectorTab.allCases) { tab in
                    Text(tab.title).tag(tab)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .frame(maxWidth: fills && !isSheet ? 320 : .infinity)
            .accessibilityIdentifier("inspector-tab-picker")

            if fills && !isSheet {
                Spacer(minLength: 0)
            }

            Button(action: onToggleFill) {
                Image(systemName: fills ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right")
                    .frame(width: 36, height: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(fills ? "Restore the inspector" : "Fill the screen with the inspector")
            .accessibilityIdentifier("inspector-fill-button")

            if isSheet {
                Button("Done", action: onClose)
                    .font(.body.weight(.semibold))
                    .frame(minHeight: 44)
                    .accessibilityIdentifier("inspector-close-button")
            } else if fills {
                Button(action: onClose) {
                    Image(systemName: "xmark")
                        .frame(width: 36, height: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Hide Inspector")
                .accessibilityIdentifier("inspector-close-button")
            }
        }
        .padding(.horizontal, isSheet ? 14 : 8)
        .padding(.top, isSheet ? 14 : 4)
        .padding(.bottom, 4)
        .frame(minHeight: 48)
    }
}
#endif
