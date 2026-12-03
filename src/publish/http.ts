/**
 * HTTPS for the hosting APIs (Netlify, Vercel, Neocities, cPanel). In the iOS app requests go through
 * the native CodeviaTransfer plugin (binary bodies, no CORS); on web/dev and in tests through fetch.
 * Tokens are passed in by the caller and never logged.
 */
import { Capacitor } from '@capacitor/core';
import { base64ToBytes, bytesToBase64, decodeUtf8, encodeUtf8 } from '../core/bytes';
import { CodeviaTransfer } from './native';
import { PublishError } from './types';

export interface ApiRequest {
  url: string;
  method?: 'GET' | 'POST' | 'PUT' | 'PATCH' | 'DELETE';
  headers?: Record<string, string>;
  body?: Uint8Array | string;
  timeoutMs?: number;
  signal?: AbortSignal;
}

export interface ApiResponse {
  status: number;
  headers: Record<string, string>;
  body: Uint8Array;
  text(): string;
  json<T = unknown>(): T;
}

type Transport = (req: ApiRequest) => Promise<{ status: number; headers: Record<string, string>; body: Uint8Array }>;

const nativeTransport: Transport = async (req) => {
  const body = req.body === undefined ? undefined : typeof req.body === 'string' ? encodeUtf8(req.body) : req.body;
  const res = await CodeviaTransfer.http({
    url: req.url,
    method: req.method ?? 'GET',
    headers: req.headers,
    bodyBase64: body ? bytesToBase64(body) : undefined,
    timeoutMs: req.timeoutMs ?? 60_000,
  });
  return { status: res.status, headers: res.headers, body: base64ToBytes(res.bodyBase64 || '') };
};

const fetchTransport: Transport = async (req) => {
  const res = await fetch(req.url, {
    method: req.method ?? 'GET',
    headers: req.headers,
    body: req.body as BodyInit | undefined,
    signal: req.signal,
    credentials: 'omit',
    cache: 'no-store',
  });
  const headers: Record<string, string> = {};
  res.headers.forEach((v, k) => (headers[k.toLowerCase()] = v));
  return { status: res.status, headers, body: new Uint8Array(await res.arrayBuffer()) };
};

let override: Transport | null = null;
/** Tests: replace the transport (null restores the platform default). */
export function setApiTransport(t: Transport | null): void {
  override = t;
}

export async function api(req: ApiRequest): Promise<ApiResponse> {
  if (!/^https:\/\//i.test(req.url)) throw new PublishError('invalid', 'Only https:// addresses are supported');
  if (req.signal?.aborted) throw new PublishError('cancelled', 'Cancelled');
  const transport = override ?? (Capacitor.isNativePlatform() ? nativeTransport : fetchTransport);
  let res;
  try {
    res = await transport(req);
  } catch (e) {
    if (req.signal?.aborted || (e as Error)?.name === 'AbortError') throw new PublishError('cancelled', 'Cancelled');
    const msg = String((e as { message?: string })?.message ?? e);
    throw new PublishError(/time/i.test(msg) ? 'timeout' : 'network', msg);
  }
  return {
    ...res,
    text: () => decodeUtf8(res.body),
    json: <T>() => {
      try {
        return JSON.parse(decodeUtf8(res.body)) as T;
      } catch {
        return {} as T;
      }
    },
  };
}

/** Maps an HTTP error status of a hosting API to a PublishError with the service's own message. */
export function httpError(res: ApiResponse, service: string): PublishError {
  const data = res.json<{ message?: string; error?: string | { message?: string }; errors?: unknown }>();
  const detail =
    (typeof data.error === 'object' ? data.error?.message : data.error) || data.message || (Array.isArray(data.errors) ? data.errors.join(' ') : '') || res.text().slice(0, 200);
  const code = res.status === 401 ? 'auth' : res.status === 403 ? 'permission' : res.status === 404 ? 'not-found' : 'service';
  return new PublishError(code, `${service}: HTTP ${res.status}${detail ? ` — ${detail}` : ''}`);
}

/** multipart/form-data body. */
export function multipart(parts: Array<{ name: string; value: string } | { name: string; filename: string; data: Uint8Array; type?: string }>): { body: Uint8Array; contentType: string } {
  const boundary = `----codevia${Math.random().toString(16).slice(2)}${Date.now().toString(16)}`;
  const chunks: Uint8Array[] = [];
  const quote = (s: string) => s.replace(/["\r\n]/g, (c) => encodeURIComponent(c));
  for (const p of parts) {
    if ('data' in p) {
      chunks.push(encodeUtf8(`--${boundary}\r\nContent-Disposition: form-data; name="${quote(p.name)}"; filename="${quote(p.filename)}"\r\nContent-Type: ${p.type ?? 'application/octet-stream'}\r\n\r\n`));
      chunks.push(p.data);
      chunks.push(encodeUtf8('\r\n'));
    } else {
      chunks.push(encodeUtf8(`--${boundary}\r\nContent-Disposition: form-data; name="${quote(p.name)}"\r\n\r\n${p.value}\r\n`));
    }
  }
  chunks.push(encodeUtf8(`--${boundary}--\r\n`));
  const size = chunks.reduce((a, c) => a + c.length, 0);
  const body = new Uint8Array(size);
  let at = 0;
  for (const c of chunks) {
    body.set(c, at);
    at += c.length;
  }
  return { body, contentType: `multipart/form-data; boundary=${boundary}` };
}
