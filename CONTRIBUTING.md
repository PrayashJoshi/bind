# Contributing to Bind

Bind is an early, source-only preview: there is no download, so everyone builds it from source. Bug reports, fixes and focused improvements are welcome.

Read [AGENTS.md](AGENTS.md) first. It is the guide for contributors and coding agents. For a large change, please open an issue before writing it, so the approach can be agreed first.

By taking part you agree to follow the [Code of Conduct](CODE_OF_CONDUCT.md). Report security problems privately, as [SECURITY.md](SECURITY.md) describes, not in a public issue.

## Baseline

- An Apple silicon Mac running macOS 26.0 or later
- Xcode 27.2
- Swift 6 language mode, set by the project
- [Bun](https://bun.sh) 1.3.x, to build the AI sidecar

Run every command below from the repository root.

## Signing

The Xcode project names the maintainer's Apple developer team, which you can't sign with. On the command line, add these two settings to every `xcodebuild` command to sign the build to run locally:

```sh
CODE_SIGN_IDENTITY=- DEVELOPMENT_TEAM=
```

The commands in this file already include them. In Xcode, open **Signing & Capabilities** and set the signing certificate to **Sign to Run Locally** for the `Bind` target (and for `BindTests`, to run tests there). Don't commit that change to `Bind.xcodeproj/project.pbxproj`.

## Build

Build the AI sidecar first. The app build copies `backend/dist/bind-backend` and `backend/prompts` into the app bundle only if they exist, so rebuild the sidecar after changing anything in `backend/`.

```sh
(cd backend && bun install --frozen-lockfile && bun run build)
```

Then build the app:

```sh
xcodebuild -project Bind.xcodeproj -scheme Bind -configuration Debug \
  -destination 'platform=macOS' -derivedDataPath .build/DerivedData \
  CODE_SIGN_IDENTITY=- DEVELOPMENT_TEAM= \
  build
```

`./scripts/run-bind.sh` does a Debug build and opens the app. It builds the sidecar only when `backend/dist/bind-backend` is missing.

## Test

### AI sidecar

Build the sidecar before running these tests: several of them start the compiled binary.

```sh
(cd backend && bun run typecheck && bun run test)
```

### App

Run app tests with their own bundle identifier and their own DerivedData folder. A plain `xcodebuild test` can quit a copy of Bind that you have open, because both have the same bundle identifier.

```sh
xcodebuild -project Bind.xcodeproj -scheme Bind -configuration Debug \
  -destination 'platform=macOS' -derivedDataPath .build/TestDerivedData \
  CODE_SIGN_IDENTITY=- DEVELOPMENT_TEAM= \
  'PRODUCT_BUNDLE_IDENTIFIER=com.pjoshi.$(TARGET_NAME).isolatedtest' \
  test -only-testing:BindTests
```

Keep the single quotes, so that your shell passes `$(TARGET_NAME)` to Xcode unchanged.

To run one suite or one test, replace the last argument:

```sh
-only-testing:BindTests/BindStorageTests
-only-testing:'BindTests/BindStorageTests/someTest()'
```

Most suites are Swift Testing structs; `ChatLogFormatterTests` uses XCTest.

### Local packages

```sh
swift test --package-path Packages/BindMarkdownEngine
swift test --package-path Packages/BindMarkdownUI
```

`Packages/BindMarkdownEngine` is a fork. Record every change that diverges from upstream in its [FORK.md](Packages/BindMarkdownEngine/FORK.md).

## Before you open a pull request

- Run the build and the tests that cover your change.
- Run `git diff --check`.
- Automated tests don't cover how the app looks and feels. For a visible or interactive change, such as keyboard, focus, pointer, drag and drop, window or appearance behavior, say what you checked by hand and what a reviewer should check.
- Leave out API keys, personal documents and your signing settings.

## License

Bind is released under the [MIT License](LICENSE), and contributions are accepted under the same license. Code under `Packages/BindMarkdownEngine` keeps [its own license](Packages/BindMarkdownEngine/LICENSE).
