# Agent instructions

Read this before you change Bind. [README.md](README.md) is the overview, and [CONTRIBUTING.md](CONTRIBUTING.md) has the contribution rules, the signing notes and the full test commands.

## What Bind is

Bind is a native macOS app for reading, notes, research and agent-assisted work. It is content-first: documents are the product, and chat and agents are tools that work on them. The app is Swift 6 with SwiftUI and AppKit, for macOS 26 or later on Apple silicon. The AI chat runs in a Bun sidecar in `backend/`, which speaks JSON-RPC 2.0 over stdio.

## Build and test

Build the sidecar first, with Bun 1.3.x. The app build copies it into the bundle only if it exists.

```sh
(cd backend && bun install --frozen-lockfile && bun run build)
```

Every `xcodebuild` command below signs the build to run locally:

```sh
xcodebuild -project Bind.xcodeproj -scheme Bind -configuration Debug \
  -destination 'platform=macOS' -derivedDataPath .build/DerivedData \
  CODE_SIGN_IDENTITY=- DEVELOPMENT_TEAM= build
```

App unit tests. Use an isolated bundle identifier, so the test run never quits a copy of Bind you have open:

```sh
xcodebuild -project Bind.xcodeproj -scheme Bind -configuration Debug \
  -destination 'platform=macOS' -derivedDataPath .build/TestDerivedData \
  CODE_SIGN_IDENTITY=- DEVELOPMENT_TEAM= \
  'PRODUCT_BUNDLE_IDENTIFIER=com.pjoshi.$(TARGET_NAME).isolatedtest' \
  test -only-testing:BindTests
```

One suite: `-only-testing:BindTests/BindStorageTests`. Packages and the sidecar:

```sh
swift test --package-path Packages/BindMarkdownEngine
swift test --package-path Packages/BindMarkdownUI
(cd backend && bun run typecheck && bun run test)
```

Run the sidecar tests after building the binary, because several of them start it. `./scripts/run-bind.sh` builds the app and opens it.

## Code map

- `Bind/App`, `Bind/Layout`: the app entry and the window layout. `LayoutState` owns the sidebar, main column and right panel.
- `Bind/Panes`: sidebar, command palette, chat, settings, project views and the Peek pane.
- `Bind/Surfaces`: document surfaces for Markdown, PDF, plain text and images.
- `Bind/Services`: storage (`Storage/`, with GRDB under `Storage/Database/`), the search index (`Index/`), keymap, AI and chat, the sidecar client (`Backend/`), PDF, marks and links.
- `Bind/Models`, `Bind/Style`, `Bind/TabBar`, `Bind/ViewModels`: data types, design tokens, the tab bar and view models.
- `BindTests`: unit tests, mostly Swift Testing. `BindUITests` is a scaffold; interface behavior is checked by hand.
- `Packages/BindMarkdownEngine`: the Markdown editor, a fork of swift-markdown-engine under Apache-2.0. `FORK.md` lists every change from upstream.
- `Packages/BindMarkdownUI`: the Markdown renderer for chat.
- `backend/src`: the sidecar. `main.ts` is the RPC entry, `harness.ts` runs the pi session, and `providers.ts` and `custom-providers.ts` hold the model providers. Prompts are in `backend/prompts` and tests in `backend/test`.
- `scripts/`: `run-bind.sh`. `.github/`: issue and pull request templates.

## Hard rules

- Keyboard shortcuts are `BindAction`s in `KeymapStore`, and `LayoutState` dispatches them. Add a command there, not as an ad-hoc `.keyboardShortcut`.
- Import GRDB only under `Bind/Services/Storage/Database/` and in `BindMetadataStore`. Code outside the store passes `*Record` value types, never GRDB rows.
- Reach linked folders only through `BindStorageProvider`, which handles bookmarks, `NSFileCoordinator` and path-traversal checks.
- Tests use `BindMetadataStore(inMemory: true)` or temp directories. No test may touch the real support directory; `BIND_APP_SUPPORT_DIR` redirects it.
- Import `MarkdownEngine` only under `Bind/Surfaces/Markdown/`. Record every divergence from upstream in `Packages/BindMarkdownEngine/FORK.md`.
- The sidecar writes only JSONL to stdout. It loads `pi-coding-agent` only through the contained session in `backend/src/harness.ts`, and it never reads or writes `~/.pi`, the home directory or the working tree.
- Document content does not depend on views, renderers or model runtimes. Keep indexes, summaries and caches rebuildable.
- Treat imported, generated, executable and agent-written material as untrusted where it enters Bind.
- New interactive surfaces work with native focus and responder behavior and can be reached from the keyboard.
- Prefer the smallest implementation that solves the problem: existing Bind code first, then Apple frameworks, then small project code. Avoid speculative frameworks, generic service layers and wrappers with one caller.
- Verify with the build and the unit tests. Say in the pull request which visual or interaction behavior you checked by hand.
