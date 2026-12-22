// Keys and encryption (docs/mcp-format.md, section 7). Only Web Crypto.

const utf8 = new TextEncoder();
type Bytes = Uint8Array<ArrayBuffer>;

export function base64url(b: Uint8Array): string {
  let s = '';
  for (const x of b) s += String.fromCharCode(x);
  return btoa(s).replaceAll('+', '-').replaceAll('/', '_').replaceAll('=', '');
}
const unbase64 = (s: string): Bytes => Uint8Array.from(atob(s.replaceAll('-', '+').replaceAll('_', '/')), (c) => c.charCodeAt(0));

export const random = (bytes: number) => base64url(crypto.getRandomValues(new Uint8Array(bytes)));

export const sha256 = async (s: string | Bytes) => new Uint8Array(await crypto.subtle.digest('SHA-256', typeof s === 'string' ? utf8.encode(s) : s));
export const hex = (b: Uint8Array) => [...b].map((x) => x.toString(16).padStart(2, '0')).join('');
/** Compared as hashes, so that the time says nothing about content or length. */
export const same = async (a: string, b: string) => crypto.subtle.timingSafeEqual(await sha256(a), await sha256(b));

async function key(secret: string, salt: Bytes, info: string) {
  const raw = await crypto.subtle.importKey('raw', utf8.encode(secret), 'HKDF', false, ['deriveKey']);
  return crypto.subtle.deriveKey({ name: 'HKDF', hash: 'SHA-256', salt, info: utf8.encode(info) }, raw, { name: 'AES-GCM', length: 256 }, false, ['encrypt', 'decrypt']);
}

export const CREDENTIAL = 'homeroll drime credential v1';
export const LINK = 'homeroll link v1';
export const ACCESS = 'homeroll drime access v1';

/** `value` as JSON, only readable with `secret`. */
export async function seal(value: unknown, secret: string, info: string): Promise<string> {
  const salt = crypto.getRandomValues(new Uint8Array(16)), iv = crypto.getRandomValues(new Uint8Array(12));
  const data = await crypto.subtle.encrypt({ name: 'AES-GCM', iv }, await key(secret, salt, info), utf8.encode(JSON.stringify(value)));
  return [salt, iv, new Uint8Array(data)].map(base64url).join('.');
}

export async function unseal<T>(sealed: string, secret: string, info: string): Promise<T> {
  const [salt, iv, data] = sealed.split('.').map(unbase64) as [Bytes, Bytes, Bytes];
  const plain = await crypto.subtle.decrypt({ name: 'AES-GCM', iv }, await key(secret, salt, info), data);
  return JSON.parse(new TextDecoder().decode(plain)) as T;
}
