// The eight petals of the app's icon, as glass: they bend what is behind them, tint it like the icon does, and catch light.
import * as T from 'three';

// measured in Resources/Assets.xcassets/AppIcon: each petal's colour, and how much lighter the icon is where a petal and
// the next one overlap than the two colours laid over each other
const TINT = ['#bcf5a2', '#aff67c', '#78db51', '#5fbf5c', '#176d2c', '#4db44e', '#3ca83f', '#8edc7d'];
const OVER = [[0.91, 0.95, 0.91], [1.26, 1.03, 1.42], [1.08, 1.07, 0.78], [3.05, 1.51, 2.56], [1.94, 1.47, 1.79], [0.93, 1.05, 1.32], [1.9, 1.21, 1.87], [0.91, 0.97, 0.88]];
// a petal: two round ends and the sides between them; the upright ones, and the slimmer ones on the diagonals
const SHAPES = [{ inner: .075, wide: .298, cap: .331, tip: .327, p: 1.8, q: .55 }, { inner: .084, wide: .282, cap: .331, tip: .42, p: 2, q: .6 }];

/** One petal along +y, from its inner end to 1 */
function petal({ inner, wide, cap, tip, p, q }) {
  const A = 112, R = 22, mid = [], edge = [], low = inner + tip;
  const width = (y) => y > 1 - cap ? wide * Math.pow(Math.max(0, 1 - ((y - 1 + cap) / cap) ** 2.15), 1 / 2.15)
    : y < low ? wide * Math.pow(Math.max(0, 1 - ((low - y) / tip) ** p), q) : wide;
  for (let k = 0; k < A; k++) {
    const a = k / A * Math.PI * 2, s = (1 - Math.cos(a)) / 2, y = inner + s * (1 - inner); // evenly around both ends
    edge.push([Math.sign(Math.sin(a)) * width(y), y]); mid.push(Math.min(.70, Math.max(.37, y)));
  }
  const pos = [], thick = [], rim = [], idx = [];
  const depth = (p) => 0.085 * Math.pow(Math.max(0, 1 - p ** 5), 0.5);
  for (const side of [1, -1]) {
    const base = pos.length / 3;
    for (let r = 0; r <= R; r++) {
      const p = Math.sin(Math.PI / 2 * r / R);
      for (let k = 0; k < A; k++) {
        const [x, y] = edge[k];
        pos.push(x * p, mid[k] + (y - mid[k]) * p, side * depth(p));
        thick.push(depth(p) / 0.085); rim.push(p);
      }
    }
    for (let r = 0; r < R; r++) for (let k = 0; k < A; k++) {
      const a = base + r * A + k, b = base + r * A + (k + 1) % A, c = a + A, d = b + A;
      if (side > 0) idx.push(a, b, d, a, d, c); else idx.push(a, d, b, a, c, d);
    }
  }
  const g = new T.BufferGeometry();
  g.setAttribute('position', new T.Float32BufferAttribute(pos, 3));
  g.setAttribute('thick', new T.Float32BufferAttribute(thick, 1));
  g.setAttribute('rim', new T.Float32BufferAttribute(rim, 1));
  g.setIndex(idx); g.computeVertexNormals();
  return g;
}

const vertex = /* glsl */`
attribute float thick; attribute float rim;
varying vec3 vN, vP; varying float vT, vR, vY, vX;
void main() {
  vec4 p = modelViewMatrix * vec4(position, 1.);
  vN = normalize(normalMatrix * normal); vP = p.xyz; vT = thick; vR = rim; vY = position.y; vX = position.x;
  gl_Position = projectionMatrix * p;
}`;
// what is in front (a photo, the phone) covers the glass
const hide = /* glsl */`
uniform sampler2D depth; uniform vec2 size; varying vec3 vN, vP; varying float vT, vR, vY, vX;
void covered() { if (texture2D(depth, gl_FragCoord.xy / size).r < gl_FragCoord.z - 1e-5) discard; }`;

// the darker one of two petals carries the correction of their overlap; the pair (a, b) has the entry a
const dark = TINT.map((c) => parseInt(c.slice(3, 5), 16));
const carry = (a, b, me) => new T.Vector3(...((dark[a] < dark[b] ? a : b) === me ? OVER[a] : [1, 1, 1]));

export class Flower {
  constructor() {
    this.geometry = SHAPES.map(petal); const f = (x) => x.toFixed(4);
    this.size = new T.Vector2(1, 1);
    this.scene = new T.Scene(); this.group = new T.Group(); this.scene.add(this.group);
    const make = (size, fragmentShader, extra, uniforms = {}) => new T.ShaderMaterial({
      uniforms: { depth: { value: null }, size: { value: size }, ...uniforms }, vertexShader: vertex, fragmentShader,
      transparent: true, depthTest: false, depthWrite: false, side: T.FrontSide, ...extra });
    this.bend = make(this.size, hide + /* glsl */`
      uniform float strength;
      void main() { covered();
        vec3 n = normalize(vN); float edge = pow(1. - abs(n.z), 1.4);
        gl_FragColor = vec4(-n.xy * (.018 + .13 * edge) * (1. - smoothstep(.90, .995, vR)) * strength / max(1., -vP.z * .16), 0., 0.); }`,
      { blending: T.CustomBlending, blendEquation: T.AddEquation, blendSrc: T.OneFactor, blendDst: T.OneFactor }, { strength: { value: 1 } });
    this.petals = TINT.map((c, i) => {
      const o = new T.Mesh(this.geometry[i % 2]), other = SHAPES[1 - i % 2]; o.rotation.order = 'ZXY'; this.group.add(o);
      const pale = { value: 0 }, tint = { value: new T.Color(c) }, glow = { value: 0 }, closed = { value: 1 };
      return { o, i, pale, glow, closed,
        colour: make(this.size, hide + /* glsl */`
          uniform vec3 tint, next, prev; uniform float pale, closed;
          // inside the neighbour, which is this petal turned by an eighth
          float in_(vec2 p) { float y = p.y, w = y > ${f(1 - other.cap)} ? pow(max(0., 1. - pow((y - ${f(1 - other.cap)}) / ${f(other.cap)}, 2.15)), .465) : y < ${f(other.inner + other.tip)} ? pow(max(0., 1. - pow((${f(other.inner + other.tip)} - y) / ${f(other.tip)}, ${f(other.p)})), ${f(other.q)}) : 1.;
            float d = w * ${f(other.wide)} - abs(p.x); return smoothstep(-.004, .004, d) * step(${f(other.inner)}, y) * step(y, 1.); }
          void main() { covered();
            float n = abs(normalize(vN).z); const float h = .70710678;
            vec3 c = mix(tint, vec3(1.), .07 * smoothstep(.55, 1., vY) + .30 * smoothstep(.22, .075, vY)); // lighter at both ends
            c *= mix(vec3(1.), next, closed * in_(vec2(vX - vY, vX + vY) * h)) * mix(vec3(1.), prev, closed * in_(vec2(vX + vY, vY - vX) * h));
            c = mix(c, vec3(1.), .20 * smoothstep(.80, .94, vR) * (1. - smoothstep(.95, 1., vR)) * smoothstep(.45, .95, vY)); // light inside the outer edge
            c *= mix(.93, 1., smoothstep(.0, .5, n));
            gl_FragColor = vec4(mix(c, vec3(1.), pale), 1.); }`,
          { blending: T.CustomBlending, blendEquation: T.AddEquation, blendSrc: T.DstColorFactor, blendDst: T.ZeroFactor }, { tint, pale, closed, next: { value: carry(i, (i + 1) % 8, i) }, prev: { value: carry((i + 7) % 8, i, i) } }),
        light: make(this.size, hide + /* glsl */`
          uniform vec3 tint; uniform float pale, glow; uniform vec2 lamp;
          float box(vec2 p, vec2 c, vec2 h, float s) { vec2 d = abs(p - c) - h; return 1. - smoothstep(-s, s, max(d.x, d.y)); }
          void main() { covered();
            vec3 n = normalize(vN), v = normalize(vP), r = reflect(v, n);
            float f = pow(1. - max(0., dot(-v, n)), 3.);
            vec2 q = r.xy / (abs(r.z) + .35) - lamp;
            float s = box(q, vec2(-.55, 1.05), vec2(.62, .30), .16) * .62 + box(q, vec2(1.25, .15), vec2(.10, .75), .10) * .38
                    + box(q, vec2(-.2, -1.5), vec2(1.1, .12), .22) * .22;
            float line = smoothstep(.945, .985, vR) * (1. - smoothstep(.985, 1., vR));
            vec3 c = vec3(1.) * (s * (.30 + .9 * f) + line * .16 * smoothstep(.35, .95, vY) + glow * .12) + tint * f * .18;
            gl_FragColor = vec4(c * (1. - pale * .4), 1.); }`,
          { blending: T.CustomBlending, blendEquation: T.AddEquation, blendSrc: T.OneFactor, blendDst: T.OneMinusSrcColorFactor },
          { tint, pale, glow, lamp: (this.lamp ??= { value: new T.Vector2() }) }) };
    });
    // the coloured light the glass lets through onto what is behind it
    this.shade = new T.Group();
    this.shadows = this.petals.map((p) => {
      const m = new T.Mesh(this.geometry[p.i % 2], new T.ShaderMaterial({
        uniforms: { tint: { value: new T.Color(TINT[p.i]) }, amount: { value: 0 } }, transparent: true, depthWrite: false, side: T.FrontSide,
        vertexShader: 'attribute float rim; varying float vR; void main() { vR = rim; gl_Position = projectionMatrix * modelViewMatrix * vec4(position.xy, 0., 1.); }',
        fragmentShader: 'uniform vec3 tint; uniform float amount; varying float vR; void main() { float a = pow(1. - smoothstep(0., 1., vR), 1.3) * amount; gl_FragColor = vec4(mix(vec3(1.), tint * .88, a), 1.); }',
        blending: T.CustomBlending, blendEquation: T.AddEquation, blendSrc: T.DstColorFactor, blendDst: T.ZeroFactor }));
      this.shade.add(m); return m;
    });
  }
  use(kind) { for (const p of this.petals) p.o.material = kind === 'bend' ? this.bend : p[kind]; }
  set depth(t) { this.bend.uniforms.depth.value = t; for (const p of this.petals) { p.colour.uniforms.depth.value = t; p.light.uniforms.depth.value = t; } }
}
