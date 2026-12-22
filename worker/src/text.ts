// Names, IDs and file names. The same rules as in the app (App/MCP/AgentModels.swift, AgentFiles.swift).

/** Said to the agent, or to the app, as it is. Never put a key, a token or an address into one. */
export class Problem extends Error {}

export const isID = (s: unknown): s is string => typeof s === 'string' && /^[A-Za-z0-9_.#-]{1,80}$/.test(s);
export const isChangeID = (s: unknown): s is string => typeof s === 'string' && /^chg_[A-Za-z0-9_-]{16,64}$/.test(s);

/** "<id>~<year>" → the ID as the catalog has it */
export const bare = (id: string) => id.split('~', 1)[0]!;

/** At most `max` characters, never half of one. */
export function cut(s: string, max: number): string {
  if (s.length <= max) return s;
  const all = [...s];
  return all.length <= max ? s : all.slice(0, max).join('');
}

/** One line without control or direction characters. U+200D stays: it joins emoji. */
export function line(s: string, max: number): string {
  const one = s.replace(/(?!\u200d)[\p{Cc}\p{Cf}\p{Zl}\p{Zp}\p{Co}\p{Cs}]/gu, ' ').split(/\s+/).filter(Boolean).join(' ');
  const short = cut(one, max);
  return short === one ? one : short + '…';
}

export const fold = (s: string) => s.toLowerCase().replaceAll('_', ' ');

const split = (s: string): [string, string] => {
  const dot = s.lastIndexOf('.');
  return dot > 0 ? [s.slice(0, dot), s.slice(dot)] : [s, ''];
};
const bytes = (s: string) => new TextEncoder().encode(s).length;

/** A name that is only a name: no folders, nothing invisible, not hidden, not endless. */
export function fileName(s: string, fallback: string): string {
  let t = line(s, 1000).replace(/[/\\:*?"<>|]/g, '_').trim().replace(/^\.+|\.+$/g, '');
  if (!t) t = fallback;
  if ([...t].length <= 120 && bytes(t) <= 240) return t;
  const [stem, ext] = split(t);
  let short = [...stem].slice(0, 100);
  while (bytes(short.join('')) > 200) short = short.slice(0, -1);
  return short.join('') + (ext.length <= 12 ? ext : '');
}

/** Not used yet in this answer; upper and lower case count as the same, as on a Mac. */
export function uniqueName(name: string, used: Set<string>): string {
  const [stem, ext] = split(name);
  let out = name;
  for (let n = 2; used.has(out.toLowerCase()); n++) out = `${stem}-${n}${ext}`;
  used.add(out.toLowerCase());
  return out;
}

/** For the path of a link and for `filename*`. */
export const escaped = (s: string) =>
  encodeURIComponent(s.toWellFormed()).replace(/[!'()*]/g, (c) => '%' + c.charCodeAt(0).toString(16).toUpperCase());

export const disposition = (name: string) =>
  `attachment; filename="${[...name].map((c) => (/^[\x20-\x7e]$/.test(c) && c !== '"' && c !== '\\' ? c : '_')).join('')}"; filename*=UTF-8''${escaped(name)}`;

export type Range = 'whole' | 'impossible' | { first: number; last: number };

/** `Range: bytes=…` for a file of known size. Anything but one plain range means the whole file. */
export function parseRange(header: string | null, size: number, conditional: boolean): Range {
  const m = /^\s*bytes=\s*(\d{0,15})\s*-\s*(\d{0,15})\s*$/i.exec(header ?? '');
  if (!m || conditional) return 'whole';
  const [a, b] = [m[1]!, m[2]!];
  if (!a) {
    if (!b) return 'whole';
    return +b === 0 || size === 0 ? 'impossible' : { first: Math.max(0, size - +b), last: size - 1 };
  }
  if (b && +b < +a) return 'whole';
  return +a < size ? { first: +a, last: b ? Math.min(+b, size - 1) : size - 1 } : 'impossible';
}
