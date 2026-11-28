//
//  SettingsSidebarView.swift
//  Bind
//
//  Settings category navigation hosted in the native workspace sidebar.
//

import SwiftUI

struct SettingsSidebarView: View {
    @Bindable var layout: LayoutState
    @State private var searchText: String = ""

    private var filteredCategories: [SettingsCategory] {
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return SettingsCategory.allCases }
        return SettingsCategory.allCases.filter {
            $0.rawValue.localizedCaseInsensitiveContains(query)
        }
    }

    private var selectionBinding: Binding<SettingsCategory?> {
        Binding(
            get: { layout.selectedSettingsCategory },
            set: { newValue in
                if let newValue {
                    layout.selectedSettingsCategory = newValue
                }
            }
        )
    }

    var body: some View {
        VStack(spacing: 0) {
            BindToolbar {
                FilterField(text: $searchText, prompt: "Filter settings...")
            }

            if filteredCategories.isEmpty {
                ContentUnavailableView.search(text: searchText)
            } else {
                List(selection: selectionBinding) {
                    ForEach(filteredCategories) { category in
                        Label(category.rawValue, systemImage: category.icon)
                            .tag(category)
                    }
                }
                .listStyle(.sidebar)
                .scrollContentBackground(.hidden)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(BindStyle.Color.pane)
    }
}
