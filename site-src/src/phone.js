// The phone: a plain slab of aluminium and glass. Its screen shows pictures of the real app (website pictures of the simulator).
import * as T from 'three';

// where the photos are on the first screenshot, in parts of its width and height; filled in from the picture itself
export { SCREEN } from './screen.js';
import { SCREEN } from './screen.js';

// the proportions of a current iPhone: 71.5 mm wide with a screen of 65 mm, a thin black border, a rounded metal frame
const RATIO = SCREEN.width / SCREEN.height, SH = .965, SW = SH * RATIO, BORDER = .0105, FRAME = .0125, RADIUS = .0695, D = .054;

function rounded(w, h, r) {
  const s = new T.Shape(), x = w / 2, y = h / 2, k = r * .36; // a little squarer than a circle
  s.moveTo(-x + r, -y); s.lineTo(x - r, -y); s.bezierCurveTo(x - k, -y, x, -y + k, x, -y + r); s.lineTo(x, y - r); s.bezierCurveTo(x, y - k, x - k, y, x - r, y);
  s.lineTo(-x + r, y); s.bezierCurveTo(-x + k, y, -x, y - k, -x, y - r); s.lineTo(-x, -y + r); s.bezierCurveTo(-x, -y + k, -x + k, -y, -x + r, -y); return s;
}
const shared = 'varying vec3 vN, vP; varying vec2 vU; void main() { vec4 p = modelViewMatrix * vec4(position, 1.); vN = normalize(normalMatrix * normal); vP = p.xyz; vU = uv; gl_Position = projectionMatrix * p; }';

export class Phone {
  constructor(shots) {
    this.group = new T.Group();
    const w = SW + (BORDER + FRAME) * 2, h = SH + (BORDER + FRAME) * 2, r = RADIUS + BORDER + FRAME, B = .0105;
    // brushed metal under a bright room: light bands that wander over the curve of the edge as the phone turns
    const metal = new T.ShaderMaterial({ vertexShader: shared.replace('vU = uv;', 'vU = position.xy;'), fragmentShader: /* glsl */`varying vec3 vN, vP; varying vec2 vU;
      void main() { vec3 n = normalize(vN), v = normalize(vP), q = reflect(v, n);
        vec3 c = mix(vec3(.43, .49, .43), vec3(.78, .84, .775), smoothstep(-.9, .7, q.y + q.z * .35));
        c += vec3(.95, 1., .95) * (smoothstep(.22, .0, abs(q.x * .8 + q.y * .35 - .52)) * .34 + smoothstep(.16, .0, abs(q.x + .62)) * .22);
        c = mix(c, vec3(.97, 1., .975), pow(1. - max(0., dot(-v, n)), 4.) * .55);
        // the thin lines of the antennas
        float a = min(abs(abs(vU.y) - .407), abs(abs(vU.x) - .150)); a = step(${(SW / 2).toFixed(4)}, max(abs(vU.x), abs(vU.y) - ${((SH - SW) / 2).toFixed(4)})) * (1. - smoothstep(.0012, .0020, a));
        gl_FragColor = vec4(mix(c, vec3(.60, .66, .60), a * .7), 1.); }` });
    const body = new T.Mesh(new T.ExtrudeGeometry(rounded(w - B * 2, h - B * 2, r - B), { depth: D - B * 2, bevelEnabled: true, bevelThickness: B, bevelSize: B, bevelSegments: 8, curveSegments: 28 }), metal);
    body.position.z = B - D; this.group.add(body);
    // buttons: action and volume on the left, side button and camera control on the right
    const key = (x, y, len, out) => { const s = new T.Mesh(new T.CapsuleGeometry(.0085, len - .017, 6, 14), metal); s.scale.x = .42; s.position.set(Math.sign(x) * (w / 2 - .0016 + out), y, -D / 2); this.group.add(s); };
    key(-1, .292, .036, .0012); key(-1, .214, .068, .0012); key(-1, .132, .068, .0012); key(1, .188, .106, .0012); key(1, -.118, .078, -.0018);
    const face = new T.Mesh(new T.ShapeGeometry(rounded(SW + BORDER * 2, SH + BORDER * 2, RADIUS + BORDER), 28), new T.MeshBasicMaterial({ color: 0x030403 })); face.position.z = .0008; this.group.add(face);
    this.u = { a: { value: shots[0] }, b: { value: shots[1] ?? shots[0] }, k: { value: 0 }, on: { value: 0 }, slide: { value: 0 }, empty: { value: 0 }, size: { value: new T.Vector2(SW, SH) } };
    this.shots = shots;
    this.screen = new T.Mesh(new T.PlaneGeometry(SW, SH), new T.ShaderMaterial({ uniforms: this.u, vertexShader: shared, fragmentShader: /* glsl */`
      uniform sampler2D a, b; uniform float k, on, empty; uniform vec2 size; varying vec3 vN, vP; varying vec2 vU;
      void main() { vec2 p = (vU - .5) * size, q = abs(p) - size * .5 + ${RADIUS.toFixed(4)}; float d = length(max(q, 0.)) + min(max(q.x, q.y), 0.) - ${RADIUS.toFixed(4)};
        if (d > 0.) discard;
        // the next picture opens out of the middle, like a photo in the app
        float s = mix(.34, 1., k); vec2 v = (vU - vec2(.5, mix(.55, .5, k))) / s + .5; vec2 m = abs(v - .5) - .5;
        vec3 c = texture2D(a, vU).rgb; float inside = step(max(m.x, m.y), 0.) * smoothstep(0., .25, k);
        c = mix(mix(c, vec3(1.), k * .25), texture2D(b, v).rgb, inside);
        c = mix(vec3(1.), c, on);
        vec2 i = abs(p - vec2(0., size.y * .4628)) - vec2(size.x * .1565 - size.y * .0212, 0.); float isle = length(max(i, 0.)) - size.y * .0212;
        c *= smoothstep(-.0008, .0008, isle);
        vec3 r = reflect(normalize(vP), normalize(vN)); c += smoothstep(.10, .0, abs(r.x + r.y * .55 + .42)) * .07;
        gl_FragColor = vec4(c, 1.); }` }));
    this.screen.position.z = .0014; this.group.add(this.screen);
  }
  cell(k, v) { const c = SCREEN.cells[k]; return this.group.localToWorld(v.set((c.x + c.w / 2 - .5) * SW, (.5 - c.y - c.w * RATIO / 2) * SH, .004)); }
  cellSize(k) { return SCREEN.cells[k].w * SW * this.group.scale.x; }
  show(on, step) {
    const n = this.shots.length, i = Math.min(n - 1, Math.floor(step)), j = Math.min(n - 1, i + 1), last = step >= 2;
    this.u.on.value = on; this.u.a.value = this.shots[last ? 2 : i]; this.u.b.value = this.shots[last ? 0 : j]; this.u.k.value = Math.min(1, step - i);
  }
  empty(k) { this.u.empty.value = k; }
}
