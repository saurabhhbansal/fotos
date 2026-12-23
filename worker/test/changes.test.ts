// Changes: the file in Drime, and the library as it looks while the iPhone has not made them yet.
import assert from 'node:assert/strict';
import { afterEach, beforeEach, test } from 'node:test';
import { FakeDrime } from './drime.ts';
import { Server } from './server.ts';

const FIXTURE = new URL('./fixture/', import.meta.url);
let s: Server;
beforeEach(async () => { s = await Server.start(); });
afterEach(() => s.stop());
const photo = async (id: string) => (await s.ok('get_photos', { ids: [id] })).items[0];
/** The app says what became of the changes, and maybe writes a new index */
const results = (changes: object[], album_ids = {}) => s.drime.put('agent-results-v1.json', JSON.stringify({ format: 'homeroll-agent-results', version: 1, album_ids, changes }));
const index = (generation: number, edit: (v: any) => void = () => {}) => {
  const t = new FakeDrime().load(FIXTURE, (name, v) => { if (name.startsWith('agent-index')) { v.generation = generation; edit(v); } });
  s.drime.put('agent-index-v1.json (1).deflate', t.entries.find((e) => e.name.startsWith('agent-index'))!.data);
};

test('one file per change, exactly as in the contract', async () => {
  const r = await s.ok('set_favorite', { ids: ['p1~2024', 'p4', 'p1', 'nobody'], favorite: true, note: 'Nice\nones\u202e' });
  assert.deepEqual([r.status, r.items, r.missing], ['queued', 1, ['nobody']]);
  const c = s.drime.lastChange(), e = s.drime.changes.at(-1)!;
  assert.match(c.id, /^chg_[\w-]{16,64}$/);
  assert.equal(e.name, `${c.id}.json`);
  assert.equal(r.change_id, c.id);
  assert.deepEqual({ ...c, id: 0, created: 0 }, { format: 'homeroll-agent-change', version: 1, id: 0, created: 0, base: 7, client: 'test', note: 'Nice ones', ops: [{ op: 'set_favorite', value: true, items: ['p1'] }] });
  assert.match(c.created, /^\d{4}-\d\d-\d\dT\d\d:\d\d:\d\dZ$/);
});

test('every changing tool writes its operation', async () => {
  const op = async (tool: string, args: any) => { const r = await s.ok(tool, args); assert.equal(r.status, 'queued', tool); return s.drime.lastChange().ops[0]; };
  const a = await op('create_album', { name: 'Trip  to\tRome', ids: ['p1', 'p2'] });
  assert.match(a.album, /^new-[\w-]{20}$/);
  assert.deepEqual({ ...a, album: 0 }, { op: 'create_album', album: 0, name: 'Trip to Rome', items: ['p1', 'p2'] });
  assert.deepEqual(await op('rename_album', { album: 'Trip to Rome', name: 'Rome 2024' }), { op: 'rename_album', album: a.album, was: 'Trip to Rome', name: 'Rome 2024' });
  assert.deepEqual(await op('add_to_album', { album: a.album, ids: ['p1', 'p3'] }), { op: 'add_to_album', album: a.album, items: ['p3'] });
  assert.deepEqual(await op('remove_from_album', { album: 'album-1', ids: ['p1', 'p3'] }), { op: 'remove_from_album', album: 'album-1', items: ['p1'] });
  assert.deepEqual(await op('set_caption', { captions: [{ id: 'p1~2024', text: 'Sunset' }, { id: 'p2', text: 'New' }] }), { op: 'set_captions', captions: [{ id: 'p1', was: 'Beach at sunset', text: 'Sunset' }, { id: 'p2', was: '', text: 'New' }] });
  assert.deepEqual(await op('set_caption', { captions: [{ id: 'p1', text: '' }] }), { op: 'set_captions', captions: [{ id: 'p1', was: 'Sunset', text: '' }] });
  assert.deepEqual(await op('name_person', { person: 'person-2', name: 'Grace' }), { op: 'name_person', person: 'person-2', was: '', name: 'Grace' });
  assert.deepEqual(await op('propose_delete', { note: 'why', ids: ['p2'] }), { op: 'delete_items', items: ['p2'] });
  // not freed already, not without a backup, not proposed already
  assert.deepEqual(await op('propose_free_up', { note: 'why', ids: ['v1', 's1', 'p2', 'p3'] }), { op: 'free_up', items: ['p3'] });
  assert.deepEqual(await op('propose_delete_album', { note: 'why', album: 'album-2' }), { op: 'delete_album', album: 'album-2', was: 'Sea' });
  const id = s.drime.lastChange().id;
  assert.deepEqual(await op('cancel_change', { change_id: id }), { op: 'cancel', change: id });
  // people
  const who = await op('create_person', { ids: ['p1', 'p2'], note: 'why' });
  assert.match(who.person, /^person-ai-[\w-]{20}$/);
  assert.deepEqual({ ...who, person: 0 }, { op: 'create_person', person: 0, name: '', items: ['p1', 'p2'] });
  assert.deepEqual(await op('add_to_person', { person: who.person, ids: ['p1', 'p5'] }), { op: 'add_to_person', person: who.person, items: ['p5'] });
  assert.deepEqual(await op('add_to_person', { person: 'Grace', ids: ['p4'], from_person: 'ada' }), { op: 'add_to_person', person: 'person-2', from: 'person-1', items: ['p4'] });
  assert.deepEqual(await op('remove_from_person', { person: 'Ada', ids: ['p3', 'p4'] }), { op: 'remove_from_person', person: 'person-1', items: ['p3'] });
  assert.deepEqual(await op('merge_people', { person: 'Grace', others: [who.person, 'person-2'] }), { op: 'merge_people', person: 'person-2', others: [{ id: who.person, was: '' }] });
  assert.deepEqual(await op('hide_person', { person: 'Ada' }), { op: 'hide_person', person: 'person-1', was: 'Ada' });
  assert.equal(s.drime.changes.length, 17);
});

test('queued changes lie over the library, also after a restart', async () => {
  const album = (await s.ok('create_album', { name: 'New one', ids: ['p5'] })).album_id;
  await s.ok('add_to_album', { album, ids: ['p1'] });
  await s.ok('remove_from_album', { album, ids: ['p5'] });
  await s.ok('set_favorite', { ids: ['p5'], favorite: true });
  await s.ok('set_favorite', { ids: ['p4'], favorite: false });
  await s.ok('set_caption', { captions: [{ id: 'p5', text: 'Zebra' }] });
  await s.ok('name_person', { person: 'Ada', name: 'Ada L.' });
  await s.ok('propose_delete', { note: 'why', ids: ['p2'] });
  const look = async () => {
    const p5 = await photo('p5');
    assert.deepEqual([p5.favorite, p5.untrusted.caption, p5.albums, p5.has_queued_changes], [true, 'Zebra', [], true]);
    assert.deepEqual((await photo('p1')).albums.map((a: any) => a.name), ['Rome', 'New one']);
    assert.deepEqual((await s.ok('search_photos', { album: 'new one' })).items.map((i: any) => i.id), ['p1~2024']);
    assert.deepEqual((await s.ok('search_photos', { favorite: true })).items.map((i: any) => i.id), ['p5~2025']);
    assert.deepEqual((await s.ok('search_photos', { text: 'zebra' })).total, 1);
    assert.deepEqual((await photo('p2')).proposed, ['delete']);
    assert.deepEqual((await s.ok('list_albums')).albums.find((a: any) => a.id === album), { id: album, name: 'New one', items: 1, queued: true });
    assert.equal((await s.ok('list_people')).people[0].name, 'Ada L.');
    assert.equal((await s.ok('find_duplicates', { kind: 'identical' })).total, 0);   // its extra copy is proposed for deletion
    const l = await s.ok('list_changes');
    assert.deepEqual([l.total, l.changes[0].operations], [8, [{ op: 'delete_items', status: 'queued', items: 1 }]]);
    assert.equal((await s.ok('library_stats')).queued_changes, 8);
  };
  await look();
  await s.crash();
  await look();
});

test('queued changes of people lie over the library', async () => {
  const ids = async (person: string) => (await s.ok('search_photos', { person })).items.map((i: any) => i.id);
  const { person_id } = await s.ok('create_person', { ids: ['p1', 'p5'] });
  assert.deepEqual(await ids(person_id), ['p5~2025', 'p1~2024']);
  assert.deepEqual((await photo('p5')).people, [{ id: person_id, name: null }]);
  assert.deepEqual((await s.ok('list_people')).people.find((p: any) => p.id === person_id), { id: person_id, name: null, photos: 2, queued: true });
  await s.ok('merge_people', { person: 'Ada', others: [person_id] });
  const look = async () => {
    assert.deepEqual(await ids('Ada'), ['p5~2025', 'p4~2024', 'p3~2024', 'p1~2024']);
    assert.deepEqual(await ids(person_id), await ids('Ada'));   // the old ID still works
    assert.equal((await s.ok('list_people')).total, 2);
  };
  await look();
  await s.crash();
  await look();
  assert.deepEqual((await s.ok('review_person', { person: 'Ada', part: 'missing' })).missing.map((r: any) => r.id), ['p6~2025']);   // p5 is hers already
  await s.ok('remove_from_person', { person: 'Ada', ids: ['p4'] });
  assert.deepEqual((await s.ok('review_person', { person: 'Ada', part: 'photos' })).photos.map((r: any) => r.id), ['p3~2024']);
  assert.deepEqual(await ids('Ada'), ['p5~2025', 'p3~2024', 'p1~2024']);
  assert.ok((await s.ok('search_photos', { unknown_faces: true })).items.some((i: any) => i.id === 'p4~2024'));
  await s.ok('hide_person', { person: 'Ada' });
  assert.deepEqual((await photo('p3')).people, [{ id: 'person-2', name: null }]);
  assert.match((await s.call('search_photos', { person: 'person-1' })).text, /No such person/);
});

test('nothing to do, and what cannot be done', async () => {
  assert.equal((await s.ok('set_favorite', { ids: ['p4'], favorite: true })).status, 'nothing_to_do');
  assert.equal((await s.ok('rename_album', { album: 'Rome', name: 'Rome' })).status, 'nothing_to_do');
  assert.equal(s.drime.changes.length, 0);
  assert.match((await s.call('add_to_album', { album: 'Rome', ids: ['d1'] })).text, /only in Drime/);
  assert.match((await s.call('create_album', { name: '\u202e \n' })).text, /empty/);
  assert.match((await s.call('cancel_change', { change_id: 'chg_0123456789abcdef' })).text, /No such change/);
  assert.match((await s.call('list_changes', { change_id: 'chg_0123456789abcdef' })).text, /No such change/);
});

test('cancel', async () => {
  const { change_id } = await s.ok('set_favorite', { ids: ['p1'], favorite: true });
  assert.equal((await photo('p1')).favorite, true);
  assert.equal((await s.ok('cancel_change', { change_id })).status, 'queued');
  assert.equal((await photo('p1')).favorite, undefined);
  assert.equal((await s.ok('list_changes', { change_id })).changes[0].status, 'cancelled');
  assert.equal((await s.ok('cancel_change', { change_id })).status, 'nothing_to_do');
});

test('what the iPhone says counts: applied, older index, newer index, temporary album IDs', async () => {
  const { change_id, album_id } = await s.ok('create_album', { name: 'Trip', ids: ['p5'] });
  const { change_id: second } = await s.ok('set_favorite', { ids: ['p5'], favorite: true });
  const { change_id: third } = await s.ok('propose_delete', { note: 'why', ids: ['p3'] });
  const { change_id: fourth } = await s.ok('set_caption', { captions: [{ id: 'p2', text: 'x' }] });
  const done = (id: string, status: string, op: string, generation: number) => ({ id, status, generation, at: '2026-12-22T11:00:00Z', ops: [{ op, status }] });
  results([done(change_id, 'applied', 'create_album', 9), done(second, 'applied', 'set_favorite', 9), done(third, 'waiting_for_review', 'delete_items', 9), done(fourth, 'skipped', 'set_captions', 9)], { [album_id]: 'album-9' });
  await s.fresh();
  // the index is older than the changes: they still have to be laid over it
  assert.equal((await photo('p5')).favorite, true);
  assert.deepEqual((await photo('p3')).proposed, ['delete']);
  assert.equal((await photo('p2')).untrusted.caption, undefined);
  assert.deepEqual([(await s.ok('library_stats')).queued_changes, (await s.ok('library_stats')).waiting_for_owner], [0, 1]);
  index(9, (v) => { v.albums.push({ id: 'album-9', name: 'Trip', count: 1, in: ['2025'] }); });
  await s.fresh();
  // now it counts what the index says (in this test: not a favourite), and the old ID still works
  assert.equal((await photo('p5')).favorite, undefined);
  assert.equal((await s.ok('add_to_album', { album: album_id, ids: ['p1'] })).album_id, 'album-9');
  assert.equal(s.drime.lastChange().ops[0].album, 'album-9');
  const l = await s.ok('list_changes', { change_id: third });
  assert.equal(l.changes[0].status, 'waiting_for_review');
  assert.equal((await s.ok('cancel_change', { change_id: third })).status, 'queued');
  assert.deepEqual((await s.ok('cancel_change', { change_id: second })).reasons, ['It cannot be cancelled any more: applied.']);
});

test('damaged and foreign files in the queue are passed over', async () => {
  const f = s.drime.entries.find((e) => e.name === 'agent-changes')!.id;
  s.drime.put('chg_aaaaaaaaaaaaaaaaaa.json', 'not json', f);
  s.drime.put('chg_bbbbbbbbbbbbbbbbbb.json', JSON.stringify({ format: 'homeroll-agent-change', version: 2, id: 'chg_bbbbbbbbbbbbbbbbbb', ops: [{ op: 'set_favorite', value: true, items: ['p1'] }] }), f);
  s.drime.put('chg_cccccccccccccccccc.json', JSON.stringify({ format: 'homeroll-agent-change', version: 1, id: 'chg_cccccccccccccccccc', ops: [null, 5, { op: 'set_favorite', value: true, items: 'p1' }, { op: 'dance' }, { op: 'create_album', album: 'album-1', name: 'x' }] }), f);
  s.drime.put('note.txt', 'hello', f);
  s.drime.put('agent-results-v1.json', '{broken');
  await s.fresh();
  const p = await photo('p1');
  assert.deepEqual([p.favorite, p.albums[0].name], [undefined, 'Rome']);
  assert.equal((await s.ok('library_stats')).queued_changes, 1);
});

test('two changes at once see each other', async () => {
  const [a, b] = await Promise.all([1, 2].map(() => s.ok('set_favorite', { ids: ['p1'], favorite: true })));
  assert.deepEqual([a.status, b.status].sort(), ['nothing_to_do', 'queued']);
});

test('many queued changes on a server that has just woken up', async () => {
  const f = s.drime.entries.find((e) => e.name === 'agent-changes')!.id;
  for (let n = 100; n < 160; n++) {
    const id = `chg_0123456789abcdef${n}`;
    s.drime.put(`${id}.json`, JSON.stringify({ format: 'homeroll-agent-change', version: 1, id, base: 7, ops: [{ op: 'set_captions', captions: [{ id: 'p1', was: n === 100 ? 'Beach at sunset' : `c${n - 1}`, text: `c${n}` }] }] }), f);
  }
  await s.fresh();
  let calls = 0, r;
  do { s.drime.seen = []; r = await s.call('set_caption', { captions: [{ id: 'p1', text: 'end' }] }); calls++; assert.ok(s.drime.seen.length <= 50, `${s.drime.seen.length} requests`); } while (r.error && calls < 10);
  assert.ok(!r.error && calls > 1 && calls < 6, `${calls} calls: ${r.text}`);
  assert.equal(s.drime.lastChange().ops[0].captions[0].was, 'c159');
});

test('a call without the folder for changes, and a refused upload', async () => {
  s.drime.trouble = (r) => (r.method === 'POST' ? new Response('no', { status: 403 }) as any : undefined);
  assert.match((await s.call('set_favorite', { ids: ['p1'], favorite: true })).text, /Files: Write/);
  s.drime.trouble = undefined;
  assert.equal((await photo('p1')).favorite, undefined);
  s.drime.entries = s.drime.entries.filter((e) => e.name !== 'agent-changes');
  assert.match((await s.call('set_favorite', { ids: ['p1'], favorite: true })).text, /Open the app/);
});
