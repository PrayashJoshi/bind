//
//  BindToolbar.swift
//  Bind
//
//  The one in-pane toolbar: fixed height, shared surface, trailing hairline.
//  Every pane header (sidebar, main column, chat, settings) uses this container.
//

import SwiftUI

struct BindToolbar<Content: View>: View {
    @ViewBuilder var content: Content

    var body: some View {
        HStack(spacing: 8) {
            content
        }
        .padding(.horizontal, BindStyle.Size.toolbarInset)
        .frame(height: BindStyle.Size.toolbar)
        .frame(maxWidth: .infinity)
        .background(BindStyle.Color.toolbar)
        .overlay(alignment: .bottom) {
            Rectangle()
                .fill(BindStyle.Color.hairline)
                .frame(height: BindStyle.Size.hairline)
        }
    }
}

/// Icon-only toolbar button with a fixed hit target and a required accessibility label.
struct ToolbarIconButton: View {
    let systemImage: String
    let label: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: systemImage)
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(.secondary)
                .frame(width: BindStyle.Size.toolbarButton, height: BindStyle.Size.toolbarButton)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(label)
        .accessibilityLabel(label)
    }
}

/// A toolbar spinner that appears only when a load takes long enough to notice.
struct LoadingIndicator: View {
    let isActive: Bool
    @State private var isVisible = false

    var body: some View {
        ZStack {
            if isVisible { ProgressView().controlSize(.mini) }
        }
        .frame(width: BindStyle.Size.toolbarButton, height: BindStyle.Size.toolbarButton)
        .accessibilityLabel(isVisible ? "Loading" : "")
        .task(id: isActive) {
            guard isActive else { isVisible = false; return }
            try? await Task.sleep(for: .milliseconds(150))
            if !Task.isCancelled { isVisible = true }
        }
    }
}

/// Compact search field for toolbars.
struct FilterField: View {
    @Binding var text: String
    let prompt: String

    var body: some View {
        HStack(spacing: 5) {
            Image(systemName: "magnifyingglass")
                .foregroundStyle(.secondary)
            TextField(prompt, text: $text)
                .textFieldStyle(.plain)
            if !text.isEmpty {
                Button {
                    text = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Clear filter")
            }
        }
        .font(.system(size: 11.5))
        .padding(.horizontal, 6)
        .frame(height: BindStyle.Size.toolbarControl)
        .background(BindStyle.Color.pane, in: RoundedRectangle(cornerRadius: BindStyle.Radius.control))
        .overlay(
            RoundedRectangle(cornerRadius: BindStyle.Radius.control)
                .stroke(BindStyle.Color.hairline, lineWidth: BindStyle.Size.hairline)
        )
    }
}
