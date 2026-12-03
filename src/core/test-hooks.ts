/**
 * Test-only switches (URL parameters `?e2e`, `?store=`, `?lang=` and the `__codevia` handle used by
 * the E2E suite and the screenshot script). They exist only in development, unit tests and builds made
 * with VITE_TEST_HOOKS=1; the App Store build (`npm run build`) compiles them out entirely.
 */
export const TEST_HOOKS: boolean = import.meta.env.DEV || import.meta.env.MODE === 'test' || import.meta.env.VITE_TEST_HOOKS === '1';

/** A URL parameter, read only in builds with test hooks. */
export function testParam(name: string): string | null {
  if (!TEST_HOOKS) return null;
  try {
    return new URLSearchParams(globalThis.location?.search ?? '').get(name);
  } catch {
    return null;
  }
}
