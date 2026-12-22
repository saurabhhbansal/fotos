// The server as it is, plus what only a test needs: another time, and losing the memory.
import worker, { Connection as Real } from '../src/index.ts';

const now = Date.now.bind(Date);
let shift = 0;
Date.now = () => now() + shift;

export class Connection extends Real {
  crash() { this.ctx.abort('test'); }
  alarmNow() { return this.alarm(); }
  sql(q: string) { return this.ctx.storage.sql.exec(q).toArray(); }
  dump() {
    return JSON.stringify(['connection', 'links', 'attempts', 'signin'].map((t) => this.ctx.storage.sql.exec(`SELECT * FROM ${t}`).toArray()));
  }
}

export default {
  async fetch(r: Request, env: any, ctx: ExecutionContext) {
    const url = new URL(r.url);
    if (!url.pathname.startsWith('/__test/')) return worker.fetch!(r as any, env, ctx);
    const o = env.CONNECTION.get(env.CONNECTION.idFromName('connection'));
    switch (url.pathname) {
      case '/__test/later': shift += Number(url.searchParams.get('ms')); break;
      case '/__test/crash': try { await o.crash(); } catch { /* that is the point */ } break;
      case '/__test/alarm': await o.alarmNow(); break;
      case '/__test/sql': return Response.json(await o.sql(await r.text()));
      case '/__test/dump': return new Response(await o.dump());
    }
    return new Response('ok');
  },
};
