/**
 * Passwords, keys and tokens of publish profiles: iOS Keychain (this device only, never iCloud),
 * memory on web/dev. Never in project metadata, files, exports or logs.
 */
import { getSecureStore } from '../github/secure-store';
import type { PublishSecret } from './types';

const key = (profileId: string) => `publish:${profileId}`;

export async function loadSecret(profileId: string): Promise<PublishSecret> {
  const raw = await getSecureStore().get(key(profileId));
  if (!raw) return {};
  try {
    return JSON.parse(raw) as PublishSecret;
  } catch {
    return {};
  }
}

export async function saveSecret(profileId: string, secret: PublishSecret): Promise<void> {
  const clean = Object.fromEntries(Object.entries(secret).filter(([, v]) => typeof v === 'string' && v !== '')) as PublishSecret;
  if (Object.keys(clean).length) await getSecureStore().set(key(profileId), JSON.stringify(clean));
  else await getSecureStore().remove(key(profileId));
}

export const removeSecret = (profileId: string): Promise<void> => getSecureStore().remove(key(profileId));
