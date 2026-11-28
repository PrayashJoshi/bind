# Security Policy

## Supported versions

Bind is an early preview that you build from source. Security fixes go into the latest version of the default branch. Older commits and tags don't get separate fixes.

## Reporting a vulnerability

Please report it privately, using GitHub's private vulnerability reporting: open this repository's **Security** tab and choose **Report a vulnerability**. Don't open a public issue, pull request or discussion about it.

Include what you can:

- the commit you built (`git rev-parse HEAD`) and your macOS version;
- the steps to reproduce the problem, or a proof of concept;
- what an attacker could do with it.

Remove API keys, tokens and personal documents from anything you attach.

## How Bind handles your keys

Provider API keys and sign-in tokens are stored in `agent/credentials.json` under the app's folder in Application Support, with `0600` permissions (readable and writable only by your user account). **They are not in the Keychain yet**, and the file isn't encrypted by Bind, so other software running as your user can read it.

| Build | File |
| --- | --- |
| Debug (what `scripts/run-bind.sh` builds) | `~/Library/Application Support/Bind-Dev/agent/credentials.json` |
| Release | `~/Library/Application Support/Bind/agent/credentials.json` |

If you add a key to `agent/models.json` by hand, it stays there as you typed it. The paths are defined in [BindStoragePaths.swift](Bind/Services/Backend/BindStoragePaths.swift).

## The AI sidecar and the network

Chat runs through a sidecar, `bind-backend`, which the app starts as a child process on your Mac and talks to over standard input and output.

The sidecar talks only to the model providers you configure, which includes signing in to them. One thing happens without any setup: when it starts, it looks for an [Ollama](https://ollama.com) server at `http://localhost:11434`, or at the Ollama address you've set.

What you send in chat, including anything the assistant's tools read from your library for a reply, goes to the provider that answers. Web search needs a ChatGPT (OpenAI Codex) sign-in and sends its search queries to OpenAI.

A way to make Bind or its sidecar send your data or keys anywhere else is a vulnerability. Please report it.

Neither the app nor the sidecar runs in an operating system sandbox yet: both have your user account's file rights.
