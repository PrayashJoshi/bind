//
//  TabShape.swift
//  Bind
//
//  Custom tab shape with rounded top corners and outward concave bottom flares.
//

import SwiftUI

@MainActor
struct TabShape: Shape {
    var topRadius: CGFloat = BindStyle.Radius.tabTop
    var concaveRadius: CGFloat = BindStyle.Radius.tabConcave

    nonisolated func path(in rect: CGRect) -> Path {
        var path = Path()

        let tr = min(topRadius, rect.height / 2, rect.width / 4)
        let cr = min(concaveRadius, rect.height / 2, rect.width / 4)

        // 1. Bottom-left point
        path.move(to: CGPoint(x: rect.minX, y: rect.maxY))

        // 2. Left concave flare curving outward into the bar
        path.addArc(
            center: CGPoint(x: rect.minX, y: rect.maxY - cr),
            radius: cr,
            startAngle: .degrees(90),
            endAngle: .degrees(0),
            clockwise: true
        )

        // 3. Left vertical line
        path.addLine(to: CGPoint(x: rect.minX + cr, y: rect.minY + tr))

        // 4. Top-left convex corner
        path.addArc(
            center: CGPoint(x: rect.minX + cr + tr, y: rect.minY + tr),
            radius: tr,
            startAngle: .degrees(180),
            endAngle: .degrees(270),
            clockwise: false
        )

        // 5. Top horizontal line
        path.addLine(to: CGPoint(x: rect.maxX - cr - tr, y: rect.minY))

        // 6. Top-right convex corner
        path.addArc(
            center: CGPoint(x: rect.maxX - cr - tr, y: rect.minY + tr),
            radius: tr,
            startAngle: .degrees(270),
            endAngle: .degrees(0),
            clockwise: false
        )

        // 7. Right vertical line
        path.addLine(to: CGPoint(x: rect.maxX - cr, y: rect.maxY - cr))

        // 8. Right concave flare curving outward into the bar
        path.addArc(
            center: CGPoint(x: rect.maxX, y: rect.maxY - cr),
            radius: cr,
            startAngle: .degrees(180),
            endAngle: .degrees(90),
            clockwise: true
        )

        // 9. Bottom baseline
        path.addLine(to: CGPoint(x: rect.minX, y: rect.maxY))
        path.closeSubpath()

        return path
    }
}
