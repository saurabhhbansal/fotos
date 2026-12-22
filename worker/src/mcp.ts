// The Model Context Protocol, by hand and without a library (docs/mcp-format.md, section 2): 2026-07-28, and the older
// clients that start with "initialize". Same behaviour as App/MCP/MCPCore.swift.
import data from './agent-tools.json';
import { line, Problem } from './text.ts';
import type { Answer } from './tools.ts';

export const VERSION = '1.0.0';
const MODERN = '2026-07-28', LEGACY = ['2025-11-25', '2025-06-18', '2025-03-26'];
const META = 'io.modelcontextprotocol/';
const SERVER = { name: 'homeroll-drime', title: 'HomeRoll for Drime', version: VERSION };

interface Tool { name: string; inputSchema: Schema; annotations: { readOnlyHint: boolean } }
const TOOLS = data.tools as unknown as Tool[];
const NEEDS = data.needs as Record<string, string>;
const INSTRUCTIONS = data.instructions.join('\n');

export interface Allowed { changes: boolean; originals: boolean }
export interface Reply { status: number; body?: string; headers?: Record<string, string> }
export interface Caller {
  allowed(): Promise<Allowed>;
  run(tool: string, args: Record<string, any>, client?: string): Promise<Answer>;
  /** Older clients say who they are only once. */
  client?: string;
}
type Id = string | number;

const json = (status: number, body: unknown): Reply => ({ status, body: JSON.stringify(body), headers: { 'content-type': 'application/json' } });
export const failure = (status: number, id: Id | null, code: number, message: string, more?: unknown) =>
  json(status, { jsonrpc: '2.0', id: id ?? undefined, error: { code, message, data: more } });

/** Header values that are not plain ASCII come as "=?base64?…?=". */
function decoded(v: string | null): string | null {
  const m = v && /^=\?base64\?(.*)\?=$/.exec(v);
  if (!m) return v;
  try { return new TextDecoder('utf-8', { fatal: true }).decode(Uint8Array.from(atob(m[1]!), (c) => c.charCodeAt(0))); } catch { return null; }
}

export async function handle(body: string, header: (name: string) => string | null, caller: Caller): Promise<Reply> {
  let m: any;
  try { m = JSON.parse(body); } catch { return failure(400, null, -32700, 'Parse error'); }
  if (m === null || typeof m !== 'object' || Array.isArray(m) || m.jsonrpc !== '2.0' || typeof m.method !== 'string') return failure(400, null, -32600, 'Invalid request');
  if (!('id' in m)) return { status: 202 };   // a notification: nothing here needs one
  const id: Id = m.id, method: string = m.method, params = m.params ?? {};
  if (typeof id !== 'string' && !Number.isInteger(id)) return failure(400, null, -32600, 'The id must be a string or an integer');
  if (typeof params !== 'object' || Array.isArray(params)) return failure(400, id, -32602, 'params must be an object');

  const meta = params._meta, asked = meta?.[META + 'protocolVersion'], told = header('mcp-protocol-version');
  if (asked === undefined && told !== MODERN && method !== 'server/discover') return old(id, method, params, caller);

  // current clients: every request stands alone and repeats the essentials in headers
  if (typeof asked !== 'string') return failure(400, id, -32602, '_meta must name the protocol version');
  if (told !== asked || header('mcp-method') !== method) return failure(400, id, -32020, 'Header mismatch: the headers do not match the body');
  if (asked !== MODERN) return failure(400, id, -32022, 'Unsupported protocol version', { supported: [MODERN], requested: line(asked, 40) });
  const can = meta[META + 'clientCapabilities'];
  if (can === null || typeof can !== 'object' || Array.isArray(can)) return failure(400, id, -32602, '_meta must carry the client capabilities');
  const info = meta[META + 'clientInfo'];
  const done = (r: object, listed = false) => json(200, { jsonrpc: '2.0', id, result: {
    ...r, resultType: 'complete', _meta: { [META + 'serverInfo']: SERVER }, ...(listed ? { ttlMs: 3_600_000, cacheScope: 'private' } : {}),
  } });
  switch (method) {
    case 'server/discover': return done({ supportedVersions: [MODERN], capabilities: { tools: {} }, instructions: INSTRUCTIONS }, true);
    case 'tools/list': return done({ tools: await list(caller) }, true);
    case 'tools/call': {
      if (typeof params.name !== 'string') return failure(400, id, -32602, "The tool's name is missing");
      if (decoded(header('mcp-name')) !== params.name) return failure(400, id, -32020, 'Header mismatch: Mcp-Name does not match the body');
      const r = await call(params, caller, who(info));
      return r ? done(r) : failure(200, id, -32602, 'Unknown tool');
    }
    default: return failure(404, id, -32601, 'Method not found');
  }
}

const who = (info: any): string | undefined => [info?.title, info?.name].find((s) => typeof s === 'string' && s !== '');

/** Clients before 2026-07-28 */
async function old(id: Id, method: string, params: any, caller: Caller): Promise<Reply> {
  const ok = (result: object) => json(200, { jsonrpc: '2.0', id, result });
  switch (method) {
    case 'initialize':
      caller.client = who(params.clientInfo);
      return ok({ protocolVersion: LEGACY.includes(params.protocolVersion) ? params.protocolVersion : LEGACY[0], capabilities: { tools: {} }, serverInfo: SERVER, instructions: INSTRUCTIONS });
    case 'ping': return ok({});
    case 'tools/list': return ok({ tools: await list(caller) });
    case 'tools/call': {
      const r = typeof params.name === 'string' ? await call(params, caller, caller.client) : null;
      return r ? ok(r) : failure(200, id, -32602, 'Unknown tool');
    }
    default: return failure(200, id, -32601, 'Method not found');
  }
}

async function list(caller: Caller) {
  const may = await caller.allowed();
  return TOOLS.filter((t) => !refusal(t, may));
}

function refusal(t: Tool, may: Allowed): string | undefined {
  if (!t.annotations.readOnlyHint && !may.changes) return 'Changes are switched off in the app (AI Assistants → Allow Changes).';
  const need = NEEDS[t.name];
  if (need === 'originals' && !may.originals) return 'The owner does not share originals (AI Assistants → Original Photos & Videos).';
  // a switch this version does not know is not on
  return need === undefined || need === 'originals' ? undefined : 'This server does not have that tool.';
}

/** null: there is no such tool */
async function call(params: any, caller: Caller, client?: string): Promise<object | null> {
  const tool = TOOLS.find((t) => t.name === params.name);
  if (!tool) return null;
  try {
    const args = params.arguments ?? {};
    const wrong = refusal(tool, await caller.allowed()) ?? problem(args, tool.inputSchema);
    if (wrong) throw new Problem(wrong);
    const a = await caller.run(tool.name, args, client);
    return { content: [
      { type: 'text', text: JSON.stringify(a.json) },
      ...(a.pictures ?? []).map((p) => ({ type: 'image', mimeType: 'image/jpeg', data: base64(p) })),
    ] };
  } catch (e) {
    // only sentences meant for the agent; anything else could hold a key or an address
    return { content: [{ type: 'text', text: e instanceof Problem ? e.message : 'That did not work. Try again later.' }], isError: true };
  }
}

function base64(b: Uint8Array): string {
  let s = '';
  for (let i = 0; i < b.length; i += 0x8000) s += String.fromCharCode(...b.subarray(i, i + 0x8000));
  return btoa(s);
}

// The part of JSON Schema the tools use

interface Schema {
  type?: string; enum?: unknown[]; properties?: Record<string, Schema>; required?: string[]; additionalProperties?: boolean; items?: Schema;
  minItems?: number; maxItems?: number; minLength?: number; maxLength?: number; minimum?: number; maximum?: number; pattern?: string;
}
const TYPE: Record<string, (v: unknown) => boolean> = {
  object: (v) => v !== null && typeof v === 'object' && !Array.isArray(v), array: Array.isArray, string: (v) => typeof v === 'string',
  boolean: (v) => typeof v === 'boolean', integer: (v) => Number.isSafeInteger(v), number: (v) => typeof v === 'number',
};

/** What is wrong with the value, or undefined */
export function problem(v: any, s: Schema, at = 'arguments', depth = 0): string | undefined {
  if (depth >= 12) return `${at} is nested too deeply.`;
  if (s.type && !TYPE[s.type]?.(v)) return `${at} must be ${s.type}.`;
  if (s.enum && !s.enum.includes(v)) return `${at} must be one of: ${s.enum.join(', ')}.`;
  if (typeof v === 'string') {
    const n = [...v].length;
    if (s.minLength !== undefined && (n < s.minLength || !v.trim())) return `${at} is empty.`;
    if (s.maxLength !== undefined && n > s.maxLength) return `${at} is too long (at most ${s.maxLength} characters).`;
    if (s.pattern && !new RegExp(`^(?:${s.pattern})$`, 'u').test(v)) return `${at} has the wrong form.`;
  } else if (typeof v === 'number') {
    if (s.minimum !== undefined && v < s.minimum) return `${at} must be at least ${s.minimum}.`;
    if (s.maximum !== undefined && v > s.maximum) return `${at} must be at most ${s.maximum}.`;
  } else if (Array.isArray(v)) {
    if (s.minItems !== undefined && v.length < s.minItems) return `${at} is empty.`;
    if (s.maxItems !== undefined && v.length > s.maxItems) return `${at} has too many entries (at most ${s.maxItems}); split the call.`;
    if (s.items) for (const [i, x] of v.entries()) { const p = problem(x, s.items, `${at}[${i}]`, depth + 1); if (p) return p; }
  } else if (v && typeof v === 'object') {
    for (const k of s.required ?? []) if (!Object.hasOwn(v, k)) return `${at}.${k} is missing.`;
    for (const k of Object.keys(v).sort()) {
      const sub = s.properties && Object.hasOwn(s.properties, k) ? s.properties[k] : undefined;
      if (!sub) { if (s.additionalProperties === false) return `${at}.${line(k, 40)} is not a known parameter.`; continue; }
      const p = problem(v[k], sub, `${at}.${k}`, depth + 1);
      if (p) return p;
    }
  }
  return undefined;
}
