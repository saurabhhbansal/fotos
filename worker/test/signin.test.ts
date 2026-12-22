// The server's own sign-in at Drime: redeeming, renewing (one at a time, nothing lost), links across a renewal, ending.
import assert from 'node:assert/strict';
import { afterEach, beforeEach, describe, test } from 'node:test';
import { Response } from 'miniflare';
import { FOLDER, TOKEN } from './drime.ts';
import { Server } from './server.ts';

const MIN = 60_000, HOUR = 60 * MIN;
let s: Server;
beforeEach(async () => {
  s = await Server.start({ allow: true });
  s.drime.put('IMG_p1', new Uint8Array(500).fill(7), 1, 'file-p1');
});
afterEach(() => s.stop());

const connect = async (consent: object, more = {}) => { const r = await s.api('POST', 'connect', { consent, folder_id: FOLDER, ...more }); return [r.status, r.body.error?.code ?? r.body]; };
const status = async () => (await s.api('GET', 'status')).body;
const link = async (): Promise<string> => (await s.ok('get_photo_files', { ids: ['p1'] })).items[0].files[0].url;
const get = async (url: string) => { const r = await s.fetch(url); return [r.status, (await r.arrayBuffer()).byteLength]; };
/** Holds the token address until `go` is called; `arrived` when a request is there */
function gate(type: string, took: boolean) {
  let go!: () => void, came!: () => void;
  const open = new Promise<void>((ok) => { go = ok; }), arrived = new Promise<void>((ok) => { came = ok; });
  s.drime.hold = async (t, after) => { if (t === type && after === took) { came(); await open; } };
  return { go: () => { s.drime.hold = undefined; go(); }, arrived };
}

describe('allowing', () => {
  test('the server redeems the code; nothing readable is stored or said', async () => {
    assert.equal((await s.ok('library_stats')).items, 9);
    const st = await status();
    assert.deepEqual([st.connected, st.sign_in, st.signed_out], [true, true, undefined]);
    const g = s.drime.grant, dump = await s.dump();
    for (const x of [g.refresh, ...g.access, 'folder-hash', 'test-client']) assert.ok(!dump.includes(x), x);
  });

  test('refused: used code, wrong account, missing permission, malformed', async () => {
    await s.api('DELETE', 'connection'); await s.api('POST', 'setup', { secret: 'a long setup secret, really' }).then((k) => { s.key = k.body.access_key; s.manage = k.body.manage_key; });
    const used = s.drime.allow();
    assert.deepEqual(await connect(used), [200, { connected: true }]);
    assert.deepEqual(await connect(used), [400, 'code_refused']);
    assert.deepEqual(await connect({ ...s.drime.allow(), code_verifier: 'x'.repeat(43) }), [400, 'code_refused']);
    for (const bad of [{}, null, { ...s.drime.allow(), redirect_uri: 'https://evil.example/' }, { ...s.drime.allow(), code: 'a\nb' }, { ...s.drime.allow(), client_id: 'a b' }]) assert.deepEqual(await connect(bad as object), [400, 'bad_consent']);
    assert.deepEqual(await connect(s.drime.allow(), { token: TOKEN }), [400, 'bad_consent']);
    const r = await s.api('POST', 'connect', { consent: used, folder_id: FOLDER });
    assert.ok(!r.text.includes('detail') && !r.text.includes(used.code));
    assert.equal((await s.ok('library_stats')).items, 9);   // the working one was not lost
    assert.equal((await s.api('POST', 'connect', { consent: s.drime.allow(), folder_id: FOLDER }, { manage: '' })).status, 401);
  });

  test('a failed first try gives the sign-in back, a failed second one leaves the first alone', async () => {
    const first = s.drime.grant;
    assert.deepEqual(await connect(s.drime.allow({ scope: 'files.read' })), [400, 'missing_scope']);
    assert.deepEqual([first.alive, s.drime.grant.access.size], [true, 0]);   // only the new access token was ended
    assert.equal((await s.ok('library_stats')).items, 9);
    await s.api('DELETE', 'connection');
    assert.equal(first.alive, false);
    const k = await s.api('POST', 'setup', { secret: 'a long setup secret, really' });
    s.key = k.body.access_key; s.manage = k.body.manage_key;
    assert.deepEqual(await connect(s.drime.allow({ user: 'somebody else' })), [400, 'folder_not_found']);
    assert.equal(s.drime.grant.alive, false);
    s.drime.trouble = (_, u) => (u.pathname.includes('/model') ? new Response('', { status: 503, headers: { 'retry-after': '9' } }) : undefined);
    assert.deepEqual(await connect(s.drime.allow()), [502, 'drime']);
    assert.equal(s.drime.grant.alive, false);
    assert.equal((await status()).connected, false);
  });

  test('from a pasted token to the sign-in and back', async () => {
    assert.deepEqual((await s.api('POST', 'connect', { token: TOKEN, folder_id: FOLDER })).body, { connected: true });
    assert.deepEqual([(await status()).sign_in, s.drime.grant.alive], [undefined, false]);
    assert.equal((await s.ok('library_stats')).items, 9);
    assert.deepEqual(await connect(s.drime.allow()), [200, { connected: true }]);
    assert.equal((await status()).sign_in, true);
    assert.equal((await s.ok('library_stats')).items, 9);
  });
});

describe('renewing', () => {
  test('by time: only when it runs out, once for many calls', async () => {
    await s.ok('library_stats');
    await s.later(50 * MIN);
    await s.ok('library_stats');
    assert.deepEqual(s.drime.renewals, []);
    await s.later(6 * MIN);
    const all = await Promise.all(Array.from({ length: 6 }, () => s.call('library_stats')));
    assert.ok(all.every((r) => !r.error));
    assert.deepEqual(s.drime.renewals, ['ok']);
    await s.crash();
    await s.later(HOUR);
    await s.ok('library_stats');
    assert.deepEqual(s.drime.renewals, ['ok', 'ok']);
  });

  test('by 401 in the middle of a call: once, for all requests of it', async () => {
    s.drime.grant.access.clear();   // Drime does not take it any more, although its hour is not over
    assert.equal((await s.ok('search_photos')).items.length, 9);
    assert.deepEqual(s.drime.renewals, ['ok']);
    // a change is written once
    s.drime.grant.access.clear();
    const n = s.drime.changes.length;
    await s.ok('create_album', { name: 'New' });
    assert.deepEqual([s.drime.changes.length, s.drime.renewals.length], [n + 1, 2]);
    // still 401 afterwards: no second renewal
    s.drime.trouble = (_, u) => (u.pathname.startsWith('/api/') ? new Response('', { status: 401 }) : undefined);
    await s.fresh(); await s.later(20_000);
    assert.match((await s.call('library_stats')).text, /does not accept/);
    assert.equal(s.drime.renewals.length, 3);
  });

  test('a new key during a renewal', async () => {
    await s.later(HOUR);
    const g = gate('refresh_token', true), call = s.call('library_stats');
    await g.arrived;
    const rotated = s.api('POST', 'rotate');
    await s.api('GET', 'info');
    g.go();
    assert.ok((await call).error);
    const r = await rotated;
    assert.equal(r.status, 200);
    s.key = r.body.access_key;
    assert.equal((await s.ok('library_stats')).items, 9);
    await s.later(HOUR);
    assert.equal((await s.ok('library_stats')).items, 9);
    assert.deepEqual(s.drime.renewals, ['ok', 'ok']);
  });

  test('links ended, or everything set up anew, during a renewal', async () => {
    await s.later(HOUR);
    let g = gate('refresh_token', true), call = s.call('library_stats');
    await g.arrived;
    assert.equal((await s.api('DELETE', 'links')).status, 200);
    g.go();
    assert.match((await call).text, /changed meanwhile/);
    assert.equal((await s.ok('library_stats')).items, 9);
    assert.deepEqual(s.drime.renewals, ['ok']);
    await s.later(HOUR);
    g = gate('refresh_token', true); call = s.call('library_stats');
    await g.arrived;
    const k = await s.api('POST', 'setup', { secret: 'a long setup secret, really' });
    g.go();
    assert.ok((await call).error);
    s.key = k.body.access_key; s.manage = k.body.manage_key;
    assert.equal((await status()).connected, false);
    assert.equal(JSON.parse(await s.dump())[3].length, 0);
  });

  test('disconnecting during a renewal ends the newest sign-in', async () => {
    await s.later(HOUR);
    const g = gate('refresh_token', true), call = s.call('library_stats');
    await g.arrived;
    const off = s.api('DELETE', 'connection');
    g.go();
    assert.deepEqual((await off).body, { deleted: true, revoked: true });
    await call;
    assert.equal(s.drime.grant.alive, false);
    assert.equal(await s.dump(), '[[],[],[],[]]');
  });

  test('Drime does not answer: everything stays, nothing is sent twice', async () => {
    await s.later(55 * MIN);
    // it never arrived
    s.drime.hold = () => { throw new Error('no network'); };
    assert.equal((await s.ok('library_stats')).items, 9);   // the old token still has a few minutes
    s.drime.hold = undefined;
    assert.equal((await s.ok('library_stats')).items, 9);
    assert.deepEqual(s.drime.renewals, []);                 // not at once again
    await s.later(21_000);
    await s.crash();
    assert.equal((await s.ok('library_stats')).items, 9);
    assert.deepEqual(s.drime.renewals, ['ok']);
    // an error of Drime's, after the old token has run out
    await s.later(HOUR);
    s.drime.hold = () => new Response('secret detail', { status: 500 });
    const r = await s.call('library_stats');
    assert.match(r.text, /could not be reached/);
    s.drime.hold = () => new Response('', { status: 429 });
    await s.later(21_000);
    assert.ok((await s.call('library_stats')).error);
    s.drime.hold = undefined;
    assert.equal((await status()).connected, true);
    await s.later(21_000);
    assert.equal((await s.ok('library_stats')).items, 9);
    assert.deepEqual(s.drime.renewals, ['ok', 'ok']);
  });

  test('the answer was lost on the way: the old token tells, and nothing is sent twice', async () => {
    await s.later(56 * MIN);
    s.drime.hold = (_, took) => { if (took) throw new Error('lost'); };
    assert.match((await s.call('library_stats')).text, /could not be reached|has ended/);
    s.drime.hold = undefined;
    await s.later(21_000);
    assert.match((await s.call('library_stats')).text, /has ended this server's access/);
    assert.deepEqual(s.drime.renewals, ['ok']);
    const st = await status();
    assert.deepEqual([st.connected, st.signed_out, st.sign_in], [false, true, undefined]);
    // allowed again with the keys it has
    assert.deepEqual(await connect(s.drime.allow()), [200, { connected: true }]);
    assert.deepEqual([(await status()).signed_out, (await s.ok('library_stats')).items], [undefined, 9]);
  });

  test('Drime ended the sign-in', async () => {
    const url = await link();
    s.drime.grant.alive = false;
    assert.match((await s.call('search_photos')).text, /allow it again/);
    assert.equal((await status()).signed_out, true);
    assert.equal((await get(url))[0], 404);
    assert.equal(JSON.parse(await s.dump())[0][0].credential, null);
    assert.ok((await s.tools()).length > 0);
    assert.match((await s.call('search_photos')).text, /allow it again/);
    assert.deepEqual(s.drime.renewals, ['unknown']);
  });

  test('the app keeps an unused sign-in alive', async () => {
    const renew = async (n: number) => { const r = await s.api('POST', 'renew', undefined, { manage: '' }); assert.equal(r.status, 200); assert.equal(s.drime.renewals.length, n); return r.body; };
    assert.equal((await renew(0)).sign_in, true);
    await s.later(6 * 24 * HOUR);
    await renew(0);
    await s.later(25 * HOUR);
    await renew(1); await renew(1);
    s.drime.grant.alive = false;
    await s.later(8 * 24 * HOUR);
    assert.equal((await renew(2)).signed_out, true);
    assert.equal((await s.api('POST', 'renew', undefined, { key: `${s.key.slice(0, -2)}xx` })).status, 401);
  });
});

describe('links', () => {
  test('a link lives on after a renewal, and is made with a token that lasts', async () => {
    await s.later(40 * MIN);
    const a = await link();
    assert.deepEqual(s.drime.renewals, []);
    await s.later(10 * MIN);
    const b = await link();   // nine minutes left are too few
    assert.deepEqual(s.drime.renewals, ['ok']);
    assert.deepEqual([await get(a), await get(b)], [[200, 500], [200, 500]]);
    await s.crash();
    await s.later(14 * MIN);
    assert.deepEqual([await get(a), await get(b)], [[404, 48], [200, 500]]);
  });

  test('a renewal between looking up and fetching', async () => {
    const url = await link();
    await get(url);
    let first = true;
    s.drime.trouble = (_, u) => {
      if (!u.pathname.includes('/download/') || !first) return undefined;
      first = false;
      return new Response('', { status: 401 });
    };
    // no newer token: no endless loop
    assert.equal((await get(url))[0], 502);
    const uses = JSON.parse(await s.dump())[1][0].uses;
    assert.equal(uses, 98);
    // a call renews the sign-in just then: the newer token fetches the file, still as one use
    first = true;
    s.drime.trouble = async (_, u) => {
      if (!u.pathname.includes('/download/') || !first) return undefined;
      first = false;
      s.drime.grant.access.clear();
      await s.fresh(); await s.ok('library_stats');
      return undefined;
    };
    assert.deepEqual(await get(url), [200, 500]);
    assert.deepEqual([s.drime.renewals, JSON.parse(await s.dump())[1][0].uses], [['ok'], 97]);
  });

  test('without Drime no link is made that would end early', async () => {
    await s.later(50 * MIN);
    s.drime.hold = () => { throw new Error('no network'); };
    assert.match((await s.call('get_photo_files', { ids: ['p1'] })).text, /could not be reached/);
  });
});

test('what the version before stored keeps working', async () => {
  const o = await Server.start();
  try {
    o.drime.put('IMG_p1', new Uint8Array(500), 1, 'file-p1');
    const url = (await o.ok('get_photo_files', { ids: ['p1'] })).items[0].files[0].url;
    await o.fetch('/__test/sql', { method: 'POST', body: 'DROP TABLE signin' });
    await o.crash();
    assert.equal((await o.fetch(url)).status, 200);
    assert.equal((await o.ok('library_stats')).items, 9);
    const st = (await o.api('GET', 'status')).body;
    assert.deepEqual([st.connected, st.sign_in, st.signed_out], [true, undefined, undefined]);
    assert.deepEqual((await o.api('POST', 'renew')).body.connected, true);
    assert.deepEqual((await o.api('DELETE', 'connection')).body, { deleted: true });
    assert.deepEqual(o.drime.renewals, []);
  } finally { await o.stop(); }
});
