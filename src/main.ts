import { App } from './app';
import { applyDocumentLang, initI18n, t } from './i18n';
import './styles/app.css';
import { applyTheme } from './ui/theme';

/**
 * iOS Dynamic Type: WKWebView resolves `font: -apple-system-body` to the user's text size (17px by default).
 * The UI is laid out in px, so scale it as a whole, capped so the phone layout still fits.
 */
function applyDynamicType(): void {
  const probe = document.createElement('span');
  probe.style.font = '-apple-system-body';
  probe.style.position = 'absolute';
  probe.style.visibility = 'hidden';
  document.body.append(probe);
  const size = parseFloat(getComputedStyle(probe).fontSize);
  probe.remove();
  const supported = probe.style.font !== '';
  const textScale = supported && size ? Math.max(1, size / 17) : 1;
  const scale = Math.min(1.3, textScale);
  document.documentElement.style.setProperty('--welcome-text-scale', String(textScale));
  document.documentElement.style.setProperty('--ui-scale', String(scale));
  document.documentElement.classList.toggle('dynamic-type', scale > 1);
}
applyDocumentLang();
// Follow the system theme until the saved preference is read (avoids a flash of the wrong theme).
applyTheme('system');
applyDynamicType();
window.addEventListener('resize', applyDynamicType);

const root = document.getElementById('app')!;
const app = new App(root);

// The dictionary of the interface language (other than English/Russian) loads before the first render.
initI18n()
  .then(() => applyDocumentLang())
  .then(() => app.start())
  .catch((e) => {
    console.error(e);
    root.innerHTML = `<div class="fatal" role="alert"><h1>${t('Не удалось запустить приложение')}</h1><p></p><button class="btn primary">${t('Перезапустить')}</button></div>`;
    root.querySelector('.fatal p')!.textContent = String((e as Error)?.message ?? e);
    root.querySelector('.fatal button')!.addEventListener('click', () => location.reload());
  });

if (import.meta.env.DEV || (import.meta.env.MODE === 'e2e' && new URLSearchParams(location.search).has('e2e'))) {
  (globalThis as unknown as { __codevia: App }).__codevia = app;
}
