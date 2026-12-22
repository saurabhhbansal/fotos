// How much a large library costs: CPU time of workerd itself, requests, memory. Linux only (/proc).
//   /tmp/check-mcp export /tmp/big 50000    (scripts/check-mcp.swift, see the comment at its top)
//   npm run measure -- /tmp/big
import { readdirSync, readFileSync } from 'node:fs';
import { Catalog } from '../src/catalog.ts';
import { Drime } from '../src/drime.ts';
import { FakeDrime, FOLDER, TOKEN } from './drime.ts';
import { Server } from './server.ts';

const folder = process.argv[2];
if (!folder) { console.error('Which folder? See the top of this file.'); process.exit(1); }
const drime = new FakeDrime().load(folder);
const size = (p: string) => drime.entries.filter((e) => e.name.startsWith(p)).reduce((n, e) => n + (e.data?.length ?? 0), 0);
console.log('packed:', Object.fromEntries(['agent-index', 'agent-items', 'agent-text', 'agent-pictures', 'agent-files', 'agent-duplicates'].map((p) => [p, `${drime.entries.filter((e) => e.name.startsWith(p) && e.data).length} files, ${Math.round(size(p) / 1000)} KB`])));
const s = await Server.start({ drime });

const workerd = readdirSync('/proc').filter((p) => /^\d+$/.test(p)).filter((p) => {
  try { const t = readFileSync(`/proc/${p}/stat`, 'utf8'); return t.includes('(workerd)') && t.split(') ')[1]!.split(' ')[1] === String(process.pid); } catch { return false; }
});
const cpu = () => workerd.reduce((n, p) => n + readdirSync(`/proc/${p}/task`).reduce((m, t) => {
  try { return m + Number(readFileSync(`/proc/${p}/task/${t}/schedstat`, 'utf8').split(' ')[0]); } catch { return m; }
}, 0), 0) / 1e6;
const memory = () => workerd.reduce((n, p) => n + Number(/VmRSS:\s+(\d+)/.exec(readFileSync(`/proc/${p}/status`, 'utf8'))![1]), 0) / 1000;

const idle = memory();
async function measure(what: string, work: () => Promise<unknown>) {
  drime.seen = [];
  const c = cpu(), t = performance.now(), note = await work();
  console.log(`${what.padEnd(52)} CPU ${(cpu() - c).toFixed(1).padStart(7)} ms   ${String(drime.seen.length).padStart(3)} requests   ${(performance.now() - t).toFixed(0).padStart(5)} ms   memory +${(memory() - idle).toFixed(0)} MB  ${note ?? ''}`);
}
const call = (name: string, args = {}) => async () => { const r = await s.call(name, args); return r.error ? r.text : [r.json.total !== undefined && `total ${r.json.total}`, r.json.next_cursor && 'more', r.json.note].filter(Boolean).join(', '); };
async function all(name: string, args: Record<string, unknown>) {
  let cursor: string | undefined;
  for (let n = 1; ; n++) {
    let next: string | undefined;
    await measure(`  ${name} ${JSON.stringify(args)} #${n}`, async () => { const r = await s.ok(name, cursor ? { ...args, cursor } : args); next = r.items.length < 50 ? r.next_cursor : undefined; return `${r.items.length} items ${r.next_cursor ? 'more' : ''}`; });
    if (!(cursor = next)) return;
  }
}

for (let n = 0; n < 60; n++) await (await s.fetch('/api/info')).text();   // compiled code, as on a server in use
await measure('60 × routing only (GET /api/info)', async () => { for (let n = 0; n < 60; n++) await (await s.fetch('/api/info')).text(); });
await measure('60 × server/discover (Worker and Durable Object)', async () => { for (let n = 0; n < 60; n++) await (await s.rpc('server/discover')).text(); });
await s.later(61_000);
await s.crash();
console.log('after a pause (nothing in memory):');
await measure('  library_stats', call('library_stats'));
await measure('  search_photos, newest 50', call('search_photos'));
await measure('  search_photos, a month', call('search_photos', { from: '2020-07', to: '2020-07' }));
await measure('  search_photos, largest', call('search_photos', { sort: 'largest' }));
await s.crash();
console.log('nothing in memory, the whole library:');
await all('search_photos', { type: 'video', min_bytes: 6_199_500 });
await measure('  the same again', call('search_photos', { type: 'video', min_bytes: 6_199_500 }));
await s.crash();
console.log('nothing in memory, the whole library with recognised text:');
await all('search_photos', { text: 'birthday museum letter snow train garden receipt mountain music street friends dinner beach coffee zebra' });
await measure('  the same again', call('search_photos', { text: 'birthday museum letter snow train garden receipt mountain music street friends dinner beach coffee zebra' }));
await measure('find_duplicates', call('find_duplicates'));
await measure('storage_report', call('storage_report'));
const ids = (await s.ok('search_photos', { limit: 200 })).items.map((i: any) => i.id);
await s.fresh();
await measure('get_photo_files, 50 items', call('get_photo_files', { ids: ids.slice(0, 50) }));
await measure('set_favorite, 200 items', call('set_favorite', { ids, favorite: true }));
await s.crash();
await measure('set_favorite after a pause', call('set_favorite', { ids: ids.slice(0, 50), favorite: false }));

const big = new Uint8Array(100_000_000), f = (await s.ok('get_photo_files', { ids: [ids[0]] })).items[0].files[0];
s.drime.trouble = (_, u) => (u.pathname.includes('/download/') ? new Response(null, { status: 302, headers: { location: 'https://x.r2.cloudflarestorage.com/big' } }) as any : u.host.includes('r2') ? new Response(big, { headers: { 'content-length': String(big.length) } }) as any : undefined);
await measure('download of 100 MB', async () => { const r = await s.fetch(f.url); let n = 0; for await (const x of r.body as any) n += x.length; return `${r.status}, ${n / 1e6} MB`; });
await s.stop();

// What stays in memory, counted by Node after a garbage collection: the same code, only not inside workerd
const real = globalThis.fetch;
globalThis.fetch = (async (url: any, init: any = {}) => {
  const r = await drime.handle({ url: String(url), method: init.method ?? 'GET', headers: new Headers(init.headers) } as any);
  return new globalThis.Response(r.body as any, { status: r.status, headers: Object.fromEntries(r.headers) });
}) as any;
drime.trouble = undefined;
const now = () => { for (let n = 0; n < 3; n++) (globalThis as any).gc(); const m = process.memoryUsage(); return (m.heapUsed + m.external) / 1e6; };
const before = now();
const catalog = new Catalog({ id: FOLDER, hash: 'folder-hash' });
const fresh = () => new Drime(TOKEN);
const v = await catalog.view(fresh());
for (const [n, x] of v.index.shards.entries()) { const d = fresh(); await catalog.items(d, v, n); await catalog.texts(d, x); await catalog.files(d, x); }
console.log(`the whole library read once, still in memory: ${(now() - before).toFixed(1)} MB of 128`);
globalThis.fetch = real;
