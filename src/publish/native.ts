/**
 * Contract of the native plugin `CodeviaTransfer` (plugins/transfer, Swift).
 * SFTP (SSH), FTP and FTPS cannot be spoken from the WebView (no raw sockets), so the plugin does the
 * protocol work; everything else (what to upload, diffing, profiles, secrets) lives in TypeScript.
 *
 * Errors reject with `code` set to one of TransferErrorCode and a human-readable `message`
 * (English, never containing passwords or keys). HOST_KEY_* and CERT_UNTRUSTED carry `data.fingerprint`.
 */
import { registerPlugin } from '@capacitor/core';

export type TransferProtocol = 'sftp' | 'ftp' | 'ftps' | 'ftps-implicit';

export type TransferAuth =
  | { type: 'password'; password: string }
  /** `privateKey`: OpenSSH private key text (unencrypted ed25519 or RSA), or `ed25519-seed:<base64 32 bytes>`
   *  as returned by generateKey(). */
  | { type: 'key'; privateKey: string; passphrase?: string };

export interface ConnectOptions {
  protocol: TransferProtocol;
  host: string;
  port: number;
  username: string;
  auth: TransferAuth;
  /** SFTP: required. The server's host key fingerprint the user accepted ("SHA256:<base64, no padding>").
   *  A different key rejects with HOST_KEY_MISMATCH. */
  hostKeyFingerprint?: string;
  /** FTPS: SHA-256 fingerprint ("SHA256:…") of a server certificate the user chose to trust although
   *  iOS does not (self-signed, wrong name). Without it an untrusted certificate rejects with CERT_UNTRUSTED. */
  certFingerprint?: string;
  timeoutMs?: number;
}

export interface RemoteEntry {
  name: string;
  type: 'file' | 'dir' | 'link' | 'other';
  size: number;
  /** Seconds since 1970, when the server reports it. */
  mtime?: number;
}

export type TransferErrorCode =
  | 'HOST_KEY_UNKNOWN'
  | 'HOST_KEY_MISMATCH'
  | 'CERT_UNTRUSTED'
  | 'AUTH_FAILED'
  | 'CONNECT_FAILED'
  | 'TIMEOUT'
  | 'NOT_FOUND'
  | 'PERMISSION_DENIED'
  | 'TLS_FAILED'
  | 'PROTOCOL_ERROR'
  | 'NO_SESSION'
  | 'CANCELLED';

export interface HttpRequestOptions {
  url: string;
  method: 'GET' | 'POST' | 'PUT' | 'PATCH' | 'DELETE';
  headers?: Record<string, string>;
  /** Request body as base64 (binary-safe). */
  bodyBase64?: string;
  timeoutMs?: number;
}

export interface HttpResponseData {
  status: number;
  /** Header names in lower case. */
  headers: Record<string, string>;
  bodyBase64: string;
  url: string;
}

export interface CodeviaTransferPlugin {
  /** SFTP: reads the server's host key without logging in. FTPS: reads the server certificate.
   *  Resolves { fingerprint, keyType } ("ssh-ed25519", "ecdsa-sha2-nistp256", "ssh-rsa", "x509"). */
  probe(options: { protocol: TransferProtocol; host: string; port: number; timeoutMs?: number }): Promise<{ fingerprint: string; keyType: string; trusted?: boolean }>;
  connect(options: ConnectOptions): Promise<{ sessionId: string; banner?: string }>;
  list(options: { sessionId: string; path: string }): Promise<{ entries: RemoteEntry[] }>;
  /** Creates the directory and its missing parents; an existing directory is not an error. */
  mkdir(options: { sessionId: string; path: string }): Promise<void>;
  /** Writes the whole file (created or replaced). */
  upload(options: { sessionId: string; path: string; dataBase64: string }): Promise<void>;
  /** Deletes a file. A missing file is not an error. */
  remove(options: { sessionId: string; path: string }): Promise<void>;
  disconnect(options: { sessionId: string }): Promise<void>;
  /** New Ed25519 key pair: `publicKey` in OpenSSH format ("ssh-ed25519 AAAA… comment"),
   *  `privateKey` as "ed25519-seed:<base64>" (to be stored in the Keychain by the caller). */
  generateKey(options: { comment?: string }): Promise<{ publicKey: string; privateKey: string; fingerprint: string }>;
  /** Binary-safe HTTPS request through URLSession (Netlify, Vercel, Neocities, cPanel). */
  http(options: HttpRequestOptions): Promise<HttpResponseData>;
}

export const CodeviaTransfer = registerPlugin<CodeviaTransferPlugin>('CodeviaTransfer');
