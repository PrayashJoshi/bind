# Changelog

All notable changes to this project will be documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/), and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

## [0.1.0] - 2026-11-28

First public preview. Source only: there is no download. You build it from source on an Apple silicon Mac running macOS 26.

### Added

- A single-window workspace: tabs with pinned Home and Library, a sidebar, a right panel with Peek and Chat, a command palette (⌘P and ⇧⌘P), and a keymap you can edit, with a menu bar generated from it.
- A local library: SQLite metadata, managed files, linked folders that update live, an Inbox, Trash and a Gallery of images.
- Notes in a native Markdown editor: `[[wiki links]]` with backlinks, unlinked mentions and rename updates, image embeds, quick notes in Peek, drafts named by their heading, and locked notes.
- A connections view in the Library preview, and an Info tab for every document.
- Readers for PDF (outline, go to page, find, OCR on request, dark pages in Dark Mode), plain text, code and images.
- Marks: highlight passages in PDFs, notes, text and code files, crop regions of PDF pages, set an intent and status, reply, filter them in the Marks tab, and drag a mark into a note as a linked quote.
- Chat in the right panel, run by a bundled sidecar: streaming Markdown and math, `bind:N` source citations, library search, reading of opened books and marks, and short memories you approve.
- Model providers: OpenAI, Google, OpenRouter, NVIDIA, Ollama and a ChatGPT subscription sign-in, plus custom OpenAI-compatible connections, backup API keys and a fallback model.

### Not in this release

- No signed or notarized download. Build from source.
- The PDF agent is deferred to a later release.
- Adaption is not a built-in provider. You can add it, or any other OpenAI-compatible service, as a custom connection.
