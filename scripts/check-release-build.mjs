// Fails if the App Store build (dist/) contains test-only hooks (see src/core/test-hooks.ts).
// Run after `npm run build`; CI and Codemagic call it so a test build can never be shipped.
import { readdirSync, readFileSync } from 'node:fs';

const bad = [/\.__codevia=/, /get\("e2e"\)/, /get\("store"\)/];
const hits = [];
for (const f of readdirSync('dist/assets').filter((x) => x.endsWith('.js'))) {
  const text = readFileSync(`dist/assets/${f}`, 'utf8');
  for (const re of bad) if (re.test(text)) hits.push(`${f}: ${re}`);
}
if (hits.length) {
  console.error('Test hooks found in the release build:\n' + hits.join('\n'));
  process.exit(1);
}
console.log('Release build has no test hooks.');
