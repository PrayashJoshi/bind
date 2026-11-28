/**
 * JSON-RPC 2.0 over newline-delimited stdio.
 *
 * Symmetric bidirectional JSON-RPC 2.0 implementation.
 * Outgoing reverse requests (e.g. tool/execute) and incoming forward requests
 * share the same transport and error boundaries.
 */
import { RpcError } from "./protocol.js";

export interface RpcErrorObject {
  code: number;
  message: string;
  data?: unknown;
}

export interface Envelope {
  jsonrpc: "2.0";
  id?: string | null;
  method?: string;
  params?: unknown;
  result?: unknown;
  error?: RpcErrorObject;
}

/** Thrown by handlers to return a specific JSON-RPC error code. */
export class RpcFailure extends Error {
  constructor(
    readonly code: number,
    message: string,
    readonly data?: unknown,
  ) {
    super(message);
  }
}

/** Anything that validates and narrows incoming params (e.g. Zod schema). */
interface ParamSchema<T> {
  parse(value: unknown): T;
}

type RequestHandler<T> = (params: T, id: string) => Promise<unknown> | unknown;
type NotificationHandler<T> = (params: T) => void;

interface PendingWaiter {
  resolve(value: unknown): void;
  reject(error: Error): void;
  token?: string;
}

export class RpcPeer {
  private readonly requests = new Map<
    string,
    {
      schema: ParamSchema<unknown>;
      handler: RequestHandler<any>;
    }
  >();
  private readonly notifications = new Map<
    string,
    {
      schema: ParamSchema<unknown>;
      handler: NotificationHandler<any>;
    }
  >();
  /** Reverse calls we sent to the client (Swift), awaiting response. */
  private readonly pending = new Map<string, PendingWaiter>();
  private nextId = 0;

  constructor(
    private readonly write: (line: string) => void,
    private readonly log: (message: string) => void,
  ) {}

  onRequest<T>(
    method: string,
    schema: ParamSchema<T>,
    handler: RequestHandler<T>,
  ): void {
    this.requests.set(method, { schema, handler });
  }

  onNotification<T>(
    method: string,
    schema: ParamSchema<T>,
    handler: NotificationHandler<T>,
  ): void {
    this.notifications.set(method, { schema, handler });
  }

  notify(method: string, params: unknown): void {
    this.send({ jsonrpc: "2.0", method, params });
  }

  /** Send a reverse request to the client (e.g. Swift shell) and wait for result. */
  callClient<R>(
    method: string,
    params: unknown,
    signal?: AbortSignal,
    token?: string,
  ): Promise<R> {
    const id = `s${++this.nextId}`;
    return new Promise<R>((resolve, reject) => {
      if (signal?.aborted) {
        reject(new Error("aborted"));
        return;
      }
      const onAbort = () => {
        this.pending.delete(id);
        reject(new Error("aborted"));
      };
      if (signal) {
        signal.addEventListener("abort", onAbort, { once: true });
      }
      this.pending.set(id, {
        resolve: (val) => {
          if (signal) signal.removeEventListener("abort", onAbort);
          (resolve as (v: unknown) => void)(val);
        },
        reject: (err) => {
          if (signal) signal.removeEventListener("abort", onAbort);
          reject(err);
        },
        token,
      });
      this.send({ jsonrpc: "2.0", id, method, params });
    });
  }

  /** Abort outstanding reverse calls if client or connection is closed. */
  failPending(
    predicate: (waiter: { id: string; token?: string }) => boolean,
    error: Error,
  ): void {
    for (const [id, waiter] of [...this.pending]) {
      if (!predicate({ id, token: waiter.token })) continue;
      this.pending.delete(id);
      waiter.reject(error);
    }
  }

  /** Handle one newline-delimited JSON line. Never throws. */
  async handleLine(line: string): Promise<void> {
    let raw: unknown;
    try {
      raw = JSON.parse(line);
    } catch {
      this.send({
        jsonrpc: "2.0",
        id: null,
        error: { code: RpcError.parseError, message: "invalid JSON" },
      });
      return;
    }

    if (!raw || typeof raw !== "object" || Array.isArray(raw)) {
      this.send({
        jsonrpc: "2.0",
        id: null,
        error: {
          code: RpcError.invalidRequest,
          message: "invalid request object",
        },
      });
      return;
    }

    const envelope = raw as Envelope;

    if (envelope.method !== undefined) {
      if (envelope.id !== undefined && envelope.id !== null) {
        await this.serveRequest(envelope.id, envelope.method, envelope.params);
      } else {
        this.serveNotification(envelope.method, envelope.params);
      }
      return;
    }

    // Response to a request we sent
    const id = envelope.id;
    if (id === undefined || id === null) {
      this.log("received envelope with neither method nor id");
      return;
    }
    const waiter = this.pending.get(id);
    if (!waiter) return;
    this.pending.delete(id);
    if (envelope.error) {
      waiter.reject(
        new RpcFailure(
          envelope.error.code,
          envelope.error.message,
          envelope.error.data,
        ),
      );
    } else {
      waiter.resolve(envelope.result);
    }
  }

  private async serveRequest(
    id: string,
    method: string,
    params: unknown,
  ): Promise<void> {
    const entry = this.requests.get(method);
    if (!entry) {
      this.send({
        jsonrpc: "2.0",
        id,
        error: {
          code: RpcError.methodNotFound,
          message: `unknown method ${method}`,
        },
      });
      return;
    }

    let parsed: unknown;
    try {
      parsed = entry.schema.parse(params ?? {});
    } catch (error) {
      this.send({
        jsonrpc: "2.0",
        id,
        error: {
          code: RpcError.invalidParams,
          message: error instanceof Error ? error.message : "invalid params",
        },
      });
      return;
    }

    try {
      const result = await entry.handler(parsed, id);
      this.send({ jsonrpc: "2.0", id, result: result ?? {} });
    } catch (error) {
      if (error instanceof RpcFailure) {
        this.send({
          jsonrpc: "2.0",
          id,
          error: {
            code: error.code,
            message: error.message,
            data: error.data,
          },
        });
      } else {
        this.send({
          jsonrpc: "2.0",
          id,
          error: {
            code: RpcError.internalError,
            message: error instanceof Error ? error.message : String(error),
          },
        });
      }
    }
  }

  private serveNotification(method: string, params: unknown): void {
    const entry = this.notifications.get(method);
    if (!entry) return; // Notifications are fire-and-forget
    try {
      entry.handler(entry.schema.parse(params ?? {}));
    } catch (error) {
      this.log(
        `notification ${method} failed: ${error instanceof Error ? error.message : error}`,
      );
    }
  }

  private send(envelope: Envelope): void {
    this.write(JSON.stringify(envelope) + "\n");
  }
}
