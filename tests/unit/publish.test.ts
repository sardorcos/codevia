import { afterEach, describe, expect, it } from 'vitest';
import { binaryFile, textFile, type Files } from '../../src/core/types';
import { computePlan, DEFAULT_EXCLUDES, isExcluded, parentDirs, parsePatterns, remotePath } from '../../src/publish/plan';
import { publish } from '../../src/publish/publisher';
import { setApiTransport } from '../../src/publish/http';
import { setTransferPlugin, transferError } from '../../src/publish/targets';
import type { CodeviaTransferPlugin } from '../../src/publish/native';
import type { PublishProfile } from '../../src/publish/types';
import { decodeUtf8, encodeUtf8 } from '../../src/core/bytes';

const profile = (over: Partial<PublishProfile> = {}): PublishProfile => ({ id: 'p1', name: 'site', kind: 'sftp', excludes: [...DEFAULT_EXCLUDES], deleteRemoved: false, ...over });

const files: Files = {
  'index.html': textFile('<h1>Hi</h1>'),
  'css/site.css': textFile('h1{color:red}'),
  'img/logo.png': binaryFile(new Uint8Array([1, 2, 3])),
  '.env': textFile('SECRET=1'),
  'node_modules/x/index.js': textFile('x'),
  '.git/config': textFile('[core]'),
};

afterEach(() => {
  setApiTransport(null);
  setTransferPlugin(null);
});

describe('exclude patterns', () => {
  it('match folders, names at any depth and anchored paths like .gitignore', () => {
    expect(isExcluded('node_modules/a/b.js', ['node_modules/'])).toBe(true);
    expect(isExcluded('src/node_modules/a.js', ['node_modules/'])).toBe(true);
    expect(isExcluded('docs/.env', ['.env'])).toBe(true);
    expect(isExcluded('.env.local', ['.env.*'])).toBe(true);
    expect(isExcluded('a/b/debug.log', ['*.log'])).toBe(true);
    expect(isExcluded('build/out.txt', ['/build/out.txt'])).toBe(true);
    expect(isExcluded('x/build/out.txt', ['/build/out.txt'])).toBe(false);
    expect(isExcluded('docs/a/b.md', ['docs/**/*.md'])).toBe(true);
    expect(isExcluded('index.html', DEFAULT_EXCLUDES)).toBe(false);
    expect(isExcluded('environment.js', ['.env'])).toBe(false);
  });

  it('parses one pattern per line, ignoring comments', () => {
    expect(parsePatterns('a/\n# note\n\n *.tmp ')).toEqual(['a/', '*.tmp']);
  });
});

describe('publish plan', () => {
  it('first publish uploads every included file and lists what is excluded', async () => {
    const plan = await computePlan(files, profile());
    expect(plan.added.map((f) => f.path)).toEqual(['css/site.css', 'img/logo.png', 'index.html']);
    expect(plan.excluded).toEqual(['.env', '.git/config', 'node_modules/x/index.js']);
    expect(plan.added[0]!.sha256).toMatch(/^[0-9a-f]{64}$/);
    expect(plan.added[0]!.sha1).toBeUndefined();
  });

  it('next publish sends only new and changed files and reports removed ones', async () => {
    const first = await computePlan(files, profile());
    const last = { at: '', files: Object.fromEntries(first.all.map((f) => [f.path, f.sha256])) };
    last.files['old.html'] = 'abc';
    const next = { ...files, 'index.html': textFile('<h1>Hello</h1>'), 'new.js': textFile('1') };
    const plan = await computePlan(next, profile({ last }));
    expect(plan.changed.map((f) => f.path)).toEqual(['index.html']);
    expect(plan.added.map((f) => f.path)).toEqual(['new.js']);
    expect(plan.unchanged.map((f) => f.path)).toEqual(['css/site.css', 'img/logo.png']);
    expect(plan.removed).toEqual(['old.html']);
    const full = await computePlan(next, profile({ last }), { full: true });
    expect(full.added.length).toBe(4);
  });

  it('adds SHA-1 for services that address files by it', async () => {
    const plan = await computePlan({ 'a.txt': textFile('abc') }, profile({ kind: 'netlify' }));
    expect(plan.all[0]!.sha1).toBe('a9993e364706816aba3e25717850c26c9cd0d89d');
  });

  it('builds remote paths and parent folders', () => {
    expect(remotePath('/var/www/', 'a/b.html')).toBe('/var/www/a/b.html');
    expect(remotePath('', 'a.html')).toBe('a.html');
    expect(parentDirs(['a/b/c.txt', 'a/d.txt', 'x.txt'])).toEqual(['a', 'a/b']);
  });
});

/** In-memory SFTP/FTP server behind the native plugin contract. */
function fakeServer(opts: { fingerprint?: string; password?: string } = {}) {
  const fs = new Map<string, string>();
  const dirs = new Set<string>();
  const calls: string[] = [];
  const fail = (code: string, message: string, data?: unknown) => Object.assign(new Error(message), { code, data });
  const plugin: CodeviaTransferPlugin = {
    probe: async () => ({ fingerprint: opts.fingerprint ?? 'SHA256:abc', keyType: 'ssh-ed25519' }),
    connect: async (o) => {
      calls.push(`connect ${o.protocol} ${o.host}:${o.port}`);
      if (o.protocol === 'sftp' && o.hostKeyFingerprint !== (opts.fingerprint ?? 'SHA256:abc'))
        throw fail(o.hostKeyFingerprint ? 'HOST_KEY_MISMATCH' : 'HOST_KEY_UNKNOWN', 'host key', { fingerprint: opts.fingerprint ?? 'SHA256:abc' });
      if (o.auth.type === 'password' && o.auth.password !== (opts.password ?? 'pw')) throw fail('AUTH_FAILED', 'Authentication failed');
      return { sessionId: 's1' };
    },
    list: async (o) => ({ entries: [...fs.keys()].filter((k) => k.startsWith(o.path)).map((k) => ({ name: k, type: 'file' as const, size: 1 })) }),
    mkdir: async (o) => void (calls.push(`mkdir ${o.path}`), dirs.add(o.path)),
    upload: async (o) => void (calls.push(`upload ${o.path}`), fs.set(o.path, atob(o.dataBase64))),
    remove: async (o) => void (calls.push(`remove ${o.path}`), fs.delete(o.path)),
    disconnect: async () => void calls.push('disconnect'),
    generateKey: async () => ({ publicKey: 'ssh-ed25519 AAAA test', privateKey: 'ed25519-seed:AAAA', fingerprint: 'SHA256:x' }),
    http: async () => ({ status: 200, headers: {}, bodyBase64: '', url: '' }),
  };
  return { plugin, fs, dirs, calls };
}

describe('publishing to a file server (SFTP/FTP through the native plugin)', () => {
  it('creates folders, uploads changed files only, deletes removed files when asked, then disconnects', async () => {
    const srv = fakeServer();
    setTransferPlugin(srv.plugin);
    const p = profile({ host: 'example.com', username: 'me', remoteDir: '/var/www/site', hostKeyFingerprint: 'SHA256:abc', authType: 'password' });
    const plan = await computePlan(files, p);
    const res = await publish(p, { password: 'pw' }, files, plan);
    expect(res.uploaded).toBe(3);
    expect(srv.fs.get('/var/www/site/index.html')).toBe('<h1>Hi</h1>');
    expect(srv.calls).toContain('mkdir /var/www/site/css');
    expect(srv.calls.at(-1)).toBe('disconnect');

    const p2 = { ...p, deleteRemoved: true, last: { at: '', files: res.manifest } };
    const next = { ...files, 'index.html': textFile('<h1>v2</h1>') } as Files;
    delete next['css/site.css'];
    srv.calls.length = 0;
    const res2 = await publish(p2, { password: 'pw' }, next, await computePlan(next, p2));
    expect(srv.calls.filter((c) => c.startsWith('upload'))).toEqual(['upload /var/www/site/index.html']);
    expect(srv.calls).toContain('remove /var/www/site/css/site.css');
    expect(res2.removed).toBe(1);
  });

  it('refuses a server whose host key changed and reports the new fingerprint', async () => {
    setTransferPlugin(fakeServer({ fingerprint: 'SHA256:new' }).plugin);
    const p = profile({ host: 'h', username: 'u', hostKeyFingerprint: 'SHA256:old' });
    await expect(publish(p, { password: 'pw' }, files, await computePlan(files, p))).rejects.toMatchObject({ code: 'host-key-mismatch', fingerprint: 'SHA256:new' });
  });

  it('maps plugin errors to publish errors', () => {
    expect(transferError(Object.assign(new Error('x'), { code: 'AUTH_FAILED' })).code).toBe('auth');
    expect(transferError(Object.assign(new Error('x'), { code: 'CERT_UNTRUSTED', data: { fingerprint: 'SHA256:c' } }))).toMatchObject({ code: 'cert-untrusted', fingerprint: 'SHA256:c' });
  });
});

type Call = { url: string; method: string; headers: Record<string, string>; body: string };
function fakeApi(handler: (c: Call) => { status?: number; json?: unknown }) {
  const calls: Call[] = [];
  setApiTransport(async (req) => {
    const body = req.body === undefined ? '' : typeof req.body === 'string' ? req.body : decodeUtf8(req.body);
    const c = { url: req.url, method: req.method ?? 'GET', headers: req.headers ?? {}, body };
    calls.push(c);
    const r = handler(c);
    return { status: r.status ?? 200, headers: {}, body: encodeUtf8(JSON.stringify(r.json ?? {})) };
  });
  return calls;
}

describe('publishing through hosting APIs', () => {
  const site: Files = { 'index.html': textFile('<h1>Hi</h1>'), 'a.css': textFile('a{}'), 'b.css': textFile('a{}') };

  it('Netlify: digest deploy uploads only the files Netlify asks for and waits until ready', async () => {
    let polls = 0;
    const calls = fakeApi((c) => {
      if (c.method === 'POST' && c.url.endsWith('/deploys')) return { json: { id: 'd1', required: [sha1Of('a{}')] } };
      if (c.url.endsWith('/deploys/d1')) return { json: polls++ ? { state: 'ready', ssl_url: 'https://x.netlify.app' } : { state: 'processing' } };
      return { json: { id: 's1' } };
    });
    const p = profile({ kind: 'netlify', siteId: 's1' });
    const res = await publish(p, { token: 't' }, site, await computePlan(site, p));
    const deploy = calls.find((c) => c.url.endsWith('/sites/s1/deploys'))!;
    expect(JSON.parse(deploy.body).files).toEqual({ '/a.css': sha1Of('a{}'), '/b.css': sha1Of('a{}'), '/index.html': sha1Of('<h1>Hi</h1>') });
    expect(deploy.headers.Authorization).toBe('Bearer t');
    // Two files with the same content are uploaded once.
    expect(calls.filter((c) => c.method === 'PUT').map((c) => c.url)).toEqual(['https://api.netlify.com/api/v1/deploys/d1/files/a.css']);
    expect(res.url).toBe('https://x.netlify.app');
  }, 10_000);

  it('Vercel: uploads the files reported missing, then creates the deployment', async () => {
    let created = 0;
    const calls = fakeApi((c) => {
      if (c.url.includes('/v13/deployments') && c.method === 'POST')
        return created++ ? { json: { id: 'dpl', url: 'site-abc.vercel.app' } } : { status: 400, json: { error: { code: 'missing_files', missing: [sha1Of('<h1>Hi</h1>')] } } };
      if (c.url.includes('/v13/deployments/dpl')) return { json: { readyState: 'READY', url: 'site-abc.vercel.app', alias: ['site.vercel.app'] } };
      return { json: {} };
    });
    const p = profile({ kind: 'vercel', siteId: 'site' });
    const res = await publish(p, { token: 't' }, site, await computePlan(site, p));
    const uploads = calls.filter((c) => c.url.endsWith('/v2/files'));
    expect(uploads.map((c) => c.headers['x-vercel-digest'])).toEqual([sha1Of('<h1>Hi</h1>')]);
    expect(JSON.parse(calls.filter((c) => c.method === 'POST' && c.url.includes('/v13/deployments'))[0]!.body)).toMatchObject({ name: 'site', target: 'production' });
    expect(res.url).toBe('https://site.vercel.app');
  });

  it('Neocities: compares with the site by SHA-1 and deletes only files it published before', async () => {
    const calls = fakeApi((c) => {
      if (c.url.endsWith('/info')) return { json: { result: 'success', info: { sitename: 'me' } } };
      if (c.url.endsWith('/list'))
        return {
          json: {
            result: 'success',
            files: [
              { path: 'index.html', is_directory: false, sha1_hash: sha1Of('<h1>Hi</h1>') },
              { path: 'old.html', is_directory: false, sha1_hash: 'x' },
              { path: 'mine.html', is_directory: false, sha1_hash: 'y' },
            ],
          },
        };
      return { json: { result: 'success' } };
    });
    const p = profile({ kind: 'neocities', deleteRemoved: true, last: { at: '', files: { 'old.html': 'z' } } });
    const res = await publish(p, { token: 't' }, site, await computePlan(site, p));
    expect(calls.filter((c) => c.url.endsWith('/upload')).length).toBe(2);
    expect(calls.filter((c) => c.url.endsWith('/delete')).map((c) => decodeURIComponent(c.body))).toEqual(['filenames[]=old.html']);
    expect(res.url).toBe('https://me.neocities.org');
  });

  it('cPanel: token header, folder creation and multipart upload into the site folder', async () => {
    const calls = fakeApi((c) => (c.url.includes('/json-api/') ? { json: { cpanelresult: { event: { result: 1 } } } } : { json: { status: 1, data: { succeeded: 1, failed: 0 } } }));
    const p = profile({ kind: 'cpanel', host: 'host.example', username: 'me', remoteDir: 'public_html' });
    await publish(p, { token: 'TOKEN' }, { 'css/a.css': textFile('a{}') }, await computePlan({ 'css/a.css': textFile('a{}') }, p));
    expect(calls[0]!.headers.Authorization).toBe('cpanel me:TOKEN');
    expect(calls.some((c) => c.url.includes('cpanel_jsonapi_func=mkdir') && c.url.includes('path=public_html') && c.url.includes('name=css'))).toBe(true);
    const up = calls.find((c) => c.url.endsWith('/execute/Fileman/upload_files'))!;
    expect(up.url.startsWith('https://host.example:2083/')).toBe(true);
    expect(up.body).toContain('name="dir"\r\n\r\npublic_html/css');
    expect(up.body).toContain('filename="a.css"');
  });

  it('reports a rejected token as an authentication error', async () => {
    fakeApi(() => ({ status: 401, json: { message: 'Access Denied' } }));
    const p = profile({ kind: 'netlify', siteId: 's1' });
    await expect(publish(p, { token: 'bad' }, site, await computePlan(site, p))).rejects.toMatchObject({ code: 'auth' });
  });
});

function sha1Of(s: string): string {
  // Small synchronous SHA-1 for expected values (independent of the code under test).
  const msg = encodeUtf8(s);
  const ml = msg.length * 8;
  const withPad = new Uint8Array(((msg.length + 9 + 63) >> 6) << 6);
  withPad.set(msg);
  withPad[msg.length] = 0x80;
  const dv = new DataView(withPad.buffer);
  dv.setUint32(withPad.length - 4, ml);
  let [a, b, c, d, e] = [0x67452301, 0xefcdab89, 0x98badcfe, 0x10325476, 0xc3d2e1f0];
  const w = new Uint32Array(80);
  for (let i = 0; i < withPad.length; i += 64) {
    for (let t = 0; t < 16; t++) w[t] = dv.getUint32(i + t * 4);
    for (let t = 16; t < 80; t++) w[t] = ((w[t - 3]! ^ w[t - 8]! ^ w[t - 14]! ^ w[t - 16]!) << 1) | ((w[t - 3]! ^ w[t - 8]! ^ w[t - 14]! ^ w[t - 16]!) >>> 31);
    let [A, B, C, D, E] = [a, b, c, d, e];
    for (let t = 0; t < 80; t++) {
      const f = t < 20 ? (B & C) | (~B & D) : t < 40 ? B ^ C ^ D : t < 60 ? (B & C) | (B & D) | (C & D) : B ^ C ^ D;
      const k = t < 20 ? 0x5a827999 : t < 40 ? 0x6ed9eba1 : t < 60 ? 0x8f1bbcdc : 0xca62c1d6;
      const tmp = (((A << 5) | (A >>> 27)) + f + E + k + w[t]!) >>> 0;
      [E, D, C, B, A] = [D, C, (B << 30) | (B >>> 2), A, tmp];
    }
    [a, b, c, d, e] = [(a + A) >>> 0, (b + B) >>> 0, (c + C) >>> 0, (d + D) >>> 0, (e + E) >>> 0];
  }
  return [a, b, c, d, e].map((x) => (x >>> 0).toString(16).padStart(8, '0')).join('');
}
