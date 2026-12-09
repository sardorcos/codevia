import { mkdtemp, rm, writeFile } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import { join, sep } from 'node:path';
import { pathToFileURL } from 'node:url';
import { IDBFactory } from 'fake-indexeddb';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import type { RunRequest, WorkerMessage } from '../../src/runtime/protocol';

const appBase = 'https://app.example.invalid/pyodide/';
const wheelPath = 'example_dependency-1.0-py3-none-any.whl';
const externalWheel = 'https://packages.example.invalid/' + wheelPath;
const bundledWheel = appBase + wheelPath;
const cdnWheel = 'https://cdn.jsdelivr.net/' + wheelPath;
const userRequest = 'https://data.example.invalid/sample.json';

function makeWorker() {
  const nativeFetch = vi.fn<typeof fetch>(async (input) => {
    const path = String(input);
    if (path.endsWith('pyodide-lock.json')) return Response.json({ packages: {} });
    if (path.endsWith('bundled.json')) return Response.json({ packages: [] });
    return new Response('fixture');
  });
  return {
    nativeFetch,
    worker: {
      location: { href: 'https://app.example.invalid/worker.js' },
      fetch: nativeFetch as typeof fetch,
      onmessage: null as ((event: { data: RunRequest | { type: 'preload'; base: string } }) => void) | null,
      postMessage: vi.fn<(message: WorkerMessage) => void>(),
    },
  };
}

describe('Python dependency network permission', () => {
  let fixtureDirectory: string;
  let harness: ReturnType<typeof makeWorker>;

  beforeEach(async () => {
    vi.resetModules();
    harness = makeWorker();
    vi.stubGlobal('self', harness.worker);
    vi.stubGlobal('indexedDB', new IDBFactory());
    let checkOfflinePackageUrl: (url: string) => void;
    vi.stubGlobal('loadTestPythonRuntime', () => ({
      version: 'fixture',
      FS: {
        analyzePath: () => ({ exists: false }),
        mkdirTree: vi.fn(),
        writeFile: vi.fn(),
      },
      registerJsModule(_name: string, module: { check_offline_package_url: (url: string) => void }) {
        checkOfflinePackageUrl = module.check_offline_package_url;
      },
      setStdout: vi.fn(),
      setStderr: vi.fn(),
      setStdin: vi.fn(),
      loadPackage: vi.fn(),
      async runPythonAsync(code: string) {
        const call = code.split('\n').at(-1) ?? '';
        const requirements = /^await (micropip\.(?:PackageManager\(_CodeviaOfflinePackages\)|install)(?:\.install)?)\((.*)\)$/.exec(call);
        if (!requirements) return;
        const [url] = JSON.parse(requirements[2]!) as string[];
        if (requirements[1]!.includes('PackageManager')) {
          checkOfflinePackageUrl(url!);
          await harness.worker.fetch(url!, { redirect: 'error' });
        } else await harness.worker.fetch(url!);
      },
      globals: {
        get: () => () => {
          void harness.worker.fetch(userRequest);
          return 0;
        },
      },
    }));
    fixtureDirectory = await mkdtemp(join(tmpdir(), 'codevia-python-test-'));
    await writeFile(join(fixtureDirectory, 'pyodide.mjs'), 'export const loadPyodide = globalThis.loadTestPythonRuntime;');
    await import('../../src/runtime/python.worker');
    harness.worker.onmessage!({ data: { type: 'preload', base: pathToFileURL(fixtureDirectory + sep).href } });
    await vi.waitFor(() => expect(harness.worker.postMessage).toHaveBeenCalledWith({ type: 'ready', version: 'fixture' }));
    harness.nativeFetch.mockClear();
  });

  afterEach(async () => {
    vi.unstubAllGlobals();
    if (fixtureDirectory) await rm(fixtureDirectory, { recursive: true, force: true });
  });

  async function run(wheel: string, allowNetwork: boolean, id = 'run') {
    harness.worker.onmessage!({ data: {
      type: 'run',
      id,
      base: appBase,
      entry: 'main.py',
      allowNetwork,
      files: [{ path: 'requirements.txt', text: true, content: wheel }],
    } });
    await vi.waitFor(() => expect(harness.worker.postMessage).toHaveBeenCalledWith(
      expect.objectContaining({ type: 'done', id, exitCode: 0 }),
    ));
  }

  it('blocks uncached external wheels with downloads off and preserves user-code fetch', async () => {
    await run(externalWheel, false);
    expect(harness.nativeFetch.mock.calls.map(([input]) => input)).toEqual([userRequest]);
    expect(harness.worker.postMessage).toHaveBeenCalledWith(
      expect.objectContaining({ type: 'stderr', text: expect.stringContaining('Download Python packages') }),
    );
  });

  it('allows bundled requests without following a redirect when downloads are off', async () => {
    await run(bundledWheel, false);
    expect(harness.nativeFetch).toHaveBeenCalledWith(bundledWheel, { redirect: 'error' });
  });

  it('keeps external wheel downloads available after opt-in', async () => {
    await run(externalWheel, true);
    expect(harness.nativeFetch.mock.calls.map(([input]) => input)).toContain(externalWheel);
  });

  it('can reuse a cached package after downloads are turned off', async () => {
    await run(cdnWheel, true, 'opted-in');
    expect(harness.nativeFetch.mock.calls.map(([input]) => input)).toContain(cdnWheel);
    harness.nativeFetch.mockClear();
    harness.worker.postMessage.mockClear();
    await run(cdnWheel, false);
    expect(harness.nativeFetch.mock.calls.map(([input]) => input)).toEqual([userRequest]);
    expect(harness.worker.postMessage.mock.calls.some(([message]) => message.type === 'stderr')).toBe(false);
  });
});
