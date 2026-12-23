// Keys, the app's HTTP API, the protocol, download links, and Drime in trouble.
import assert from 'node:assert/strict';
import { after, afterEach, before, beforeEach, describe, test } from 'node:test';
import { Client, StreamableHTTPClientTransport } from '@modelcontextprotocol/client';
import { Response } from 'miniflare';
import { FOLDER, TOKEN } from './drime.ts';
import { HOME, SECRET, Server } from './server.ts';

const FIXTURE = new URL('./fixture/', import.meta.url);
const DEAD = 'This link is no longer valid. Ask for a new one.';
const from = (ip: string) => ({ 'cf-connecting-ip': ip });

describe('keys', () => {
  let s: Server;
  beforeEach(async () => { s = await Server.start(); });
  afterEach(() => s.stop());

  test('setup: secret, attempts, addresses', async () => {
    const try_ = async (secret: unknown, ip: string) => (await s.api('POST', 'setup', { secret }, { headers: from(ip) })).status;
    for (let n = 0; n < 5; n++) assert.equal(await try_('wrong wrong wrong wrong', '1.1.1.1'), 403);
    assert.equal(await try_(SECRET, '1.1.1.1'), 429);
    assert.equal(await try_(null, '1.1.1.2'), 403);
    // one IPv6 user has very many addresses
    for (let n = 0; n < 5; n++) assert.equal(await try_('x', `2001:db8:0:1::${n + 1}`), 403);
    assert.equal(await try_(SECRET, '2001:db8:0:1:9:9:9:9'), 429);
    assert.equal(await try_(SECRET, '2001:db8:0:2::1'), 200);
    await s.crash();
    assert.equal(await try_(SECRET, '1.1.1.1'), 429);
    await s.later(601_000);
    assert.equal(await try_(SECRET, '1.1.1.1'), 200);
  });

  test('setup again ends the connection before', async () => {
    const old = { key: s.key, manage: s.manage }, url = (await s.ok('get_photo_files', { ids: ['p1'] })).items[0].files[0].url;
    const k = await s.api('POST', 'setup', { secret: ` ${SECRET} ` });
    assert.match(k.body.access_key, /^hrk_[\w-]{16}_[\w-]{43}$/);
    assert.match(k.body.manage_key, /^hrm_[\w-]{43}$/);
    assert.equal(k.body.mcp_url, `${HOME}/mcp`);
    assert.equal((await s.api('GET', 'status', undefined, old)).status, 401);
    assert.equal((await s.fetch(url)).status, 404);
    s.key = k.body.access_key; s.manage = k.body.manage_key;
    assert.equal((await s.api('GET', 'status')).body.connected, false);
    assert.match((await s.call('library_stats')).text, /not connected/);
    assert.ok((await s.tools()).includes('search_photos'));
  });

  test('connect checks the token and the folder', async () => {
    const c = async (token: unknown, folder_id: unknown) => { const r = await s.api('POST', 'connect', { token, folder_id }); return [r.status, r.body.error?.code]; };
    assert.deepEqual(await c('another-token-000', FOLDER), [400, 'token_refused']);
    assert.deepEqual(await c(TOKEN, 5), [400, 'folder_not_found']);
    assert.deepEqual(await c(TOKEN, s.drime.entries.find((e) => e.type === 'file')!.id), [400, 'folder_not_found']);
    assert.deepEqual(await c('with\nnewline', FOLDER), [400, 'bad_token']);
    assert.deepEqual(await c(TOKEN, '100'), [400, 'bad_folder']);
    s.drime.trouble = () => new Response('', { status: 500 });
    assert.deepEqual(await c(TOKEN, FOLDER), [502, 'drime']);
    s.drime.trouble = undefined;
    assert.equal((await s.ok('library_stats')).items, 9);   // the working one was not lost
    assert.equal((await s.api('POST', 'connect', { token: TOKEN, folder_id: FOLDER }, { manage: '' })).status, 401);
    assert.equal((await s.api('POST', 'connect', { token: TOKEN, folder_id: FOLDER }, { manage: s.key })).status, 401);
  });

  test('status, rotate, disconnect', async () => {
    const url = (await s.ok('get_photo_files', { ids: ['p1'] })).items[0].files[0].url;
    const st = (await s.api('GET', 'status')).body;
    assert.deepEqual([st.connected, st.catalog_written], [true, '2026-12-22T10:00:00Z']);
    assert.ok(Math.abs(Date.parse(st.last_used) - Date.now()) < 5000);
    assert.equal((await s.api('POST', 'rotate', undefined, { manage: `hrm_${'x'.repeat(43)}` })).status, 401);
    const old = s.key, r = await s.api('POST', 'rotate');
    s.key = r.body.access_key;
    assert.equal(r.body.mcp_url, `${HOME}/mcp`);
    assert.equal((await s.api('GET', 'status', undefined, { key: old })).status, 401);
    assert.equal((await s.fetch(url)).status, 404);
    assert.equal((await s.ok('library_stats')).items, 9);
    assert.deepEqual((await s.api('DELETE', 'connection')).body, { deleted: true });
    assert.equal((await s.api('GET', 'status')).status, 401);
    assert.equal(await s.dump(), '[[],[],[],[]]');
    await s.connect();
    assert.equal((await s.ok('library_stats')).items, 9);
  });

  test('nothing readable is stored', async () => {
    const url: string = (await s.ok('get_photo_files', { ids: ['p1', 'p3'] })).items[0].files[0].url;
    const dump = await s.dump();
    const secrets = [TOKEN, 'folder-hash', s.key, s.key.slice(-43), s.manage, s.manage.slice(4), url.split('/f/')[1]!.split('/')[0]!.slice(17), 'IMG_1', 'file-p1', 'Rome', SECRET];
    for (const x of secrets) assert.ok(!dump.includes(x), x.slice(0, 6));
    assert.ok(dump.length > 500);
  });

  test('wrong keys are slowed down, right ones from elsewhere are not', async () => {
    const wrong = `${s.key.slice(0, -4)}AAAA`, status = async (key: string, ip: string) => (await s.api('GET', 'status', undefined, { key, headers: from(ip) })).status;
    for (let n = 0; n < 10; n++) assert.equal(await status(wrong, '9.9.9.9'), 401);
    assert.equal(await status(s.key, '9.9.9.9'), 429);
    assert.equal(await status(s.key, '9.9.9.8'), 200);
    await s.later(61_000);
    assert.equal(await status(s.key, '9.9.9.9'), 200);
    const r = await s.rpc('tools/list', {}, { authorization: `Bearer ${wrong}` });
    assert.deepEqual([r.status, r.headers.get('www-authenticate')], [401, 'Bearer']);
    for (const authorization of ['', 'Bearer', `Basic ${s.key}`, 'Bearer hrk_short_key']) assert.equal((await s.rpc('tools/list', {}, { authorization })).status, 401);
  });

  test('120 requests a minute', async () => {
    const all = await Promise.all(Array.from({ length: 125 }, () => s.rpc('server/discover').then(async (r) => { await r.text(); return r.status; })));
    assert.equal(all.filter((x) => x === 200).length, 120);
    const r = await s.rpc('server/discover');
    assert.deepEqual([r.status, r.headers.has('retry-after')], [429, true]);
  });
});

test('a setup secret that is missing or was left as it is', async () => {
  for (const secret of [null, 'replace-me']) {
    const s = await Server.start({ secret, connect: false });
    const r = await s.api('POST', 'setup', { secret: secret ?? '' });
    assert.deepEqual([r.status, r.body.error.code], [503, 'no_setup_secret']);
    await s.stop();
  }
});

describe('protocol', () => {
  let s: Server;
  before(async () => { s = await Server.start(); });
  after(() => s.stop());
  const post = (body: string, headers: Record<string, string> = {}, path = '/mcp') =>
    s.fetch(path, { method: 'POST', body, headers: { 'content-type': 'application/json', authorization: `Bearer ${s.key}`, ...headers } });

  test('routes and headers', async () => {
    assert.deepEqual((await s.api('GET', 'info')).body, { service: 'homeroll-agents', api: 1, drime_sign_in: true });
    assert.match(await (await s.fetch('/')).text(), /It works/);
    for (const p of ['/.well-known/oauth-protected-resource', '/favicon.ico', '/api/nothing', '/api/info/', '/f', '/mcp/a/b']) assert.equal((await s.fetch(p)).status, 404, p);
    assert.equal((await s.fetch('http://agents.example.workers.dev/api/info')).status, 403);
    for (const p of ['/', '/api/info', '/nothing', '/f/x/y', '/mcp']) {
      const h = (await s.fetch(p)).headers;
      assert.deepEqual([h.get('cache-control'), h.get('referrer-policy'), h.get('x-content-type-options'), h.get('access-control-allow-origin')], ['no-store', 'no-referrer', 'nosniff', null], p);
    }
    for (const method of ['GET', 'DELETE', 'OPTIONS']) {
      const r = await s.fetch('/mcp', { method, headers: { authorization: `Bearer ${s.key}` } });
      assert.deepEqual([r.status, r.headers.get('allow')], [405, 'POST']);
    }
  });

  test('malformed requests', async () => {
    const code = async (r: any) => { const x = await r; return [x.status, ((await x.json()) as any).error.code]; };
    assert.deepEqual(await code(post('{', {})), [400, -32700]);
    assert.deepEqual(await code(post('[]')), [400, -32600]);
    assert.deepEqual(await code(post('{"jsonrpc":"2.0","id":null,"method":"ping"}')), [400, -32600]);
    assert.deepEqual(await code(post('{}', { 'content-type': 'text/plain' })), [415, -32600]);
    assert.deepEqual(await code(post(`"${'x'.repeat(1_000_001)}"`)), [413, -32600]);
    assert.deepEqual(await code(s.rpc('tools/list', {}, { 'mcp-method': 'tools/call' })), [400, -32020]);
    assert.deepEqual(await code(s.rpc('tools/call', { name: 'library_stats' }, { 'mcp-name': 'search_photos' })), [400, -32020]);
    assert.deepEqual(await code(s.rpc('resources/list')), [404, -32601]);
    assert.deepEqual(await code(s.rpc('tools/call', { name: 'delete_everything' })), [200, -32602]);
    const v = await post(JSON.stringify({ jsonrpc: '2.0', id: 1, method: 'tools/list', params: { _meta: { 'io.modelcontextprotocol/protocolVersion': '2099-01-01', 'io.modelcontextprotocol/clientCapabilities': {} } } }), { 'mcp-protocol-version': '2099-01-01', 'mcp-method': 'tools/list' });
    assert.deepEqual([v.status, ((await v.json()) as any).error.data], [400, { supported: ['2026-07-28'], requested: '2099-01-01' }]);
    assert.equal((await post('{"jsonrpc":"2.0","method":"notifications/initialized"}')).status, 202);
    assert.equal((await s.rpc('tools/list', {}, { origin: 'https://evil.example' })).status, 403);
    assert.equal((await s.rpc('tools/call', { name: 'library_stats' }, { 'mcp-name': `=?base64?${btoa('library_stats')}?=` })).status, 200);
  });

  test('the key in the path', async () => {
    assert.equal((await s.rpc('tools/list', {}, { authorization: '' }, `/mcp/${s.key}`)).status, 200);
    assert.equal((await s.rpc('tools/list', {}, { authorization: '' }, `/mcp/${s.key.slice(0, -1)}x`)).status, 401);
  });

  test('the official client, current and older protocol', async () => {
    const url = new URL('/mcp', await s.mf.ready);
    for (const mode of ['modern', 'legacy'] as const) {
      const c = new Client({ name: 'real-client', version: '1' }, mode === 'modern' ? { versionNegotiation: { mode: { pin: '2026-07-28' } } } as any : undefined);
      await c.connect(new StreamableHTTPClientTransport(url, { requestInit: { headers: { authorization: `Bearer ${s.key}` } } }));
      assert.equal(c.getServerVersion()?.name, 'fotos');
      assert.equal((await c.listTools()).tools.length, 26);
      const r: any = await c.callTool({ name: 'search_photos', arguments: { type: 'video' } });
      assert.equal(JSON.parse(r.content[0].text).items[0].id, 'v1~2024');
      await c.close();
    }
  });
});

describe('download links', () => {
  let s: Server;
  beforeEach(async () => {
    s = await Server.start();
    for (const e of ['p1', 'p2', 'p2live', 'p3', 'p3edit', 'p5']) s.drime.put(`IMG_${e}`, new Uint8Array(500).map((_, i) => i % 251), 1, `file-${e}`);
  });
  afterEach(() => s.stop());
  const link = async (id: string, more = {}): Promise<string> => (await s.ok('get_photo_files', { ids: [id], ...more })).items[0].files[0].url;
  const get = async (url: string, headers: Record<string, string> = {}, method = 'GET') => {
    const r = await s.fetch(url, { headers, method });
    return { status: r.status, h: r.headers, body: new Uint8Array(await r.arrayBuffer()) };
  };

  test('the whole file, HEAD, ranges', async () => {
    const url = await link('p1');
    s.drime.seen = [];
    const r = await get(url);
    assert.deepEqual([r.status, r.body.length, r.body[250], r.body[251]], [200, 500, 250, 0]);
    assert.deepEqual(['content-type', 'content-length', 'accept-ranges', 'content-disposition', 'cache-control', 'x-content-type-options', 'referrer-policy', 'access-control-allow-origin'].map((n) => r.h.get(n)),
      ['image/heic', '500', 'bytes', 'attachment; filename="IMG_1.HEIC"; filename*=UTF-8\'\'IMG_1.HEIC', 'no-store', 'nosniff', 'no-referrer', null]);
    // the token goes to Drime and never to its storage
    assert.deepEqual(s.drime.seen.map((x) => [x.host, x.auth]), [['app.drime.cloud', true], ['bucket.r2.cloudflarestorage.com', false]]);
    s.drime.seen = [];
    const h = await get(url, {}, 'HEAD');
    assert.deepEqual([h.status, h.h.get('content-length'), h.body.length, s.drime.seen.length], [200, '500', 0, 0]);
    const p = await get(url, { range: 'bytes=10-19' });
    assert.deepEqual([p.status, p.h.get('content-range'), p.h.get('content-length'), p.body[0]], [206, 'bytes 10-19/500', '10', 10]);
    assert.deepEqual([(await get(url, { range: 'bytes=-5' })).h.get('content-range'), (await get(url, { range: 'bytes=490-9999' })).h.get('content-range')], ['bytes 495-499/500', 'bytes 490-499/500']);
    const no = await get(url, { range: 'bytes=500-' });
    assert.deepEqual([no.status, no.h.get('content-range')], [416, 'bytes */500']);
    for (const headers of [{ range: 'bytes=0-1,5-6' }, { range: 'pages=1-2' }, { range: 'bytes=0-1', 'if-range': '"x"' }] as Record<string, string>[]) assert.equal((await get(url, headers)).status, 200);
    assert.equal((await get(url, {}, 'POST')).status, 405);
    // the size is not known beforehand
    const five = await link('p5');
    assert.equal((await get(five, { range: 'bytes=10-19' })).h.get('content-range'), 'bytes 10-19/500');
    assert.equal((await get(five)).h.get('content-length'), '500');
    // Drime hands the file out itself
    s.drime.redirect = false;
    assert.equal((await get(url)).body.length, 500);
    assert.match((await get(await link('p3'))).h.get('content-disposition')!, /filename="_berraschung _\.jpg"; filename\*=UTF-8''%C3%9Cberraschung%20%F0%9F%8E%82\.jpg$/);
  });

  test('a link ends: time, number of uses, end of all, wrong ones', async () => {
    const dead = async (url: string, ip = '5.5.5.5') => { const r = await get(url, from(ip)); assert.deepEqual([r.status, new TextDecoder().decode(r.body)], [404, DEAD]); };
    const a = await link('p1');
    for (let n = 0; n < 100; n += 20) assert.ok((await Promise.all(Array.from({ length: 20 }, () => get(a, {}, 'HEAD')))).every((r) => r.status === 200));
    await dead(a);
    const b = await link('p1');
    await s.later(14 * 60_000);
    assert.equal((await get(b)).status, 200);
    await s.later(61_000);
    await dead(b);
    await s.fetch('/__test/alarm');
    assert.equal(JSON.parse(await s.dump())[1].length, 0);
    const c = await link('p1');
    assert.deepEqual((await s.api('DELETE', 'links')).body, { ended: 1 });
    await dead(c);
    await dead(`${HOME}/f/${'a'.repeat(16)}.${'b'.repeat(43)}/x.jpg`);
    await dead(`${HOME}/f/short/x.jpg`);
    const d = await link('p1');
    for (let n = 0; n < 30; n++) await get(`${HOME}/f/${'a'.repeat(16)}.${'b'.repeat(43)}/x`, from('6.6.6.6'));
    assert.equal((await get(d, from('6.6.6.6'))).status, 429);
    assert.equal((await get(d, from('6.6.6.7'))).status, 200);
  });

  test('at most 500 links, the oldest go first', async () => {
    const first = await link('p1');
    for (let n = 0; n < 50; n++) await Promise.all(Array.from({ length: 2 }, () => s.ok('get_photo_files', { ids: ['p1', 'p2', 'p3', 'p5'] })));
    assert.equal(JSON.parse(await s.dump())[1].length, 500);
    assert.equal((await get(first)).status, 404);
  });

  test('an item hidden or a switch turned off since: the link is dead', async () => {
    const [p1, p3] = [await link('p1'), await link('p3')];
    // the app leaves the hidden item out of the next index
    s.drime.load(FIXTURE, (name, v) => { if (name.includes('-items-')) v.items = v.items.filter((i: any) => i.id !== 'p1'); if (name.includes('-files-')) delete v.files.p1; }, '2');
    await s.later(61_000);
    assert.equal((await get(p1)).status, 404);
    assert.equal((await get(p3)).status, 200);
    assert.deepEqual((await s.call('get_photos', { ids: ['p1'] })).error, true);
    s.drime.load(FIXTURE, (name, v) => { if (name.startsWith('agent-index')) v.shares_originals = false; }, '3');
    await s.later(61_000);
    assert.equal((await get(p3)).status, 404);
  });

  test('Drime in trouble while downloading', async () => {
    const url = await link('p1');
    const status = async (answer: () => any) => { s.drime.trouble = (_, u) => (u.pathname.includes('/download/') ? answer() : undefined); const r = await get(url); return [r.status, r.h.get('retry-after')]; };
    assert.deepEqual(await status(() => new Response('', { status: 401 })), [502, null]);
    assert.deepEqual(await status(() => new Response('', { status: 404 })), [404, null]);
    assert.deepEqual(await status(() => new Response('', { status: 429 })), [503, '60']);
    s.drime.seen = [];
    for (const location of ['http://bucket.r2.cloudflarestorage.com/file-p1', 'ftp://x/y', 'https://user:pw@x.example/', '']) {
      assert.deepEqual(await status(() => new Response(null, { status: 302, headers: { location } })), [502, null], location);
    }
    assert.ok(s.drime.seen.every((x) => x.host === 'app.drime.cloud'));
    s.drime.trouble = (_, u) => (u.host.includes('r2') ? new Response(null, { status: 302, headers: { location: 'https://elsewhere.example/' } }) : undefined);
    assert.equal((await get(url)).status, 502);
  });
});

describe('Drime in trouble', () => {
  let s: Server;
  beforeEach(async () => { s = await Server.start(); });
  afterEach(() => s.stop());

  test('401, 403, 429, 500, no answer', async () => {
    const say = async (status: number, headers = {}) => { s.drime.trouble = () => new Response('secret detail', { status, headers }); return (await s.call('library_stats')).text; };
    assert.match(await say(401), /does not accept the token/);
    assert.match(await say(403), /not allowed/);
    assert.match(await say(429, { 'retry-after': '60' }), /busy/);
    assert.match(await say(500, { 'retry-after': '0' }), /HTTP 500/);
    s.drime.trouble = () => { throw new Error('no network'); };
    const r = await s.call('library_stats');
    assert.ok(r.error && !r.text.includes('network') && !r.text.includes(TOKEN));
    // once more is enough when it was only for a moment
    let n = 0;
    s.drime.trouble = () => (n++ === 0 ? new Response('', { status: 429, headers: { 'retry-after': '1' } }) : undefined);
    assert.equal((await s.ok('library_stats')).items, 9);
    // the list of tools does not depend on Drime
    s.drime.trouble = () => new Response('', { status: 500, headers: { 'retry-after': '0' } });
    await s.fresh();
    assert.equal((await s.tools()).length, 26);
  });

  test('no catalog yet, damaged, newer, too large', async () => {
    const index = s.drime.entries.find((e) => e.name.startsWith('agent-index'))!, good = index.data!;
    const say = async (data: Uint8Array) => { index.data = data; index.id++; await s.fresh(); return (await s.call('library_stats')).text; };
    const { deflateRawSync } = await import('node:zlib');
    assert.match(await say(good.slice(0, 100)), /could not be read/);
    assert.match(await say(new TextEncoder().encode('{}')), /could not be read/);
    assert.match(await say(deflateRawSync('{"format":"homeroll-agent-index","version":2}')), /newer catalog/);
    assert.match(await say(new Uint8Array(4_000_001)), /could not be read/);
    assert.match(await say(deflateRawSync(new Uint8Array(33_000_000).fill(32))), /could not be read/);   // 32 KB that unpack to 33 MB
    assert.match(await say(deflateRawSync('{"format":"homeroll-agent-index","version":1}')), /^\{/);        // empty, but valid
    index.data = good; index.id++;
    await s.fresh();
    assert.equal((await s.ok('library_stats')).items, 9);
    s.drime.entries = s.drime.entries.filter((e) => e !== index);
    await s.fresh();
    assert.match((await s.call('search_photos')).text, /no catalog in Drime yet/);
  });

  test('a new index while reading: files of the old one are gone', async () => {
    await s.ok('library_stats');
    // the app replaced everything between the listing and the reading
    const old = s.drime.entries.filter((e) => e.hash.startsWith('hash-of'));
    s.drime.entries = s.drime.entries.filter((e) => !old.includes(e) && !e.name.startsWith('agent-index'));
    s.drime.load(FIXTURE, undefined, '2');
    assert.equal((await s.ok('search_photos')).items.length, 9);
  });

  test('a long folder comes in pages', async () => {
    s.drime.perPage = 3;
    await s.fresh();
    assert.equal((await s.ok('search_photos')).items.length, 9);
  });
});
