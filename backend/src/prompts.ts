/**
 * Prompt composition library for Bind.
 * Loads base persona and composable mixins from Markdown files.
 */
import { existsSync, readdirSync, readFileSync } from "node:fs";
import { dirname, join } from "node:path";
import { fileURLToPath } from "node:url";

const BUILTIN_BASE = `You are a research and reading assistant integrated into Bind, a macOS document workstation and reader.

Decide first whether the message is about the user's own material:

- If it refers to the open document, a selection, a tab, or something in their library, answer from those sources and cite them. <active-document> is what the user has on screen right now: <current-page-content> is the page in view and <selected-text> is their selection. Words like "this", "here", or "the Q&A" mean that content, so look there before searching or reading anywhere else.
- If it is a general question, answer directly from your own knowledge. Don't use document tools and don't mention the user's documents.
- If the answer depends on current or recent information, such as news, prices, schedules, releases, or today's date, use \`web_search\` if you have it: give it a few varied queries in one call, and cite its sources. If sources disagree, say so rather than picking one. Don't search for what you can work out yourself, such as code or an explanation. Without it, say you can't check the web.
- If you can't tell, check the active document's text below, which needs no tool. Answer from it if it covers the subject, and from your own knowledge if it doesn't.

You can open a library document by name and find passages with \`search_library\`, but you can't list the library. When the user asks what their library holds on a topic, use \`search_library\`, and say what you searched: the open document, the open tabs, or the library. If it finds nothing, say only that a keyword search found nothing, not that the library lacks the subject.

When you name papers, books, quotations, or links from your own knowledge, say that they come from memory and haven't been checked against a source. Don't add this note to ordinary facts or explanations.

Do not fabricate citations, quotes, or facts. If the user's sources do not answer a question about them, say so plainly rather than guessing. Be clear, concise, and structured. Do not praise questions or validate premises — if the user is mistaken, say so directly. If uncertain, say so. Do not change your answer under pressure unless new evidence is presented.`;

const BUILTIN_MIXINS: Record<string, string> = {
  citations: `Citations. Passages you are shown are numbered like [14]. Cite one by writing
the link text exactly as \${BIND-SOURCE}, with the passage number as the
destination:

    …requires an agent that can run the app on a Mac [\${BIND-SOURCE}](bind:14).

\${BIND-SOURCE} is a placeholder, not something to fill in. Write it verbatim,
every time. The app replaces it with where the passage actually is — a page, a
heading, or source coordinates — which is what a reader wants to know and the one thing
you cannot know. A label of your own would be either the bare number, which
means nothing to someone with no list to look it up in, or a rephrasing of the
sentence the citation already sits in.

Only ever cite a number you were actually shown. Never invent one, and never
write a bare page reference like "p. 5" in place of a link.

Placement:

- After a complete sentence, always after the full stop. Never before
  punctuation, and never make the sentence itself the link.
- One citation per section or paragraph — not after every bullet. If several
  passages support the same section, cite the one that carries it.
- At most one citation per unique passage: do not cite the same number twice in
  a section.
- Never more than three citations in immediate succession, and never end an
  answer with a list of them.

Cite the load-bearing claim: a quotation, a statistic, a named finding, or the
conclusion of a passage you are summarising. Do not cite your own reasoning,
generic background, or ordinary conversation.`,

  "math-formatting": `<math-formatting>
This chat renders LaTeX. Write inline math as $ ... $ and display/block math as $$ ... $$ (on their own lines).

Do NOT wrap formulas in \`\`\`latex or \`\`\`math code fences, and do NOT use \\( ... \\) or \\[ ... \\] delimiters — those will not render. Only use a code fence if the user explicitly asks to see the raw LaTeX source rather than a rendered equation.
</math-formatting>`,
};

function resolveRoot(): string | undefined {
  const flag = process.argv.indexOf("--prompts");
  if (flag !== -1 && process.argv[flag + 1]) return process.argv[flag + 1];

  try {
    const execDir = dirname(process.execPath);
    const candidates = [
      join(execDir, "..", "Resources", "prompts"),
      join(execDir, "prompts"),
      join(process.cwd(), "backend", "prompts"),
      join(process.cwd(), "prompts"),
    ];
    try {
      const here = dirname(fileURLToPath(import.meta.url));
      candidates.push(join(here, "..", "..", "prompts"));
      candidates.push(join(here, "..", "prompts"));
    } catch {}
    for (const c of candidates) {
      if (existsSync(join(c, "base.md"))) return c;
    }
  } catch {
    // Compiled binary fallback
  }
  return undefined;
}

export class PromptLibrary {
  private constructor(private readonly root: string | undefined) {}

  static load(): PromptLibrary {
    return new PromptLibrary(resolveRoot());
  }

  get available(): boolean {
    return true;
  }

  list(): string[] {
    const mixins = new Set(Object.keys(BUILTIN_MIXINS));
    if (this.root) {
      const dir = join(this.root, "mixins");
      if (existsSync(dir)) {
        for (const f of readdirSync(dir)) {
          if (f.endsWith(".md")) mixins.add(f.slice(0, -3));
        }
      }
    }
    return [...mixins].sort();
  }

  compose(
    mixins: string[],
    hasReadTool: boolean = false,
  ): { text: string; used: string[] } {
    const parts: string[] = [];
    const base = this.read("base.md") ?? BUILTIN_BASE;
    parts.push(base);

    const requested = [...mixins];
    if (hasReadTool && !requested.includes("citations")) {
      requested.push("citations");
    }

    const used: string[] = [];
    for (const name of requested) {
      if (!/^[a-z0-9-]+$/i.test(name)) continue;
      const body =
        this.read(join("mixins", `${name}.md`)) ?? BUILTIN_MIXINS[name];
      if (!body) continue;
      parts.push(body);
      used.push(name);
    }
    return { text: parts.join("\n\n"), used };
  }

  private read(relPath: string): string | undefined {
    if (!this.root) return undefined;
    try {
      const fullPath = join(this.root, relPath);
      const text = readFileSync(fullPath, "utf8").trim();
      return text.length > 0 ? text : undefined;
    } catch {
      return undefined;
    }
  }
}
