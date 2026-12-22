// The Worker carries its own copy of the tool list, because Cloudflare copies only this folder. Both must be the same.
import { readFileSync } from 'node:fs';
const [ours, app] = ['../src/agent-tools.json', '../../Resources/agent-tools.json'].map((p) => readFileSync(new URL(p, import.meta.url), 'utf8'));
if (ours !== app) {
  console.error('worker/src/agent-tools.json differs from Resources/agent-tools.json. Copy the one that is right over the other.');
  process.exit(1);
}
console.log('Tool lists are the same.');
