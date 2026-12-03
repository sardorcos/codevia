/**
 * Publishing a project to the user's own hosting: file servers (SFTP, FTPS, FTP, cPanel) and static
 * hosts with an API (Netlify, Vercel, Neocities). GitHub Pages lives in the GitHub tool.
 *
 * A profile is stored in the project's metadata (no secrets); passwords, keys and tokens live in the
 * iOS Keychain under `publish:<profile id>` (see ./secrets.ts).
 */

export type TargetKind = 'sftp' | 'ftps' | 'ftps-implicit' | 'ftp' | 'cpanel' | 'netlify' | 'vercel' | 'neocities';

export interface PublishProfile {
  id: string;
  /** Shown in the list, e.g. "example.com (SFTP)". */
  name: string;
  kind: TargetKind;
  /** File servers and cPanel. */
  host?: string;
  port?: number;
  username?: string;
  /** Folder on the server the project is uploaded into (e.g. /var/www/site, public_html). */
  remoteDir?: string;
  /** SFTP: password or private key (the secret itself is in the Keychain). */
  authType?: 'password' | 'key';
  /** SFTP: host key fingerprint the user accepted ("SHA256:…"). */
  hostKeyFingerprint?: string;
  /** FTPS: fingerprint of a certificate the user chose to trust although iOS does not. */
  certFingerprint?: string;
  /** Netlify site id; Vercel project name. */
  siteId?: string;
  /** Address of the published site, opened after publishing. */
  siteUrl?: string;
  /** Vercel: team id (optional). */
  teamId?: string;
  /** Patterns of files that are never uploaded (see DEFAULT_EXCLUDES). */
  excludes: string[];
  /** Also delete from the server the files that were published before and are gone from the project. */
  deleteRemoved: boolean;
  /** The last successful publish: what was uploaded, by SHA-256 (path → hex). */
  last?: { at: string; files: Record<string, string>; url?: string };
}

/** Secret of a profile (Keychain). */
export interface PublishSecret {
  password?: string;
  /** OpenSSH private key text or "ed25519-seed:…" from the app's key generator. */
  privateKey?: string;
  passphrase?: string;
  /** API token (cPanel, Netlify, Vercel, Neocities). */
  token?: string;
  /** Public key of a generated key pair, to show again. */
  publicKey?: string;
}

export interface PlanFile {
  path: string;
  size: number;
  sha256: string;
  /** Services that address files by SHA-1 (Netlify, Vercel, Neocities). */
  sha1?: string;
}

export interface Plan {
  added: PlanFile[];
  changed: PlanFile[];
  unchanged: PlanFile[];
  /** Published before, no longer in the project (deleted on the server only with deleteRemoved). */
  removed: string[];
  /** Project files matched by an exclude pattern. */
  excluded: string[];
  /** Every included file (the services that take a full file list need it). */
  all: PlanFile[];
}

/** What a publish actually does once the target has looked at the plan. */
export interface Work {
  upload: PlanFile[];
  remove: string[];
}

export type PublishErrorCode =
  | 'auth'
  | 'host-key-unknown'
  | 'host-key-mismatch'
  | 'cert-untrusted'
  | 'network'
  | 'timeout'
  | 'not-found'
  | 'permission'
  | 'tls'
  | 'service'
  | 'invalid'
  | 'unsupported'
  | 'cancelled';

export class PublishError extends Error {
  constructor(
    readonly code: PublishErrorCode,
    message: string,
    /** HOST_KEY_* / CERT_UNTRUSTED: the fingerprint the server presented. */
    readonly fingerprint?: string,
  ) {
    super(message);
    this.name = 'PublishError';
  }
}

/** One publishing target, created for a single publish (see ./targets). */
export interface Deployer {
  /** Connects and checks access. */
  open(signal?: AbortSignal): Promise<void>;
  /** Turns the local plan into the work to do (some services know which files they already have). */
  prepare(plan: Plan, signal?: AbortSignal): Promise<Work>;
  upload(file: PlanFile, bytes: Uint8Array, signal?: AbortSignal): Promise<void>;
  remove(path: string, signal?: AbortSignal): Promise<void>;
  /** Completes the publish (a deploy on Netlify/Vercel) and returns the site address when known. */
  finish(signal?: AbortSignal): Promise<{ url?: string }>;
  close(): Promise<void>;
}
