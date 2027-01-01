// What the app leaves in Drime (docs/mcp-format.md, sections 5 and 6), read step by step and kept in memory only.
// Files stay packed: 50,000 items unpacked would not fit into the 128 MB a Durable Object has.
import { Drime, type Entry, Gone, Spent } from './drime.ts';
import { bare, isChangeID, isID, Problem } from './text.ts';

export interface FileRef { name: string; hash: string }
export interface Shard { key: string; from: string; to: string; count: number; items: FileRef; text?: FileRef; pictures?: FileRef; files?: FileRef }
export interface Part { items: number; bytes: number }
export interface Index {
  generation: number; written: string;
  allow_changes?: boolean; shares_people?: boolean; shares_locations?: boolean; shares_pictures?: boolean; shares_originals?: boolean;
  totals: any; shards: Shard[]; duplicates?: FileRef; duplicate_groups?: number; extra_copies_bytes?: number;
  albums: { id: string; name: string; count: number; in: string[] }[];
  people: { id: string; name: string; photos: number; in: string[]; fit?: string }[];
  fits?: { key: string; file: FileRef }[];
  largest: { id: string; bytes: number; shard: string }[];
  storage?: any;
}
export interface Item {
  id: string; type: string; taken: string; name?: string; size?: number; w?: number; h?: number; dur?: number; live?: boolean; fav?: boolean;
  cap?: string; labels?: string[]; tags?: string[]; albums?: string[]; people?: string[]; where: string; backed_up: boolean; verified?: boolean;
  lat?: number; lon?: number; unknown_faces?: number;
}
export interface Stored { hash: string; name: string; bytes?: number; mime: string }
export interface Files { original?: Stored; current?: Stored; live?: Stored; stale?: boolean }
/** How well the faces of a person's group hang together, worked out on the iPhone (similarities × 100) */
export interface FitRow { id: string; y: string; l?: number; f?: number; n?: string; nf?: number; c?: boolean }
export interface Fit {
  same: number; apart: number;
  looks: { photos: number; fit: number; near?: string; near_fit?: number; examples: string[] }[];
  inside: FitRow[]; missing: FitRow[]; alike: { id: string; fit: number }[];
}
export interface Group { kind: string; keep: string; reason: string; items: string[]; bytes?: number; in?: string[] }

export interface Op {
  op: string; value?: boolean; items?: string[]; captions?: { id: string; was: string; text: string }[];
  album?: string; person?: string; was?: string; name?: string; change?: string; from?: string; others?: { id: string; was: string }[];
}
export interface Change { id: string; created?: string; note?: string; ops: Op[] }
export interface OpResult { op: string; status: string; applied?: number; already?: number; skipped?: number; rejected?: number; reasons?: string[] }
interface Results { album_ids: Record<string, string>; changes: { id: string; status: string; generation: number; at: string; note?: string; ops: OpResult[] }[] }

const PACKED = 4_000_000, UNPACKED = 32_000_000, CHANGE = 1_000_000;
const KEEP_PACKED = 36_000_000, KEEP_READ = 10_000_000;
/** How long a look at the folder counts */
const FRESH = 15_000;

const UNREADABLE = 'The catalog in Drime could not be read. Open the app on the iPhone and try again in a few minutes.';
const list = <T>(v: unknown): T[] => (Array.isArray(v) ? v : []);
const text = (v: unknown): v is string => typeof v === 'string';
const file = (f: any): f is FileRef => text(f?.name) && text(f?.hash) && f.hash !== '';

/** Raw deflate → text. null: more than allowed, or damaged */
export async function unpack(packed: Uint8Array<ArrayBuffer>, max = UNPACKED): Promise<string | null> {
  const out = new Blob([packed]).stream().pipeThrough(new DecompressionStream('deflate-raw'));
  const decoder = new TextDecoder();
  let s = '', n = 0;
  try {
    for await (const part of out) {
      n += part.length;
      if (n > max) return null;
      s += decoder.decode(part, { stream: true });
    }
    return s + decoder.decode();
  } catch { return null; }
}

function parse(s: string | null, format: string): any {
  let v: any;
  try { v = s === null ? null : JSON.parse(s); } catch { v = null; }
  if (v?.format !== format) throw new Problem(UNREADABLE);
  if (!(v.version <= 1)) throw new Problem('The app writes a newer catalog than this server can read. Deploy the newest version of the server.');
  return v;
}

/** Least recently used goes first when the sizes add up to more than `max`. */
class Shelf<T> {
  private readonly held = new Map<string, { v: T; size: number }>();
  private sum = 0;
  private readonly max: number;
  constructor(max: number) { this.max = max; }
  get(k: string): T | undefined {
    const e = this.held.get(k);
    if (e) { this.held.delete(k); this.held.set(k, e); }
    return e?.v;
  }
  has(k: string) { return this.held.has(k); }
  put(k: string, v: T, size: number) {
    this.sum += size - (this.held.get(k)?.size ?? 0);
    this.held.delete(k); this.held.set(k, { v, size });
    for (const [o, e] of this.held) {
      if (this.sum <= this.max || o === k) break;
      this.held.delete(o); this.sum -= e.size;
    }
  }
}

export class Catalog {
  private folder: { id: number; hash: string };
  private looked = 0;
  private looking?: Promise<void>;
  private index?: { entry: number; data: Index };
  private results?: { entry: number; data: Results };
  private readonly changes = new Map<number, Change | null>();
  private queue: Entry[] = [];
  changesFolder?: Entry;
  private readonly packs = new Shelf<Uint8Array<ArrayBuffer>>(KEEP_PACKED);
  private readonly loading = new Map<string, Promise<Uint8Array<ArrayBuffer>>>();
  private readonly read = new Shelf<any>(KEEP_READ);
  /** item → place of its shard in the index */
  private where = new Map<string, number>();
  /** shard indices already added to `where` for the current index */
  private indexedShards = new Set<number>();
  private last?: View;

  constructor(folder: { id: number; hash: string }) { this.folder = folder; }

  get entry() { return this.index?.entry; }
  get written() { return this.index?.data.written || undefined; }

  /** The next look goes to Drime. */
  stale() { this.looked = 0; }

  /** The newest index with queued changes laid over it. */
  async view(drime: Drime, maxAge = FRESH): Promise<View> {
    if (Date.now() - this.looked > maxAge) {
      this.looking ??= this.look(drime).finally(() => { this.looking = undefined; });
      await this.looking;
    }
    if (!this.index) throw new Problem('There is no catalog in Drime yet. Open the app on the iPhone and leave it open for a few minutes, on Wi-Fi.');
    return (this.last ??= new View(this.index.data, this.results?.data, this.queue.map((e) => this.changes.get(e.id)), this.queue));
  }

  private async look(drime: Drime) {
    const all = await drime.children(this.folder);
    // Drime renames on a clash and does not replace: the highest entry is the current one
    const newest = (prefix: string) => all.filter((e) => !e.folder && e.name.startsWith(prefix)).at(-1);
    const index = newest('agent-index-v1'), results = newest('agent-results-v1');
    const nextChangesFolder = all.find((e) => e.folder && e.name === 'agent-changes');
    let nextIndex = this.index;
    let indexChanged = false;
    let nextResults = this.results;
    let nextQueue: Entry[] = [];
    await Promise.all([
      (async () => {
        if (!index) { nextIndex = undefined; indexChanged = true; return; }
        if (index.id === this.index?.entry) return;
        const packed = await drime.file(index.hash, PACKED);
        const data = Catalog.checked(parse(packed && await unpack(packed), 'homeroll-agent-index'));
        nextIndex = { entry: index.id, data };
        indexChanged = true;
      })(),
      (async () => {
        if (!results) { nextResults = undefined; return; }
        if (results.id === this.results?.entry) return;
        const d = await drime.file(results.hash, PACKED);
        // a damaged results file must not hide the library
        let r: any;
        try { r = d && parse(new TextDecoder().decode(d), 'homeroll-agent-results'); } catch { r = null; }
        nextResults = { entry: results.id, data: {
          album_ids: r?.album_ids && typeof r.album_ids === 'object' ? r.album_ids : {},
          changes: list<any>(r?.changes).filter((c) => isChangeID(c?.id) && text(c.status)).map((c) => ({ ...c, generation: Number(c.generation) || 0, ops: list(c.ops) })),
        } };
      })(),
      (async () => {
        nextQueue = nextChangesFolder ? (await drime.children(nextChangesFolder)).filter((e) => !e.folder && e.name.startsWith('chg_')) : [];
      })(),
    ]);
    // Commit folder, index, results, and queue together only after all three fetches succeed.
    this.changesFolder = nextChangesFolder;
    this.index = nextIndex;
    if (indexChanged) { this.where = new Map(); this.indexedShards = new Set(); }
    this.results = nextResults;
    this.queue = nextQueue;
    const there = new Set(this.queue.map((e) => e.id));
    for (const id of this.changes.keys()) if (!there.has(id)) this.changes.delete(id);
    this.last = undefined;
    await this.readQueue(drime, 22);
    this.last = undefined;
    this.looked = Date.now();
  }

  /** Reads queued changes as far as this call's requests go; `spare` stay for the rest of the tool. The next call goes on. */
  async readQueue(drime: Drime, spare: number) {
    const open = this.queue.filter((e) => !this.changes.has(e.id)).slice(0, Math.max(0, Math.floor((drime.left - spare) / 2)));
    if (!open.length) return;
    await Promise.all(open.map(async (e) => {
      let c: any = null;
      try {
        const d = await drime.file(e.hash, CHANGE);
        c = d && JSON.parse(new TextDecoder().decode(d));
      } catch (x) {
        if (x instanceof Spent) return;
        // gone: the app has just finished with it. Not JSON: the app will reject it, so it counts for nothing here.
        if (x instanceof Problem && !(x instanceof Gone)) throw x;
      }
      const ops = list<any>(c?.ops).filter((o) => text(o?.op));
      this.changes.set(e.id, c?.format === 'homeroll-agent-change' && c.version === 1 && isChangeID(c.id) && ops.length ? { ...c, ops } : null);
    }));
    this.last = undefined;
  }

  private static checked(x: any): Index {
    const part = (p: any) => ({ items: Number(p?.items) || 0, bytes: Number(p?.bytes) || 0 });
    const t = x.totals ?? {};
    for (const k of ['phone', 'freed', 'drime', 'photo', 'video', 'screenshot', 'in_drime', 'can_be_freed']) t[k] = part(t[k]);
    const named = (l: unknown) => list<any>(l).filter((a) => isID(a?.id) && text(a.name)).map((a) => ({ ...a, in: list<string>(a.in) }));
    const shards = list<any>(x.shards).filter((s) => text(s?.key) && text(s.from) && text(s.to) && file(s.items));
    for (const s of shards) for (const k of ['text', 'pictures', 'files']) if (!file(s[k])) delete s[k];
    return {
      ...x, generation: Number(x.generation) || 0, written: String(x.written ?? ''), totals: t, shards: shards.map((s) => ({ ...s, count: Number(s.count) || 0 })),
      duplicates: file(x.duplicates) ? x.duplicates : undefined, albums: named(x.albums), people: x.shares_people ? named(x.people) : [],
      largest: list<any>(x.largest).filter((l) => isID(l?.id) && text(l.shard)),
    };
  }

  /** A change this server has just written. */
  added(e: Entry, c: Change) {
    this.changes.set(e.id, c);
    if (!this.queue.some((q) => q.id === e.id)) this.queue.push(e);
    this.queue.sort((a, b) => a.id - b.id);
    this.last = undefined;
  }

  // Files of the index

  private pack(drime: Drime, f: FileRef): Promise<Uint8Array<ArrayBuffer>> {
    const have = this.packs.get(f.name);
    if (have) return Promise.resolve(have);
    let p = this.loading.get(f.name);
    if (!p) {
      p = (async () => {
        const d = await drime.file(f.hash, PACKED);
        if (!d) throw new Problem(UNREADABLE);
        this.packs.put(f.name, d, d.length);
        return d;
      })().finally(() => this.loading.delete(f.name));
      this.loading.set(f.name, p);
    }
    return p;
  }

  has(f?: FileRef) { return !f || this.packs.has(f.name) || this.read.has(f.name); }

  /** Fetches these side by side, as far as this call's requests go. Trouble shows when a file is really read. */
  warm(drime: Drime, files: (FileRef | undefined)[]) {
    for (const f of files) {
      if (!f || this.has(f) || this.loading.has(f.name)) continue;
      if (drime.left < 2) return;
      this.pack(drime, f).catch(() => {});
    }
  }

  private async open(drime: Drime, f: FileRef, format: string, key: string): Promise<any> {
    const have = this.read.get(f.name);
    if (have) return have;
    const s = await unpack(await this.pack(drime, f));
    const v = parse(s, format)[key];
    if (!v || typeof v !== 'object') throw new Problem(UNREADABLE);
    this.read.put(f.name, v, s!.length);
    return v;
  }

  async items(drime: Drime, v: View, n: number): Promise<Item[]> {
    const f = v.index.shards[n]!.items;
    if (!this.read.has(f.name)) {
      const rows = list<Item>(await this.open(drime, f, 'homeroll-agent-items', 'items')).filter((i) => isID(i?.id) && text(i.taken));
      this.read.put(f.name, rows, JSON_SIZE * rows.length);
    }
    const rows = this.read.get(f.name) as Item[];
    if (v.index === this.index?.data && !this.indexedShards.has(n)) {
      for (const i of rows) this.where.set(i.id, n);
      this.indexedShards.add(n);
    }
    return rows;
  }

  private async map<T>(drime: Drime, f: FileRef | undefined, format: string, key: string): Promise<(id: string) => T | undefined> {
    if (!f) return () => undefined;
    const m = await this.open(drime, f, format, key);
    return (id) => (Object.hasOwn(m, id) ? m[id] : undefined);
  }
  texts(drime: Drime, s: Shard) { return this.map<string>(drime, s.text, 'homeroll-agent-text', 'text'); }
  pictures(drime: Drime, s: Shard) { return this.map<string>(drime, s.pictures, 'homeroll-agent-pictures', 'pictures'); }
  files(drime: Drime, s: Shard) { return this.map<Files>(drime, s.files, 'homeroll-agent-files', 'files'); }

  async duplicates(drime: Drime, v: View): Promise<Group[]> {
    if (!v.index.duplicates) return [];
    return list<any>(await this.open(drime, v.index.duplicates, 'homeroll-agent-duplicates', 'groups')).filter((g) => text(g?.kind) && list(g.items).every(isID));
  }

  /** undefined: the app has not written it (yet) */
  async fit(drime: Drime, v: View, person: string): Promise<Fit | undefined> {
    const key = v.index.people.find((p) => p.id === person)?.fit;
    const f = list<any>(v.index.fits).find((x) => x?.key === key)?.file;
    if (key === undefined || !file(f)) return undefined;
    const all = await this.open(drime, f, 'homeroll-agent-fits', 'people'), x = Object.hasOwn(all, person) ? all[person] : undefined;
    if (!x || typeof x !== 'object') return undefined;
    const rows = (l: unknown) => list<any>(l).filter((r) => isID(r?.id) && /^\d{4}$/.test(String(r.y))) as FitRow[];
    return {
      same: Number(x.same) || 0, apart: Number(x.apart) || 0, inside: rows(x.inside), missing: rows(x.missing), alike: list<any>(x.alike).filter((a) => text(a?.id)),
      looks: list<any>(x.looks).map((l) => ({ ...l, photos: Number(l?.photos) || 0, examples: list<any>(l?.examples).filter(isID) })),
    };
  }

  /**
   * Finds items by ID: "<id>~<year>" in the shards of that year, a bare one everywhere, newest first.
   * What is not in the answer does not exist.
   */
  async find(drime: Drime, v: View, ids: string[], hint: string[] = []): Promise<Map<string, { item: Item; shard: number }>> {
    const out = new Map<string, { item: Item; shard: number }>();
    const open = new Map(ids.map((id) => [bare(id), id.split('~')[1]]));
    const take = async (n: number, wanted: Iterable<string>) => {
      const rows = new Map((await this.items(drime, v, n)).map((i) => [i.id, i]));
      for (const id of wanted) {
        const item = rows.get(id);
        if (item) { out.set(id, { item: v.now(item), shard: n }); open.delete(id); }
      }
    };
    const visit = async (shards: Map<number, string[]>) => {
      this.warm(drime, [...shards.keys()].map((n) => v.index.shards[n]!.items));
      for (const [n, wanted] of shards) await take(n, wanted.filter((id) => open.has(id)));
    };
    const plan = (of: (id: string, year?: string) => number[]) => {
      const m = new Map<number, string[]>();
      for (const [id, year] of open) for (const n of of(id, year)) m.set(n, [...(m.get(n) ?? []), id]);
      return m;
    };
    await visit(plan((id) => { const n = this.where.get(id); return n === undefined ? [] : [n]; }));
    if (open.size) await visit(plan((_, year) => v.shards((s) => (year ? s.key.slice(0, 4) === year : hint.includes(s.key)))));
    for (const [id, year] of open) if (year) open.delete(id);
    for (let n = v.index.shards.length - 1; n >= 0 && open.size; n--) {
      this.warm(drime, [n, n - 1, n - 2, n - 3].map((k) => v.index.shards[k]?.items));
      await take(n, [...open.keys()]);
    }
    return out;
  }
  /** Known without asking Drime, once its shard was read */
  shardOf(id: string) { return this.where.get(id); }
}
const JSON_SIZE = 450;

type Edit = { k: 'fav'; to: boolean } | { k: 'cap'; was: string; to: string } | { k: 'in' | 'out'; album: string } | { k: 'who'; person: string; from?: string } | { k: 'not'; person: string };

export interface Album { id: string; name: string; count: number; in: string[]; queued?: boolean; asked?: boolean }
export interface Person { id: string; name: string; photos: number; in: string[]; queued?: boolean }

/** The library as an agent should see it now: the index and, laid over it, what is queued (section 5.5). */
export class View {
  readonly index: Index;
  readonly albums = new Map<string, Album>();
  readonly people = new Map<string, Person>();
  readonly results: Results;
  /** Waiting changes, oldest first, as the agent should see them */
  readonly pending: { change: Change; status: 'queued' | 'cancelled' }[] = [];
  /** Queued files this server has not read yet */
  readonly unread: number;
  private readonly edits = new Map<string, Edit[]>();
  private readonly asked = new Map<string, Set<string>>();
  /** People merged into another one; undefined: hidden */
  private readonly became = new Map<string, string | undefined>();

  constructor(index: Index, results: Results | undefined, changes: (Change | null | undefined)[], queue: Entry[]) {
    this.index = index;
    this.results = results ?? { album_ids: {}, changes: [] };
    this.unread = queue.length - changes.filter((c) => c !== undefined).length;
    for (const a of index.albums) this.albums.set(a.id, { ...a });
    for (const p of index.people) this.people.set(p.id, { ...p });
    const known = new Map(this.results.changes.map((c) => [c.id, c]));
    const all = changes.filter((c) => !!c);
    const seen = new Set<string>();
    const open: Change[] = [];
    for (const c of all) {
      if (seen.has(c.id)) continue;
      seen.add(c.id);
      const r = known.get(c.id);
      if (r) {
        // done on the iPhone, but this index is older than that
        if ((r.status === 'applied' || r.status === 'partial') && r.generation > index.generation) this.lay(c.ops, false);
        else if (r.status === 'waiting_for_review') this.lay(c.ops.filter((o) => ASKING.has(o.op)), true);
        continue;
      }
      open.push(c);
    }
    const cancelled = new Set<string>();
    for (let i = open.length - 1; i >= 0; i--) {
      const c = open[i]!;
      if (cancelled.has(c.id)) continue;
      for (const o of c.ops) if (o.op === 'cancel' && text(o.change)) cancelled.add(o.change);
    }
    for (const c of open) {
      const isCancelled = cancelled.has(c.id);
      this.pending.push({ change: c, status: isCancelled ? 'cancelled' : 'queued' });
      if (!isCancelled) this.lay(c.ops, true);
    }
  }

  private edit(ids: unknown, e: Edit) {
    for (const id of list<string>(ids)) { const l = this.edits.get(id); if (l) l.push(e); else this.edits.set(id, [e]); }
  }

  private lay(ops: Op[], open: boolean) {
    for (const o of ops) {
      const album = text(o.album) ? this.album(o.album) : undefined;
      switch (o.op) {
        case 'set_favorite': this.edit(o.items, { k: 'fav', to: o.value === true }); break;
        case 'set_captions':
          for (const c of list<any>(o.captions)) if (text(c?.text)) this.edit([c.id], { k: 'cap', was: String(c.was ?? ''), to: c.text });
          break;
        case 'create_album':
          if (album || !text(o.album) || !text(o.name)) break;
          this.albums.set(o.album, { id: o.album, name: o.name, count: list(o.items).length, in: [], queued: true });
          this.edit(o.items, { k: 'in', album: o.album });
          break;
        case 'rename_album': if (album && album.name === o.was && text(o.name)) { album.name = o.name; album.queued = true; } break;
        case 'add_to_album': case 'remove_from_album': {
          if (!album) break;
          const add = o.op === 'add_to_album';
          this.edit(o.items, { k: add ? 'in' : 'out', album: album.id });
          album.count = Math.max(0, album.count + (add ? 1 : -1) * list(o.items).length); album.queued = true;
          break;
        }
        case 'name_person': {
          const p = this.people.get(o.person ?? '');
          if (p && p.name === o.was && text(o.name)) { p.name = o.name; p.queued = true; }
          break;
        }
        case 'create_person':
          if (!text(o.person) || this.people.has(o.person)) break;
          this.people.set(o.person, { id: o.person, name: text(o.name) ? o.name : '', photos: list(o.items).length, in: [], queued: true });
          this.edit(o.items, { k: 'who', person: o.person });
          break;
        case 'add_to_person': case 'remove_from_person': {
          const p = this.person(o.person ?? '');
          if (!p) break;
          const add = o.op === 'add_to_person', n = list(o.items).length, from = add && text(o.from) ? this.person(o.from) : undefined;
          this.edit(o.items, add ? { k: 'who', person: p.id, from: from?.id } : { k: 'not', person: p.id });
          p.photos = Math.max(0, p.photos + (add ? n : -n)); p.queued = true;
          if (from) { from.photos = Math.max(0, from.photos - n); from.queued = true; }
          break;
        }
        case 'merge_people': {
          const p = this.person(o.person ?? '');
          if (!p) break;
          for (const x of list<any>(o.others)) {
            const other = text(x?.id) ? this.people.get(x.id) : undefined;
            if (!other || other === p || other.name !== x.was) continue;
            p.photos += other.photos; p.in = [...new Set([...p.in, ...other.in])]; p.name ||= other.name; p.queued = true;
            this.people.delete(other.id); this.became.set(other.id, p.id);
          }
          break;
        }
        case 'hide_person': {
          const p = this.people.get(o.person ?? '');
          if (p && p.name === o.was) { this.people.delete(p.id); this.became.set(p.id, undefined); }
          break;
        }
        case 'delete_album': if (album && open) album.asked = true; break;
        case 'delete_items': case 'free_up':
          if (open) for (const id of list<string>(o.items)) {
            const s = this.asked.get(id) ?? new Set();
            this.asked.set(id, s.add(o.op === 'free_up' ? 'free_up' : 'delete'));
          }
      }
    }
  }

  /** By ID, also by the temporary one of an album the iPhone has made meanwhile. */
  album(id: string): Album | undefined {
    const real = Object.hasOwn(this.results.album_ids, id) ? this.results.album_ids[id]! : id;
    return this.albums.get(real) ?? this.albums.get(id);
  }

  /** By ID, also by that of somebody merged into them */
  person(id: string): Person | undefined {
    for (let n = 0; n < 50 && this.became.has(id); n++) id = this.became.get(id) ?? '';
    return this.people.get(id);
  }

  /** The item with queued changes laid over it */
  now(i: Item): Item {
    const l = this.edits.get(i.id), moved = this.became.size > 0 && i.people?.some((p) => this.became.has(p));
    if (!l && !moved) return i;
    const x = { ...i };
    for (const e of l ?? []) {
      if (e.k === 'fav') x.fav = e.to || undefined;
      else if (e.k === 'cap') { if ((x.cap ?? '') === e.was) x.cap = e.to || undefined; }
      else if (e.k === 'who') {
        if (x.people?.includes(e.person)) continue;
        x.people = [...(x.people ?? []).filter((p) => p !== e.from), e.person];
        if (!e.from && x.unknown_faces) x.unknown_faces = x.unknown_faces - 1 || undefined;
      } else if (e.k === 'not') {
        if (!x.people?.includes(e.person)) continue;
        x.people = x.people.filter((p) => p !== e.person); x.unknown_faces = (x.unknown_faces ?? 0) + 1;
      } else {
        const without = (x.albums ?? []).filter((a) => a !== e.album);
        x.albums = e.k === 'in' ? [...without, e.album] : without;
      }
    }
    if (this.became.size && x.people) x.people = [...new Set(x.people.flatMap((p) => this.person(p)?.id ?? []))];
    return x;
  }
  /** Whether queued changes put this item to the person (true), took it from them (false), or neither */
  moved(id: string, person: string): boolean | undefined {
    let is: boolean | undefined;
    for (const e of this.edits.get(id) ?? []) {
      if (e.k === 'who') {
        if (this.person(e.person)?.id === person) is = true; else if (e.from && this.person(e.from)?.id === person) is = false;
      } else if (e.k === 'not' && this.person(e.person)?.id === person) is = false;
    }
    return is;
  }
  changed(id: string) { return this.edits.has(id) || this.asked.has(id); }
  proposed(id: string): string[] | undefined { const s = this.asked.get(id); return s && [...s]; }
  /** Items a queued change put into this album */
  joined(album: string): string[] {
    return [...this.edits].filter(([, l]) => l.some((e) => e.k === 'in' && e.album === album)).map(([id]) => id);
  }
  /** Items a queued change gave to this person, or to somebody merged into them */
  shown(person: string): string[] {
    return [...this.edits].filter(([, l]) => l.some((e) => e.k === 'who' && this.person(e.person)?.id === person)).map(([id]) => id);
  }
  shards(which: (s: Shard) => boolean): number[] {
    return this.index.shards.flatMap((s, n) => (which(s) ? [n] : [])).reverse();
  }
}
export const ASKING = new Set(['delete_items', 'free_up', 'delete_album']);
