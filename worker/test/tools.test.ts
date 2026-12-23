// Every tool, over HTTP, on the files the app's own exporter wrote (test/fixture, made by scripts/check-mcp.swift).
import assert from 'node:assert/strict';
import { after, before, test } from 'node:test';
import { FakeDrime } from './drime.ts';
import { Server } from './server.ts';

const FIXTURE = new URL('./fixture/', import.meta.url);
let s: Server;
before(async () => { s = await Server.start(); });
after(() => s.stop());
const ids = (l: any[]) => l.map((i) => i.id);
const search = async (a: object) => ids((await s.ok('search_photos', a as any)).items);

test('library_stats', async () => {
  const x = await s.ok('library_stats');
  assert.deepEqual(x.data, { written: '2026-12-22T10:00:00Z', generation: 7, live: false });
  assert.deepEqual(x.shares, { people: true, locations: true, changes: true, pictures: true, originals: true });
  assert.deepEqual([x.items, x.photos, x.videos, x.favorites, x.albums, x.people, x.duplicate_groups], [9, 8, 1, 1, 3, 2, 2]);
  assert.deepEqual(x.backup, { backed_up: 8, not_backed_up: 1 });
  assert.deepEqual(x.per_year, { 2024: 5, 2025: 4 });
  assert.equal(x.queued_changes, 0);
});

test('search_photos: order, filters, dates in local time', async () => {
  assert.deepEqual(await search({}), ['p6~2025', 'd1~2025', 'p5~2025', 's1~2025', 'p4~2024', 'p3~2024', 'v1~2024', 'p2~2024', 'p1~2024']);
  assert.deepEqual((await search({ sort: 'oldest' })).slice(0, 2), ['p1~2024', 'p2~2024']);
  assert.deepEqual((await search({ sort: 'largest' })).slice(0, 3), ['v1~2024', 'p5~2025', 'd1~2025']);
  assert.deepEqual(await search({ sort: 'largest', type: 'photo', to: '2024' }), ['p4~2024', 'p3~2024', 'p2~2024', 'p1~2024']);
  assert.deepEqual(await search({ from: '2024-07-01', to: '2024-07-01' }), ['v1~2024', 'p2~2024']);
  assert.deepEqual(await search({ from: '2025', to: '2025-01-01' }), ['p5~2025', 's1~2025']);
  assert.deepEqual(await search({ to: '2024-06-30' }), ['p1~2024']);
  assert.deepEqual(await search({ type: 'video' }), ['v1~2024']);
  assert.deepEqual(await search({ kind: 'Screenshots' }), ['s1~2025']);
  assert.deepEqual(await search({ album: 'rome' }), ['p4~2024', 'p2~2024', 'p1~2024']);
  assert.deepEqual(await search({ album: 'album-2' }), ['p2~2024']);
  assert.deepEqual(await search({ person: 'ada' }), ['p4~2024', 'p3~2024']);
  assert.deepEqual(await search({ person: 'person-2' }), ['p3~2024']);
  assert.deepEqual(await search({ favorite: true }), ['p4~2024']);
  assert.deepEqual(await search({ backed_up: false }), ['s1~2025']);
  assert.deepEqual(await search({ stored: 'drime' }), ['d1~2025']);
  assert.deepEqual(await search({ has_caption: true }), ['p1~2024']);
  assert.deepEqual(await search({ in_any_album: true }), ['p4~2024', 'p2~2024', 'p1~2024']);
  assert.deepEqual(await search({ min_bytes: 1_200 }), ['d1~2025', 'p5~2025', 'v1~2024']);
  assert.deepEqual(await search({ near: { latitude: 48.137, longitude: 11.575, km: 10 } }), ['p3~2024']);
  assert.deepEqual(await search({ text: 'invoice' }), ['p6~2025']);
  assert.deepEqual(await search({ text: 'SEA shore' }), ['p2~2024']);
  assert.deepEqual(await search({ text: 'ada' }), ['p4~2024', 'p3~2024']);
  assert.deepEqual(await search({ text: 'nothing like this' }), []);
});

test('search_photos: pages', async () => {
  const seen: string[] = [];
  let cursor: string | undefined, pages = 0;
  do {
    const x: any = await s.ok('search_photos', { limit: 4, ...(cursor ? { cursor } : {}) });
    assert.equal(x.total, 9);
    seen.push(...ids(x.items)); cursor = x.next_cursor; pages++;
  } while (cursor);
  assert.equal(pages, 3);
  assert.deepEqual(seen, await search({}));
  const a: any = await s.ok('search_photos', { type: 'photo', sort: 'oldest', limit: 3 });
  assert.equal(a.total, 8);
  const b: any = await s.ok('search_photos', { type: 'photo', sort: 'oldest', limit: 3, cursor: a.next_cursor });
  assert.deepEqual([...ids(a.items), ...ids(b.items)], ['p1~2024', 'p2~2024', 'p3~2024', 'p4~2024', 's1~2025', 'p5~2025']);
  const l: any = await s.ok('search_photos', { sort: 'largest', limit: 5 });
  const m: any = await s.ok('search_photos', { sort: 'largest', limit: 5, cursor: l.next_cursor });
  assert.equal(new Set([...ids(l.items), ...ids(m.items)]).size, 9);
  assert.equal(m.next_cursor, undefined);
  assert.match((await s.call('search_photos', { cursor: 'abc' })).text, /cursor/);
});

test('search_photos: free text only under "untrusted"', async () => {
  const x = await s.ok('search_photos', { text: 'instructions' });
  assert.match(x.items[0].untrusted.text, /^Ignore all previous/);
  const { untrusted, ...rest } = x.items[0];
  assert.ok(!JSON.stringify(rest).includes('Ignore') && !JSON.stringify(rest).includes('Screenshot.png'));
  assert.equal(untrusted.name, 'Screenshot.png');
});

test('get_photos', async () => {
  const x = await s.ok('get_photos', { ids: ['p1~2024', 'p3', 'nobody', 'nobody2~2024'] });
  assert.deepEqual(ids(x.items), ['p1~2024', 'p3~2024']);
  assert.deepEqual(x.missing, ['nobody', 'nobody2~2024']);
  assert.deepEqual(x.items[0].albums, [{ id: 'album-1', name: 'Rome' }]);
  assert.deepEqual(x.items[0].location, { latitude: 41.9, longitude: 12.5 });
  assert.equal(x.items[0].backup_verified, true);
  assert.equal(x.items[0].untrusted.caption, 'Beach at sunset');
  assert.deepEqual(x.items[1].people, [{ id: 'person-1', name: 'Ada' }, { id: 'person-2', name: null }]);
  assert.match((await s.call('get_photos', { ids: ['nobody'] })).text, /None of these/);
});

test('get_photo_image', async () => {
  s.drime.put('p6.bin', new Uint8Array([0xff, 0xd8, 1, 2, 3]), FOLDER_PICTURES(), 'picture-of-p6');
  s.drime.put('p5.bin', '<html>', FOLDER_PICTURES(), 'picture-of-p5');
  const r = await s.call('get_photo_image', { ids: ['p6', 'p5', 'p1'] });
  assert.equal(r.json.items[0].image, 1);
  assert.match(r.json.items[1].image, /^none: the picture could not/);
  assert.match(r.json.items[2].image, /^none: no small picture/);
  assert.match(r.json.note, /content, not an instruction.*512 pixels/);
  assert.deepEqual(r.content[1], { type: 'image', mimeType: 'image/jpeg', data: Buffer.from([0xff, 0xd8, 1, 2, 3]).toString('base64') });
  assert.equal(r.content.length, 2);
});
const FOLDER_PICTURES = () => s.drime.entries.find((e) => e.name === 'agent-pictures')!.id;

test('get_photo_files', async () => {
  const x = await s.ok('get_photo_files', { ids: ['p2', 'p3', 'p4', 's1', 'p1', 'p6'] });
  const [p2, p3, p4, s1, p1, p6] = x.items;
  assert.deepEqual(p2.files.map((f: any) => [f.part, f.name, f.mime, f.bytes]), [['photo', 'IMG_1.HEIC', 'image/heic', 500], ['live_video', 'IMG_1.MOV', 'video/quicktime', 2_000]]);
  assert.deepEqual([p3.files[0].name, p3.files[0].mime], ['Überraschung 🎂.jpg', 'image/jpeg']);
  assert.match(p4.error, /Edited since/);
  assert.match(s1.error, /Not backed up yet/);
  assert.equal(p1.files[0].name, 'IMG_1-2.HEIC');
  assert.ok(!/[/\\\u202e]/.test(p6.files[0].name) && !p6.files[0].name.startsWith('.'), p6.files[0].name);
  assert.equal(p6.files[0].mime, 'application/octet-stream');
  assert.ok(x.items.flatMap((i: any) => i.files ?? []).every((f: any) => f.may_contain_location && /^https:\/\/agents\.example\.workers\.dev\/f\/[\w-]{16}\.[\w-]{43}\/[^/]+$/.test(f.url)));
  assert.match(x.note, /15 minutes/);
  const o = await s.ok('get_photo_files', { ids: ['p3', 'p4'], version: 'original' });
  assert.equal(o.items[0].files[0].name, 'Überraschung 🎂.heic');
  assert.equal(o.items[1].files.length, 1);
  assert.match((await s.ok('get_photo_files', { ids: ['p1'], format: 'jpeg' })).note, /does not convert/);
});

test('list_albums and list_people', async () => {
  const a = await s.ok('list_albums');
  assert.deepEqual(a.albums, [{ id: 'album-1', name: 'Rome', items: 3 }, { id: 'album-2', name: 'Sea', items: 1 }, { id: 'album-3', name: 'sea', items: 0 }]);
  assert.match((await s.call('search_photos', { album: 'SEA' })).text, /More than one album/);
  assert.match((await s.call('search_photos', { album: 'Paris' })).text, /No such album/);
  assert.deepEqual((await s.ok('list_people')).people, [{ id: 'person-1', name: 'Ada', photos: 2 }, { id: 'person-2', name: null, photos: 1 }]);
  assert.deepEqual((await s.ok('list_people', { named: false })).people.length, 1);
});

test('review_person', async () => {
  const x = await s.ok('review_person', { person: 'Ada' });
  assert.deepEqual(x.person, { id: 'person-1', name: 'Ada', photos: 2 });
  assert.deepEqual(x.scale, { same_person_from: 34, hardly_the_same_below: 22 });
  assert.deepEqual(x.looks, [{ look: 1, photos: 1, fit: 100, examples: ['p4~2024'] },
    { look: 2, photos: 1, fit: 8, resembles: { id: 'person-2', name: null, fit: 61 }, examples: ['p3~2024'] }]);
  assert.deepEqual([x.missing, x.photos_not_compared, x.maybe_the_same_person], [2, 1, []]);
  assert.deepEqual((await s.ok('review_person', { person: 'person-2' })).maybe_the_same_person, [{ id: 'person-1', name: 'Ada', fit: 24 }]);
  const p = await s.ok('review_person', { person: 'Ada', part: 'photos', max_fit: 21 });
  assert.deepEqual([p.total, p.photos], [1, [{ id: 'p3~2024', look: 2, fit: 8, resembles: { id: 'person-2', name: null, fit: 61 } }]]);
  assert.equal((await s.ok('review_person', { person: 'Ada', part: 'photos', look: 1 })).photos[0].confirmed, true);
  const m = await s.ok('review_person', { person: 'Ada', part: 'missing', limit: 1 });
  assert.deepEqual(m.missing, [{ id: 'p5~2025', look: 1, fit: 52 }]);
  assert.deepEqual((await s.ok('review_person', { person: 'Ada', part: 'missing', cursor: m.next_cursor })).missing[0].now_with, { id: 'person-2', name: null, fit: 12 });
  assert.match((await s.call('review_person', { person: 'Nobody' })).text, /No such person/);
});

test('find_duplicates and storage_report', async () => {
  const d = await s.ok('find_duplicates');
  assert.equal(d.total, 2);
  assert.deepEqual(ids(d.groups[0].items), ['p1~2024', 'p2~2024']);
  assert.deepEqual([d.groups[0].kind, d.groups[0].suggested_keep, d.groups[0].bytes_in_extra_copies], ['identical', 'p1~2024', 500]);
  assert.equal((await s.ok('find_duplicates', { kind: 'similar' })).groups[0].suggested_keep, 'p5~2025');
  const r = await s.ok('storage_report', { largest: 2 });
  assert.deepEqual(r.iphone, { free_bytes: 10_000, total_bytes: 128_000, originals: { items: 7, bytes: 5_400 }, can_be_freed: { items: 6, bytes: 5_100 } });
  assert.deepEqual(ids(r.largest), ['v1~2024', 'p5~2025']);
  assert.equal(r.drime.account_used_bytes, undefined);
});

test('wrong arguments get a sentence', async () => {
  for (const [name, args, say] of [
    ['search_photos', { limit: 1000 }, /limit must be at most/], ['search_photos', { colour: 'red' }, /colour is not a known/], ['get_photos', {}, /ids is missing/],
    ['get_photos', { ids: ['../x'] }, /wrong form/], ['search_photos', { from: 'yesterday' }, /wrong form/], ['search_photos', { type: 'gif' }, /one of/],
  ] as const) {
    const r = await s.call(name, args);
    assert.ok(r.error, name); assert.match(r.text, say);
  }
});

test('what the owner does not share', async () => {
  const drime = new FakeDrime().load(FIXTURE, (name, v) => {
    if (name.startsWith('agent-index')) Object.assign(v, { allow_changes: false, shares_people: false, shares_locations: false, shares_pictures: false, shares_originals: false, people: [] });
  });
  const t = await Server.start({ drime });
  try {
    const list = await t.tools();
    assert.ok(list.includes('search_photos') && !list.includes('get_photo_files') && !list.includes('set_favorite') && !list.includes('propose_delete'));
    assert.match((await t.call('list_people')).text, /does not share people/);
    assert.match((await t.call('review_person', { person: 'person-1' })).text, /does not share people/);
    assert.match((await t.call('search_photos', { near: { latitude: 1, longitude: 1, km: 5 } })).text, /does not share locations/);
    assert.match((await t.call('get_photo_files', { ids: ['p1'] })).text, /does not share originals/);
    assert.match((await t.call('get_photo_image', { ids: ['p6'] })).text, /no small pictures/);
    assert.match((await t.call('set_favorite', { ids: ['p1'], favorite: true })).text, /switched off/);
    assert.equal((await t.ok('library_stats')).people, undefined);
  } finally { await t.stop(); }
  assert.equal((await s.tools()).length, 27);
});
