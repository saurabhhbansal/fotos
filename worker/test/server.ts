// Runs the server in workerd, the way Cloudflare does, with a fake Drime behind it.
import { build } from 'esbuild';
import { type Response, Miniflare } from 'miniflare';
import { FakeDrime, FOLDER, TOKEN } from './drime.ts';

export const SECRET = 'a long setup secret, really';
export const HOME = 'https://agents.example.workers.dev';
const FIXTURE = new URL('./fixture/', import.meta.url);

let script: Promise<string> | undefined;
export const bundle = () => (script ??= build({
  entryPoints: [new URL('./entry.ts', import.meta.url).pathname], bundle: true, write: false, format: 'esm', target: 'es2024', external: ['cloudflare:*'], logLevel: 'error',
}).then((r) => r.outputFiles[0]!.text));

export interface Result { json: any; text: string; error: boolean; content: any[] }

export class Server {
  readonly mf: Miniflare;
  readonly drime: FakeDrime;
  key = ''; manage = '';
  private constructor(mf: Miniflare, drime: FakeDrime) { this.mf = mf; this.drime = drime; }

  static async start(o: { secret?: string | null; drime?: FakeDrime; bindings?: Record<string, string>; connect?: boolean; allow?: boolean } = {}) {
    const drime = o.drime ?? new FakeDrime().load(FIXTURE);
    const texts = { ...(o.secret === null ? {} : { SETUP_SECRET: o.secret ?? SECRET }), ...o.bindings };
    const mf = new Miniflare({ workers: [{
      config: {
        name: 'agents', compatibilityDate: '2026-12-01',
        manifest: { mainModule: 'index.js', modules: { 'index.js': { type: 'esm', contents: await bundle() } } },
        env: {
          CONNECTION: { type: 'durable-object', worker: 'agents', exportName: 'Connection' },
          ...Object.fromEntries(Object.entries(texts).map(([k, value]) => [k, { type: 'text' as const, value }])),
        },
        exports: { Connection: { type: 'durable-object', storage: 'sqlite' } },
      },
      dev: { stripCfConnectingIp: false, outboundService: { type: 'fetcher', handler: drime.handle } },
    }] });
    const s = new Server(mf, drime);
    if (o.connect !== false) await s.connect(o.allow);
    return s;
  }
  async connect(allow = false) {
    const k = await this.api('POST', 'setup', { secret: SECRET });
    if (k.status !== 200) throw new Error(`setup: ${k.status}`);
    this.key = k.body.access_key; this.manage = k.body.manage_key;
    const c = await this.api('POST', 'connect', { ...(allow ? { consent: this.drime.allow() } : { token: TOKEN }), folder_id: FOLDER });
    if (c.status !== 200) throw new Error(`connect: ${c.status}`);
  }
  stop() { return this.mf.dispose(); }

  fetch(path: string, init: any = {}): Promise<Response> {
    return this.mf.dispatchFetch(path.startsWith('http') ? path : HOME + path, { redirect: 'manual', ...init });
  }
  async api(method: string, path: string, body?: unknown, o: { key?: string; manage?: string; headers?: Record<string, string> } = {}) {
    const r = await this.fetch(`/api/${path}`, { method, body: body === undefined ? undefined : JSON.stringify(body), headers: {
      'content-type': 'application/json', authorization: `Bearer ${o.key ?? this.key}`, 'homeroll-manage-key': o.manage ?? this.manage, ...o.headers } });
    const text = await r.text();
    return { status: r.status, headers: r.headers, text, body: JSON.parse(text) };
  }
  /** Like a current client */
  rpc(method: string, params: any = {}, headers: Record<string, string> = {}, path = '/mcp') {
    return this.fetch(path, { method: 'POST', headers: {
      'content-type': 'application/json', authorization: `Bearer ${this.key}`, 'mcp-protocol-version': '2026-07-28', 'mcp-method': method,
      ...(params.name ? { 'mcp-name': params.name } : {}), ...headers,
    }, body: JSON.stringify({ jsonrpc: '2.0', id: 1, method, params: { ...params, _meta: {
      'io.modelcontextprotocol/protocolVersion': '2026-07-28', 'io.modelcontextprotocol/clientCapabilities': {}, 'io.modelcontextprotocol/clientInfo': { name: 'test', version: '1' } } } }) });
  }
  async call(name: string, args: Record<string, unknown> = {}): Promise<Result> {
    const r = await this.rpc('tools/call', { name, arguments: args });
    const b: any = await r.json();
    if (!b.result) throw new Error(`HTTP ${r.status} ${JSON.stringify(b)}`);
    const text = b.result.content[0].text;
    return { text, error: b.result.isError === true, json: b.result.isError ? undefined : JSON.parse(text), content: b.result.content };
  }
  async tools(): Promise<string[]> { return ((await (await this.rpc('tools/list')).json()) as any).result.tools.map((t: any) => t.name); }
  async ok(name: string, args: Record<string, unknown> = {}) {
    const r = await this.call(name, args);
    if (r.error) throw new Error(`${name}: ${r.text}`);
    return r.json;
  }
  later(ms: number) { return this.fetch(`/__test/later?ms=${ms}`); }
  /** The listing of Drime is looked at anew. */
  fresh() { return this.later(20_000); }
  crash() { return this.fetch('/__test/crash'); }
  async dump() { return (await this.fetch('/__test/dump')).text(); }
}
