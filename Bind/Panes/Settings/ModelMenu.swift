import SwiftUI

/// A pop-up button over the models of every provider that's set up, one submenu per provider.
struct ModelMenu: View {
    let catalog: AIProviderCatalog
    let selection: ModelRef?
    let onSelect: (ModelRef) -> Void

    var body: some View {
        Menu {
            ForEach(catalog.configuredProviders) { provider in
                Menu(provider.name) {
                    ForEach(provider.models, id: \.id) { model in
                        let ref = ModelRef(providerId: provider.id, model: model.id)
                        // A toggle in a menu draws the system checkmark.
                        Toggle(model.name, isOn: Binding(get: { selection == ref }, set: { _ in onSelect(ref) }))
                    }
                }
            }
        } label: {
            Text(selection.map(catalog.label(for:)) ?? "Choose a Model")
        }
        .menuStyle(.borderedButton)
        .controlSize(.small)
        .fixedSize()
    }
}
