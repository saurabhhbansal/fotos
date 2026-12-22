// The phone: a plain slab of aluminium and glass. Its screen shows pictures of the real app (website pictures of the simulator).
import * as T from 'three';

// where the photos are on the first screenshot, in parts of its width and height; filled in from the picture itself
export { SCREEN } from './screen.js';
import { SCREEN } from './screen.js';

const RATIO = SCREEN.width / SCREEN.height, SH = .965, SW = SH * RATIO, RIM = .019, RADIUS = .075;

function rounded(w, h, r) {
  const s = new T.Shape(), x = w / 2, y = h / 2, k = r * .36; // a little squarer than a circle
  s.moveTo(-x + r, -y); s.lineTo(x - r, -y); s.bezierCurveTo(x - k, -y, x, -y + k, x, -y + r); s.lineTo(x, y - r); s.bezierCurveTo(x, y - k, x - k, y, x - r, y);
  s.lineTo(-x + r, y); s.bezierCurveTo(-x + k, y, -x, y - k, -x, y - r); s.lineTo(-x, -y + r); s.bezierCurveTo(-x, -y + k, -x + k, -y, -x + r, -y); return s;
}
const shared = 'varying vec3 vN, vP; varying vec2 vU; void main() { vec4 p = modelViewMatrix * vec4(position, 1.); vN = normalize(normalMatrix * normal); vP = p.xyz; vU = uv; gl_Position = projectionMatrix * p; }';

export class Phone {
  constructor(shots) {
    this.group = new T.Group();
    const w = SW + RIM * 2, h = SH + RIM * 2, r = RADIUS + RIM, D = .036;
    const body = new T.Mesh(new T.ExtrudeGeometry(rounded(w, h, r), { depth: D, bevelEnabled: true, bevelThickness: .008, bevelSize: .007, bevelSegments: 5, curveSegments: 20 }),
      new T.ShaderMaterial({ vertexShader: shared, fragmentShader: /* glsl */`varying vec3 vN, vP; varying vec2 vU;
        void main() { vec3 n = normalize(vN), r = reflect(normalize(vP), n); float l = .5 + .5 * r.y;
          vec3 c = mix(vec3(.50, .58, .52), vec3(.97, 1., .975), smoothstep(.15, .85, l)); c = mix(c, vec3(1.), smoothstep(.55, .95, abs(r.x)) * .55); c *= .80 + .2 * smoothstep(-.2, .8, n.z + n.y);
          gl_FragColor = vec4(c, 1.); }` }));
    body.position.z = -D - .008; this.group.add(body);
    const face = new T.Mesh(new T.ShapeGeometry(rounded(w - .006, h - .006, r - .003), 20), new T.MeshBasicMaterial({ color: 0x050706 })); face.position.z = .0006; this.group.add(face);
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
