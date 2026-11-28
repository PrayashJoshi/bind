// Web search against a fake Codex endpoint: live only, low reasoning, every query at once,
// one failure kept to its query, repeats served once, and nothing sent without a sign-in.
import { WebSearch, accountIdFromToken } from "../src/websearch.ts";

let failures = 0;
const assert = (cond: boolean, label: string) => {
  if (cond) console.log(`ok   ${label}`);
  else {
    failures++;
    console.error(`FAIL ${label}`);
  }
};

const sse = (events: [string, unknown][]) =>
  events.map(([type, data]) => `event: ${type}\ndata: ${JSON.stringify(data)}\n\n`).join("");

const bodies: Record<string, unknown>[] = [];
let inFlight = 0;
let maxInFlight = 0;
const fakeFetch = (async (_url: unknown, init?: RequestInit) => {
  const body = JSON.parse(String(init?.body)) as Record<string, any>;
  bodies.push(body);
  const query = body.input[0].content[0].text as string;
  inFlight++;
  maxInFlight = Math.max(maxInFlight, inFlight);
  await new Promise((r) => setTimeout(r, 30));
  inFlight--;
  if (query === "broken") return new Response("overloaded", { status: 503 });
  return new Response(
    sse([
      ["response.created", { response: { id: "r1" } }],
      ["response.output_item.done", { item: { type: "web_search_call", id: "ws1", status: "completed", action: { type: "search", query } } }],
      ["response.output_item.done", { item: { type: "message", role: "assistant", content: [{ type: "output_text", text: `About ${query}.`, annotations: [{ type: "url_citation", title: "Source", url: `https://example.com/${encodeURIComponent(query)}` }] }] } }],
      ["response.completed", { response: { usage: { input_tokens: 1, output_tokens: 1 } } }],
    ]),
    { status: 200, headers: { "content-type": "text/event-stream" } },
  );
}) as typeof fetch;

const search = new WebSearch({ auth: async () => ({ token: "t", accountId: "a" }), model: () => "gpt-luna", fetchImpl: fakeFetch });
const progress: number[] = [];
const first = await search.run(["one", "two", "broken", "one"], "medium", new AbortController().signal, (p) => progress.push(p.done));

assert(first.outcomes.length === 3, "duplicate queries are sent once");
assert(maxInFlight === 3, `queries run at once (${maxInFlight} in flight)`);
assert(bodies.every((b) => (b.tools as any[])[0].external_web_access === true && !("indexed_web_access" in (b.tools as any[])[0])), "every request is live");
assert(bodies.every((b) => (b.reasoning as any)?.effort === "low"), "every request asks for low reasoning");
const one = first.outcomes.find((o) => o.query === "one")!;
assert(one.text === "About one." && one.sources[0]?.url === "https://example.com/one" && one.actions === 1, "an outcome carries its answer, sources and actions");
assert(first.outcomes.find((o) => o.query === "broken")?.error?.includes("503") === true, "a failed query is reported in its outcome");
assert(progress.join(",") === "1,2,3", "progress counts each finished query");

const before = bodies.length;
await search.run(["two"], "medium", new AbortController().signal, () => {});
assert(bodies.length === before, "a repeated query is served without a request");

const signedOut = new WebSearch({ auth: async () => undefined, model: () => "gpt-luna", fetchImpl: fakeFetch });
let refused = false;
try {
  await signedOut.run(["x"], "medium", new AbortController().signal, () => {});
} catch (error) {
  refused = error instanceof Error && error.message.includes("sign-in");
}
assert(refused && bodies.length === before, "nothing is sent without a sign-in");

const payload = Buffer.from(JSON.stringify({ "https://api.openai.com/auth": { chatgpt_account_id: "acct_1" } })).toString("base64url");
assert(accountIdFromToken(`h.${payload}.s`) === "acct_1", "the account id is read from the token");

console.log(failures === 0 ? "\nAll web search tests passed." : `\n${failures} failure(s).`);
process.exit(failures === 0 ? 0 : 1);
