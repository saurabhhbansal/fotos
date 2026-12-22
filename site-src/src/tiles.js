// The photos: one instanced mesh, one atlas, rounded corners in the shader.
import * as T from 'three';

export const COLS = 6, ROWS = 4, KINDS = COLS * ROWS;

export class Tiles {
  constructor(count, atlas) {
    const g = new T.InstancedBufferGeometry().copy(new T.PlaneGeometry(1, 1));
    this.count = count; this.kind = new Float32Array(count); this.look = new Float32Array(count * 4);
    g.setAttribute('kind', new T.InstancedBufferAttribute(this.kind, 1));
    this.looks = new T.InstancedBufferAttribute(this.look, 4); this.looks.setUsage(T.DynamicDrawUsage);
    g.setAttribute('look', this.looks);
    this.material = new T.ShaderMaterial({
      uniforms: { atlas: { value: atlas }, near: { value: 7.5 }, far: { value: 20 } }, transparent: false, side: T.DoubleSide, alphaToCoverage: true,
      // look: whiteness, corner radius, gloss, lift out of the fog
      vertexShader: /* glsl */`
        attribute float kind; attribute vec4 look; varying vec2 vU; varying float vK, vZ; varying vec4 vL; varying vec3 vN, vP;
        void main() { vU = uv; vK = kind; vL = look; vec4 p = modelViewMatrix * instanceMatrix * vec4(position, 1.);
          vN = normalize(mat3(modelViewMatrix) * mat3(instanceMatrix) * vec3(0., 0., 1.)); vP = p.xyz; vZ = -p.z; gl_Position = projectionMatrix * p; }`,
      fragmentShader: /* glsl */`
        uniform sampler2D atlas; uniform float near, far; varying vec2 vU; varying float vK, vZ; varying vec4 vL; varying vec3 vN, vP;
        void main() {
          vec2 q = abs(vU - .5) - (.5 - vL.y); float d = length(max(q, 0.)) + min(max(q.x, q.y), 0.) - vL.y;
          float a = clamp(.5 - d / fwidth(d), 0., 1.); if (a < .01) discard;
          vec2 cell = vec2(mod(vK + .5, ${COLS}.) - .5, floor((vK + .5) / ${COLS}.));
          vec2 u = (cell + clamp(vec2(vU.x, 1. - vU.y), .004, .996)) / vec2(${COLS}., ${ROWS}.); u.y = 1. - u.y;
          vec2 dx = dFdx(vU) / vec2(${COLS}., ${ROWS}.), dy = dFdy(vU) / vec2(${COLS}., ${ROWS}.);
          vec3 c = textureGrad(atlas, u, dx, dy).rgb;
          vec3 n = normalize(vN); vec3 r = reflect(normalize(vP), n.z < 0. ? -n : n);
          c += vL.z * smoothstep(.12, 0., abs(r.x + r.y * .6 - .25)) * .35;
          float fog = smoothstep(near, far, vZ) * (1. - vL.w);
          gl_FragColor = vec4(mix(c, vec3(1.), max(vL.x, fog)), a); }` });
    this.mesh = new T.InstancedMesh(g, this.material, count);
    this.mesh.instanceMatrix.setUsage(T.DynamicDrawUsage); this.mesh.frustumCulled = false;
    this.p = new T.Vector3(); this.q = new T.Quaternion(); this.s = new T.Vector3(); this.m = new T.Matrix4();
  }
  put(i, p, q, s, white, corner, gloss, lift) {
    this.s.setScalar(Math.max(s, 1e-5)); this.m.compose(p, q, this.s); this.m.toArray(this.mesh.instanceMatrix.array, i * 16);
    const o = i * 4; this.look[o] = white; this.look[o + 1] = corner; this.look[o + 2] = gloss; this.look[o + 3] = lift;
  }
  done() { this.mesh.instanceMatrix.needsUpdate = true; this.looks.needsUpdate = true; }
}
