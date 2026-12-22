// Pictures of the real app (simulator, the photos of img/PHOTOS.md). On the first one, `cells` are the photos in the
// order they are used: place in parts of the picture, and which photo of the atlas it is.
const W = 1206, H = 2622, row = (r) => [0, 1, 2].map((c) => ({ x: c * 404 / W, y: (172 + r * 404) / H, w: 398 / W, kind: r * 3 + c }));
export const SCREEN = { width: W, height: H, shots: ['app-1.webp', 'app-2.webp', 'app-3.webp'], cells: [1, 2, 3, 4, 5, 0].flatMap(row) };
