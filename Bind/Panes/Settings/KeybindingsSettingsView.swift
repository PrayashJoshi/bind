//
//  KeybindingsSettingsView.swift
//  Bind
//
//  Interactive Keybindings editor and recorder for SettingsView.
//

import AppKit
import SwiftUI

public struct KeybindingsSettingsView: View {
    @State private var store: KeymapStore = .shared
    @State private var searchText: String = ""
    @State private var recordingAction: BindAction? = nil
    @State private var eventMonitor: Any? = nil

    private let categories = ["Workspace", "Tabs", "Chat", "Library", "Document"]

    /// A key another action already holds. Nothing changes until the user says to take it over.
    private struct PendingTakeover {
        let action: BindAction
        let shortcut: KeyShortcut
        let holder: BindAction
    }
    @State private var pendingTakeover: PendingTakeover?
    /// An editor key the recorder refused for a global action.
    @State private var refusedShortcut: KeyShortcut?

    public init() {}

    public var body: some View {
        VStack(spacing: 0) {
            headerBar

            // Warning Banner for parse/disk errors
            if let error = store.parseError {
                HStack(spacing: 10) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.yellow)
                        .font(.system(size: 14))

                    VStack(alignment: .leading, spacing: 2) {
                        Text("keymap.json Parse Error")
                            .font(.system(size: 12, weight: .semibold))
                        Text(error)
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                    }

                    Spacer()

                    Button("Reload") {
                        store.reloadFromDisk()
                    }
                    .controlSize(.small)

                    Button("Reset Defaults") {
                        store.resetToDefaults()
                    }
                    .controlSize(.small)
                }
                .padding(.horizontal, 20)
                .padding(.vertical, 10)
                .background(Color.yellow.opacity(0.12))

                Rectangle()
                    .fill(BindStyle.Color.hairline)
                    .frame(height: BindStyle.Size.hairline)
            }

            // Grouped Action List
            ScrollView {
                VStack(alignment: .leading, spacing: 22) {
                    let visibleCategories = categories.filter { hasMatchingActions(in: $0) }

                    if visibleCategories.isEmpty {
                        ContentUnavailableView(
                            "No Actions Found",
                            systemImage: "keyboard",
                            description: Text("No keybindings match \"\(searchText)\".")
                        )
                        .padding(.top, 40)
                    } else {
                        ForEach(visibleCategories, id: \.self) { category in
                            categorySection(category)
                        }
                    }
                }
                .padding(20)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(BindStyle.Color.pane)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(BindStyle.Color.pane)
        .onDisappear {
            stopRecording()
        }
        .alert(
            "\(pendingTakeover?.shortcut.displaySymbols ?? "") is already in use",
            isPresented: Binding(get: { pendingTakeover != nil }, set: { if !$0 { pendingTakeover = nil } })
        ) {
            Button("Replace") {
                if let pending = pendingTakeover { store.setShortcut(pending.shortcut, for: pending.action) }
                pendingTakeover = nil
            }
            Button("Cancel", role: .cancel) { pendingTakeover = nil }
        } message: {
            if let pending = pendingTakeover {
                Text("\(pending.holder.title) uses it. Replacing leaves \(pending.holder.title) with no shortcut.")
            }
        }
        .alert(
            "\(refusedShortcut?.displaySymbols ?? "") belongs to the text editor",
            isPresented: Binding(get: { refusedShortcut != nil }, set: { if !$0 { refusedShortcut = nil } })
        ) {
            Button("OK", role: .cancel) { refusedShortcut = nil }
        } message: {
            Text("Editors use it for formatting or editing. Choose another shortcut.")
        }
    }

    // MARK: - Header Bar

    private var headerBar: some View {
        BindToolbar {
            FilterField(text: $searchText, prompt: "Filter actions...")
                .frame(maxWidth: 220)

            Spacer()

            Button("Open keymap.json", systemImage: "arrow.up.right.square") {
                NSWorkspace.shared.open(BindStoragePaths.keymapFile)
            }

            Button("Reset Defaults", systemImage: "arrow.counterclockwise") {
                store.resetToDefaults()
            }
        }
        .controlSize(.small)
    }

    // MARK: - Category Section

    private func categorySection(_ category: String) -> some View {
        let actions = BindAction.allCases.filter { $0.category == category && matchesFilter($0) }

        return VStack(alignment: .leading, spacing: 6) {
            Text(category.uppercased())
                .font(BindStyle.Font.sectionHeader)
                .tracking(BindStyle.Font.sectionHeaderTracking)
                .opacity(BindStyle.Font.sectionHeaderOpacity)
                .foregroundStyle(.secondary)
                .padding(.horizontal, 6)

            VStack(spacing: 1) {
                ForEach(actions) { action in
                    actionRow(action)
                }
            }
            .background(
                RoundedRectangle(cornerRadius: BindStyle.Radius.control)
                    .stroke(BindStyle.Color.hairline, lineWidth: 1)
            )
            .clipShape(RoundedRectangle(cornerRadius: BindStyle.Radius.control))
        }
    }

    // MARK: - Action Row

    private func actionRow(_ action: BindAction) -> some View {
        let isRecording = recordingAction == action
        let shortcut = store.shortcut(for: action)

        return HStack(alignment: .center, spacing: 12) {
            VStack(alignment: .leading, spacing: 3) {
                Text(action.title)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(Color.primary)

                Text(action.rawValue)
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(.secondary)
            }

            Spacer()

            // Shortcut Pill Button
            Button {
                toggleRecording(for: action)
            } label: {
                if isRecording {
                    Text("Press keys… (Esc to cancel, Delete to clear)")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(Color.accentColor)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        .background(
                            RoundedRectangle(cornerRadius: BindStyle.Radius.control)
                                .fill(Color.accentColor.opacity(0.10))
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: BindStyle.Radius.control)
                                .stroke(Color.accentColor, lineWidth: 1.5)
                        )
                } else {
                    HStack(spacing: 4) {
                        if let shortcut {
                            Text(shortcut.displaySymbols)
                                .font(.system(size: 12.5, weight: .semibold, design: .rounded))
                                .foregroundStyle(Color.primary)
                        } else {
                            Text("Unassigned")
                                .font(.system(size: 11.5))
                                .foregroundStyle(.secondary)
                        }
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(
                        RoundedRectangle(cornerRadius: BindStyle.Radius.control)
                            .fill(BindStyle.Color.pressed)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: BindStyle.Radius.control)
                            .stroke(BindStyle.Color.hairline, lineWidth: 1)
                    )
                }
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 9)
        .background(BindStyle.Color.pane)
    }

    // MARK: - Filtering

    private func hasMatchingActions(in category: String) -> Bool {
        BindAction.allCases.contains { $0.category == category && matchesFilter($0) }
    }

    private func matchesFilter(_ action: BindAction) -> Bool {
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return true }
        if action.title.localizedCaseInsensitiveContains(query) { return true }
        if action.rawValue.localizedCaseInsensitiveContains(query) { return true }
        if let shortcut = store.shortcut(for: action) {
            if shortcut.displaySymbols.localizedCaseInsensitiveContains(query) { return true }
            if shortcut.keyString.localizedCaseInsensitiveContains(query) { return true }
        }
        return false
    }

    // MARK: - Key Recording

    private func toggleRecording(for action: BindAction) {
        if recordingAction == action {
            stopRecording()
        } else {
            startRecording(for: action)
        }
    }

    private func startRecording(for action: BindAction) {
        stopRecording()
        recordingAction = action
        KeymapStore.shared.isRecording = true

        eventMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            guard self.recordingAction == action else { return event }

            // Escape (keyCode 53) cancels recording
            if event.keyCode == 53 {
                DispatchQueue.main.async {
                    self.stopRecording()
                }
                return nil
            }

            // Delete / Backspace (keyCode 51) clears binding
            if event.keyCode == 51 {
                DispatchQueue.main.async {
                    self.store.setShortcut(nil, for: action)
                    self.stopRecording()
                }
                return nil
            }

            // Any key press with at least one modifier (.command, .control, .option)
            let requiredModifiers = event.modifierFlags.intersection([.command, .control, .option])
            if !requiredModifiers.isEmpty {
                if let newShortcut = KeyShortcut(event: event) {
                    DispatchQueue.main.async {
                        if action.refusesEditorKey(newShortcut) {
                            self.refusedShortcut = newShortcut
                        } else if let holder = self.store.conflictingAction(for: newShortcut, excluding: action) {
                            self.pendingTakeover = PendingTakeover(action: action, shortcut: newShortcut, holder: holder)
                        } else {
                            self.store.setShortcut(newShortcut, for: action)
                        }
                        self.stopRecording()
                    }
                    return nil
                }
            }

            // Consume other key events while actively recording
            return nil
        }
    }

    private func stopRecording() {
        if let monitor = eventMonitor {
            NSEvent.removeMonitor(monitor)
            eventMonitor = nil
        }
        recordingAction = nil
        KeymapStore.shared.isRecording = false
    }
}
