// The one connection this server has: keys, the encrypted Drime token, download links, and the catalog in memory.
// One Durable Object: it may use 30 s of CPU per call, a plain Worker on the free plan 10 ms.
import { DurableObject } from 'cloudflare:workers';
import { Catalog } from './catalog.ts';
import { CREDENTIAL, hex, LINK, random, same, seal, sha256, unseal } from './crypto.ts';
import { Drime, said } from './drime.ts';
import { type Allowed, failure, handle, type Reply } from './mcp.ts';
import { escaped, Problem } from './text.ts';
import { type LinkWish, run } from './tools.ts';

export interface Env { CONNECTION: DurableObjectNamespace<Connection>; SETUP_SECRET?: string; ALLOWED_ORIGINS?: string;
  /** Set by the app when it uploads the server itself: which upload this is, and which version. Not secret. */
  SETUP_ID?: string; BUILD?: string }

const MINUTE = 60_000;
const LIFE = 15 * MINUTE, USES = 100, MOST = 500;
const DEAD = 'This link is no longer valid. Ask for a new one.';

/** What the Drime token opens; only with the access key's secret */
interface Credential { token: string; folder: { id: number; hash: string } }
interface LinkRecord extends LinkWish, Credential { entry: number }
interface Row extends Record<string, SqlStorageValue> { id: string; access: string; manage: string; credential: string | null; last_used: number | null; changes: number; originals: number }

export interface AccessKey { id: string; secret: string }
export interface Call { method: string; body: string | null; json: boolean; headers: Record<string, string | null>; address: string; origin: string }
export type Opened = { status: number; text: string; retry?: number } | { token: string; hash: string; name: string; mime: string; bytes?: number };

/** At most `most` in a minute, per name. In memory: exact as long as somebody is trying. */
class Limit {
  private readonly times = new Map<string, number[]>();
  private readonly most: number;
  constructor(most: number) { this.most = most; }
  full(who: string) {
    const l = (this.times.get(who) ?? []).filter((t) => t > Date.now() - MINUTE);
    if (l.length) this.times.set(who, l); else this.times.delete(who);
    return l.length >= this.most;
  }
  add(who: string) {
    if (this.times.size > 5000) this.times.clear();
    this.times.set(who, [...(this.times.get(who) ?? []), Date.now()]);
  }
}

const json = (status: number, body: unknown): Reply => ({ status, body: JSON.stringify(body), headers: { 'content-type': 'application/json' } });
const refuse = (status: number, code: string, message: string): Reply => json(status, { error: { code, message } });
const busy = (seconds: number): Reply => ({ ...refuse(429, 'too_many_requests', 'Too many requests. Try again later.'), headers: { 'content-type': 'application/json', 'retry-after': String(seconds) } });

export class Connection extends DurableObject<Env> {
  private readonly sql: SqlStorage;
  private catalog?: Catalog;
  private readonly wrong = new Limit(10);
  private readonly requests = new Limit(120);
  private readonly badLinks = new Limit(30);
  /** Goes up whenever a key, a token or the links end. What began before must not leave anything behind. */
  private epoch = 0;
  private client?: string;
  private turn: Promise<unknown> = Promise.resolve();
  private awake?: ReturnType<typeof setTimeout>;

  constructor(ctx: DurableObjectState, env: Env) {
    super(ctx, env);
    this.sql = ctx.storage.sql;
    this.tables();
  }

  private tables() {
    this.sql.exec(`
      CREATE TABLE IF NOT EXISTS connection (one INTEGER PRIMARY KEY CHECK (one = 1), id TEXT NOT NULL, access TEXT NOT NULL, manage TEXT NOT NULL,
        credential TEXT, last_used INTEGER, changes INTEGER NOT NULL DEFAULT 0, originals INTEGER NOT NULL DEFAULT 0);
      CREATE TABLE IF NOT EXISTS links (hash TEXT PRIMARY KEY, ends INTEGER NOT NULL, uses INTEGER NOT NULL, record TEXT NOT NULL);
      CREATE TABLE IF NOT EXISTS attempts (address TEXT NOT NULL, at INTEGER NOT NULL);`);
  }

  private row() { return this.sql.exec<Row>('SELECT * FROM connection').toArray()[0]; }

  /** Drops what is in memory and all links. */
  private end(): number {
    this.epoch++;
    this.catalog = undefined; this.client = undefined;
    const { n } = this.sql.exec<{ n: number }>('SELECT count(*) AS n FROM links WHERE ends > ? AND uses > 0', Date.now()).one();
    this.sql.exec('DELETE FROM links');
    return n;
  }

  // Keys

  private async allowed(key: AccessKey | null, address: string, manage?: string | null): Promise<Row | Reply> {
    if (this.wrong.full(address)) return busy(60);
    const row = this.row();
    const right = !!key && !!row && (await same(await hash(key.secret), row.access)) && key.id === row.id
      && (manage === undefined || (manage !== null && (await same(await hash(manage), row.manage))));
    if (!right) {
      this.wrong.add(address);
      return { ...refuse(401, 'wrong_key', 'The access key is not valid.'), headers: { 'content-type': 'application/json', 'www-authenticate': 'Bearer' } };
    }
    return row;
  }

  // HTTP API for the app (section 8)

  async setup(secret: unknown, address: string, origin: string): Promise<Reply> {
    const now = Date.now(), chosen = this.env.SETUP_SECRET ?? '';
    this.sql.exec('DELETE FROM attempts WHERE at < ?', now - 10 * MINUTE);
    if (this.sql.exec<{ n: number }>('SELECT count(*) AS n FROM attempts WHERE address = ?', address).one().n >= 5) return busy(600);
    if (chosen.trim().length < 16) {
      return refuse(503, 'no_setup_secret', 'This server has no safe setup secret. Set SETUP_SECRET to at least 16 characters in Cloudflare (Settings → Variables and Secrets).');
    }
    // counted before the comparison: many at once must not get more tries
    this.sql.exec('INSERT INTO attempts (address, at) VALUES (?, ?)', address, now);
    if (typeof secret !== 'string' || !(await same(secret.trim(), chosen.trim()))) return refuse(403, 'wrong_secret', 'The setup secret is not right.');
    this.sql.exec('DELETE FROM attempts WHERE address = ?', address);
    const id = random(12), access = random(32), manage = `hrm_${random(32)}`;
    const [a, m] = [await hash(access), await hash(manage)];
    this.end();
    this.sql.exec('INSERT OR REPLACE INTO connection (one, id, access, manage) VALUES (1, ?, ?, ?)', id, a, m);
    return json(200, { access_key: `hrk_${id}_${access}`, manage_key: manage, mcp_url: `${origin}/mcp` });
  }

  async attach(key: AccessKey | null, manage: string | null, address: string, token: unknown, folder: unknown): Promise<Reply> {
    const row = await this.allowed(key, address, manage);
    if ('status' in row) return row as Reply;
    if (typeof token !== 'string' || !/^[\x21-\x7e]{8,4096}$/.test(token)) return refuse(400, 'bad_token', 'This is not a Drime token.');
    if (!Number.isSafeInteger(folder) || (folder as number) <= 0) return refuse(400, 'bad_folder', 'The folder is not valid.');
    const epoch = this.epoch;
    let hashOf: string;
    try {
      const drime = new Drime(token), r = await drime.model(folder as number);
      if (r.status === 401) return refuse(400, 'token_refused', 'Drime does not accept this token.');
      if (r.status === 403 || r.status === 404) {
        return refuse(400, 'folder_not_found', 'This token cannot read the app\'s folder. Make it in the same Drime account, with "Files: Write".');
      }
      if (r.status !== 200) return refuse(502, 'drime', said(r.status));
      if (!r.entry?.folder || r.entry.id !== folder) return refuse(400, 'folder_not_found', 'The app\'s folder is not in this Drime account.');
      hashOf = r.entry.hash;
      await drime.children(r.entry);
    } catch (e) { return refuse(502, 'drime', e instanceof Problem ? e.message : 'Drime could not be reached.'); }
    const credential = await seal({ token, folder: { id: folder as number, hash: hashOf } } satisfies Credential, key!.secret, CREDENTIAL);
    if (epoch !== this.epoch) return refuse(409, 'changed', 'The connection was changed meanwhile. Try again.');
    this.end();
    this.sql.exec('UPDATE connection SET credential = ?', credential);
    return json(200, { connected: true });
  }

  async status(key: AccessKey | null, address: string): Promise<Reply> {
    const row = await this.allowed(key, address);
    if ('status' in row) return row as Reply;
    return json(200, { connected: row.credential !== null, catalog_written: this.catalog?.written, last_used: row.last_used ? iso(row.last_used) : undefined });
  }

  async rotate(key: AccessKey | null, manage: string | null, address: string, origin: string): Promise<Reply> {
    const row = await this.allowed(key, address, manage);
    if ('status' in row) return row as Reply;
    const epoch = this.epoch, id = random(12), access = random(32), h = await hash(access);
    const credential = row.credential && (await seal(await unseal(row.credential, key!.secret, CREDENTIAL), access, CREDENTIAL));
    if (epoch !== this.epoch) return refuse(409, 'changed', 'The connection was changed meanwhile. Try again.');
    this.end();
    this.sql.exec('UPDATE connection SET id = ?, access = ?, credential = ?', id, h, credential);
    return json(200, { access_key: `hrk_${id}_${access}`, mcp_url: `${origin}/mcp` });
  }

  async endLinks(key: AccessKey | null, manage: string | null, address: string): Promise<Reply> {
    const row = await this.allowed(key, address, manage);
    if ('status' in row) return row as Reply;
    // the app calls this after something was hidden: what is in memory is old, too
    return json(200, { ended: this.end() });
  }

  async disconnect(key: AccessKey | null, manage: string | null, address: string): Promise<Reply> {
    const row = await this.allowed(key, address, manage);
    if ('status' in row) return row as Reply;
    this.end();
    await this.ctx.storage.deleteAll();
    this.tables();
    return json(200, { deleted: true });
  }

  // MCP

  async mcp(key: AccessKey | null, c: Call): Promise<Reply> {
    const row = await this.allowed(key, c.address);
    if ('status' in row) return row as Reply;
    if (this.requests.full('')) return busy(30);
    this.requests.add('');
    if (c.method !== 'POST') return { status: 405, headers: { allow: 'POST' } };
    if (!c.json) return failure(415, null, -32600, 'Send application/json');
    if (c.body === null) return failure(413, null, -32600, 'The request is too large');
    if (Date.now() - (row.last_used ?? 0) > MINUTE) this.sql.exec('UPDATE connection SET last_used = ?', Date.now());
    this.stayAwake();

    const epoch = this.epoch;
    let credential: Promise<Credential> | undefined;
    const drime = async () => {
      if (!row.credential) throw new Problem('The server is not connected to Drime. Connect it in the app (AI Assistants → Your Own Cloudflare).');
      const x = await (credential ??= unseal<Credential>(row.credential, key!.secret, CREDENTIAL));
      still();
      this.catalog ??= new Catalog(x.folder);
      return { ...x, catalog: this.catalog };
    };
    const still = () => { if (epoch !== this.epoch) throw new Problem('The key or the connection was changed meanwhile. Try again.'); };
    // one budget of outgoing requests for the whole call
    let client: Drime | undefined;
    const self = this;
    const reply = await handle(c.body, (n) => c.headers[n] ?? null, {
      get client() { return self.client; },
      set client(v) { self.client = v; },
      allowed: async () => {
        try {
          const d = await drime();
          const v = await d.catalog.view((client ??= new Drime(d.token)));
          return this.remember(row, { changes: !!v.index.allow_changes, originals: !!v.index.shares_originals });
        } catch (e) {
          if (!(e instanceof Problem)) throw e;
          // Drime does not answer: the list of tools stays what it was; a call says what is wrong
          return { changes: !!row.changes, originals: !!row.originals };
        }
      },
      run: async (tool, args, who) => {
        const d = await drime();
        const answer = await run(tool, args, {
          catalog: d.catalog, drime: (client ??= new Drime(d.token)), client: who, still,
          links: (wishes, entry) => this.link(wishes.map((w) => ({ ...w, token: d.token, folder: d.folder, entry })), row.id, c.origin, still),
          alone: (work) => {
            const next = this.turn.then(work, work);
            this.turn = next.catch(() => {});
            return next;
          },
        });
        // hidden photos must not leave after the app has said so
        still();
        return answer;
      },
    });
    this.stayAwake();
    return reply;
  }

  private remember(row: Row, may: Allowed): Allowed {
    if (!!row.changes !== may.changes || !!row.originals !== may.originals) {
      row.changes = +may.changes; row.originals = +may.originals;
      this.sql.exec('UPDATE connection SET changes = ?, originals = ? WHERE id = ?', row.changes, row.originals, row.id);
    }
    return may;
  }

  /** Agents ask several times in a row: the catalog stays in memory for two minutes instead of ten seconds. */
  private stayAwake() {
    if (this.awake !== undefined) clearTimeout(this.awake);
    this.awake = setTimeout(() => { this.awake = undefined; }, 2 * MINUTE);
  }

  // Links (section 4)

  private async link(records: LinkRecord[], id: string, origin: string, still: () => void): Promise<string[]> {
    const ends = Date.now() + LIFE;
    const made = await Promise.all(records.map(async (r) => {
      const secret = random(32);
      return { secret, name: r.name, hash: await hash(secret), record: await seal(r, secret, LINK) };
    }));
    still();
    for (const m of made) this.sql.exec('INSERT INTO links (hash, ends, uses, record) VALUES (?, ?, ?, ?)', m.hash, ends, USES, m.record);
    this.sql.exec('DELETE FROM links WHERE rowid NOT IN (SELECT rowid FROM links ORDER BY rowid DESC LIMIT ?)', MOST);
    if ((await this.ctx.storage.getAlarm()) === null) await this.ctx.storage.setAlarm(ends + 1000);
    return made.map((m) => `${origin}/f/${id}.${m.secret}/${escaped(m.name)}`);
  }

  override async alarm() {
    this.sql.exec('DELETE FROM links WHERE ends <= ?', Date.now());
    const { next } = this.sql.exec<{ next: number | null }>('SELECT min(ends) AS next FROM links').one();
    if (next !== null) await this.ctx.storage.setAlarm(next + 1000);
  }

  /** Counts one use and says what to fetch. The Worker streams the file, so this object can sleep meanwhile. */
  async open(id: string, secret: string, address: string): Promise<Opened> {
    if (this.badLinks.full(address)) return { status: 429, text: 'Too many requests.', retry: 60 };
    const dead = (): Opened => { this.badLinks.add(address); return { status: 404, text: DEAD }; };
    const h = await hash(secret), epoch = this.epoch;
    const l = this.sql.exec<{ record: string }>('UPDATE links SET uses = uses - 1 WHERE hash = ? AND ends > ? AND uses > 0 RETURNING record', h, Date.now()).toArray()[0];
    if (!l || this.row()?.id !== id) return dead();
    try {
      const r = await unseal<LinkRecord>(l.record, secret, LINK);
      if (epoch !== this.epoch) return dead();
      this.catalog ??= new Catalog(r.folder);
      const there = await this.shared(this.catalog, r);
      if (epoch !== this.epoch) return dead();
      if (!there) { this.sql.exec('DELETE FROM links WHERE hash = ?', h); return dead(); }
      return { token: r.token, hash: r.hash, name: r.name, mime: r.mime, bytes: r.bytes };
    } catch (e) {
      return { status: 502, text: e instanceof Problem ? e.message : 'That did not work. Try again later.' };
    }
  }

  /** Is the item still in the newest index, with this file? Looked up at most once a minute. */
  private async shared(c: Catalog, r: LinkRecord): Promise<boolean> {
    const drime = new Drime(r.token), v = await c.view(drime, MINUTE);
    if (!v.index.shares_originals) return false;
    if (c.entry === r.entry) return true;
    const f = (await c.find(drime, v, [r.item])).get(r.item);
    if (!f) return false;
    const files = (await c.files(drime, v.index.shards[f.shard]!))(r.item);
    return [files?.original, files?.current, files?.live].some((x) => x?.hash === r.hash);
  }
}

const hash = async (s: string) => hex(await sha256(s));
const iso = (t: number) => new Date(t).toISOString().replace(/\.\d+Z/, 'Z');
