import AppKit
import SwiftUI

/// Settings pane for configuring the active floating agent pet and importing Codex-compatible pet packages.
struct PetSettingsView: View {
    let layout: LayoutState
    @Bindable var controller: AgentPetController = .shared
    @State private var installedPets: [PetFolder.Installed] = []
    @State private var previews: [String: CGImage] = [:]
    @State private var failure: String?
    private let sounds = PetChime.availableSounds()

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                HStack(alignment: .top) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Agent Pet")
                            .font(.system(size: 15, weight: .semibold))
                        Text("A small companion that follows the chat: it works while the agent works, and shows the answer in a popup. Supports Codex-compatible pet folders (pet.json and a 1536×1872 spritesheet).")
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button("Import Pet…") {
                        if layout.importPet() { reload() }
                    }
                    .controlSize(.small)
                }

                Rectangle()
                    .fill(BindStyle.Color.hairline)
                    .frame(height: BindStyle.Size.hairline)

                // Visibility & Size Controls
                VStack(alignment: .leading, spacing: 12) {
                    HStack {
                        Toggle("Show agent pet", isOn: $controller.isEnabled)
                            .font(.system(size: 12.5))

                        Spacer()

                        Text(controller.state.label)
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 2)
                            .background(
                                Capsule().fill(BindStyle.Color.hover)
                            )
                    }

                    HStack(spacing: 12) {
                        Text("Size")
                            .font(.system(size: 12.5))

                        Picker("", selection: sizeSelection) {
                            Text("Small").tag(0.375)
                            Text("Standard").tag(0.5)
                            Text("Large").tag(0.75)
                        }
                        .labelsHidden()
                        .pickerStyle(.segmented)
                        .frame(width: 210)

                        Spacer()

                        Button("Wave") {
                            controller.transition(to: .waving)
                        }
                        .controlSize(.small)
                        .disabled(!controller.isEnabled)

                        Button("Reset Position") {
                            controller.resetPosition()
                        }
                        .controlSize(.small)
                        .disabled(!controller.isEnabled)
                    }
                }

                HStack(spacing: 12) {
                    Toggle("Play a sound when a reply arrives", isOn: $controller.chimeEnabled)
                        .font(.system(size: 12.5))
                    Spacer()
                    Picker("Sound", selection: $controller.chimeSound) {
                        ForEach(sounds, id: \.self) { Text($0).tag($0) }
                    }
                    .labelsHidden()
                    .frame(width: 110)
                    .disabled(!controller.chimeEnabled)
                    .onChange(of: controller.chimeSound) { _, name in PetChime.play(name) }
                }

                Rectangle()
                    .fill(BindStyle.Color.hairline)
                    .frame(height: BindStyle.Size.hairline)

                Text("Available Pets")
                    .font(.system(size: 13, weight: .medium))

                VStack(spacing: 6) {
                    petRow(
                        manifest: PetFolder.builtInManifest,
                        preview: PetAtlas.builtIn.previewImage,
                        onRemove: nil
                    )

                    ForEach(installedPets) { pet in
                        petRow(
                            manifest: pet.manifest,
                            preview: previews[pet.id] ?? PetAtlas.builtIn.previewImage,
                            onRemove: { remove(pet) }
                        )
                    }
                }

                if let failure {
                    Text(failure)
                        .font(.system(size: 12))
                        .foregroundStyle(.red)
                }
            }
            .padding(24)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .task { reload() }
    }

    private var sizeSelection: Binding<Double> {
        Binding(
            get: {
                if controller.scale < 0.44 { return 0.375 }
                if controller.scale > 0.62 { return 0.75 }
                return 0.5
            },
            set: { controller.scale = $0 }
        )
    }

    private func petRow(
        manifest: PetFolder.Manifest,
        preview: CGImage,
        onRemove: (() -> Void)?
    ) -> some View {
        let isSelected = controller.selectedPetID == manifest.id
        return HStack(spacing: 12) {
            Image(decorative: preview, scale: 1.0)
                .interpolation(.none)
                .resizable()
                .aspectRatio(contentMode: .fit)
                .frame(width: 36, height: 39)
                .background(
                    RoundedRectangle(cornerRadius: BindStyle.Radius.control)
                        .fill(BindStyle.Color.hover)
                )

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(manifest.displayName)
                        .font(.system(size: 13, weight: isSelected ? .semibold : .medium))

                    if manifest.id == PetFolder.builtInID {
                        Text("Built-in")
                            .font(.system(size: 9.5, weight: .medium))
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(
                                RoundedRectangle(cornerRadius: BindStyle.Radius.control / 2)
                                    .fill(BindStyle.Color.hover)
                            )
                    }
                }

                if !manifest.description.isEmpty {
                    Text(manifest.description)
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            Spacer()

            if isSelected {
                Text("Active")
                    .font(.system(size: 11, weight: .medium))
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(Capsule().fill(Color.accentColor.opacity(0.12)))
                    .foregroundStyle(Color.accentColor)
            } else {
                Button("Select") {
                    controller.selectedPetID = manifest.id
                }
                .controlSize(.small)
            }

            if let onRemove {
                Button("Remove", action: onRemove)
                    .controlSize(.small)
                    .accessibilityLabel("Remove \(manifest.displayName)")
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(
            RoundedRectangle(cornerRadius: BindStyle.Radius.control)
                .fill(isSelected ? BindStyle.Color.rowSelected : Color.clear)
        )
    }

    private func reload() {
        let list = PetFolder.installed()
        installedPets = list
        var map: [String: CGImage] = [:]
        for pet in list {
            if let atlas = try? PetAtlas.load(from: pet.spritesheetURL) {
                map[pet.id] = atlas.previewImage
            }
        }
        previews = map
    }

    private func remove(_ pet: PetFolder.Installed) {
        do {
            let wasSelected = (controller.selectedPetID == pet.id)
            try PetFolder.remove(pet)
            if wasSelected {
                controller.selectedPetID = PetFolder.builtInID
            }
            failure = nil
            reload()
        } catch {
            failure = error.localizedDescription
        }
    }
}
