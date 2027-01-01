// Fotos agents: lets an AI assistant work with the photo library that the app Fotos describes in Drime.
// Runs in the user's own Cloudflare account. Contract: docs/mcp-format.md in https://github.com/saurabhhbansal/fotos
//
// This part only sorts requests, limits their size and passes files through; everything else is in the Durable Object.
// Nothing is logged: addresses here can hold keys.
import type { AccessKey, Env, Opened } from './connection.ts';
import { download, readAll } from './drime.ts';
import type { Reply } from './mcp.ts';
import { disposition, parseRange, Problem } from './text.ts';

export { Connection } from './connection.ts';

const ALWAYS = { 'cache-control': 'no-store', 'referrer-policy': 'no-referrer', 'x-content-type-options': 'nosniff' };
const DEAD = 'This link is no longer valid. Ask for a new one.';

const answer = (r: Reply) => new Response(r.body ?? null, { status: r.status, headers: { ...r.headers, ...ALWAYS } });
const refuse = (status: number, code: string, message: string, headers: Record<string, string> = {}) =>
  answer({ status, body: JSON.stringify({ error: { code, message } }), headers: { 'content-type': 'application/json', ...headers } });

const ACCESS = /^hrk_([A-Za-z0-9_-]{16})_([A-Za-z0-9_-]{43})$/;
function accessKey(s: string | null | undefined): AccessKey | null {
  const m = ACCESS.exec(s ?? '');
  return m && { id: m[1]!, secret: m[2]! };
}
const bearer = (r: Request) => accessKey(/^bearer +(\S+)$/i.exec(r.headers.get('authorization')?.trim() ?? '')?.[1]);

/** An IPv6 user has a whole /64. */
function address(r: Request): string {
  const ip = r.headers.get('cf-connecting-ip') ?? '';
  if (!ip.includes(':')) return ip;
  const [head = '', tail] = ip.split('::');
  const front = head.split(':').filter(Boolean), back = (tail ?? '').split(':').filter(Boolean);
  return [...front, ...Array(tail === undefined ? 0 : Math.max(0, 8 - front.length - back.length)).fill('0'), ...back].slice(0, 4).join(':');
}

export default {
  async fetch(request, env): Promise<Response> {
    try { return await route(request, env); } catch {
      // also what Cloudflare throws when a daily limit of the plan is used up
      return refuse(503, 'unavailable', 'The server has a problem, or a daily limit of its Cloudflare plan is used up. Try again later.');
    }
  },
} satisfies ExportedHandler<Env>;

async function route(request: Request, env: Env): Promise<Response> {
  const url = new URL(request.url), path = url.pathname;
  if (url.protocol !== 'https:' && !['localhost', '127.0.0.1'].includes(url.hostname)) return refuse(403, 'https_only', 'Use HTTPS.');
  const connection = () => env.CONNECTION.get(env.CONNECTION.idFromName('connection'));

  const link = /^\/f\/([^/]+)(?:\/[^/]*)?$/.exec(path);
  if (link) return file(request, link[1]!, (id, secret, bad) => connection().open(id, secret, address(request), bad) as Promise<Opened>);

  const mcp = /^\/mcp(?:\/([^/]*))?\/?$/.exec(path);
  if (mcp) {
    const origin = request.headers.get('origin');
    if (origin !== null && !(env.ALLOWED_ORIGINS ?? '').split(',').map((s) => s.trim()).filter(Boolean).includes(origin)) return refuse(403, 'origin', 'Browsers are not allowed.');
    const key = mcp[1] ? accessKey(mcp[1]) : bearer(request);
    // not even the form of a key: nobody has to be woken up for that
    if (!key) return refuse(401, 'no_key', 'The access key is missing.', { 'www-authenticate': 'Bearer' });
    const h = (n: string) => request.headers.get(n);
    const body = request.method === 'POST' ? await read(request, 1_000_000) : '';
    return answer(await connection().mcp(key, {
      method: request.method, body, address: address(request), origin: url.origin,
      json: h('content-type')?.split(';')[0]!.trim().toLowerCase() === 'application/json',
      headers: { 'mcp-protocol-version': h('mcp-protocol-version'), 'mcp-method': h('mcp-method'), 'mcp-name': h('mcp-name') },
    }) as Reply);
  }

  if (path.startsWith('/api/')) return api(request, env, url, connection);
  if (path === '/' && request.method === 'GET') {
    return answer({ status: 200, headers: { 'content-type': 'text/plain; charset=utf-8' },
      body: `This is your server for AI assistants in Fotos. It works.\n\nEnter this address in the app, under AI Assistants → Your Own Cloudflare:\n${url.origin}\n` });
  }
  return refuse(404, 'not_found', 'There is nothing here.');
}

/** null: too large */
async function read(request: Request, max: number): Promise<string | null> {
  if (Number(request.headers.get('content-length')) > max) return null;
  const b = await readAll(request.body, max);
  return b && new TextDecoder().decode(b);
}

type Stub = DurableObjectStub<import('./connection.ts').Connection>;

async function api(request: Request, env: Env, url: URL, connection: () => Stub): Promise<Response> {
  const call = `${request.method} ${url.pathname}`, who = address(request);
  const key = bearer(request), manage = request.headers.get('homeroll-manage-key');
  const body = async (): Promise<Record<string, unknown> | null> => {
    try {
      const v = JSON.parse((await read(request, 16_384)) ?? '');
      return v && typeof v === 'object' && !Array.isArray(v) ? v : null;
    } catch { return null; }
  };
  const bad = () => refuse(400, 'bad_request', 'The request could not be read.');
  switch (call) {
    case 'GET /api/info': return answer({ status: 200, body: JSON.stringify({ service: 'homeroll-agents', api: 1, drime_sign_in: true, setup_id: env.SETUP_ID, build: env.BUILD }), headers: { 'content-type': 'application/json' } });
    case 'POST /api/setup': { const b = await body(); return b ? answer(await connection().setup(b.secret as string, who, url.origin) as Reply) : bad(); }
    case 'POST /api/connect': { const b = await body(); return b ? answer(await connection().attach(key, manage, who, b.token as string, b.folder_id as number, b.consent as object) as Reply) : bad(); }
    case 'GET /api/status': return answer(await connection().status(key, who) as Reply);
    case 'POST /api/renew': return answer(await connection().renew(key, who) as Reply);
    case 'POST /api/rotate': return answer(await connection().rotate(key, manage, who, url.origin) as Reply);
    case 'DELETE /api/links': return answer(await connection().endLinks(key, manage, who) as Reply);
    case 'DELETE /api/connection': return answer(await connection().disconnect(key, manage, who) as Reply);
    default: return refuse(404, 'not_found', 'There is nothing here.');
  }
}

/** A file behind a link: from Drime's storage to whoever asks, without keeping any of it. */
async function file(request: Request, token: string, open: (id: string, secret: string, bad?: string) => Promise<Opened>): Promise<Response> {
  const text = (status: number, s: string, headers: Record<string, string> = {}) =>
    new Response(request.method === 'HEAD' ? null : s, { status, headers: { 'content-type': 'text/plain; charset=utf-8', ...headers, ...ALWAYS } });
  if (request.method !== 'GET' && request.method !== 'HEAD') return text(405, 'Only GET and HEAD.', { allow: 'GET, HEAD' });
  const t = /^([A-Za-z0-9_-]{16})\.([A-Za-z0-9_-]{43})$/.exec(token);
  if (!t) return text(404, DEAD);
  const f = await open(t[1]!, t[2]!);
  if ('status' in f) return text(f.status, f.text, f.retry ? { 'retry-after': String(f.retry) } : {});

  const headers = new Headers({ ...ALWAYS, 'accept-ranges': 'bytes', 'content-type': f.mime, 'content-disposition': disposition(f.name) });
  const asked = request.headers.get('range'), conditional = request.headers.has('if-range');
  let range: string | undefined, status = 200, length = f.bytes;
  if (f.bytes !== undefined) {
    const r = parseRange(asked, f.bytes, conditional);
    if (r === 'impossible') return text(416, 'The file does not have this range.', { 'content-range': `bytes */${f.bytes}` });
    if (r !== 'whole') {
      range = `bytes=${r.first}-${r.last}`; status = 206; length = r.last - r.first + 1;
      headers.set('content-range', `bytes ${r.first}-${r.last}/${f.bytes}`);
    }
  } else if (parseRange(asked, Number.MAX_SAFE_INTEGER, conditional) !== 'whole') range = asked!.trim();
  if (request.method === 'HEAD') {
    if (length !== undefined) headers.set('content-length', String(length));
    return new Response(null, { status: f.bytes === undefined ? 200 : status, headers });
  }

  let r: Response;
  try {
    r = await download(f.token, f.hash, { range });
    if (r.status === 401) {
      await r.body?.cancel().catch(() => {});
      // Was the sign-in renewed between the two? That ends the token at once.
      const g = await open(t[1]!, t[2]!, f.token);
      if (!('status' in g)) r = await download(g.token, g.hash, { range });
    }
  } catch (e) {
    return text(502, e instanceof Problem ? e.message : 'Drime could not be reached. Try again later.');
  }
  const back = r.headers.get('content-range');
  if (r.status !== 200 && !(r.status === 206 && range && back)) {
    await r.body?.cancel();
    if (r.status === 416 && range) return text(416, 'The file does not have this range.', back ? { 'content-range': back } : {});
    if (r.status === 404 || r.status === 410) return text(404, DEAD);
    if (r.status === 429) return text(503, 'Drime is busy. Try again in a minute.', { 'retry-after': '60' });
    return text(502, 'Drime could not hand out the file. Try again later.');
  }
  // the storage has the last word: it may ignore a range, or know the size better
  if (r.status === 206) headers.set('content-range', back!); else headers.delete('content-range');
  const size = r.headers.get('content-length');
  if (size && !r.headers.has('content-encoding')) headers.set('content-length', size);
  return new Response(r.body, { status: r.status, headers });
}
