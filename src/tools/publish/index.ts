/**
 * Publish tool: upload the open project to the user's own server (SFTP, FTPS, FTP, cPanel) or a static
 * host (Netlify, Vercel, Neocities). Every step is visible and starts only when the user taps:
 * connect → check the server's identity → review exactly which files change → publish.
 */
import { t } from '../../i18n';
import { formatBytes, makeId } from '../../core/bytes';
import type { Files } from '../../core/types';
import { copyText } from '../../platform/native';
import { CodeviaTransfer, type TransferProtocol } from '../../publish/native';
import { computePlan, DEFAULT_EXCLUDES, parsePatterns } from '../../publish/plan';
import { publish } from '../../publish/publisher';
import { loadSecret, removeSecret, saveSecret } from '../../publish/secrets';
import { DEFAULT_PORTS, listRemote, nativeAvailable, needsNativeApp, netlifyCreateSite, netlifySites, transferError } from '../../publish/targets';
import { PublishError, type Plan, type PublishProfile, type PublishSecret, type TargetKind } from '../../publish/types';
import type { Tool, ToolContext } from '../types';
import { callout, esc, icon, Life, Nav, spinnerLine, Task, type Screen } from '../github/ui';
import './publish.css';

interface KindInfo {
  kind: TargetKind;
  title: string;
  description: string;
  group: 'server' | 'host';
  icon: string;
}

export const KINDS: KindInfo[] = [
  { kind: 'sftp', title: 'SFTP', description: 'Свой сервер или хостинг по SSH: шифрование, вход по паролю или ключу', group: 'server', icon: 'lock' },
  { kind: 'ftps', title: 'FTPS', description: 'FTP с шифрованием TLS (порт 21) — есть почти на любом хостинге', group: 'server', icon: 'server' },
  { kind: 'ftps-implicit', title: 'FTPS (implicit)', description: 'FTP поверх TLS на порту 990', group: 'server', icon: 'server' },
  { kind: 'ftp', title: 'FTP', description: 'Без шифрования: пароль и файлы передаются открыто', group: 'server', icon: 'server' },
  { kind: 'cpanel', title: 'cPanel', description: 'Хостинг с панелью cPanel: загрузка по API-токену', group: 'server', icon: 'grid' },
  { kind: 'netlify', title: 'Netlify', description: 'Статический сайт на домене *.netlify.app', group: 'host', icon: 'globe' },
  { kind: 'vercel', title: 'Vercel', description: 'Статический сайт на домене *.vercel.app', group: 'host', icon: 'globe' },
  { kind: 'neocities', title: 'Neocities', description: 'Бесплатный хостинг для личных сайтов, *.neocities.org', group: 'host', icon: 'globe' },
];
const kindInfo = (k: TargetKind) => KINDS.find((x) => x.kind === k)!;

/** Where the token for a service is created (opened in Safari). */
const TOKEN_HELP: Partial<Record<TargetKind, { url: string; text: string }>> = {
  netlify: { url: 'https://app.netlify.com/user/applications#personal-access-tokens', text: 'Netlify → User settings → Applications → Personal access tokens' },
  vercel: { url: 'https://vercel.com/account/tokens', text: 'Vercel → Account settings → Tokens' },
  neocities: { url: 'https://neocities.org/settings', text: 'Neocities → Settings → API Key' },
  cpanel: { url: 'https://docs.cpanel.net/cpanel/security/manage-api-tokens-in-cpanel/', text: 'cPanel → Security → Manage API Tokens' },
};

export function errorMessage(e: unknown): string {
  if (!(e instanceof PublishError)) return String((e as Error)?.message ?? e);
  switch (e.code) {
    case 'auth':
      return t('Сервер не принял логин, пароль, ключ или токен. Проверьте их и попробуйте снова.');
    case 'host-key-mismatch':
      return t('Ключ сервера изменился. Это бывает после переустановки сервера, но может означать подмену. Подключение остановлено.');
    case 'cert-untrusted':
      return t('iOS не доверяет сертификату сервера (самоподписанный или выдан на другое имя).');
    case 'timeout':
      return t('Сервер не ответил вовремя. Проверьте адрес, порт и интернет.');
    case 'network':
      return t('Не удалось подключиться: {message}', { message: e.message });
    case 'not-found':
      return t('Не найдено на сервере: {message}', { message: e.message });
    case 'permission':
      return t('Нет прав на запись в эту папку: {message}', { message: e.message });
    case 'tls':
      return t('Не удалось установить защищённое соединение: {message}. Если сервер требует повторного использования TLS-сессии, используйте SFTP.', { message: e.message });
    case 'unsupported':
      return t('SFTP и FTP работают в приложении Codevia на iPhone и iPad.');
    case 'cancelled':
      return t('Отменено');
    default:
      return e.message;
  }
}

function mount(root: HTMLElement, ctx: ToolContext): () => void {
  const life = new Life();
  const nav = new Nav(root, life);
  root.classList.add('pub');

  const profiles = (): PublishProfile[] => ctx.project()?.publish ?? [];
  const saveProfile = async (p: PublishProfile) => {
    const list = profiles().filter((x) => x.id !== p.id);
    await ctx.updateMeta({ publish: [...list, p] });
  };
  const deleteProfile = async (p: PublishProfile) => {
    await ctx.updateMeta({ publish: profiles().filter((x) => x.id !== p.id) });
    await removeSecret(p.id);
  };

  // ---------------------------------------------------------------- list
  const listScreen: Screen = {
    title: t('Публикация'),
    render(body) {
      const list = profiles();
      body.innerHTML = `<div class="gh-section">
        <p class="gh-note">${esc(t('Загрузите проект на свой сервер или хостинг. Перед загрузкой видно, какие файлы новые, изменённые или будут удалены; отправляются только изменения.'))}</p>
        ${
          list.length
            ? `<div class="list" role="list">${list
                .map(
                  (p) => `<button class="row-button" role="listitem" data-open="${esc(p.id)}"><span class="tool-ico">${icon(kindInfo(p.kind).icon)}</span>
            <span class="row-main"><span class="row-title">${esc(p.name)}</span><span class="row-description">${esc(kindInfo(p.kind).title)} · ${
              p.last ? esc(t('опубликовано {date}', { date: new Date(p.last.at).toLocaleString() })) : esc(t('ещё не публиковался'))
            }</span></span>${icon('chevron', 'sm')}</button>`,
                )
                .join('')}</div>`
            : `<div class="gh-empty">${icon('upload', 'xl')}<p>${esc(t('Мест публикации пока нет.'))}</p></div>`
        }
        <button class="btn primary full" data-add>${icon('plus', 'sm')} ${esc(t('Добавить место публикации'))}</button>
        <p class="form-help">${esc(t('GitHub Pages — в инструменте GitHub («Опубликовать сайт»).'))}</p>
      </div>`;
      body.querySelector('[data-add]')!.addEventListener('click', () => nav.push(kindScreen()));
      body.querySelectorAll<HTMLElement>('[data-open]').forEach((b) =>
        b.addEventListener('click', () => {
          const p = profiles().find((x) => x.id === b.dataset.open);
          if (p) nav.push(planScreen(p));
        }),
      );
    },
  };

  // ---------------------------------------------------------------- choose a kind
  const kindScreen = (): Screen => ({
    title: t('Куда публиковать'),
    render(body) {
      const group = (g: KindInfo['group'], title: string) =>
        `<h3 class="section-heading tool-group">${esc(title)}</h3><div class="list" role="list">${KINDS.filter((k) => k.group === g)
          .map((k) => {
            const off = needsNativeApp(k.kind) && !nativeAvailable();
            return `<button class="row-button tool-row" role="listitem" data-kind="${k.kind}" ${off ? 'aria-disabled="true"' : ''}><span class="tool-ico">${icon(k.icon)}</span>
              <span class="row-main"><span class="row-title">${esc(k.title)}</span><span class="row-description">${esc(t(k.description))}${off ? ` · ${esc(t('в приложении на iPhone и iPad'))}` : ''}</span></span>${icon('chevron', 'sm')}</button>`;
          })
          .join('')}</div>`;
      body.innerHTML = `<div class="gh-section">${group('server', t('Свой сервер или хостинг'))}${group('host', t('Хостинги статических сайтов'))}</div>`;
      body.querySelectorAll<HTMLElement>('[data-kind]').forEach((b) =>
        b.addEventListener('click', () => {
          if (b.getAttribute('aria-disabled') === 'true') {
            ctx.toast(t('SFTP и FTP работают в приложении Codevia на iPhone и iPad.'));
            return;
          }
          const kind = b.dataset.kind as TargetKind;
          const project = ctx.project();
          nav.push(
            formScreen({
              id: makeId(),
              name: project ? `${project.name} · ${kindInfo(kind).title}` : kindInfo(kind).title,
              kind,
              port: DEFAULT_PORTS[kind],
              remoteDir: kind === 'cpanel' ? 'public_html' : '',
              authType: 'password',
              excludes: [...DEFAULT_EXCLUDES],
              deleteRemoved: false,
            }, true),
          );
        }),
      );
    },
  });

  // ---------------------------------------------------------------- form
  const formScreen = (initial: PublishProfile, isNew: boolean): Screen => ({
    title: isNew ? kindInfo(initial.kind).title : t('Настройки публикации'),
    render(body) {
      const p: PublishProfile = structuredClone(initial);
      let secret: PublishSecret = {};
      const server = ['sftp', 'ftps', 'ftps-implicit', 'ftp', 'cpanel'].includes(p.kind);
      const help = TOKEN_HELP[p.kind];
      const field = (id: string, label: string, value: string, attrs = '') =>
        `<div class="field"><label class="field-label" for="pub-${id}">${esc(label)}</label><input id="pub-${id}" class="text-input ${/host|user|dir|site|token|key/.test(id) ? 'mono' : ''}" data-f="${id}" value="${esc(value)}" autocapitalize="off" autocorrect="off" spellcheck="false" ${attrs}></div>`;
      body.innerHTML = `<form class="gh-section stack" data-form novalidate>
        ${p.kind === 'ftp' ? callout(esc(t('FTP без шифрования: пароль и файлы видны в сети. Используйте SFTP или FTPS, если хостинг их поддерживает.')), 'warning') : ''}
        ${field('name', t('Название'), p.name)}
        ${
          server
            ? `${field('host', p.kind === 'cpanel' ? t('Адрес cPanel (домен или сервер)') : t('Сервер'), p.host ?? '', 'inputmode="url" placeholder="example.com"')}
          ${field('port', t('Порт'), String(p.port ?? DEFAULT_PORTS[p.kind]), 'inputmode="numeric"')}
          ${field('user', t('Имя пользователя'), p.username ?? '')}`
            : ''
        }
        ${
          p.kind === 'sftp'
            ? `<div class="field"><span class="field-label">${esc(t('Вход'))}</span>
          <div class="segmented" role="group"><button type="button" data-auth="password" class="${p.authType !== 'key' ? 'active' : ''}">${esc(t('Пароль'))}</button><button type="button" data-auth="key" class="${p.authType === 'key' ? 'active' : ''}">${esc(t('SSH-ключ'))}</button></div></div>
          <div data-auth-box></div>`
            : p.kind === 'cpanel' || !server
              ? `${field('token', p.kind === 'neocities' ? t('API-ключ') : t('Токен доступа'), '', 'type="password" autocomplete="off"')}
            ${help ? `<p class="form-help">${esc(t('Где взять: {path}', { path: help.text }))} <button type="button" class="link-btn" data-help>${esc(t('Открыть'))}</button></p>` : ''}`
              : field('password', t('Пароль'), '', 'type="password" autocomplete="off"')
        }
        ${server ? field('dir', t('Папка на сервере'), p.remoteDir ?? '', `placeholder="${p.kind === 'cpanel' ? 'public_html' : '/var/www/site'}"`) : ''}
        ${p.kind === 'netlify' ? `<div class="field"><span class="field-label">${esc(t('Сайт Netlify'))}</span><div data-sites class="stack"><p class="form-help">${esc(t('Введите токен и загрузите список сайтов или создайте новый.'))}</p></div>
          <div class="btn-row"><button type="button" class="btn secondary tiny" data-load-sites>${esc(t('Загрузить сайты'))}</button><button type="button" class="btn secondary tiny" data-new-site>${icon('plus', 'sm')} ${esc(t('Новый сайт'))}</button></div></div>` : ''}
        ${p.kind === 'vercel' ? `${field('site', t('Название проекта Vercel'), p.siteId ?? '', 'placeholder="my-site"')}${field('team', t('ID команды (необязательно)'), p.teamId ?? '')}` : ''}
        ${p.kind !== 'netlify' && p.kind !== 'vercel' ? field('url', t('Адрес сайта (необязательно)'), p.siteUrl ?? '', 'inputmode="url" placeholder="https://example.com"') : ''}
        <details class="pub-more"><summary>${esc(t('Исключения и удаление файлов'))}</summary>
          <div class="field"><label class="field-label" for="pub-ex">${esc(t('Не загружать (по шаблону в строке)'))}</label>
          <textarea id="pub-ex" class="text-input textarea mono" rows="5" data-f="excludes" autocapitalize="off" autocorrect="off" spellcheck="false">${esc(p.excludes.join('\n'))}</textarea></div>
          ${
            p.kind === 'netlify' || p.kind === 'vercel'
              ? `<p class="form-help">${esc(t('Каждая публикация на Netlify и Vercel — полная копия проекта: удалённые из проекта файлы исчезают с сайта автоматически.'))}</p>`
              : `<label class="setting-row switch-row"><span class="row-main"><span class="row-title">${esc(t('Удалять с сервера файлы, удалённые из проекта'))}</span><span class="row-description">${esc(t('Только файлы, которые Codevia загружал раньше. Перед удалением список покажется в предпросмотре.'))}</span></span><input type="checkbox" class="switch" data-f="delete" ${p.deleteRemoved ? 'checked' : ''}></label>`
          }
        </details>
        <div data-status></div>
        <div class="stack">
          <button type="button" class="btn secondary full" data-test>${icon('refresh', 'sm')} ${esc(t('Проверить подключение'))}</button>
          <button type="submit" class="btn primary full">${esc(isNew ? t('Сохранить') : t('Сохранить изменения'))}</button>
          ${isNew ? '' : `<button type="button" class="btn danger full" data-delete>${icon('trash', 'sm')} ${esc(t('Удалить место публикации'))}</button>`}
        </div>
        <p class="form-help">${icon('lock', 'xs')} ${esc(t('Пароли, ключи и токены хранятся только в Связке ключей этого устройства.'))}</p>
      </form>`;

      const form = body.querySelector<HTMLFormElement>('[data-form]')!;
      const status = body.querySelector<HTMLElement>('[data-status]')!;
      const val = (f: string) => body.querySelector<HTMLInputElement | HTMLTextAreaElement>(`[data-f="${f}"]`)?.value.trim() ?? '';

      void loadSecret(p.id).then((s) => {
        if (life.dead) return;
        secret = s;
        const tok = body.querySelector<HTMLInputElement>('[data-f="token"]');
        const pw = body.querySelector<HTMLInputElement>('[data-f="password"]');
        if (tok && s.token) tok.placeholder = '••••••••';
        if (pw && s.password) pw.placeholder = '••••••••';
        renderAuth();
      });

      const renderAuth = () => {
        const box = body.querySelector<HTMLElement>('[data-auth-box]');
        if (!box) return;
        if (p.authType !== 'key') {
          box.innerHTML = field('password', t('Пароль'), '', `type="password" autocomplete="off" ${secret.password ? 'placeholder="••••••••"' : ''}`);
          return;
        }
        box.innerHTML = `<div class="stack">
          ${
            secret.publicKey
              ? `<div class="field"><span class="field-label">${esc(t('Открытый ключ — добавьте его на сервер (~/.ssh/authorized_keys или панель хостинга)'))}</span><pre class="console log-pre pub-key">${esc(secret.publicKey)}</pre>
              <button type="button" class="btn secondary tiny" data-copy-key>${icon('copy', 'sm')} ${esc(t('Скопировать открытый ключ'))}</button></div>`
              : ''
          }
          <button type="button" class="btn secondary full" data-gen>${icon('lock', 'sm')} ${esc(secret.privateKey ? t('Создать новый ключ') : t('Создать SSH-ключ на устройстве'))}</button>
          <div class="field"><label class="field-label" for="pub-key">${esc(t('…или вставьте свой закрытый ключ (OpenSSH)'))}</label>
          <textarea id="pub-key" class="text-input textarea mono" rows="3" data-f="key" placeholder="-----BEGIN OPENSSH PRIVATE KEY-----" autocapitalize="off" autocorrect="off" spellcheck="false"></textarea></div>
        </div>`;
        box.querySelector('[data-copy-key]')?.addEventListener('click', () => void copyText(secret.publicKey ?? '').then(() => ctx.toast(t('Скопировано'), 'success')));
        box.querySelector('[data-gen]')!.addEventListener('click', async () => {
          if (!nativeAvailable()) return ctx.toast(t('SFTP и FTP работают в приложении Codevia на iPhone и iPad.'));
          const k = await CodeviaTransfer.generateKey({ comment: `codevia@${p.name.replace(/\s+/g, '-').slice(0, 40)}` });
          secret = { ...secret, privateKey: k.privateKey, publicKey: k.publicKey };
          await saveSecret(p.id, secret);
          renderAuth();
          ctx.toast(t('Ключ создан. Добавьте открытый ключ на сервер.'), 'success');
        });
      };
      body.querySelectorAll<HTMLElement>('[data-auth]').forEach((b) =>
        b.addEventListener('click', () => {
          p.authType = b.dataset.auth as 'password' | 'key';
          body.querySelectorAll('[data-auth]').forEach((x) => x.classList.toggle('active', x === b));
          renderAuth();
        }),
      );
      body.querySelector('[data-help]')?.addEventListener('click', () => help && ctx.openExternal(help.url));

      const collect = (): PublishProfile => {
        p.name = val('name') || p.name;
        if (server) {
          p.host = val('host').replace(/^[a-z]+:\/\//i, '').replace(/\/.*$/, '');
          p.port = Number(val('port')) || DEFAULT_PORTS[p.kind];
          p.username = val('user');
          p.remoteDir = val('dir');
        }
        if (p.kind === 'vercel') {
          p.siteId = val('site');
          p.teamId = val('team') || undefined;
        }
        const url = val('url');
        if (url || p.kind !== 'netlify') p.siteUrl = url || p.siteUrl;
        p.excludes = parsePatterns(val('excludes'));
        const del = body.querySelector<HTMLInputElement>('[data-f="delete"]');
        if (del) p.deleteRemoved = del.checked;
        const pw = val('password');
        const tok = val('token');
        const key = val('key');
        if (pw) secret.password = pw;
        if (tok) secret.token = tok;
        if (key) secret = { ...secret, privateKey: key, publicKey: undefined };
        return p;
      };
      const validate = (): string | null => {
        if (server && !p.host) return t('Укажите сервер');
        if (server && !p.username) return t('Укажите имя пользователя');
        if ((p.kind === 'cpanel' || !server) && !secret.token) return t('Укажите токен');
        if (p.kind === 'netlify' && !p.siteId) return t('Выберите или создайте сайт Netlify');
        if (p.kind === 'vercel' && !/^[a-z0-9][a-z0-9-_.]{0,99}$/i.test(p.siteId ?? '')) return t('Название проекта Vercel: латиница, цифры и дефис');
        return null;
      };

      // Netlify sites
      const sitesBox = body.querySelector<HTMLElement>('[data-sites]');
      const showSites = (sites: Array<{ id: string; name: string; url: string }>) => {
        if (!sitesBox) return;
        sitesBox.innerHTML = sites.length
          ? `<select class="select" data-site-select>${sites.map((s) => `<option value="${esc(s.id)}" data-url="${esc(s.url)}" ${s.id === p.siteId ? 'selected' : ''}>${esc(s.name)} — ${esc(s.url)}</option>`).join('')}</select>`
          : `<p class="form-help">${esc(t('Сайтов нет — создайте новый.'))}</p>`;
        const sel = sitesBox.querySelector<HTMLSelectElement>('select');
        const pick = () => {
          if (!sel) return;
          p.siteId = sel.value;
          p.siteUrl = sel.selectedOptions[0]?.dataset.url;
        };
        sel?.addEventListener('change', pick);
        pick();
      };
      if (p.kind === 'netlify' && p.siteId) showSites([{ id: p.siteId, name: p.name, url: p.siteUrl ?? '' }]);
      body.querySelector('[data-load-sites]')?.addEventListener('click', async () => {
        collect();
        if (!secret.token) return ctx.toast(t('Укажите токен'), 'error');
        sitesBox!.innerHTML = spinnerLine(t('Загрузка…'));
        try {
          showSites(await netlifySites(secret.token));
        } catch (e) {
          sitesBox!.innerHTML = callout(esc(errorMessage(e)), 'danger');
        }
      });
      body.querySelector('[data-new-site]')?.addEventListener('click', async () => {
        collect();
        if (!secret.token) return ctx.toast(t('Укажите токен'), 'error');
        try {
          const s = await netlifyCreateSite(secret.token);
          showSites([s]);
          ctx.toast(t('Сайт создан: {url}', { url: s.url }), 'success');
        } catch (e) {
          ctx.toast(errorMessage(e), 'error');
        }
      });

      body.querySelector('[data-test]')!.addEventListener('click', async () => {
        collect();
        const problem = validate();
        if (problem) {
          status.innerHTML = callout(esc(problem), 'warning');
          return;
        }
        status.innerHTML = spinnerLine(t('Подключение…'));
        try {
          const entries = await connectWithTrust(p, secret, ctx);
          if (life.dead) return;
          status.innerHTML = callout(
            `${esc(t('Подключение работает.'))}${entries.length ? `<div class="subtxt mono">${esc(entries.slice(0, 8).join('  '))}${entries.length > 8 ? ' …' : ''}</div>` : ''}`,
            'success',
          );
        } catch (e) {
          if (!life.dead) status.innerHTML = callout(esc(errorMessage(e)), 'danger');
        }
      });

      form.addEventListener('submit', async (e) => {
        e.preventDefault();
        collect();
        const problem = validate();
        if (problem) {
          status.innerHTML = callout(esc(problem), 'warning');
          return;
        }
        await saveSecret(p.id, secret);
        await saveProfile(p);
        ctx.toast(t('Сохранено'), 'success');
        nav.home();
        if (isNew) nav.push(planScreen(p));
      });
      body.querySelector('[data-delete]')?.addEventListener('click', async () => {
        const ok = await ctx.confirm({ title: t('Удалить место публикации?'), message: t('Файлы на сервере не удаляются. Пароль или токен будет удалён с устройства.'), ok: t('Удалить'), destructive: true });
        if (!ok) return;
        await deleteProfile(p);
        nav.home();
      });
    },
  });

  // ---------------------------------------------------------------- plan + publish
  const planScreen = (p0: PublishProfile): Screen => ({
    title: p0.name,
    render(body) {
      let p = profiles().find((x) => x.id === p0.id) ?? p0;
      let full = false;
      let plan: Plan | null = null;
      const draw = async () => {
        body.innerHTML = spinnerLine(t('Сравниваем файлы…'));
        const files: Files = ctx.project()?.files ?? {};
        plan = await computePlan(files, p, { full });
        if (life.dead) return;
        const group = (title: string, items: string[], cls: string, open = false) =>
          items.length
            ? `<details class="pub-group" ${open ? 'open' : ''}><summary><span class="pub-dot ${cls}"></span>${esc(title)} <span class="muted">${items.length}</span></summary><ul class="pub-files mono">${items
                .slice(0, 300)
                .map((x) => `<li>${esc(x)}</li>`)
                .join('')}${items.length > 300 ? `<li class="muted">${esc(t('и ещё {count}', { count: items.length - 300 }))}</li>` : ''}</ul></details>`
            : '';
        const removing = p.deleteRemoved && p.kind !== 'netlify' && p.kind !== 'vercel' ? plan.removed : [];
        const toSend = plan.added.length + plan.changed.length;
        const bytes = [...plan.added, ...plan.changed].reduce((a, f) => a + f.size, 0);
        body.innerHTML = `<div class="gh-section">
          <div class="pub-target">${icon(kindInfo(p.kind).icon)}<div class="grow"><div class="row-title">${esc(kindInfo(p.kind).title)}${p.host ? ` · <span class="mono">${esc(p.username ?? '')}@${esc(p.host)}</span>` : ''}</div>
            <div class="row-description">${esc(p.remoteDir || p.siteId || p.siteUrl || '')}</div></div>
            <button class="btn ghost tiny" data-edit>${esc(t('Изменить'))}</button></div>
          ${p.last ? `<p class="form-help">${esc(t('Последняя публикация: {date}', { date: new Date(p.last.at).toLocaleString() }))}</p>` : ''}
          <h3 class="section-heading">${esc(t('Что изменится'))}</h3>
          ${
            p.kind === 'netlify' || p.kind === 'vercel' || p.kind === 'neocities'
              ? `<p class="form-help">${esc(t('Сервис сам сравнит файлы по отпечаткам и попросит только те, которых у него нет.'))}</p>`
              : ''
          }
          ${group(t('Новые'), plan.added.map((f) => f.path), 'add', true)}
          ${group(t('Изменённые'), plan.changed.map((f) => f.path), 'mod', true)}
          ${group(t('Будут удалены с сервера'), removing, 'del', true)}
          ${group(t('Без изменений'), plan.unchanged.map((f) => f.path), 'same')}
          ${group(t('Не загружаются (исключения)'), plan.excluded, 'skip')}
          ${!toSend && !removing.length ? callout(esc(t('Всё уже опубликовано — изменений нет.')), 'success') : ''}
          ${p.last ? `<label class="setting-row switch-row"><span class="row-main"><span class="row-title">${esc(t('Загрузить всё заново'))}</span><span class="row-description">${esc(t('Если файлы на сервере меняли не из Codevia'))}</span></span><input type="checkbox" class="switch" data-full ${full ? 'checked' : ''}></label>` : ''}
          <div data-run>
            <button class="btn primary full" data-publish ${!toSend && !removing.length && p.kind !== 'netlify' && p.kind !== 'vercel' ? 'disabled' : ''}>${icon('upload', 'sm')} ${esc(
              toSend ? t('Опубликовать: {count} · {size}', { count: toSend, size: formatBytes(bytes) }) : t('Опубликовать'),
            )}</button>
          </div>
          ${p.siteUrl || p.last?.url ? `<button class="btn ghost full" data-site>${icon('external', 'sm')} ${esc(t('Открыть сайт'))}</button>` : ''}
        </div>`;
        body.querySelector('[data-edit]')!.addEventListener('click', () => nav.push(formScreen(p, false)));
        body.querySelector('[data-site]')?.addEventListener('click', () => ctx.openExternal(p.last?.url || p.siteUrl || ''));
        body.querySelector<HTMLInputElement>('[data-full]')?.addEventListener('change', (e) => {
          full = (e.target as HTMLInputElement).checked;
          void draw();
        });
        body.querySelector('[data-publish]')?.addEventListener('click', () => void run());
      };

      const run = async () => {
        if (!plan) return;
        const host = body.querySelector<HTMLElement>('[data-run]')!;
        const task = new Task(host, life, { title: t('Публикация…') });
        const secret = await loadSecret(p.id);
        try {
          if (needsNativeApp(p.kind)) await ensureTrusted(p, secret, ctx, (np) => (p = np), saveProfile);
          const res = await publish(
            p,
            secret,
            ctx.project()?.files ?? {},
            plan,
            (pr) =>
              task.step(
                pr.stage === 'connect'
                  ? t('Подключение…')
                  : pr.stage === 'prepare'
                    ? t('Проверка файлов…')
                    : pr.stage === 'finish'
                      ? t('Завершение…')
                      : `${pr.stage === 'remove' ? t('Удаление') : t('Загрузка')} ${pr.path ?? ''}`,
                pr.total ? pr.done : undefined,
                pr.total || undefined,
              ),
            task.signal,
          );
          task.done();
          p = { ...p, last: { at: new Date().toISOString(), files: res.manifest, url: res.url } };
          if (res.url && !p.siteUrl) p.siteUrl = res.url;
          await saveProfile(p);
          ctx.haptic('success');
          if (life.dead) return;
          host.innerHTML = callout(
            `${esc(t('Опубликовано: загружено {up}, удалено {del}.', { up: res.uploaded, del: res.removed }))}${res.url ? `<div class="btn-row gh-callout-actions"><button class="btn primary tiny" data-open-site>${icon('external', 'sm')} ${esc(t('Открыть сайт'))}</button></div>` : ''}`,
            'success',
          );
          host.querySelector('[data-open-site]')?.addEventListener('click', () => ctx.openExternal(res.url!));
        } catch (e) {
          task.done();
          ctx.haptic('error');
          if (life.dead) return;
          host.innerHTML = `${callout(esc(errorMessage(e)), 'danger')}<button class="btn secondary full" data-retry>${esc(t('Повторить'))}</button>`;
          host.querySelector('[data-retry]')!.addEventListener('click', () => void draw());
        }
      };
      void draw();
    },
  });

  if (!ctx.project()) {
    root.innerHTML = `<div class="gh-section"><p class="gh-note">${esc(t('Откройте проект, чтобы опубликовать его.'))}</p></div>`;
  } else nav.push(listScreen);
  return () => life.dispose();
}

/**
 * First connection to a server: shows the server's fingerprint (SSH host key or TLS certificate) and
 * asks the user to trust it; a changed key stops with a warning. Returns the remote folder listing.
 */
async function connectWithTrust(p: PublishProfile, secret: PublishSecret, ctx: ToolContext): Promise<string[]> {
  if (needsNativeApp(p.kind)) await ensureTrusted(p, secret, ctx, (np) => Object.assign(p, np));
  return listRemote(p, secret);
}

async function ensureTrusted(
  p: PublishProfile,
  secret: PublishSecret,
  ctx: ToolContext,
  update: (p: PublishProfile) => void,
  persist?: (p: PublishProfile) => Promise<void>,
): Promise<void> {
  if (p.kind === 'ftp') return;
  const isSsh = p.kind === 'sftp';
  if (isSsh && p.hostKeyFingerprint) return;
  if (!isSsh && p.certFingerprint !== undefined) return;
  let probe;
  try {
    probe = await CodeviaTransfer.probe({ protocol: p.kind as TransferProtocol, host: p.host ?? '', port: p.port ?? DEFAULT_PORTS[p.kind], timeoutMs: 20_000 });
  } catch (e) {
    throw transferError(e);
  }
  if (!isSsh && probe.trusted) return; // iOS trusts the certificate: nothing to ask.
  const ok = await ctx.confirm({
    title: isSsh ? t('Доверять этому серверу?') : t('Доверять сертификату сервера?'),
    message: `${
      isSsh
        ? t('Это первое подключение к {host}. Сверьте отпечаток ключа с тем, что показывает ваш хостинг или команда ssh-keygen -lf на сервере.', { host: p.host ?? '' })
        : t('iOS не доверяет сертификату {host} (самоподписанный или выдан на другое имя). Доверяйте ему, только если уверены, что это ваш сервер.', { host: p.host ?? '' })
    }\n\n${probe.keyType}\n${probe.fingerprint}`,
    ok: t('Доверять'),
  });
  if (!ok) throw new PublishError('cancelled', 'Cancelled');
  const next = isSsh ? { ...p, hostKeyFingerprint: probe.fingerprint } : { ...p, certFingerprint: probe.fingerprint };
  update(next);
  if (persist) await persist(next);
  void secret;
}

export const publishTool: Tool = {
  id: 'publish',
  title: 'Публикация',
  icon: 'upload',
  group: 'Веб',
  description: 'SFTP, FTPS, cPanel, Netlify, Vercel и Neocities — только изменения',
  needsProject: true,
  mount,
};
