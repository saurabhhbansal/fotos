// The app brings this server along (Resources/agent-server.js) and uploads it into the user's Cloudflare account.
// `npm run app-bundle` writes that file, `npm run check-app-bundle` fails if it is not what a fresh build gives.
import { execFileSync } from 'node:child_process';
import { createHash } from 'node:crypto';
import { mkdtempSync, readdirSync, readFileSync, rmSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';

const root = new URL('../', import.meta.url), target = new URL('../../Resources/agent-server.js', import.meta.url);
const read = (p) => readFileSync(new URL(p, root), 'utf8');

const dir = mkdtempSync(join(tmpdir(), 'homeroll-server-'));
let code;
try {
  execFileSync(process.execPath, [new URL('node_modules/wrangler/bin/wrangler.js', root).pathname, 'deploy', '--dry-run', '--outdir', dir],
    { cwd: root.pathname, stdio: ['ignore', 'ignore', 'inherit'], env: { ...process.env, WRANGLER_SEND_METRICS: 'false', WRANGLER_HIDE_BANNER: 'true' } });
  code = readFileSync(join(dir, 'index.js'), 'utf8').replace(/\n\/\/# sourceMappingURL=.*\s*$/, '\n');
} finally { rmSync(dir, { recursive: true, force: true }); }

// wrangler.jsonc: only comments on lines of their own
const config = JSON.parse(read('wrangler.jsonc').replace(/^\s*\/\/.*$/gm, ''));

// FNV-1a, 64 bit, over the sources: scripts/check-mcp.swift computes the same without Node and sees a forgotten build.
let sum = 0xcbf29ce484222325n;
for (const name of [...readdirSync(new URL('src/', root)).sort().map((f) => `src/${f}`), 'wrangler.jsonc']) {
  for (const b of Buffer.from(`${name}\n${read(name)}`)) sum = ((sum ^ BigInt(b)) * 0x100000001b3n) & 0xffffffffffffffffn;
}

const about = {
  build: createHash('sha256').update(code).update(config.compatibility_date).digest('hex').slice(0, 12),
  compatibility_date: config.compatibility_date,
  migrations: config.migrations,
  sources: sum.toString(16).padStart(16, '0'),
};
const file = `// Fotos agents: the server for AI assistants, in the user's own Cloudflare account.
// Copyright © 2026 Saurabh Bansal. All rights reserved. You may run it in your own Cloudflare account, for your own use with Fotos:
// https://github.com/saurabhhbansal/fotos/blob/main/LICENSE
// Source: https://github.com/saurabhhbansal/fotos/tree/main/worker
// Made by worker/scripts/app-bundle.mjs from worker/src. Do not edit it here.
// about: ${JSON.stringify(about)}
${code}`;

if (process.argv.includes('--check')) {
  let there = '';
  try { there = readFileSync(target, 'utf8'); } catch { /* missing */ }
  if (there !== file) {
    console.error('Resources/agent-server.js is not what worker/ builds now. Run `npm run app-bundle` in worker/ and commit the file.');
    process.exit(1);
  }
  console.log(`Resources/agent-server.js is up to date (build ${about.build}).`);
} else {
  writeFileSync(target, file);
  console.log(`Resources/agent-server.js written (build ${about.build}, ${Buffer.byteLength(file)} bytes).`);
}
