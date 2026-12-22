import { start } from './main.js';

const root = document.documentElement, $ = (s) => [...document.querySelectorAll(s)];
const clamp = (x) => Math.min(1, Math.max(0, x));
const canUse = () => { try { return !!document.createElement('canvas').getContext('webgl2'); } catch { return false; } };

const bar = () => root.classList.toggle('moved', scrollY > 8);
addEventListener('scroll', bar, { passive: true }); bar();

if (!matchMedia('(prefers-reduced-motion: reduce)').matches && canUse()) {
  root.classList.add('live');
  const scenes = $('[data-scene]'), copies = scenes.map((s) => s.querySelector('.copy')), facts = $('.more li');
  let scene = null, asked = -1, typing = 0;

  // the words come and go with their scene
  function words() {
    const v = innerHeight, y = scrollY;
    scenes.forEach((s, i) => {
      const a = y - s.offsetTop, hold = s.offsetHeight - v, last = i === scenes.length - 1;
      const come = i ? clamp((a + v * .30) / (v * .28)) : 1, go = last ? 0 : i ? clamp((a - hold + v * .10) / (v * .28)) : clamp((a - hold * .10) / (hold * .32)), on = come * (1 - go);
      copies[i].style.setProperty('--on', on.toFixed(3)); copies[i].style.setProperty('--up', `${((1 - come) * 34 - go * 34).toFixed(1)}px`);
      copies[i].style.visibility = on < .01 ? 'hidden' : 'visible';
      if (s.classList.contains('more')) { const k = clamp(a / hold) * (facts.length + .4) + .9; facts.forEach((f, j) => f.style.setProperty('--lit', clamp(k - j).toFixed(3))); }
      if (s.classList.contains('ask') && scene) { const here = a > -v * .12 && a < hold + v * .1; if (here && asked < 0) ask(0); if (!here && asked >= 0) { asked = -1; clearTimeout(typing); scene.clear(); } }
    });
  }
  let due = false; const soon = () => { if (!due) { due = true; requestAnimationFrame(() => { due = false; words(); }); } };
  addEventListener('scroll', soon, { passive: true }); addEventListener('resize', soon);

  // a question, then the photos it finds
  const asks = [['Use our dog on the birthday card.', [1, 14]], ['Best night skies for the slides.', [4, 19, 13]], ['Everything from the coast.', [0, 17, 20, 13]]];
  const typed = document.getElementById('typed'), buttons = $('[data-ask]');
  function ask(n) {
    asked = n; clearTimeout(typing); scene.clear(); buttons.forEach((b, i) => b.setAttribute('aria-pressed', String(i === n)));
    const [text, kinds] = asks[n]; let i = 0; typed.textContent = '';
    const next = () => { typed.textContent = text.slice(0, ++i); typing = i < text.length ? setTimeout(next, 26 + Math.random() * 34) : setTimeout(() => scene.show(kinds), 260); };
    typing = setTimeout(next, 240);
  }
  buttons.forEach((b) => b.addEventListener('click', () => scene && ask(+b.dataset.ask)));

  words();
  start(document.getElementById('stage'), { onReady: () => root.classList.add('ready') }).then((s) => { scene = s; root.fotos = s; words(); })
    .catch((e) => { console.warn(e); root.classList.remove('live'); });
}
