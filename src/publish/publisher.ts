/** Runs a publish: connect, work out what to send, upload, delete, finish. */
import type { Files } from '../core/types';
import { fileBytes, manifestOf } from './plan';
import { createDeployer } from './targets';
import { PublishError, type Plan, type PublishProfile, type PublishSecret, type Work } from './types';

export interface PublishProgress {
  stage: 'connect' | 'prepare' | 'upload' | 'remove' | 'finish';
  done: number;
  total: number;
  path?: string;
}

export interface PublishResult {
  uploaded: number;
  removed: number;
  url?: string;
  /** Manifest to store as `profile.last.files`. */
  manifest: Record<string, string>;
  work: Work;
}

export async function publish(
  profile: PublishProfile,
  secret: PublishSecret,
  files: Files,
  plan: Plan,
  onProgress: (p: PublishProgress) => void = () => undefined,
  signal?: AbortSignal,
): Promise<PublishResult> {
  const d = await createDeployer(profile, secret);
  onProgress({ stage: 'connect', done: 0, total: 0 });
  await d.open(signal);
  try {
    onProgress({ stage: 'prepare', done: 0, total: 0 });
    const work = await d.prepare(plan, signal);
    const total = work.upload.length + work.remove.length;
    let done = 0;
    for (const f of work.upload) {
      if (signal?.aborted) throw new PublishError('cancelled', 'Cancelled');
      const file = files[f.path];
      if (!file) continue;
      onProgress({ stage: 'upload', done, total, path: f.path });
      await d.upload(f, fileBytes(file), signal);
      done++;
    }
    for (const path of work.remove) {
      if (signal?.aborted) throw new PublishError('cancelled', 'Cancelled');
      onProgress({ stage: 'remove', done, total, path });
      await d.remove(path, signal);
      done++;
    }
    onProgress({ stage: 'finish', done, total });
    const { url } = await d.finish(signal);
    return { uploaded: work.upload.length, removed: work.remove.length, url, manifest: manifestOf(plan), work };
  } finally {
    await d.close();
  }
}
