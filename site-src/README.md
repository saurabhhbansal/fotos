# The moving part of the website

`site/` is what is published. Its `fotos.js` is built from here:

```sh
npm ci
npm run build     # writes ../site/fotos.js, which is committed
```

- `src/page.js` – the words of the page, scrolling, the example questions
- `src/main.js` – the scene and its timeline: `t` runs from 0 to 6, one step per section
- `src/glass.js` – the petals; `src/tiles.js` – the photos; `src/phone.js` – the phone
- `src/screen.js` – where the photos are in `site/img/app-1.webp`, so that they land on their place in the app

Without WebGL 2, without JavaScript, or if the device asks for less motion, the page shows the same content without the scene.

The bundle contains [three.js](https://threejs.org) (MIT). `site/font/inter.woff2` is [Inter](https://rsms.me/inter/) (SIL Open Font License, `site/font/OFL.txt`), used where Apple's own typeface is not installed. Photos: `site/img/PHOTOS.md`.
