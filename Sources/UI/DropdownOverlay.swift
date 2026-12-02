import SwiftUI

struct AnchorDropdownItem: Identifiable, Hashable {
    let id: String
    let label: String
    init(_ label: String) { self.id = label; self.label = label }
    init(id: String, label: String) { self.id = id; self.label = label }
}

struct AnchorDropdownState {
    let items: [AnchorDropdownItem]
    let selectedId: String
    let anchorFrame: CGRect
    let minWidth: CGFloat
    let maxHeight: CGFloat
    let alignTrailing: Bool
    let onSelect: (String) -> Void
}

struct AnchorFramePreferenceKey: PreferenceKey {
    static var defaultValue: [String: CGRect] = [:]
    static func reduce(value: inout [String: CGRect], nextValue: () -> [String: CGRect]) {
        value.merge(nextValue(), uniquingKeysWith: { _, new in new })
    }
}

extension View {
    func trackDropdownAnchor(_ key: String, in space: CoordinateSpace) -> some View {
        background(
            GeometryReader { geo in
                Color.clear.preference(key: AnchorFramePreferenceKey.self, value: [key: geo.frame(in: space)])
            }
        )
    }
}

/// Android `showHotAnchorMenu` 1:1 recreation: white rounded card with 1pt #E4E8EC border,
/// soft shadow, top-down clip reveal animation, scrollable up to maxHeight, tap outside to dismiss.
struct AnchorDropdownOverlay: View {
    let state: AnchorDropdownState
    let containerSize: CGSize
    let onDismiss: () -> Void
    @State private var revealed = false

    private let rowHeight: CGFloat = 44

    var body: some View {
        let menuWidth = min(max(state.anchorFrame.width, state.minWidth), containerSize.width - 16)
        let desiredHeight = CGFloat(state.items.count) * rowHeight + 8
        let capHeight = state.maxHeight > 0 ? min(desiredHeight, state.maxHeight) : desiredHeight
        let rawTop = state.anchorFrame.maxY - 2
        let availBelow = max(120, containerSize.height - rawTop - 16)
        let menuHeight = min(capHeight, availBelow)

        let rawX = state.alignTrailing ? (state.anchorFrame.maxX - menuWidth) : state.anchorFrame.minX
        let clampedX = max(8, min(containerSize.width - menuWidth - 8, rawX))

        ZStack(alignment: .topLeading) {
            Color.black.opacity(0.001)
                .ignoresSafeArea()
                .onTapGesture { dismissAnimated() }

            ScrollView(.vertical, showsIndicators: false) {
                VStack(spacing: 0) {
                    ForEach(state.items) { item in
                        let isSelected = item.id == state.selectedId
                        Button {
                            dismissAnimated()
                            state.onSelect(item.id)
                        } label: {
                            HStack {
                                Text(item.label)
                                    .font(.system(size: 15, weight: isSelected ? .semibold : .regular))
                                    .foregroundStyle(isSelected ? brandBlue : .primary)
                                    .lineLimit(1)
                                Spacer(minLength: 0)
                            }
                            .padding(.horizontal, 12)
                            .frame(height: rowHeight)
                            .background(isSelected ? Color(red: 0.91, green: 0.96, blue: 0.99) : Color.clear)
                            .clipShape(RoundedRectangle(cornerRadius: 8))
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(4)
            }
            .frame(width: menuWidth, height: menuHeight)
            .background(Color(.systemBackground))
            .clipShape(RoundedRectangle(cornerRadius: 12))
            .overlay(
                RoundedRectangle(cornerRadius: 12)
                    .stroke(Color(red: 0.89, green: 0.91, blue: 0.93), lineWidth: 1)
            )
            .shadow(color: .black.opacity(0.10), radius: 12, y: 4)
            .scaleEffect(x: 1.0, y: revealed ? 1.0 : 0.01, anchor: .top)
            .opacity(revealed ? 1.0 : 0.0)
            .offset(x: clampedX, y: rawTop)
        }
        .onAppear {
            withAnimation(.easeOut(duration: 0.18)) {
                revealed = true
            }
        }
    }

    private func dismissAnimated() {
        withAnimation(.easeIn(duration: 0.12)) {
            revealed = false
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) {
            onDismiss()
        }
    }
}
