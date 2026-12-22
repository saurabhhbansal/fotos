// One scene for the whole page: the icon's flower opens, the photos behind it become the library, the library becomes the
// app, the originals move into the glass, an assistant finds some, and the flower closes again. Scrolling is the timeline.
import * as T from 'three';
import { Flower } from './glass.js';
import { Tiles, KINDS } from './tiles.js';
import { Phone, SCREEN } from './phone.js';

T.ColorManagement.enabled = false;
const base = new URL('.', import.meta.url), file = (n) => new URL('img/' + n, base).href;
const still = { matches: false };
const clamp = (x, a = 0, b = 1) => Math.min(b, Math.max(a, x)), mix = (a, b, k) => a + (b - a) * k;
const ease = (a, b, x) => { const k = clamp((x - a) / (b - a)); return k * k * k * (k * (6 * k - 15) + 10); };
const out = (k) => 1 - (1 - clamp(k)) ** 4;
const spring = (k) => k <= 0 ? 0 : 1 - Math.exp(-5.2 * k) * Math.cos(5.4 * k);
const rand = (i, s = 0) => { const v = Math.sin(i * 127.1 + s * 311.7) * 43758.5453; return v - Math.floor(v); };

export async function start(canvas, { onReady }) {
  const gl = new T.WebGLRenderer({ canvas, antialias: true, alpha: false, powerPreference: 'high-performance' });
  gl.outputColorSpace = T.LinearSRGBColorSpace; gl.autoClear = false; gl.setClearColor(0xffffff, 1);
  const small = Math.min(innerWidth, innerHeight) < 600;
  const load = (n) => new T.TextureLoader().loadAsync(file(n)).then((t) => {
    t.colorSpace = T.NoColorSpace; t.anisotropy = Math.min(8, gl.capabilities.getMaxAnisotropy()); t.generateMipmaps = true; t.minFilter = T.LinearMipmapLinearFilter; return t; });
  const flower = new Flower();
  const camera = new T.PerspectiveCamera(30, 1, 0.05, 60); camera.position.z = 7;
  const world = new T.Scene(); world.add(flower.shade);

  // ---- targets: what lies behind the glass, how it is bent, how it is tinted
  const depth = new T.DepthTexture(1, 1, T.UnsignedIntType);
  const back = new T.WebGLRenderTarget(1, 1, { samples: 4, depthTexture: depth });
  const bend = new T.WebGLRenderTarget(1, 1, { type: T.HalfFloatType, depthBuffer: false });
  const tint = new T.WebGLRenderTarget(1, 1, { samples: 4, depthBuffer: false });
  flower.depth = depth;
  const screen = new T.Scene(), quad = new T.Mesh(new T.PlaneGeometry(2, 2), new T.ShaderMaterial({
    uniforms: { back: { value: back.texture }, bend: { value: bend.texture }, tint: { value: tint.texture }, aspect: { value: 1 }, glass: { value: 0 } },
    depthTest: false, depthWrite: false, vertexShader: 'varying vec2 u; void main() { u = uv; gl_Position = vec4(position.xy, 0., 1.); }',
    fragmentShader: /* glsl */`uniform sampler2D back, bend, tint; uniform float aspect, glass; varying vec2 u;
      void main() { if (glass < .5) { gl_FragColor = vec4(texture2D(back, u).rgb, 1.); return; } vec2 o = texture2D(bend, u).xy * vec2(1. / aspect, 1.);
        vec3 c = vec3(texture2D(back, u + o * .93).r, texture2D(back, u + o).g, texture2D(back, u + o * 1.07).b);
        gl_FragColor = vec4(c * texture2D(tint, u).rgb, 1.); }` }));
  quad.frustumCulled = false; screen.add(quad);

  // ---- the white tile of the icon, for the end
  const plate = new T.Mesh(new T.PlaneGeometry(4, 4), new T.ShaderMaterial({ transparent: true, depthWrite: false, uniforms: { a: { value: 0 } },
    vertexShader: 'varying vec2 p; void main() { p = position.xy; gl_Position = projectionMatrix * modelViewMatrix * vec4(position, 1.); }',
    fragmentShader: /* glsl */`uniform float a; varying vec2 p;
      float sq(vec2 p, float r) { vec2 q = abs(p) / r; return (pow(pow(q.x, 5.) + pow(q.y, 5.), .2) - 1.) * r; }
      void main() { float d = sq(p, 1.13), s = exp(-max(0., sq(p + vec2(0., .11), 1.10)) * 5.5);
        float in_ = clamp(.5 - d / fwidth(d), 0., 1.); vec3 face = mix(vec3(.905, .907, .92), vec3(1.), smoothstep(-1.25, .8, p.y));
        face = mix(face, vec3(1.), smoothstep(.03, .0, -d));
        gl_FragColor = vec4(mix(vec3(.10, .30, .16), face, in_), mix(s * .20, 1., in_) * a); }` }));
  plate.renderOrder = -1; world.add(plate);

  // ---- photos
  const WC = 19, WR = 16, N = WC * WR;
  const [atlas, ...shots] = await Promise.all([load(small ? 'photos-s.webp' : 'photos.webp'), ...SCREEN.shots.map(load)]);
  const tiles = new Tiles(N, atlas); world.add(tiles.mesh);
  const phone = new Phone(shots); world.add(phone.group);
  // the app's grid first: the photos nearest to the viewer are the ones on the phone, in the order of the real screenshot
  const order = [...Array(N).keys()].sort((a, b) => dist(a) - dist(b)), slot = new Int16Array(N).fill(-1);
  function dist(i) { const c = i % WC - (WC - 1) / 2, r = Math.floor(i / WC); return Math.abs(r - 3) * 1.2 + Math.abs(c); }
  SCREEN.cells.forEach((_, k) => { slot[order[k]] = k; });
  for (let i = 0; i < N; i++) tiles.kind[i] = slot[i] >= 0 ? SCREEN.cells[slot[i]].kind : ((i % WC) * 7 + Math.floor(i / WC) * 11 + 3) % KINDS;
  tiles.mesh.geometry.attributes.kind.needsUpdate = true;
  
  // ---- layout
  let W = 6, H = 3.75, tall = false, U = 1;
  // the room the words leave in each part, in the scene's own units: top, middle, height
  const free = {};
  function measure(h) {
    const at = (px) => (.5 - px / h) * H;
    for (const k of ['hero', 'app', 'space', 'ask', 'get']) {
      const pin = document.querySelector(`.${k} .pin`), c = pin.querySelector('.copy');
      const a = k === 'get' ? 66 : c.offsetTop + c.offsetHeight + 18, b = k === 'get' ? c.offsetTop - 24 : pin.offsetHeight - 16;
      free[k] = { top: at(a), mid: at((a + b) / 2), h: Math.max(.3, (b - a) / h * H) };
    }
  }
  function resize() {
    const w = canvas.clientWidth, h = canvas.clientHeight; if (!w || !h) return;
    const r = Math.min(devicePixelRatio || 1, small ? 2 : 1.75) * quality;
    gl.setPixelRatio(r); gl.setSize(w, h, false);
    const x = Math.round(w * r), y = Math.round(h * r);
    back.setSize(x, y); tint.setSize(x, y); bend.setSize(x, y);
    flower.size.set(x, y);
    camera.aspect = w / h; camera.updateProjectionMatrix(); quad.material.uniforms.aspect.value = w / h;
    H = 2 * 7 * Math.tan(Math.PI / 12); W = H * w / h; tall = w / h < 0.85; U = tall ? clamp(W / 2.0, .7, 1.25) : clamp(W / 6, .72, 1.12);
    measure(h);
  }
  let quality = 1;

  // ---- the timeline
  const parts = [...document.querySelectorAll('[data-scene]')];
  let t = 0, seen = 0, born = 0, was = 0, px = 0, py = 0, mx = 0, my = 0;
  function place() {
    const y = scrollY, v = innerHeight;
    for (let k = parts.length - 1; k >= 0; k--) {
      const a = parts[k].offsetTop; if (y < a && k) continue;
      const hold = Math.max(1, parts[k].offsetHeight - v), next = k + 1 < parts.length ? parts[k + 1].offsetTop : a + parts[k].offsetHeight;
      return y <= a + hold ? k + .5 * clamp((y - a) / hold) : k + .5 + .5 * clamp((y - a - hold) / Math.max(1, next - a - hold));
    }
    return 0;
  }

  // ---- the petals
  const F = {}; // where the flower is: centre, size, turn; how far the petals are out, bent, faded
  function flowerAt(k, now) {
    switch (k) {
      case 'hero': { const f = free.hero, s = Math.min(tall ? .80 * U : 1.2 * Math.min(1, U), f.h / 2); return [0, f.top - s - (f.h - 2 * s) * .38, 0, s, 0, 0, 0, 0]; }
      case 'open': return [0, -.1, 6.4, 1.5 * U, 1.1, 1.05, -.65, 0];
      case 'glass': return tall ? [-.235 * W, free.space.mid, 0, .50 * U * snug(), 0, .02, 0, .36] : [.045 * W, 0, 0, .98 * U, 0, .02, 0, .36];
      case 'burst': return [0, -.3, 2.6, 1.5 * U, -.9, 2.6, .5, 0];
      case 'large': return tall ? [.22 * W, -1.75, -1, 1.3 * U, now * .05, .10, 0, .30] : [.50 * W, -.05, -1, 2.2 * U, now * .05, .10, 0, .16];
      case 'icon': return [0, free.get.mid, 0, Math.min((tall ? .50 : .62) * U, free.get.h / 2.55), 0, 0, 0, 0];
    }
  }
  const snug = () => Math.min(1, free.space.h / (.44 * Math.min(1.1, U) * 2.98));
  const lerpAll = (a, b, k) => a.map((v, i) => mix(v, b[i], k));
  function flowerNow(now, i) {
    const d = i * .012; // one petal after the other
    let s = flowerAt('hero', now);
    if (t > .08) s = lerpAll(s, flowerAt('open', now), ease(.08 + d, .86 + d, t));
    if (t > 2.45) s = lerpAll(s, flowerAt('glass', now), ease(2.45 + d, 2.92 + d, t));
    if (t > 3.52) s = lerpAll(s, flowerAt('burst', now), ease(3.52 + d, 3.95 + d, t));
    if (t > 4.5) s = lerpAll(s, flowerAt('large', now), ease(4.5 + d, 4.95 + d, t));
    if (t > 5.45) s = lerpAll(s, flowerAt('icon', now), ease(5.45 + d, 5.92 + d, t));
    return s;
  }
  const hot = new Float32Array(8);
  function petals(now) {
    const life = (now - born) / 1000, sec = now / 1000, rest = still.matches;
    const calm = 1 - ease(.0, .3, t) + ease(5.9, 6, t);
    flower.lamp.value.set(mx * .35, my * .25);
    let front = false;
    for (const p of flower.petals) {
      const i = p.i, s = flowerNow(sec, i);
      const b = rest ? 1 : spring((life - .15 - i * .07) / 1.5), a = -i * Math.PI / 4 - s[4] + (1 - b) * -1.1;
      const breath = rest ? 0 : Math.sin(sec * .9 + i * .8) * .018 * calm;
      // the petal under the pointer leans back
      const w = calm > .5 ? pointerOn(i, s) : 0; hot[i] += (w - hot[i]) * .12;
      const o = p.o, size = s[3] * mix(.25, 1, b) * (1 + hot[i] * .035);
      const rad = s[5] + hot[i] * .035;
      o.position.set(s[0] + Math.sin(-a) * rad * s[3], s[1] + Math.cos(-a) * rad * s[3], s[2] + (1 - b) * .8 + hot[i] * .12);
      o.rotation.set(s[6] + (1 - b) * 1.35 + breath - hot[i] * .16 + my * .07 * calm, mx * .09 * calm, a);
      o.scale.setScalar(Math.max(size, 1e-4)); o.visible = s[2] < 6.2;
      front ||= o.visible;
      p.pale.value = s[7]; p.closed.value = (1 - smooth(.01, .07, s[5])) * b; p.glow.value = hot[i];
      const m = flower.shadows[i];
      m.position.set(o.position.x * 1.0 + .03, o.position.y - .13 * s[3], s[2] - .5); m.rotation.set(0, 0, a); m.scale.setScalar(size * 1.13);
      m.visible = Math.abs(s[2]) < 1.5; m.material.uniforms.amount.value = (.26 * b) * (1 - s[7]) * (1 - ease(.1, .4, t) + ease(2.8, 3, t) * (1 - ease(3.5, 3.7, t)));
    }
    flower.group.visible = front;
    const e = ease(5.62, 5.98, t); plate.visible = e > 0; const q = flowerAt('icon', sec);
    plate.position.set(q[0], q[1] * 7.45 / 7, -.45); plate.scale.setScalar(q[3] * 1.06 * mix(.7, 1, e)); plate.material.uniforms.a.value = e;
  }
  function pointerOn(i, s) {
    const x = px * W / 2 - s[0], y = py * H / 2 - s[1], r = Math.hypot(x, y) / s[3]; if (r < .1 || r > 1.02 || !pointed) return 0;
    let d = Math.atan2(x, y) - i * Math.PI / 4; d = Math.abs(Math.atan2(Math.sin(d), Math.cos(d))); return clamp(1 - d / .42);
  }
  let pointed = false;

  // ---- the photos, each in up to five places
  const P = new T.Vector3(), Q = new T.Quaternion(), A = new T.Vector3(), B = new T.Vector3(), qa = new T.Quaternion(), qb = new T.Quaternion(), eu = new T.Euler();
  const flat = new T.Quaternion().setFromEuler(new T.Euler(-Math.PI / 2 + .46, 0, 0));
  const chosen = new Float32Array(N), want = new Int8Array(N).fill(-1); let wantCount = 0;
  function photos(now, dt) {
    const sec = now / 1000, gap = .98, run = still.matches ? 0 : t * 1.6 + sec * .035;
    phone.group.updateMatrixWorld();
    for (let i = 0; i < N; i++) {
      const c = i % WC - (WC - 1) / 2, r = Math.floor(i / WC), k = slot[i], d = rand(i), e = rand(i, 1);
      let size = 0, white = 0, corner = .045, gloss = 0, lift = 0;
      Q.identity(); P.set(0, 0, -9);
      if (t < 2.4) {
        // the library: rows by date, up to the horizon
        const depthOf = ((r * gap - run) % (WR * gap) + WR * gap) % (WR * gap), far = depthOf / (WR * gap);
        A.set(c * .9, -1.36, 3.6 - depthOf); qa.copy(flat);
        const in_ = ease(.28 + far * .12 + d * .06, .76 + far * .10 + d * .14, t);
        P.set(mix((d - .5) * .3, A.x, in_), mix(-.2 + (e - .5) * .3, A.y, in_) + Math.sin(in_ * Math.PI) * (.55 + d * .8), mix(-8, A.z, in_));
        eu.set((1 - in_) * (d - .5) * 5, (1 - in_) * (e - .5) * 5, 0); Q.setFromEuler(eu).slerp(qa, in_);
        size = .86 * in_; gloss = (1 - in_) * .7; white = smooth(.80, .98, far) + (1 - smooth(0, .05, far));
        // into the phone, or away
        const go = ease(1.5 + d * .12, 1.88 + d * .14, t);
        if (go > 0) {
          if (k >= 0) {
            phone.cell(k, B); phone.group.getWorldQuaternion(qb);
            P.lerp(B, go); P.z += Math.sin(go * Math.PI) * (1.1 + d); P.y += Math.sin(go * Math.PI) * .5;
            Q.slerp(qb, go); size = mix(size, phone.cellSize(k), go); corner = mix(corner, .0, go); lift = go; white *= 1 - go;
            if (t > 2.14) size = 0;
          } else { P.y -= go * go * 1.6; P.z -= go * 3; size *= 1 - go; }
        }
      } else if (t < 4.98) {
        if (k >= 0 && k < 8 && t < 4) {
          // the originals: out of the phone, into the glass
          const s = flowerNow(sec, k % 8), a = -(k % 8) * Math.PI / 4 - s[4], ring = .71;
          const go = ease(2.94 + (k % 8) * .028, 3.20 + (k % 8) * .028, t);
          phone.cell(k, B); phone.group.getWorldQuaternion(qb);
          A.set(s[0] + Math.sin(-a) * ring * s[3], s[1] + Math.cos(-a) * ring * s[3], s[2] - .16);
          P.copy(B).lerp(A, go); P.z += Math.sin(go * Math.PI) * 1.2; P.y += Math.sin(go * Math.PI) * .35;
          eu.set(0, Math.sin(go * Math.PI) * -.9, 0); qa.setFromEuler(eu); Q.copy(qb).slerp(qa, go);
          size = mix(phone.cellSize(k), .45 * s[3], go) * (t > 2.92 ? 1 : 0); corner = mix(0, .16, go); lift = 1; gloss = Math.sin(go * Math.PI);
        }
        // the field an assistant looks through
        const in_ = ease(3.55 + d * .14, 3.88 + d * .14, t);
        if (in_ > 0) {
          const off = ease(4.52 + d * .1, 4.8 + d * .16, t);
          const X = c * 1.06 + (e - .5) * .16 + Math.sin(sec * .12 + r) * .12, Y = (r - (WR - 1) / 2) * 1.06 + (d - .5) * .16 - .4;
          A.set(X, Y, -5.4 + d * 1.6);
          if (size > 0 || (k >= 0 && k < 8)) P.lerp(A, in_); else P.set(X * .3, Y * .3 - .6, -10).lerp(A, in_);
          eu.set((d - .5) * .3 * (2 - in_), (e - .5) * .4 * (2 - in_), 0); Q.slerp(qa.setFromEuler(eu), in_);
          size = mix(size, .94, in_) * (1 - off); corner = mix(corner, .06, in_); lift = 1;
          // above, where the words are, it fades into the page
          white = mix(white, clamp(mix(.50, 1, smooth(tall ? -2.6 : -2.8, tall ? -.5 : .15, Y)) + .1 * wantCount * (1 - 0)), in_);
          const target = want[i] >= 0 && t > 3.9 && t < 4.55 ? 1 : 0; chosen[i] += (target - chosen[i]) * (1 - Math.exp(-dt * 5.5));
          const h = chosen[i];
          if (h > .001 && row[i] !== undefined) {
            const n = wantCount, m = row[i], f = free.ask, w = tall ? Math.min(.74, W * .8 / Math.min(n, 2), f.h * .83 / Math.ceil(n / 2) - .07) : Math.min(1.12 * U, W * .8 / n, f.h * .84), kk = h * h * (3 - 2 * h);
            if (tall) B.set((m % 2 - (n > 1 ? .5 : 0)) * (w + .07), f.top * .83 - w / 2 - Math.floor(m / 2) * (w + .07), 1.2); else B.set((m - (n - 1) / 2) * (w + .13), f.top * .914 - w / 2 - (f.h * .914 - w) * .4, .6);
            B.x += mx * .05; P.lerp(B, kk); P.z += Math.sin(kk * Math.PI) * .8;
            Q.slerp(qa.setFromEuler(eu.set(-my * .05, mx * .08, 0)), kk); size = mix(size, w * (7 - B.z) / 7, kk); white *= 1 - kk; corner = mix(corner, .07, kk); gloss = Math.sin(kk * Math.PI);
          }
        }
      }
      tiles.put(i, P, Q, size < .05 ? 0 : size, clamp(white), corner, gloss, lift);
    }
    tiles.done(); tiles.mesh.visible = t > .1 && t < 4.98;
  }
  const smooth = (a, b, x) => { const k = clamp((x - a) / (b - a)); return k * k * (3 - 2 * k); };
  let row = {};
  function show(kinds) {
    // for each picture the copy that is nearest to the middle; the ones before go back to their place
    want.fill(-1); row = Object.assign({}, row); wantCount = kinds.length;
    kinds.forEach((kind, m) => {
      let best = -1, d = 1e9;
      for (let i = 0; i < N; i++) if (tiles.kind[i] === kind) { const v = Math.abs(i % WC - WC / 2) + Math.abs(Math.floor(i / WC) - 5) + (chosen[i] > .05 && row[i] !== m ? 50 : 0); if (v < d) { d = v; best = i; } }
      if (best >= 0) { want[best] = m; row[best] = m; }
    });
  }

  function phoneNow(sec) {
    const in_ = ease(1.42, 1.9, t), over = ease(2.5, 2.95, t), off = ease(3.5, 3.9, t);
    phone.group.visible = in_ > 0 && off < 1; if (!phone.group.visible) return;
    const one = tall ? [0, free.app.mid, Math.min(.68 * Math.min(1.1, U), free.app.h / 2.98)] : [.215 * W, 0, 1.0], two = tall ? [.25 * W, free.space.mid, .44 * Math.min(1.1, U) * snug()] : [.345 * W, 0, .84 * Math.min(1, U + .1)];
    const sway = still.matches ? 0 : Math.sin(sec * .6) * .02;
    phone.group.position.set(mix(one[0], two[0], over) + off * W * .6, mix(one[1], two[1], over) - (1 - in_) * 4.2, mix(0, -1.5, off));
    phone.group.scale.setScalar(mix(one[2], two[2], over) * 2.95);
    phone.group.rotation.set((1 - in_) * -.7 + my * .04 + sway, mix(-.62, -.24, in_) + mix(0, .06, over) + ease(2.0, 2.5, t) * .16 + off * .6 + mx * .07, (1 - in_) * .12);
    phone.show(t < 2.13 ? 0 : 1, t < 2.52 ? ease(2.20, 2.26, t) + ease(2.35, 2.41, t) : 2 + ease(2.56, 2.66, t));
    phone.empty(ease(2.94, 3.4, t));
  }

  // ---- frames
  let busy = false, slow = 0, frames = 0;
  function frame(now) {
    if (!busy) return;
    requestAnimationFrame(frame);
    const dt = Math.min(.1, (now - was) / 1000 || .016); was = now;
    const goal = place(); t = still.matches || api.jump ? goal : t + (goal - t) * (1 - Math.exp(-dt * 7)); if (Math.abs(goal - t) < 1e-5) t = goal;
    mx += ((still.matches ? 0 : px) - mx) * .05; my += ((still.matches ? 0 : py) - my) * .05;
    api.t = t; draw(now, dt);
    // too slow for this device: fewer pixels
    if (now - born > 2500 && quality > .55 && ++frames > 40) { slow = slow * .96 + dt * .04; if (slow > .028) { quality *= .8; frames = 0; slow = .016; resize(); } }
  }
  function draw(now, dt) {
    petals(now); phoneNow(now / 1000); photos(now, dt);
    gl.setRenderTarget(back); gl.setClearColor(0xffffff, 1); gl.clear(); gl.render(world, camera);
    if (flower.group.visible) {
      flower.bend.uniforms.strength.value = 1 - .72 * ease(2.85, 3.05, t) * (1 - ease(3.5, 3.6, t)) - .9 * ease(5.6, 5.9, t); // calm glass while the photos are in it
      flower.use('bend'); gl.setRenderTarget(bend); gl.setClearColor(0x000000, 0); gl.clear(); gl.render(flower.scene, camera);
      flower.use('colour'); gl.setRenderTarget(tint); gl.setClearColor(0xffffff, 1); gl.clear(); gl.render(flower.scene, camera);
    }
    quad.material.uniforms.glass.value = +flower.group.visible;
    gl.setRenderTarget(null); gl.clear(); gl.render(screen, camera);
    if (flower.group.visible) { flower.use('light'); gl.render(flower.scene, camera); }
  }
  const api = { t: 0, show, jump: false, clear: () => { want.fill(-1); wantCount = 0; } };
  addEventListener('resize', resize); resize();
  addEventListener('pointermove', (e) => { if (e.pointerType === 'touch') return; pointed = true; px = e.clientX / innerWidth * 2 - 1; py = 1 - e.clientY / innerHeight * 2; }, { passive: true });
  document.documentElement.addEventListener('pointerleave', () => { pointed = false; px = py = 0; });
  const run = () => { const on = !document.hidden && inView; if (on && !busy) { busy = true; was = performance.now(); requestAnimationFrame(frame); } else if (!on) busy = false; };
  let inView = true;
  new IntersectionObserver((e) => { inView = e[0].isIntersecting; run(); }).observe(canvas);
  document.addEventListener('visibilitychange', run);
  canvas.addEventListener('webglcontextlost', () => document.documentElement.classList.add('flat'));
  t = place(); born = performance.now() - (t > .05 ? 4000 : 0); draw(born, .016); run(); onReady?.();
  return api;
}
