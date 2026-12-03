/**
 * Publishing targets. File servers (SFTP / FTPS / FTP) go through the native CodeviaTransfer plugin;
 * cPanel, Netlify, Vercel and Neocities through their HTTPS APIs (./http.ts).
 */
import { Capacitor } from '@capacitor/core';
import { bytesToBase64, encodeUtf8 } from '../core/bytes';
import { api, httpError, multipart, type ApiResponse } from './http';
import { CodeviaTransfer, type CodeviaTransferPlugin, type TransferProtocol } from './native';
import { parentDirs, remotePath } from './plan';
import { PublishError, type Deployer, type Plan, type PlanFile, type PublishProfile, type PublishSecret, type Work } from './types';

let transfer: CodeviaTransferPlugin = CodeviaTransfer;
/** Tests: replace the native plugin. */
export function setTransferPlugin(p: CodeviaTransferPlugin | null): void {
  transfer = p ?? CodeviaTransfer;
}

/** File servers need the iOS app (raw sockets); the HTTPS services work everywhere. */
export const needsNativeApp = (kind: PublishProfile['kind']): boolean => kind === 'sftp' || kind === 'ftp' || kind === 'ftps' || kind === 'ftps-implicit';
export const nativeAvailable = (): boolean => Capacitor.isNativePlatform() || transfer !== CodeviaTransfer;

export const DEFAULT_PORTS: Record<PublishProfile['kind'], number> = {
  sftp: 22,
  ftps: 21,
  'ftps-implicit': 990,
  ftp: 21,
  cpanel: 2083,
  netlify: 443,
  vercel: 443,
  neocities: 443,
};

/** Native plugin errors → PublishError (codes from src/publish/native.ts). */
export function transferError(e: unknown): PublishError {
  if (e instanceof PublishError) return e;
  const err = e as { code?: string; message?: string; data?: { fingerprint?: string } };
  const msg = String(err?.message ?? e);
  const fp = err?.data?.fingerprint;
  switch (err?.code) {
    case 'HOST_KEY_UNKNOWN':
      return new PublishError('host-key-unknown', msg, fp);
    case 'HOST_KEY_MISMATCH':
      return new PublishError('host-key-mismatch', msg, fp);
    case 'CERT_UNTRUSTED':
      return new PublishError('cert-untrusted', msg, fp);
    case 'AUTH_FAILED':
      return new PublishError('auth', msg);
    case 'TIMEOUT':
      return new PublishError('timeout', msg);
    case 'NOT_FOUND':
      return new PublishError('not-found', msg);
    case 'PERMISSION_DENIED':
      return new PublishError('permission', msg);
    case 'TLS_FAILED':
      return new PublishError('tls', msg);
    case 'CANCELLED':
      return new PublishError('cancelled', msg);
    default:
      return new PublishError('network', msg);
  }
}

const check = (signal?: AbortSignal) => {
  if (signal?.aborted) throw new PublishError('cancelled', 'Cancelled');
};

// ------------------------------------------------------------------ SFTP / FTPS / FTP

class FileServerDeployer implements Deployer {
  private session: string | null = null;
  private made = new Set<string>();

  constructor(
    private readonly p: PublishProfile,
    private readonly secret: PublishSecret,
  ) {}

  async open(signal?: AbortSignal): Promise<void> {
    check(signal);
    if (!nativeAvailable()) throw new PublishError('unsupported', 'SFTP and FTP work in the Codevia app on iPhone and iPad');
    const auth =
      this.p.kind === 'sftp' && this.p.authType === 'key'
        ? { type: 'key' as const, privateKey: this.secret.privateKey ?? '', passphrase: this.secret.passphrase }
        : { type: 'password' as const, password: this.secret.password ?? '' };
    try {
      const res = await transfer.connect({
        protocol: this.p.kind as TransferProtocol,
        host: this.p.host ?? '',
        port: this.p.port ?? DEFAULT_PORTS[this.p.kind],
        username: this.p.username ?? '',
        auth,
        hostKeyFingerprint: this.p.hostKeyFingerprint,
        certFingerprint: this.p.certFingerprint,
        timeoutMs: 30_000,
      });
      this.session = res.sessionId;
    } catch (e) {
      throw transferError(e);
    }
  }

  async prepare(plan: Plan): Promise<Work> {
    return { upload: [...plan.added, ...plan.changed], remove: this.p.deleteRemoved ? plan.removed : [] };
  }

  private async ensureDirs(path: string, signal?: AbortSignal): Promise<void> {
    for (const d of parentDirs([path])) {
      if (this.made.has(d)) continue;
      check(signal);
      await transfer.mkdir({ sessionId: this.session!, path: remotePath(this.p.remoteDir, d) });
      this.made.add(d);
    }
  }

  async upload(file: PlanFile, bytes: Uint8Array, signal?: AbortSignal): Promise<void> {
    try {
      if (this.p.remoteDir && !this.made.has('')) {
        await transfer.mkdir({ sessionId: this.session!, path: this.p.remoteDir });
        this.made.add('');
      }
      await this.ensureDirs(file.path, signal);
      check(signal);
      await transfer.upload({ sessionId: this.session!, path: remotePath(this.p.remoteDir, file.path), dataBase64: bytesToBase64(bytes) });
    } catch (e) {
      throw transferError(e);
    }
  }

  async remove(path: string, signal?: AbortSignal): Promise<void> {
    check(signal);
    try {
      await transfer.remove({ sessionId: this.session!, path: remotePath(this.p.remoteDir, path) });
    } catch (e) {
      throw transferError(e);
    }
  }

  async finish(): Promise<{ url?: string }> {
    return { url: this.p.siteUrl };
  }

  async close(): Promise<void> {
    if (this.session) await transfer.disconnect({ sessionId: this.session }).catch(() => undefined);
    this.session = null;
  }
}

/** Lists the remote folder (connection check). */
export async function listRemote(p: PublishProfile, secret: PublishSecret): Promise<string[]> {
  if (needsNativeApp(p.kind)) {
    const d = new FileServerDeployer(p, secret);
    await d.open();
    try {
      const sid = (d as unknown as { session: string }).session;
      const res = await transfer.list({ sessionId: sid, path: p.remoteDir || '.' }).catch((e) => {
        throw transferError(e);
      });
      return res.entries.map((e) => (e.type === 'dir' ? `${e.name}/` : e.name));
    } finally {
      await d.close();
    }
  }
  return createDeployer(p, secret).then(async (d) => {
    await d.open();
    await d.close();
    return [];
  });
}

// ------------------------------------------------------------------ cPanel (UAPI / API 2)

class CpanelDeployer implements Deployer {
  private made = new Set<string>();
  constructor(
    private readonly p: PublishProfile,
    private readonly secret: PublishSecret,
  ) {}

  private get base(): string {
    return `https://${this.p.host}:${this.p.port ?? 2083}`;
  }
  private get auth(): Record<string, string> {
    return { Authorization: `cpanel ${this.p.username}:${this.secret.token ?? ''}` };
  }
  /** Folder relative to the cPanel home directory, e.g. public_html/site. */
  private dir(rel = ''): string {
    return remotePath((this.p.remoteDir ?? 'public_html').replace(/^\/+/, ''), rel).replace(/\/+$/, '');
  }

  private async call(path: string, signal?: AbortSignal, init: { method?: 'GET' | 'POST'; body?: Uint8Array; contentType?: string } = {}): Promise<Record<string, unknown>> {
    const res = await api({
      url: `${this.base}${path}`,
      method: init.method ?? 'GET',
      headers: { ...this.auth, ...(init.contentType ? { 'Content-Type': init.contentType } : {}) },
      body: init.body,
      signal,
    });
    if (res.status >= 400) throw httpError(res, 'cPanel');
    const data = res.json<Record<string, unknown>>();
    // UAPI: { status: 1|0, errors: [...] }; API 2: { cpanelresult: { error?, event: { result } } }
    const api2 = data.cpanelresult as { error?: string; event?: { result?: number } } | undefined;
    if (data.status === 0 || (api2 && (api2.error || api2.event?.result === 0))) {
      const errs = (data.errors as string[] | undefined)?.join(' ') || api2?.error || 'cPanel error';
      throw new PublishError(/denied|permission/i.test(errs) ? 'permission' : 'service', `cPanel: ${errs}`);
    }
    return data;
  }

  async open(signal?: AbortSignal): Promise<void> {
    if (!this.p.host || !this.p.username || !this.secret.token) throw new PublishError('invalid', 'cPanel: host, user name and API token are required');
    await this.call(`/execute/Fileman/list_files?dir=${encodeURIComponent(this.dir())}`, signal).catch(async (e: PublishError) => {
      if (e.code !== 'service') throw e;
      // The folder may not exist yet: check the account itself.
      await this.call('/execute/Fileman/list_files?dir=', signal);
    });
  }

  async prepare(plan: Plan): Promise<Work> {
    return { upload: [...plan.added, ...plan.changed], remove: this.p.deleteRemoved ? plan.removed : [] };
  }

  private async mkdir(rel: string, signal?: AbortSignal): Promise<void> {
    const full = this.dir(rel);
    const slash = full.lastIndexOf('/');
    const parent = slash > 0 ? full.slice(0, slash) : '';
    const name = full.slice(slash + 1);
    const q = new URLSearchParams({ cpanel_jsonapi_apiversion: '2', cpanel_jsonapi_module: 'Fileman', cpanel_jsonapi_func: 'mkdir', path: parent, name });
    await this.call(`/json-api/cpanel?${q}`, signal).catch((e: PublishError) => {
      // "already exists" is fine.
      if (!/exist/i.test(e.message)) throw e;
    });
  }

  async upload(file: PlanFile, bytes: Uint8Array, signal?: AbortSignal): Promise<void> {
    const dirs = ['', ...parentDirs([file.path])];
    for (const d of dirs) {
      if (this.made.has(d)) continue;
      if (d || this.p.remoteDir) await this.mkdir(d, signal);
      this.made.add(d);
    }
    const slash = file.path.lastIndexOf('/');
    const { body, contentType } = multipart([
      { name: 'dir', value: this.dir(slash > 0 ? file.path.slice(0, slash) : '') },
      { name: 'overwrite', value: '1' },
      { name: 'file-1', filename: file.path.slice(slash + 1), data: bytes },
    ]);
    const data = await this.call('/execute/Fileman/upload_files', signal, { method: 'POST', body, contentType });
    const failed = (data.data as { failed?: number } | undefined)?.failed;
    if (failed) throw new PublishError('service', `cPanel: could not upload ${file.path}`);
  }

  async remove(path: string, signal?: AbortSignal): Promise<void> {
    const q = new URLSearchParams({
      cpanel_jsonapi_apiversion: '2',
      cpanel_jsonapi_module: 'Fileman',
      cpanel_jsonapi_func: 'fileop',
      op: 'unlink',
      sourcefiles: this.dir(path),
      doubledecode: '0',
    });
    await this.call(`/json-api/cpanel?${q}`, signal).catch((e: PublishError) => {
      if (!/no such|not exist|not found/i.test(e.message)) throw e;
    });
  }

  async finish(): Promise<{ url?: string }> {
    return { url: this.p.siteUrl };
  }
  async close(): Promise<void> {}
}

// ------------------------------------------------------------------ Netlify (file digest deploy)

const NETLIFY = 'https://api.netlify.com/api/v1';

class NetlifyDeployer implements Deployer {
  private deployId = '';
  constructor(
    private readonly p: PublishProfile,
    private readonly secret: PublishSecret,
  ) {}
  private headers(extra: Record<string, string> = {}) {
    return { Authorization: `Bearer ${this.secret.token ?? ''}`, ...extra };
  }

  async open(signal?: AbortSignal): Promise<void> {
    if (!this.secret.token) throw new PublishError('invalid', 'Netlify: a personal access token is required');
    if (!this.p.siteId) throw new PublishError('invalid', 'Netlify: choose or create a site');
    const res = await api({ url: `${NETLIFY}/sites/${encodeURIComponent(this.p.siteId)}`, headers: this.headers(), signal });
    if (res.status >= 400) throw httpError(res, 'Netlify');
  }

  /** Netlify keeps every file it already has: the deploy lists all files by SHA-1 and asks only for the missing ones.
   *  Files left out of the list are not part of the new deploy, so removals are automatic. */
  async prepare(plan: Plan, signal?: AbortSignal): Promise<Work> {
    const files = Object.fromEntries(plan.all.map((f) => [`/${f.path}`, f.sha1!]));
    const res = await api({
      url: `${NETLIFY}/sites/${encodeURIComponent(this.p.siteId!)}/deploys`,
      method: 'POST',
      headers: this.headers({ 'Content-Type': 'application/json' }),
      body: JSON.stringify({ files }),
      signal,
    });
    if (res.status >= 400) throw httpError(res, 'Netlify');
    const data = res.json<{ id: string; required?: string[] }>();
    this.deployId = data.id;
    const required = new Set(data.required ?? []);
    const seen = new Set<string>();
    return { upload: plan.all.filter((f) => required.has(f.sha1!) && !seen.has(f.sha1!) && seen.add(f.sha1!)), remove: [] };
  }

  async upload(file: PlanFile, bytes: Uint8Array, signal?: AbortSignal): Promise<void> {
    const path = file.path.split('/').map(encodeURIComponent).join('/');
    const res = await api({
      url: `${NETLIFY}/deploys/${this.deployId}/files/${path}`,
      method: 'PUT',
      headers: this.headers({ 'Content-Type': 'application/octet-stream' }),
      body: bytes,
      timeoutMs: 120_000,
      signal,
    });
    if (res.status >= 400) throw httpError(res, 'Netlify');
  }

  async remove(): Promise<void> {}

  async finish(signal?: AbortSignal): Promise<{ url?: string }> {
    for (let i = 0; i < 60; i++) {
      const res = await api({ url: `${NETLIFY}/deploys/${this.deployId}`, headers: this.headers(), signal });
      if (res.status >= 400) throw httpError(res, 'Netlify');
      const d = res.json<{ state?: string; ssl_url?: string; url?: string; deploy_ssl_url?: string; error_message?: string }>();
      if (d.state === 'ready') return { url: d.ssl_url || d.url || d.deploy_ssl_url };
      if (d.state === 'error') throw new PublishError('service', `Netlify: ${d.error_message ?? 'deploy failed'}`);
      await sleep(1500, signal);
    }
    throw new PublishError('timeout', 'Netlify: the deploy is still processing; check it on netlify.com');
  }
  async close(): Promise<void> {}
}

export interface NetlifySite {
  id: string;
  name: string;
  url: string;
}

export async function netlifySites(token: string): Promise<NetlifySite[]> {
  const res = await api({ url: `${NETLIFY}/sites?per_page=100`, headers: { Authorization: `Bearer ${token}` } });
  if (res.status >= 400) throw httpError(res, 'Netlify');
  return res.json<Array<{ id: string; name: string; ssl_url?: string; url?: string }>>().map((s) => ({ id: s.id, name: s.name, url: s.ssl_url || s.url || '' }));
}

export async function netlifyCreateSite(token: string): Promise<NetlifySite> {
  const res = await api({ url: `${NETLIFY}/sites`, method: 'POST', headers: { Authorization: `Bearer ${token}`, 'Content-Type': 'application/json' }, body: '{}' });
  if (res.status >= 400) throw httpError(res, 'Netlify');
  const s = res.json<{ id: string; name: string; ssl_url?: string; url?: string }>();
  return { id: s.id, name: s.name, url: s.ssl_url || s.url || '' };
}

// ------------------------------------------------------------------ Vercel (deployments with file SHAs)

const VERCEL = 'https://api.vercel.com';

class VercelDeployer implements Deployer {
  private plan: Plan | null = null;
  private deployment: { id: string; url?: string } | null = null;
  constructor(
    private readonly p: PublishProfile,
    private readonly secret: PublishSecret,
  ) {}
  private q(): string {
    return this.p.teamId ? `?teamId=${encodeURIComponent(this.p.teamId)}` : '';
  }
  private headers(extra: Record<string, string> = {}) {
    return { Authorization: `Bearer ${this.secret.token ?? ''}`, ...extra };
  }

  async open(signal?: AbortSignal): Promise<void> {
    if (!this.secret.token) throw new PublishError('invalid', 'Vercel: an access token is required');
    if (!this.p.siteId) throw new PublishError('invalid', 'Vercel: enter a project name');
    const res = await api({ url: `${VERCEL}/v2/user${this.q()}`, headers: this.headers(), signal });
    if (res.status >= 400) throw httpError(res, 'Vercel');
  }

  private async create(signal?: AbortSignal): Promise<ApiResponse> {
    const body = {
      name: this.p.siteId,
      files: this.plan!.all.map((f) => ({ file: f.path, sha: f.sha1, size: f.size })),
      projectSettings: { framework: null },
      target: 'production',
    };
    return api({ url: `${VERCEL}/v13/deployments${this.q()}`, method: 'POST', headers: this.headers({ 'Content-Type': 'application/json' }), body: JSON.stringify(body), signal });
  }

  /** Vercel answers `missing_files` with the SHA-1 of the files it does not have yet: only those are uploaded. */
  async prepare(plan: Plan, signal?: AbortSignal): Promise<Work> {
    this.plan = plan;
    const res = await this.create(signal);
    const data = res.json<{ id?: string; url?: string; error?: { code?: string; missing?: string[] } }>();
    if (res.status < 400 && data.id) {
      this.deployment = { id: data.id, url: data.url };
      return { upload: [], remove: [] };
    }
    if (data.error?.code === 'missing_files') {
      const missing = new Set(data.error.missing ?? []);
      const seen = new Set<string>();
      return { upload: plan.all.filter((f) => missing.has(f.sha1!) && !seen.has(f.sha1!) && seen.add(f.sha1!)), remove: [] };
    }
    throw httpError(res, 'Vercel');
  }

  async upload(file: PlanFile, bytes: Uint8Array, signal?: AbortSignal): Promise<void> {
    const res = await api({
      url: `${VERCEL}/v2/files${this.q()}`,
      method: 'POST',
      headers: this.headers({ 'Content-Type': 'application/octet-stream', 'x-vercel-digest': file.sha1!, 'x-now-digest': file.sha1!, 'x-now-size': String(bytes.length) }),
      body: bytes,
      timeoutMs: 120_000,
      signal,
    });
    if (res.status >= 400) throw httpError(res, 'Vercel');
  }

  async remove(): Promise<void> {}

  async finish(signal?: AbortSignal): Promise<{ url?: string }> {
    if (!this.deployment) {
      const res = await this.create(signal);
      const data = res.json<{ id?: string; url?: string }>();
      if (res.status >= 400 || !data.id) throw httpError(res, 'Vercel');
      this.deployment = { id: data.id, url: data.url };
    }
    for (let i = 0; i < 90; i++) {
      const res = await api({ url: `${VERCEL}/v13/deployments/${this.deployment.id}${this.q()}`, headers: this.headers(), signal });
      if (res.status >= 400) throw httpError(res, 'Vercel');
      const d = res.json<{ readyState?: string; url?: string; alias?: string[]; errorMessage?: string }>();
      if (d.readyState === 'READY') return { url: `https://${d.alias?.[0] ?? d.url ?? this.deployment.url}` };
      if (d.readyState === 'ERROR' || d.readyState === 'CANCELED') throw new PublishError('service', `Vercel: ${d.errorMessage ?? d.readyState}`);
      await sleep(2000, signal);
    }
    throw new PublishError('timeout', 'Vercel: the deployment is still building; check it on vercel.com');
  }
  async close(): Promise<void> {}
}

// ------------------------------------------------------------------ Neocities

const NEOCITIES = 'https://neocities.org/api';

class NeocitiesDeployer implements Deployer {
  private remote = new Map<string, string>();
  private site = '';
  constructor(
    private readonly p: PublishProfile,
    private readonly secret: PublishSecret,
  ) {}
  private get auth() {
    return { Authorization: `Bearer ${this.secret.token ?? ''}` };
  }
  private async json<T>(res: ApiResponse): Promise<T> {
    const data = res.json<T & { result?: string; message?: string; error_type?: string }>();
    if (res.status >= 400 || data.result === 'error') {
      const code = data.error_type === 'invalid_auth' || res.status === 401 ? 'auth' : 'service';
      throw new PublishError(code, `Neocities: ${data.message ?? `HTTP ${res.status}`}`);
    }
    return data;
  }

  async open(signal?: AbortSignal): Promise<void> {
    if (!this.secret.token) throw new PublishError('invalid', 'Neocities: an API key is required');
    const info = await this.json<{ info?: { sitename?: string } }>(await api({ url: `${NEOCITIES}/info`, headers: this.auth, signal }));
    this.site = info.info?.sitename ?? '';
  }

  /** Neocities reports the SHA-1 of every file it has: the plan is checked against the real site. */
  async prepare(plan: Plan, signal?: AbortSignal): Promise<Work> {
    const list = await this.json<{ files?: Array<{ path: string; is_directory: boolean; sha1_hash?: string }> }>(await api({ url: `${NEOCITIES}/list`, headers: this.auth, signal }));
    for (const f of list.files ?? []) if (!f.is_directory && f.sha1_hash) this.remote.set(f.path, f.sha1_hash);
    const local = new Set(plan.all.map((f) => f.path));
    return {
      upload: plan.all.filter((f) => this.remote.get(f.path) !== f.sha1),
      remove: this.p.deleteRemoved ? [...this.remote.keys()].filter((p) => !local.has(p) && (plan.removed.includes(p) || this.p.last?.files[p])) : [],
    };
  }

  async upload(file: PlanFile, bytes: Uint8Array, signal?: AbortSignal): Promise<void> {
    const slash = file.path.lastIndexOf('/');
    const { body, contentType } = multipart([{ name: file.path, filename: file.path.slice(slash + 1), data: bytes }]);
    await this.json(await api({ url: `${NEOCITIES}/upload`, method: 'POST', headers: { ...this.auth, 'Content-Type': contentType }, body, timeoutMs: 120_000, signal }));
  }

  async remove(path: string, signal?: AbortSignal): Promise<void> {
    const body = encodeUtf8(new URLSearchParams([['filenames[]', path]]).toString());
    await this.json(await api({ url: `${NEOCITIES}/delete`, method: 'POST', headers: { ...this.auth, 'Content-Type': 'application/x-www-form-urlencoded' }, body, signal }));
  }

  async finish(): Promise<{ url?: string }> {
    return { url: this.p.siteUrl || (this.site ? `https://${this.site}.neocities.org` : undefined) };
  }
  async close(): Promise<void> {}
}

// ------------------------------------------------------------------

function sleep(ms: number, signal?: AbortSignal): Promise<void> {
  return new Promise((resolve, reject) => {
    const t = setTimeout(resolve, ms);
    signal?.addEventListener(
      'abort',
      () => {
        clearTimeout(t);
        reject(new PublishError('cancelled', 'Cancelled'));
      },
      { once: true },
    );
  });
}

export async function createDeployer(p: PublishProfile, secret: PublishSecret): Promise<Deployer> {
  switch (p.kind) {
    case 'sftp':
    case 'ftp':
    case 'ftps':
    case 'ftps-implicit':
      return new FileServerDeployer(p, secret);
    case 'cpanel':
      return new CpanelDeployer(p, secret);
    case 'netlify':
      return new NetlifyDeployer(p, secret);
    case 'vercel':
      return new VercelDeployer(p, secret);
    case 'neocities':
      return new NeocitiesDeployer(p, secret);
  }
}
