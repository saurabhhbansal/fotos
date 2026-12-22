// The eight petals of the app's icon, as glass: they bend what is behind them, tint it like the icon does, and catch light.
import * as T from 'three';

const TINT = ['#c0f5a6', '#aff479', '#76dc4f', '#60bf5b', '#17702d', '#4bb34b', '#3aa93e', '#90e080'];

/** One petal along +y, inner tip at 0.07, outer end at 1 (measured in the icon). */
function petal() {
  const A = 96, R = 22, inner = 0.07, wide = 0.295, bend = 0.70;
  const width = (s) => s > bend ? wide * Math.sqrt(Math.max(0, 1 - ((s - bend) / (1 - bend)) ** 2))
    : wide * Math.pow(Math.sin(Math.PI / 2 * s / bend), 0.66);
  const edge = [];
  for (let k = 0; k < A; k++) {
    // evenly around both ends
    const a = k / A * Math.PI * 2, s = (1 - Math.cos(a)) / 2;
    edge.push([Math.sign(Math.sin(a)) * width(s), inner + s * (1 - inner)]);
  }
  const mid = [0, 0.63], pos = [], thick = [], rim = [], idx = [];
  const depth = (p) => 0.085 * Math.pow(Math.max(0, 1 - p ** 3.2), 0.5);
  for (const side of [1, -1]) {
    const base = pos.length / 3;
    for (let r = 0; r <= R; r++) {
      const p = Math.sin(Math.PI / 2 * r / R);
      for (let k = 0; k < A; k++) {
        const [x, y] = edge[k];
        pos.push(mid[0] + (x - mid[0]) * p, mid[1] + (y - mid[1]) * p, side * depth(p));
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
varying vec3 vN, vP; varying float vT, vR, vY;
void main() {
  vec4 p = modelViewMatrix * vec4(position, 1.);
  vN = normalize(normalMatrix * normal); vP = p.xyz; vT = thick; vR = rim; vY = position.y;
  gl_Position = projectionMatrix * p;
}`;
// what is in front (a photo, the phone) covers the glass
const hide = /* glsl */`
uniform sampler2D depth; uniform vec2 size; varying vec3 vN, vP; varying float vT, vR, vY;
void covered() { if (texture2D(depth, gl_FragCoord.xy / size).r < gl_FragCoord.z - 1e-5) discard; }`;

export class Flower {
  constructor() {
    this.geometry = petal();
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
      const o = new T.Mesh(this.geometry); o.rotation.order = 'ZXY'; this.group.add(o);
      const pale = { value: 0 }, tint = { value: new T.Color(c) }, glow = { value: 0 };
      return { o, i, pale, glow,
        colour: make(this.size, hide + /* glsl */`
          uniform vec3 tint; uniform float pale;
          void main() { covered();
            float n = abs(normalize(vN).z);
            vec3 c = mix(tint, vec3(1.), .10 * smoothstep(.25, 1., vY));          // a little lighter outwards
            c = mix(c, c * .86, smoothstep(.55, .05, vY) * .8);                      // and deeper at the centre
            c = mix(c, vec3(1.), .30 * smoothstep(.86, 1., vR) * smoothstep(.0, .5, n));   // light in the edge
            c *= mix(.90, 1., smoothstep(.0, .55, n));
            gl_FragColor = vec4(mix(c, vec3(1.), pale), 1.); }`,
          { blending: T.CustomBlending, blendEquation: T.AddEquation, blendSrc: T.DstColorFactor, blendDst: T.ZeroFactor }, { tint, pale }),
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
            vec3 c = vec3(1.) * (s * (.30 + .9 * f) + line * .20 + glow * .12) + tint * f * .18;
            gl_FragColor = vec4(c * (1. - pale * .4), 1.); }`,
          { blending: T.CustomBlending, blendEquation: T.AddEquation, blendSrc: T.OneFactor, blendDst: T.OneMinusSrcColorFactor },
          { tint, pale, glow, lamp: (this.lamp ??= { value: new T.Vector2() }) }) };
    });
    // the coloured light the glass lets through onto what is behind it
    this.shade = new T.Group();
    this.shadows = this.petals.map((p) => {
      const m = new T.Mesh(this.geometry, new T.ShaderMaterial({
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
