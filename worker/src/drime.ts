// Drime's API (https://docs.drime.cloud), only what this server needs: list a folder, read a file, add one.
import { hex, sha256 } from './crypto.ts';
import { Problem } from './text.ts';

const BASE = 'https://app.drime.cloud/api/v1/';

export interface Entry { id: number; name: string; folder: boolean; hash: string }

/** Cloudflare's free plan allows 50 outgoing requests per call. The work goes on in the next call. */
export class Spent extends Problem {
  constructor() { super('Too much to look up in one go. Make the same call again; it goes on from where it stopped.'); }
}
/** A file the index names is not there any more: the app has just written a new index. */
export class Gone extends Problem {
  constructor() { super('The catalog in Drime has just changed. Try again in a moment.'); }
}

/**
 * The bytes of a stored file, not read yet. Drime answers with a redirect to its storage, which must never see the token:
 * so the second request is made by hand, without it.
 */
export async function download(token: string, hash: string, init: { range?: string; signal?: AbortSignal } = {}): Promise<Response> {
  const headers: Record<string, string> = { accept: '*/*', 'accept-encoding': 'identity' };
  if (init.range) headers.range = init.range;
  const first = await fetch(`${BASE}file-entries/download/${encodeURIComponent(hash)}`, {
    headers: { ...headers, authorization: `Bearer ${token}` }, redirect: 'manual', cache: 'no-store', signal: init.signal,
  });
  if (first.status < 300 || first.status >= 400) return first;
  await first.body?.cancel();
  const to = URL.parse(first.headers.get('location') ?? '', BASE);
  if (to?.protocol !== 'https:' || to.username || to.password) throw new Problem('Drime sent an address that is not allowed.');
  const second = await fetch(to, { headers, redirect: 'manual', cache: 'no-store', signal: init.signal });
  if (second.status >= 300 && second.status < 400) {
    await second.body?.cancel();
    throw new Problem('Drime sent an address that is not allowed.');
  }
  return second;
}

export async function readAll(body: ReadableStream<Uint8Array> | null, max: number): Promise<Uint8Array<ArrayBuffer> | null> {
  const parts: Uint8Array[] = [];
  let n = 0;
  if (body) {
    const reader = body.getReader();
    for (;;) {
      const { done, value } = await reader.read();
      if (done) break;
      n += value.length;
      if (n > max) { await reader.cancel(); return null; }
      parts.push(value);
    }
  }
  const all = new Uint8Array(n);
  let at = 0;
  for (const p of parts) { all.set(p, at); at += p.length; }
  return all;
}

export function said(status: number): string {
  if (status === 401) return 'Drime does not accept the token any more. Connect the server again in the app (AI Assistants → Your Own Cloudflare).';
  if (status === 403) return 'The Drime token is not allowed to do this. It needs "Files: Write".';
  if (status === 429) return 'Drime is busy. Try again in a minute.';
  return `Drime has a problem at the moment (HTTP ${status}). Try again later.`;
}

/** Requests of one call. */
export class Drime {
  /** Outgoing requests left. A download costs two: Drime and its storage. */
  left = 46;
  private readonly token: string;
  constructor(token: string) { this.token = token; }

  private async ask(cost: number, make: (signal: AbortSignal) => Promise<Response>, again: boolean): Promise<Response> {
    for (let attempt = 1; ; attempt++) {
      if (this.left < cost) throw new Spent();
      this.left -= cost;
      let r: Response;
      try { r = await make(AbortSignal.timeout(20_000)); } catch (e) {
        if (e instanceof Problem) throw e;
        if (again && attempt < 2) continue;
        throw new Problem('Drime could not be reached. Try again later.');
      }
      if (attempt < 2 && (r.status === 429 || (again && r.status >= 500))) {
        // one short wait; a longer one is for the agent
        const wait = Number(r.headers.get('retry-after') ?? 1);
        if (wait <= 3) {
          await r.body?.cancel();
          await new Promise((ok) => setTimeout(ok, Math.max(0.3, wait || 0) * 1000));
          continue;
        }
      }
      return r;
    }
  }

  /** The status when it is not 2xx, else the answer. */
  async json(path: string, init: RequestInit = {}): Promise<{ status: number; data?: any }> {
    const r = await this.ask(1, (signal) => fetch(BASE + path, {
      ...init, signal, redirect: 'manual', cache: 'no-store', headers: { ...(init.headers as object), accept: 'application/json', authorization: `Bearer ${this.token}` },
    }), (init.method ?? 'GET') === 'GET');
    if (!r.ok) { await r.body?.cancel(); return { status: r.status }; }
    try {
      const b = await readAll(r.body, 8_000_000);
      if (b) return { status: 200, data: JSON.parse(new TextDecoder().decode(b)) };
    } catch { /* below */ }
    throw new Problem('Drime sent an answer that could not be read. Try again later.');
  }

  private static entry(e: any): Entry | null {
    const id = Number(e?.id);
    return Number.isSafeInteger(id) && typeof e.name === 'string' && typeof e.hash === 'string' && e.hash
      ? { id, name: e.name, folder: e.type === 'folder', hash: e.hash } : null;
  }

  /** nil: not there, or not readable with this token */
  async model(id: number): Promise<{ status: number; entry?: Entry | null }> {
    const r = await this.json(`file-entries/${id}/model`);
    return r.status === 200 ? { status: 200, entry: Drime.entry(r.data?.fileEntry) } : { status: r.status };
  }

  /** Direct children of a folder, in the order they were made. */
  async children(folder: { id: number; hash: string }): Promise<Entry[]> {
    const out = new Map<number, Entry>();
    for (let page = 1; ; page++) {
      const q = new URLSearchParams({ workspaceId: '0', perPage: '1000', page: String(page), folderId: folder.hash });
      const r = await this.json(`drive/file-entries?${q}`);
      if (r.status === 404) throw new Problem('The app\'s folder is not in Drime any more. Connect the server again in the app.');
      if (r.status !== 200) throw new Problem(said(r.status));
      const rows: unknown[] = Array.isArray(r.data?.data) ? r.data.data : [];
      for (const x of rows as any[]) {
        const e = Drime.entry(x);
        if (e && Number(x.parent_id) === folder.id) out.set(e.id, e);
      }
      if (!rows.length || page >= (Number(r.data.last_page) || 1)) break;
    }
    return [...out.values()].sort((a, b) => a.id - b.id);
  }

  /** null: larger than `max` */
  async file(hash: string, max: number): Promise<Uint8Array<ArrayBuffer> | null> {
    const r = await this.ask(2, (signal) => download(this.token, hash, { signal }), true);
    if (r.status === 404 || r.status === 410) { await r.body?.cancel(); throw new Gone(); }
    if (!r.ok) { await r.body?.cancel(); throw new Problem(said(r.status)); }
    if (Number(r.headers.get('content-length')) > max) { await r.body?.cancel(); return null; }
    try { return await readAll(r.body, max); } catch { throw new Problem('Drime could not be reached. Try again later.'); }
  }

  /** The new file's entry ID. Not repeated after an unclear failure. */
  async upload(folder: number, name: string, data: Uint8Array<ArrayBuffer>): Promise<number> {
    const form = new FormData();
    form.set('workspaceId', '0');
    form.set('parentId', String(folder));
    form.set('lastModified', String(Date.now()));
    form.set('fileHash', hex(await sha256(data)));
    form.set('file', new File([data], name, { type: 'application/json' }));
    const r = await this.json('uploads', { method: 'POST', body: form });
    if (r.status !== 200) throw new Problem(said(r.status));
    const e = Drime.entry(r.data?.fileEntry);
    if (!e) throw new Problem('Drime did not confirm the change. Call list_changes to see whether it arrived.');
    return e.id;
  }
}
