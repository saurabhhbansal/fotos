// The one connection this server has: keys, the encrypted Drime token, download links, and the catalog in memory.
// One Durable Object: it may use 30 s of CPU per call, a plain Worker on the free plan 10 ms.
import { DurableObject } from 'cloudflare:workers';
import { Catalog } from './catalog.ts';
import { ACCESS, CREDENTIAL, hex, LINK, random, same, seal, sha256, unseal } from './crypto.ts';
import { alive, Drime, grant, revoke, said, type Tokens } from './drime.ts';
import { type Allowed, failure, handle, type Reply } from './mcp.ts';
import { escaped, Problem } from './text.ts';
import { type LinkWish, run } from './tools.ts';

export interface Env { CONNECTION: DurableObjectNamespace<Connection>; SETUP_SECRET?: string; ALLOWED_ORIGINS?: string;
  /** Set by the app when it uploads the server itself: which upload this is, and which version. Not secret. */
  SETUP_ID?: string; BUILD?: string }

const MINUTE = 60_000;
const LIFE = 15 * MINUTE, USES = 100, MOST = 500;
const DAY = 24 * 60 * MINUTE;
const CHANGED = 'The connection was changed meanwhile. Try again.';
const SIGNED_OUT = 'Drime has ended this server\'s access. Open the app and allow it again (AI Assistants → Your Own Cloudflare).';
const REFUSED = 'Drime does not hand out this file at the moment. Ask for a new link.';
const LATER = 'Drime could not be reached. Try again later.';
/** A renewal without an answer is not repeated sooner */
const REST = 20_000;
const DEAD = 'This link is no longer valid. Ask for a new one.';

/**
 * What opens the user's Drime; only readable with the access key's secret. Either a token the user made by hand, or this
 * server's own sign-in: `refresh` works once and is replaced on every renewal, `link` opens the access token that goes with it.
 */
interface Credential { token?: string; signin?: { client: string; refresh: string; link: string }; folder: { id: number; hash: string } }
/** `token` or `key`, which opens the access token of the moment: so a link outlives a renewal */
interface LinkRecord extends LinkWish { token?: string; key?: string; folder: { id: number; hash: string }; entry: number }
/** Sealed with `Credential.signin.link` */
interface Access { token: string; until: number }
/** `trying`: a renewal was sent and no usable answer came yet. `ended`: Drime ended the sign-in. */
interface Signin extends Record<string, SqlStorageValue> { access: string | null; renewed: number | null; trying: number | null; ended: number | null }
interface Row extends Record<string, SqlStorageValue> { id: string; access: string; manage: string; credential: string | null; last_used: number | null; changes: number; originals: number }

export interface AccessKey { id: string; secret: string }
export interface Call { method: string; body: string | null; json: boolean; headers: Record<string, string | null>; address: string; origin: string }
/** What the app brings from Drime's "Allow" page; only this server redeems it */
export interface Consent { code: string; code_verifier: string; redirect_uri: string; client_id: string }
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
    const now = Date.now(), cutoff = now - MINUTE;
    if (this.times.size >= 5000) {
      for (const [k, v] of this.times) {
        const kept = v.filter((t) => t > cutoff);
        if (kept.length) this.times.set(k, kept); else this.times.delete(k);
      }
      while (this.times.size >= 5000 && !this.times.has(who)) {
        const oldest = this.times.keys().next().value;
        if (oldest === undefined) break;
        this.times.delete(oldest);
      }
    }
    const prev = (this.times.get(who) ?? []).filter((t) => t > cutoff);
    prev.push(now);
    this.times.set(who, prev);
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
  /** One at a time: everything that replaces the credential. Setup is the exception; whoever comes back checks the key's ID. */
  private door: Promise<unknown> = Promise.resolve();
  private rest = 0;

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
      CREATE TABLE IF NOT EXISTS attempts (address TEXT NOT NULL, at INTEGER NOT NULL);
      CREATE TABLE IF NOT EXISTS signin (one INTEGER PRIMARY KEY CHECK (one = 1), access TEXT, renewed INTEGER, trying INTEGER, ended INTEGER);`);
  }

  private row() { return this.sql.exec<Row>('SELECT * FROM connection').toArray()[0]; }
  private signin() { return this.sql.exec<Signin>('SELECT access, renewed, trying, ended FROM signin').toArray()[0]; }

  private guarded<T>(work: () => Promise<T>): Promise<T> {
    const mine = this.door.then(work);
    this.door = mine.catch(() => {});
    return mine;
  }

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
    const hadSignin = !!this.signin()?.access;
    const id = random(12), access = random(32), manage = `hrm_${random(32)}`;
    const [a, m] = [await hash(access), await hash(manage)];
    this.end();
    this.sql.exec('INSERT OR REPLACE INTO connection (one, id, access, manage) VALUES (1, ?, ?, ?)', id, a, m);
    this.sql.exec('DELETE FROM signin');
    return json(200, { access_key: `hrk_${id}_${access}`, manage_key: manage, mcp_url: `${origin}/mcp`, ...(hadSignin ? { had_signin: true } : {}) });
  }

  /** `token`: made by hand. `consent`: this server's own sign-in, not redeemed yet. */
  async attach(key: AccessKey | null, manage: string | null, address: string, token: unknown, folder: unknown, consent?: unknown): Promise<Reply> {
    const row = await this.allowed(key, address, manage);
    if ('status' in row) return row as Reply;
    if (!Number.isSafeInteger(folder) || (folder as number) <= 0) return refuse(400, 'bad_folder', 'The folder is not valid.');
    if (consent !== undefined) {
      if (token !== undefined || !isConsent(consent)) return refuse(400, 'bad_consent', 'The permission from Drime could not be read.');
      return this.guarded(() => this.redeem(key!, consent, folder as number));
    }
    if (typeof token !== 'string' || !/^[\x21-\x7e]{8,4096}$/.test(token)) return refuse(400, 'bad_token', 'This is not a Drime token.');
    return this.guarded(async () => {
      const f = await this.folder(new Drime(token), folder as number, false);
      if ('status' in f) return f;
      const credential = await seal({ token, folder: f } satisfies Credential, key!.secret, CREDENTIAL);
      const old = await this.held(key!);
      if (this.row()?.id !== key!.id) return refuse(409, 'changed', CHANGED);
      this.end();
      this.sql.exec('UPDATE connection SET credential = ?', credential);
      this.sql.exec('DELETE FROM signin');
      // nothing new of the same Drime application here, so its authorization can end
      if (old?.signin) await revoke(old.signin.refresh, old.signin.client);
      return json(200, { connected: true });
    });
  }

  /** Is the app's folder there and readable? It also shows that this is the app's Drime account. */
  private async folder(drime: Drime, id: number, signin: boolean): Promise<{ id: number; hash: string } | Reply> {
    const other = signin ? 'Drime was allowed with another account than the one the app uses, or the app\'s folder is gone. Try again with the account of the app.'
      : 'This token cannot read the app\'s folder. Make it in the same Drime account, with "Files: Write".';
    try {
      const r = await drime.model(id);
      if (r.status === 401) return refuse(400, 'token_refused', signin ? 'Drime does not accept the new sign-in. Try again.' : 'Drime does not accept this token.');
      if (r.status === 403 || r.status === 404) return refuse(400, 'folder_not_found', other);
      if (r.status !== 200) return refuse(502, 'drime', said(r.status));
      if (!r.entry?.folder || r.entry.id !== id) return refuse(400, 'folder_not_found', signin ? other : 'The app\'s folder is not in this Drime account.');
      await drime.children(r.entry);
      return { id, hash: r.entry.hash };
    } catch (e) { return refuse(502, 'drime', e instanceof Problem ? e.message : 'Drime could not be reached.'); }
  }

  private async redeem(key: AccessKey, c: Consent, folder: number): Promise<Reply> {
    if (this.row()?.id !== key.id) return refuse(409, 'changed', CHANGED);
    const t = await grant({ grant_type: 'authorization_code', code: c.code, redirect_uri: c.redirect_uri, client_id: c.client_id, code_verifier: c.code_verifier });
    if (typeof t === 'string') return refuse(502, 'drime', t === 'busy' ? 'Drime is busy. Try again in a minute.' : 'Drime could not be reached. Try again.');
    if ('refused' in t) return refuse(400, 'code_refused', 'Drime did not accept the permission any more. It is good for one minute only. Try again.');
    let problem: Reply | undefined, f: { id: number; hash: string } | Reply | undefined;
    if (!t.scopes.includes('files.write')) problem = refuse(400, 'missing_scope', 'The server needs the permission to create and edit files. Try again and leave it switched on.');
    else {
      f = await this.folder(new Drime(t.access), folder, true);
      if ('status' in f) problem = f;
    }
    const credential: Credential = { signin: { client: c.client_id, refresh: t.refresh, link: random(32) }, folder: f as { id: number; hash: string } };
    const sealed = problem ? undefined : await this.sealed(credential, key, t);
    if (!problem && this.row()?.id !== key.id) problem = refuse(409, 'changed', CHANGED);
    if (problem) {
      // To end the new authorization would end an earlier one of the same user as well. While there is one, only the token goes.
      const earlier = !!this.row()?.credential && !!this.signin();
      await revoke(earlier ? t.access : t.refresh, c.client_id);
      return problem;
    }
    this.end();
    this.keep(sealed!);
    return json(200, { connected: true });
  }

  /** Both halves of a sign-in, ready to be stored at the same moment. */
  private async sealed(c: Credential, key: AccessKey, t: Tokens) {
    return { credential: await seal(c, key.secret, CREDENTIAL), access: await seal({ token: t.access, until: t.until } satisfies Access, c.signin!.link, ACCESS) };
  }
  private keep(s: { credential: string; access: string }) {
    this.sql.exec('UPDATE connection SET credential = ?', s.credential);
    this.sql.exec('INSERT OR REPLACE INTO signin (one, access, renewed) VALUES (1, ?, ?)', s.access, Date.now());
    this.rest = 0;
  }

  /** What is stored now. Not for a key that was replaced meanwhile. */
  private async held(key: AccessKey): Promise<Credential | undefined> {
    const row = this.row();
    return row?.id === key.id && row.credential ? unseal<Credential>(row.credential, key.secret, CREDENTIAL) : undefined;
  }

  // The server's own sign-in at Drime

  /**
   * An access token that is good for `need` more, renewed if necessary: one at a time, stored before it is used.
   * `least`: without an answer from Drime, the old one will do if it is good for this long. `bad`: Drime refused this one.
   *
   * Drime takes a refresh token that comes twice for stolen and ends everything. So the attempt is noted before it is sent. If
   * no usable answer came, the old access token tells whether Drime has carried it out (a renewal ends it). Only when that one
   * has run out as well, the refresh token is sent again: then it is the only way, and nothing that still works can be lost.
   */
  private access(key: AccessKey, need: number, least: number, bad?: string): Promise<Access> {
    return this.guarded(async () => {
      const c = await this.held(key), s = this.signin();
      if (s?.ended) throw new Problem(SIGNED_OUT);
      if (!c?.signin || !s?.access) throw new Problem(CHANGED);
      const now = await unseal<Access>(s.access, c.signin.link, ACCESS), left = now.until - Date.now(), good = now.token !== bad;
      if (good && left > need) return now;
      const old = () => { if (good && left > least) return now; throw new Problem(LATER); };
      if (Date.now() < this.rest) return old();
      this.rest = Date.now() + REST;
      if (s.trying && left > 0) {
        const works = good ? await alive(now.token) : false;
        if (works === undefined) return old();
        if (!works) return this.ended(key);
      }
      if (this.row()?.id !== key.id) throw new Problem(CHANGED);
      // the output waits for the storage: this is written down before Drime hears anything
      this.sql.exec('UPDATE signin SET trying = ?', Date.now());
      const t = await grant({ grant_type: 'refresh_token', refresh_token: c.signin.refresh, client_id: c.signin.client });
      if (t === 'unclear') return old();
      if (t === 'busy' || 'refused' in t) {
        if (t !== 'busy' && t.refused === 'invalid_grant') return this.ended(key);
        if (this.row()?.id === key.id) this.sql.exec('UPDATE signin SET trying = NULL');
        return old();
      }
      const sealed = await this.sealed({ ...c, signin: { ...c.signin, refresh: t.refresh } }, key, t);
      // set up anew in the meantime: what comes from the connection before is dropped
      if (this.row()?.id !== key.id) throw new Problem(CHANGED);
      this.keep(sealed);
      return { token: t.access, until: t.until };
    });
  }

  private ended(key: AccessKey): never {
    if (this.row()?.id !== key.id) throw new Problem(CHANGED);
    this.end();
    this.sql.exec('UPDATE connection SET credential = NULL');
    this.sql.exec('INSERT OR REPLACE INTO signin (one, ended) VALUES (1, ?)', Date.now());
    throw new Problem(SIGNED_OUT);
  }

  /** The app calls this now and then, so that a sign-in nobody uses does not run out after 90 days. */
  async renew(key: AccessKey | null, address: string): Promise<Reply> {
    const row = await this.allowed(key, address);
    if ('status' in row) return row as Reply;
    const s = this.signin();
    if (row.credential && s?.access && Date.now() - (s.renewed ?? 0) > 7 * DAY) {
      try { await this.access(key!, Infinity, 0); } catch (e) { if (!(e instanceof Problem)) throw e; }
    }
    return this.status(key, address);
  }

  async status(key: AccessKey | null, address: string): Promise<Reply> {
    const row = await this.allowed(key, address);
    if ('status' in row) return row as Reply;
    const s = this.signin();
    return json(200, { connected: row.credential !== null, sign_in: s?.access ? true : undefined, signed_out: s?.ended ? true : undefined,
      catalog_written: this.catalog?.written, last_used: row.last_used ? iso(row.last_used) : undefined });
  }

  async rotate(key: AccessKey | null, manage: string | null, address: string, origin: string): Promise<Reply> {
    const row = await this.allowed(key, address, manage);
    if ('status' in row) return row as Reply;
    const id = random(12), access = random(32), h = await hash(access);
    // after a renewal that is under way: its new refresh token has to come along
    return this.guarded(async () => {
      const c = await this.held(key!), credential = c ? await seal(c, access, CREDENTIAL) : null;
      if (this.row()?.id !== key!.id) return refuse(409, 'changed', CHANGED);
      this.end();
      this.sql.exec('UPDATE connection SET id = ?, access = ?, credential = ?', id, h, credential);
      return json(200, { access_key: `hrk_${id}_${access}`, mcp_url: `${origin}/mcp` });
    });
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
    return this.guarded(async () => {
      const c = await this.held(key!);
      if (this.row()?.id !== key!.id) return refuse(409, 'changed', CHANGED);
      this.end();
      await this.ctx.storage.deleteAll();
      this.tables();
      // Deleted in any case. The app says what is left to do if Drime did not hear of it.
      return json(200, { deleted: true, revoked: c?.signin && (await revoke(c.signin.refresh, c.signin.client)) });
    });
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
      if (!row.credential && this.signin()?.ended) throw new Problem(SIGNED_OUT);
      if (!row.credential) throw new Problem('The server is not connected to Drime. Connect it in the app (AI Assistants → Your Own Cloudflare).');
      const x = await (credential ??= unseal<Credential>(row.credential, key!.secret, CREDENTIAL));
      still();
      this.catalog ??= new Catalog(x.folder);
      return { ...x, catalog: this.catalog };
    };
    const still = () => { if (epoch !== this.epoch) throw new Problem(this.signin()?.ended ? SIGNED_OUT : 'The key or the connection was changed meanwhile. Try again.'); };
    // one budget of outgoing requests for the whole call
    let made: Promise<Drime> | undefined;
    const client = () => (made ??= (async () => {
      const { token } = await drime();
      const now = async (bad?: string) => { const t = (await this.access(key!, 5 * MINUTE, MINUTE / 2, bad)).token; still(); return t; };
      return token === undefined ? new Drime(await now(), now) : new Drime(token);
    })());
    const self = this;
    const reply = await handle(c.body, (n) => c.headers[n] ?? null, {
      get client() { return self.client; },
      set client(v) { self.client = v; },
      allowed: async () => {
        try {
          const d = await drime();
          const v = await d.catalog.view(await client());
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
          catalog: d.catalog, drime: await client(), client: who, still,
          links: async (wishes, entry) => {
            // no renewal is possible behind a link: the token has to be good for longer than the link
            if (d.signin) await this.access(key!, LIFE + MINUTE, LIFE + MINUTE);
            return this.link(wishes.map((w) => ({ ...w, token: d.token, key: d.signin?.link, folder: d.folder, entry })), row.id, c.origin, still);
          },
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

  /** The access token of the moment, for a link. After a renewal that is under way: that ends the one before. */
  private async opened(link: string, bad?: string): Promise<string> {
    await this.door;
    const s = this.signin(), token = s?.access ? (await unseal<Access>(s.access, link, ACCESS)).token : bad;
    if (token === undefined || token === bad) throw new Problem(REFUSED);
    return token;
  }

  /** Counts one use and says what to fetch. The Worker streams the file, so this object can sleep meanwhile. `bad`: Drime
   *  refused this token, which came from here a moment ago; the same use goes on with a newer one. */
  async open(id: string, secret: string, address: string, bad?: string): Promise<Opened> {
    if (this.badLinks.full(address)) return { status: 429, text: 'Too many requests.', retry: 60 };
    const dead = (): Opened => { this.badLinks.add(address); return { status: 404, text: DEAD }; };
    const h = await hash(secret), epoch = this.epoch;
    const one = bad === undefined ? 1 : 0;
    const l = this.sql.exec<{ record: string }>('UPDATE links SET uses = uses - ? WHERE hash = ? AND ends > ? AND uses >= ? RETURNING record', one, h, Date.now(), one).toArray()[0];
    if (!l || this.row()?.id !== id) return dead();
    try {
      const r = await unseal<LinkRecord>(l.record, secret, LINK);
      if (epoch !== this.epoch) return dead();
      if (bad !== undefined && r.key === undefined) throw new Problem(REFUSED);
      const token = r.key === undefined ? r.token! : await this.opened(r.key, bad);
      if (epoch !== this.epoch) return dead();
      if (bad !== undefined) return { token, hash: r.hash, name: r.name, mime: r.mime, bytes: r.bytes };
      this.catalog ??= new Catalog(r.folder);
      const drime = new Drime(token, r.key === undefined ? undefined : (old) => this.opened(r.key!, old));
      const there = await this.shared(this.catalog, r, drime);
      if (epoch !== this.epoch) return dead();
      if (!there) { this.sql.exec('DELETE FROM links WHERE hash = ?', h); return dead(); }
      return { token: drime.using, hash: r.hash, name: r.name, mime: r.mime, bytes: r.bytes };
    } catch (e) {
      return { status: 502, text: e instanceof Problem ? e.message : 'That did not work. Try again later.' };
    }
  }

  /** Is the item still in the newest index, with this file? Looked up at most once a minute. */
  private async shared(c: Catalog, r: LinkRecord, drime: Drime): Promise<boolean> {
    const v = await c.view(drime, MINUTE);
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

function isConsent(v: any): v is Consent {
  return !!v && typeof v === 'object' && typeof v.code === 'string' && /^[\x21-\x7e]{1,2048}$/.test(v.code)
    && typeof v.code_verifier === 'string' && /^[A-Za-z0-9._~-]{43,128}$/.test(v.code_verifier)
    && typeof v.redirect_uri === 'string' && /^http:\/\/127\.0\.0\.1:\d{1,5}\/oauth\/callback$/.test(v.redirect_uri)
    && typeof v.client_id === 'string' && /^[A-Za-z0-9_-]{1,100}$/.test(v.client_id);
}
