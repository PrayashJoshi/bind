// What a provider's error message means. Providers report failures as text, with
// the HTTP status first when there was a response.

export type FailureKind = "auth" | "limit" | "unavailable" | "other";

export function failureKind(message: string | undefined): FailureKind {
  const m = (message ?? "").toLowerCase();
  if (/\b(401|403|unauthorized|invalid api key|authentication)\b/.test(m)) return "auth";
  if (/\b(429|rate.?limit|quota|overloaded)\b|insufficient_quota|too many requests/.test(m)) return "limit";
  if (/\b(5\d\d|timeout|timed out|econn|network|unavailable|connection error|fetch failed)\b/.test(m)) {
    return "unavailable";
  }
  return "other";
}

/**
 * True when another key for the same service could succeed: this one is rate
 * limited, out of credit or refused. An overloaded or failing server is not
 * about the key, so it stays false.
 */
export function isKeyRefusal(message: string | undefined): boolean {
  const m = (message ?? "").toLowerCase();
  return (
    /^\s*(401|402|403|429)\b/.test(m) ||
    /rate.?limit|too many requests|quota|invalid api key|unauthorized/.test(m)
  );
}
