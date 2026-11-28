# Third-party notices

Bind is released under the [MIT License](LICENSE). The components below keep their own licenses. This file covers the third-party code and resources that this repository contains.

## swift-markdown-engine (fork), Apache License 2.0

`Packages/BindMarkdownEngine` is a fork of [swift-markdown-engine](https://github.com/nodes-app/swift-markdown-engine), licensed under the Apache License 2.0. The license text is in [`Packages/BindMarkdownEngine/LICENSE`](Packages/BindMarkdownEngine/LICENSE). [`Packages/BindMarkdownEngine/NOTICE`](Packages/BindMarkdownEngine/NOTICE) names the upstream project and the other components the fork uses. [`Packages/BindMarkdownEngine/FORK.md`](Packages/BindMarkdownEngine/FORK.md) lists every change Bind made to upstream.

## highlight.js 11.11.1, BSD-3-Clause

`Packages/BindMarkdownEngine/Sources/MarkdownEngineCodeBlocks/Resources/highlight.min.js` is highlight.js, copyright (c) 2006-2025 Josh Goebel and other contributors. The license text is in [`highlight.js-LICENSE.txt`](Packages/BindMarkdownEngine/Sources/MarkdownEngineCodeBlocks/Resources/highlight.js-LICENSE.txt).

## KaTeX, MIT

`Packages/BindMarkdownUI/Sources/BindMarkdownUI/Resources/katex.min.js` is KaTeX, copyright (c) 2013-2020 Khan Academy and other contributors. The license text is in [`katex-LICENSE.txt`](Packages/BindMarkdownUI/Sources/BindMarkdownUI/Resources/katex-LICENSE.txt).

## Skim, colour constants

The dark-mode page colours in [`Bind/Surfaces/PDF/PDFDarkPages.swift`](Bind/Surfaces/PDF/PDFDarkPages.swift) use the luminance inversion and constants from Skim's `NSGraphics_SKExtensions.m`. Bind uses those values and does not include Skim's code. Thanks to the Skim project.
