//
//  PaneDivider.swift
//  Bind
//
//  Split divider matching tab bar base color with invisible resize hit area and centered grabber.
//

import SwiftUI

struct PaneDivider: View {
    enum Growth {
        case leading
        case trailing
    }

    @Binding var width: CGFloat
    let range: ClosedRange<CGFloat>
    let grows: Growth
    var isVisible: Bool = true

    @State private var startWidth: CGFloat?
    @State private var hovering = false

    var body: some View {
        Rectangle()
            .fill(active ? BindStyle.Color.hairlineActive : BindStyle.Color.base)
            .frame(width: isVisible ? BindStyle.Size.paneDivider : 0)
            .frame(maxHeight: .infinity)
            .overlay(alignment: .center) {
                if isVisible {
                    ZStack(alignment: .center) {
                        Color.clear
                            .frame(width: BindStyle.Size.resizeHitArea)
                            .frame(maxHeight: .infinity)
                            .contentShape(Rectangle())

                        // Centered vertical grabber handle on the split line
                        Capsule()
                            .fill(BindStyle.Color.hairlineActive)
                            .frame(
                                width: BindStyle.Size.grabberWidth,
                                height: BindStyle.Size.grabberHeight
                            )
                            .opacity(active ? 1 : 0)
                    }
                    .pointerStyle(.columnResize)
                    .onHover { hovering = $0 }
                    .gesture(
                        DragGesture(minimumDistance: BindStyle.Size.divider, coordinateSpace: .global)
                            .onChanged { v in
                                let start = startWidth ?? width
                                startWidth = start
                                let delta = grows == .trailing ? v.translation.width : -v.translation.width
                                width = min(max(start + delta, range.lowerBound), range.upperBound)
                            }
                            .onEnded { _ in
                                startWidth = nil
                            }
                    )
                }
            }
            .animation(BindStyle.Motion.fade, value: active)
    }

    private var active: Bool {
        isVisible && (hovering || startWidth != nil)
    }
}
