/**
 * What a publish would change: files are compared by SHA-256 with what the last publish uploaded,
 * so only new and changed files go to the server. Exclude patterns keep secrets and tooling out.
 */
import { encodeUtf8 } from '../core/bytes';
import type { Files, ProjectFile } from '../core/types';
import type { Plan, PlanFile, PublishProfile } from './types';

/** Never uploaded unless the user removes the pattern. */
export const DEFAULT_EXCLUDES: readonly string[] = ['.git/', '.github/', 'node_modules/', '.env', '.env.*', '.DS_Store', 'Thumbs.db', '*.swp', '*.log'];

const cache = new Map<string, RegExp>();

/**
 * Gitignore-like patterns:
 * - `dir/` matches a folder (at any depth) and everything inside it;
 * - a pattern without `/` matches a file or folder name at any depth (`*.log`, `.env`);
 * - a pattern with `/` matches from the project root (`/build/out.txt` or `docs/*.md`);
 * - `*` any characters except `/`, `**` any characters, `?` one character.
 */
export function patternRegex(pattern: string): RegExp {
  const hit = cache.get(pattern);
  if (hit) return hit;
  let p = pattern.trim();
  const dirOnly = p.endsWith('/');
  if (dirOnly) p = p.slice(0, -1);
  const anchored = p.includes('/');
  if (p.startsWith('/')) p = p.slice(1);
  const body = p
    .split('')
    .map((c, i, a) => {
      if (c === '*') return a[i + 1] === '*' ? '' : a[i - 1] === '*' ? '.*' : '[^/]*';
      if (c === '?') return '[^/]';
      return /[\\^$.|+()[\]{}]/.test(c) ? `\\${c}` : c;
    })
    .join('');
  const prefix = anchored ? '^' : '(^|.*/)';
  const re = new RegExp(`${prefix}${body}${dirOnly ? '/.*' : '(/.*)?'}$`);
  cache.set(pattern, re);
  return re;
}

export function isExcluded(path: string, patterns: readonly string[]): boolean {
  return patterns.some((p) => p.trim() && !p.trim().startsWith('#') && patternRegex(p).test(path));
}

/** Patterns typed one per line (blank lines and `#` comments ignored). */
export const parsePatterns = (text: string): string[] =>
  text
    .split('\n')
    .map((l) => l.trim())
    .filter((l) => l && !l.startsWith('#'));

export const fileBytes = (f: ProjectFile): Uint8Array => (f.text ? encodeUtf8(f.content) : f.data);

const hex = (buf: ArrayBuffer): string => [...new Uint8Array(buf)].map((b) => b.toString(16).padStart(2, '0')).join('');

export async function digest(algorithm: 'SHA-256' | 'SHA-1', bytes: Uint8Array): Promise<string> {
  return hex(await crypto.subtle.digest(algorithm, bytes as BufferSource));
}

/** Services that address files by SHA-1. */
export const needsSha1 = (kind: PublishProfile['kind']): boolean => kind === 'netlify' || kind === 'vercel' || kind === 'neocities';

export async function computePlan(files: Files, profile: PublishProfile, opts: { full?: boolean } = {}): Promise<Plan> {
  const last = opts.full ? {} : (profile.last?.files ?? {});
  const plan: Plan = { added: [], changed: [], unchanged: [], removed: [], excluded: [], all: [] };
  const sha1 = needsSha1(profile.kind);
  const included = new Set<string>();
  for (const path of Object.keys(files).sort()) {
    if (isExcluded(path, profile.excludes)) {
      plan.excluded.push(path);
      continue;
    }
    const bytes = fileBytes(files[path]!);
    const entry: PlanFile = { path, size: bytes.length, sha256: await digest('SHA-256', bytes) };
    if (sha1) entry.sha1 = await digest('SHA-1', bytes);
    included.add(path);
    plan.all.push(entry);
    const before = last[path];
    if (!before) plan.added.push(entry);
    else if (before !== entry.sha256) plan.changed.push(entry);
    else plan.unchanged.push(entry);
  }
  for (const path of Object.keys(last).sort()) if (!included.has(path)) plan.removed.push(path);
  return plan;
}

/** Manifest saved after a successful publish: every included file with its hash. */
export const manifestOf = (plan: Plan): Record<string, string> => Object.fromEntries(plan.all.map((f) => [f.path, f.sha256]));

/** Joins a remote folder and a project path into a POSIX path. */
export function remotePath(dir: string | undefined, path: string): string {
  const base = (dir ?? '').trim().replace(/\/+$/, '');
  return base ? `${base}/${path}` : path;
}

/** Folders that must exist for `paths` (parents first), relative to the remote folder. */
export function parentDirs(paths: readonly string[]): string[] {
  const out = new Set<string>();
  for (const p of paths) {
    const parts = p.split('/').slice(0, -1);
    for (let i = 1; i <= parts.length; i++) out.add(parts.slice(0, i).join('/'));
  }
  return [...out].sort((a, b) => a.split('/').length - b.split('/').length || a.localeCompare(b));
}
