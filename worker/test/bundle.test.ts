// The file the app uploads into the user's Cloudflare account runs, and says which upload it is.
import assert from 'node:assert/strict';
import { readFile } from 'node:fs/promises';
import { after, test } from 'node:test';
import { Miniflare } from 'miniflare';

const file = await readFile(new URL('../../Resources/agent-server.js', import.meta.url), 'utf8');
const about = JSON.parse(/^\/\/ about: (\{.*\})$/m.exec(file)![1]!);
const SECRET = 'S'.repeat(43);
const mf = new Miniflare({ workers: [{ config: {
  name: 'homeroll-agents', compatibilityDate: about.compatibility_date,
  manifest: { mainModule: 'index.js', modules: { 'index.js': { type: 'esm', contents: file } } },
  env: {
    CONNECTION: { type: 'durable-object', worker: 'homeroll-agents', exportName: 'Connection' },
    SETUP_SECRET: { type: 'text', value: SECRET }, SETUP_ID: { type: 'text', value: 'upload-1' }, BUILD: { type: 'text', value: about.build },
  },
  exports: { Connection: { type: 'durable-object', storage: 'sqlite' } },
} }] });
after(() => mf.dispose());
const call = (method: string, path: string, body?: unknown) =>
  mf.dispatchFetch(`https://homeroll-agents.example.workers.dev${path}`, { method, body: body ? JSON.stringify(body) : undefined });

test('says what it is', async () => {
  assert.deepEqual(await (await call('GET', '/api/info')).json(), { service: 'homeroll-agents', api: 1, drime_sign_in: true, setup_id: 'upload-1', build: about.build });
  assert.deepEqual(about.migrations, [{ tag: 'v1', new_sqlite_classes: ['Connection'] }]);
});

test('its setup secret gives keys, another one does not', async () => {
  assert.equal((await call('POST', '/api/setup', { secret: 'something else, long enough' })).status, 403);
  const r = await call('POST', '/api/setup', { secret: SECRET });
  assert.equal(r.status, 200);
  const k: any = await r.json();
  assert.equal(k.mcp_url, 'https://homeroll-agents.example.workers.dev/mcp');
  assert.match(k.access_key, /^hrk_/);
});

test('readable and with its licence', () => {
  assert.match(file, /All rights reserved/);
  assert.doesNotMatch(file, /General Public License/);
  assert.ok(file.split('\n').length > 2000, 'not minified');
  assert.doesNotMatch(file, /\/home\/|\/tmp\/|\/Users\/|sourceMappingURL/);
});
