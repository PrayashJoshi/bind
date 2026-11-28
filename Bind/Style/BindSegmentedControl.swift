//
//  BindSegmentedControl.swift
//  Bind
//
//  Compact icon segments with a sliding thumb and an empty state. `Picker(.segmented)` always has a selection,
//  and these controls need none: clicking the selected segment reports nil.
//

import SwiftUI

struct BindSegmentedControl<Item: Hashable>: View {
    let items: [Item]
    let selection: Item?
    let icon: (Item) -> String
    let label: (Item) -> String
    let onSelect: (Item?) -> Void

    @Namespace private var thumb
    @State private var hovered: Item?

    var body: some View {
        HStack(spacing: 0) {
            ForEach(items, id: \.self) { item in
                segment(item, isSelected: item == selection)
            }
        }
        .animation(BindStyle.Motion.fast, value: selection)
        .animation(BindStyle.Motion.fast, value: hovered)
    }

    private func segment(_ item: Item, isSelected: Bool) -> some View {
        Button { onSelect(isSelected ? nil : item) } label: {
            Image(systemName: icon(item))
                .font(BindStyle.Font.pill)
                .foregroundStyle(isSelected ? .primary : .secondary)
                .frame(width: BindStyle.Size.pillHeight + 6, height: BindStyle.Size.pillHeight)
                .background {
                    if isSelected {
                        Capsule()
                            .fill(BindStyle.Color.pressed)
                            .matchedGeometryEffect(id: "thumb", in: thumb)
                    } else if hovered == item {
                        Capsule().fill(BindStyle.Color.hover)
                    }
                }
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .onHover { hovered = $0 ? item : (hovered == item ? nil : hovered) }
        .help(label(item))
        .accessibilityLabel(label(item))
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}
