# Bind

Bind is a native macOS workspace for learning, reading, research, notes, artifacts, and agent-assisted work. It is designed to keep the material and the work in focus while native macOS behavior handles windows, navigation, focus, and other application mechanics.

## Status

Bind is in early development. The current application provides:

- a single-window workspace shell: tab bar with pinned Home and Library, collapsible sidebar and right panel (Peek or Chat), resizable dividers, a user-editable keymap with a generated menu bar, and settings as an in-app tab;
- a local library: SQLite (GRDB) metadata, managed file storage, linked folders on disk that update live, an Inbox, trash, a Gallery of images, cover previews, an Xcode-style sidebar tree, and a project-folder home view;
- document surfaces for Markdown (a native editor with `[[wiki links]]`, image embeds and quick notes), PDF, plain text and images;
- marks: highlights and crops on PDFs, notes, text and code files, with intent, status, replies and a Marks tab;
- a right-panel AI chat backed by a bundled sidecar, with streaming Markdown/math, Swift-side workspace tools, `bind:N` source citations, and custom OpenAI-compatible connections.

Code editing, canvas, learning workflows, a PDF agent, memory, and retrieval are product direction rather than complete features.

## Requirements

- macOS 26 or later
- Xcode 27.2 (build 27B52), the current validated development baseline
- Swift 6, provided by the project configuration

## Build from source

Bind v0.1 is a source-only preview: there is no download, so you build it yourself.

You need everything under [Requirements](#requirements), plus:

- an Apple silicon Mac
- [Bun](https://bun.sh) 1.3.x, to build the AI sidecar

Clone the repository, then build and open Bind:

```sh
git clone https://github.com/PrayashJoshi/bind.git
cd bind
./scripts/run-bind.sh
```

The script builds the AI sidecar if it's missing, signs the app to run locally (you don't need an Apple developer team), and opens it. The first build also downloads the Swift packages and the sidecar's dependencies.

To build in Xcode instead, [build the sidecar](#getting-started) first, open `Bind.xcodeproj`, and under **Signing & Capabilities** set the `Bind` target's signing certificate to **Sign to Run Locally**.

The `xcodebuild` commands further down use the maintainer's signing team. To run them on your Mac, add `CODE_SIGN_IDENTITY=- DEVELOPMENT_TEAM=`. [CONTRIBUTING.md](CONTRIBUTING.md) also shows how to run the app tests without quitting a copy of Bind that you have open.

On first launch, Bind opens an empty library. To use chat, add a model provider and its API key in **Settings › AI Models**.

## Getting started

From a checkout, open the project in Xcode:

```sh
open Bind.xcodeproj
```

Build the application from the command line with the canonical Debug configuration:

```sh
xcodebuild \
  -project Bind.xcodeproj \
  -scheme Bind \
  -configuration Debug \
  -destination 'platform=macOS' \
  -derivedDataPath .build/DerivedData \
  build
```

Build and open the resulting application with the repository script:

```sh
./scripts/run-bind.sh
```

The script builds into `.build/DerivedData` and opens the Debug application bundle.

Chat requires the AI sidecar binary, which is built separately with [Bun](https://bun.sh). The Xcode build copies it into the app bundle only if it already exists:

```sh
cd backend && bun install && bun run build
```

Rebuild the sidecar after changing anything in `backend/`.

## Tests and validation

Run the Bind unit tests with:

```sh
xcodebuild \
  -project Bind.xcodeproj \
  -scheme Bind \
  -configuration Debug \
  -destination 'platform=macOS' \
  -derivedDataPath .build/DerivedData \
  test \
  -only-testing:BindTests
```

Run the local package and sidecar checks with:

```sh
swift test --package-path Packages/BindMarkdownUI
swift test --package-path Packages/BindMarkdownEngine
cd backend && bun run typecheck && bun run test
```

Before a meaningful change is considered ready, also run:

```sh
git diff --check
```

The UI test target is currently scaffolded. Keyboard behavior, focus transfer, pointer interaction, drag and drop, window behavior, appearance changes, and rapid workspace transitions require manual validation. Contributor guidance is in [CONTRIBUTING.md](CONTRIBUTING.md) and [AGENTS.md](AGENTS.md).

## Project structure

- `Bind/` — application code: `App/` (window and lifecycle), `Layout/` (shell and `LayoutState`), `Panes/` (sidebar, main column, project view, chat, settings), `Surfaces/` (Markdown, PDF, plain text, image), `Services/` (storage, links, AI backend bridge, chat, keymap), `Models/`.
- `BindTests/` — unit tests for storage, sidebar, project view, Markdown notes and links, chat bridge and tools, keymap, and window setup, plus opt-in benchmarks.
- `BindUITests/` — Xcode UI test target, currently used as a scaffold.
- `backend/` — TypeScript AI sidecar (`bind-backend`) and its prompts.
- `Packages/BindMarkdownUI/` — streaming Markdown and math renderer used by chat.
- `Packages/BindMarkdownEngine/` — local fork of swift-markdown-engine, the Markdown editor (`FORK.md` lists every divergence).
- `scripts/run-bind.sh` — builds and opens the Debug application.
- [`AGENTS.md`](AGENTS.md) — guide for contributors and coding agents.
- [`CONTRIBUTING.md`](CONTRIBUTING.md) — how to build, test, and contribute.

## Architecture at a glance

`AppDelegate` owns a single AppKit `BindWindow` hosting a SwiftUI `RootView`. One `@Observable` `LayoutState` owns tabs and shell presentation state. Library storage is a set of actors: GRDB-backed metadata, managed payload files, and linked folders, unified behind `BindStorageProvider`. Chat runs through a JSON-RPC stdio bridge to the bundled sidecar, with tools executing in Swift.

Durable content is intended to remain independent of views, renderers, and model runtimes. Filesystem paths are storage locations rather than semantic identity, and derived indexes or summaries should remain rebuildable where practical. Retrieval, memory, and the longer-term agent design remain intentionally open. See [AGENTS.md](AGENTS.md) before introducing new infrastructure.

## Development principles

Keep implementation slices small and use the existing ownership boundaries. Prefer Apple frameworks and existing project patterns before adding dependencies or abstractions. Keep application and presentation state in SwiftUI/AppKit, keep heavy ingestion or indexing work off the main interaction path, and preserve keyboard accessibility and native focus behavior.

When changing a behavior, update the document that owns the decision rather than duplicating policy across project files. Run the smallest relevant build and test commands, and report manual checks for behavior that cannot be established by automated tests.

## License

Bind is released under the [MIT License](LICENSE). `Packages/BindMarkdownEngine` is a fork that keeps the [Apache License 2.0](Packages/BindMarkdownEngine/LICENSE). Third-party components are listed in [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md).
