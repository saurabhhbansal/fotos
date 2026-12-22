// A Drime that lives in memory: just what the server uses, with the quirks that matter.
import { createHash } from 'node:crypto';
import { readFileSync } from 'node:fs';
import { deflateRawSync } from 'node:zlib';
import { Request, Response } from 'miniflare';

export const TOKEN = 'test-drime-token-0123456789';
export const FOLDER = 100;
interface Entry { id: number; name: string; type: 'file' | 'folder'; parent_id: number; hash: string; data?: Uint8Array }
export interface Seen { host: string; path: string; method: string; auth: boolean; range: string | null }

export class FakeDrime {
  entries: Entry[] = [];
  seen: Seen[] = [];
  /** Answers a request itself when it returns something */
  trouble?: (r: Request, url: URL) => Response | undefined;
  redirect = true;
  /** Where downloads are sent to */
  storage = 'https://bucket.r2.cloudflarestorage.com/';
  perPage = 1000;
  private next = 1000;

  constructor() {
    this.entries.push({ id: FOLDER, name: 'HomeRoll Agents', type: 'folder', parent_id: 0, hash: 'folder-hash' });
    this.folder('agent-changes'); this.folder('agent-pictures');
  }

  folder(name: string, parent = FOLDER) { return this.put(name, undefined, parent); }
  put(name: string, data?: Uint8Array | string, parent = FOLDER, hash?: string): Entry {
    const id = ++this.next, bytes = typeof data === 'string' ? new TextEncoder().encode(data) : data;
    const e: Entry = { id, name, type: bytes ? 'file' : 'folder', parent_id: parent, hash: hash ?? `h${id}`, data: bytes };
    this.entries.push(e);
    return e;
  }
  json(name: string, v: unknown, hash?: string) { return this.put(name, deflateRawSync(JSON.stringify(v)), FOLDER, hash); }
  remove(hash: string) { this.entries = this.entries.filter((e) => e.hash !== hash); }
  get changes() { return this.entries.filter((e) => e.type === 'file' && e.parent_id === this.entries.find((f) => f.name === 'agent-changes')?.id); }
  lastChange() { return JSON.parse(new TextDecoder().decode(this.changes.at(-1)!.data)); }

  /** What the app's exporter wrote (scripts/check-mcp.swift export). `suffix`: all files are new ones. */
  load(folder: URL | string, edit?: (name: string, v: any) => void, suffix = '') {
    const read = (n: string) => JSON.parse(readFileSync(typeof folder === 'string' ? `${folder}/${n}.json` : new URL(`${n}.json`, folder), 'utf8'));
    for (const name of read('manifest') as string[]) {
      const v = read(name); edit?.(name, v);
      if (!name.startsWith('agent-index')) { this.json(`${name}.json.deflate${suffix}`, v, `hash-of-${name}${suffix}`); continue; }
      for (const f of [v.duplicates, ...v.shards.flatMap((s: any) => [s.items, s.text, s.pictures, s.files])]) if (f) { f.name += suffix; f.hash += suffix; }
      this.json('agent-index-v1.json.deflate', v);
    }
    return this;
  }

  handle = async (r: Request): Promise<Response> => {
    const url = new URL(r.url);
    this.seen.push({ host: url.host, path: url.pathname, method: r.method, auth: r.headers.has('authorization'), range: r.headers.get('range') });
    const t = this.trouble?.(r, url);
    if (t) return t;
    if (url.host.endsWith('r2.cloudflarestorage.com')) return this.bytes(url.pathname.slice(1), r.headers.get('range'));
    if (url.host !== 'app.drime.cloud') return new Response('unexpected host', { status: 500 });
    if (r.headers.get('authorization') !== `Bearer ${TOKEN}`) return Response.json({ message: 'Unauthenticated.' }, { status: 401 });
    const path = url.pathname.replace('/api/v1/', '');
    let m;
    if (path === 'drive/file-entries') {
      const f = this.entries.find((e) => e.hash === url.searchParams.get('folderId'));
      if (!f) return Response.json({}, { status: 404 });
      // Drime may list what lies deeper, too
      const deeper = new Set([f.id, ...this.entries.filter((e) => e.parent_id === f.id && e.type === 'folder').map((e) => e.id)]);
      const all = this.entries.filter((e) => deeper.has(e.parent_id)), page = Number(url.searchParams.get('page')), size = Math.min(this.perPage, Number(url.searchParams.get('perPage')));
      return Response.json({ data: all.slice((page - 1) * size, page * size).map(({ data, ...e }) => ({ ...e, file_size: data?.length })), current_page: page, last_page: Math.max(1, Math.ceil(all.length / size)) });
    }
    if ((m = /^file-entries\/(\d+)\/model$/.exec(path))) {
      const e = this.entries.find((x) => x.id === Number(m![1]));
      return e ? Response.json({ fileEntry: { ...e, data: undefined } }) : Response.json({}, { status: 404 });
    }
    if ((m = /^file-entries\/download\/(.+)$/.exec(path))) {
      const h = decodeURIComponent(m[1]!);
      if (!this.entries.some((e) => e.hash === h)) return Response.json({}, { status: 404 });
      return this.redirect ? new Response(null, { status: 302, headers: { location: this.storage + h } }) : this.bytes(h, r.headers.get('range'));
    }
    if (path === 'uploads' && r.method === 'POST') {
      const form = await r.formData(), file = form.get('file') as unknown as File, data = new Uint8Array(await file.arrayBuffer());
      if (createHash('sha256').update(data).digest('hex') !== form.get('fileHash')) return Response.json({ message: 'hash' }, { status: 422 });
      const { data: _, ...e } = this.put(file.name, data, Number(form.get('parentId')));
      return Response.json({ status: 'success', fileEntry: e });
    }
    return Response.json({}, { status: 404 });
  };

  private bytes(hash: string, range: string | null): Response {
    const d = this.entries.find((e) => e.hash === hash)?.data;
    if (!d) return new Response('gone', { status: 404 });
    const m = /^bytes=(\d+)-(\d*)$/.exec(range ?? '');
    if (!m) return new Response(d, { headers: { 'content-length': String(d.length), 'content-type': 'binary/octet-stream' } });
    const a = +m[1]!, b = Math.min(d.length - 1, m[2] ? +m[2] : Infinity);
    if (a >= d.length) return new Response(null, { status: 416, headers: { 'content-range': `bytes */${d.length}` } });
    return new Response(d.slice(a, b + 1), { status: 206, headers: { 'content-range': `bytes ${a}-${b}/${d.length}`, 'content-length': String(b - a + 1) } });
  }
}
