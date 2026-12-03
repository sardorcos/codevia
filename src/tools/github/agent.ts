/**
 * "Delegate to an agent": a task for Claude Code or Codex is created as a GitHub issue in the
 * project's repository, with a comment that mentions the agent (@claude / @codex). The agent works in
 * the cloud and opens a pull request; this screen lists the tasks with their issue state and linked PRs.
 * Nothing runs in the app: it only creates the issue and reads its state, with the user's GitHub access.
 */
import { t } from '../../i18n';
import { githubAppInstallUrl } from '../../github/auth';
import type { AgentTask } from '../../core/types';
import type { ToolContext } from '../types';
import { mountAccount } from './account';
import { authedClient, currentAccount, onAccountChange, type AccountInfo } from './session';
import { callout, esc, icon, Life, renderError, spinnerLine } from './ui';

export const AGENTS = {
  claude: {
    name: 'Claude Code',
    mention: '@claude',
    setup: 'https://docs.anthropic.com/en/docs/claude-code/github-actions',
    setupText: 'Установите в репозиторий GitHub-приложение Claude и workflow Claude Code (инструкция Anthropic).',
  },
  codex: {
    name: 'Codex',
    mention: '@codex',
    setup: 'https://chatgpt.com/codex',
    setupText: 'Подключите этот репозиторий к Codex в его настройках GitHub.',
  },
} as const;

/** Issue body: the task plus where it came from. */
export function issueBody(task: string, branch: string): string {
  return `${task.trim()}\n\n---\n_${t('Задача создана в Codevia Pocket. Ветка: {branch}', { branch: `\`${branch}\`` })}_`;
}

/** The comment that hands the issue to the agent. */
export const mentionComment = (agent: keyof typeof AGENTS): string => `${AGENTS[agent].mention} ${t('пожалуйста, выполни задачу из этого issue и открой pull request.')}`;

export function mountAgentTool(root: HTMLElement, ctx: ToolContext): () => void {
  const life = new Life();
  let account: AccountInfo | null = null;
  let agent: keyof typeof AGENTS = 'claude';
  const manageAccess = () => (account?.kind === 'device' && githubAppInstallUrl() ? () => ctx.openExternal(githubAppInstallUrl()) : undefined);

  const draw = () => {
    if (life.dead) return;
    const p = ctx.project();
    const link = p?.github;
    if (!link) {
      root.innerHTML = `<div class="gh-section">${callout(esc(t('Сначала свяжите проект с репозиторием GitHub в разделе «Проект»: агент работает с кодом на GitHub.')), 'info')}</div>`;
      return;
    }
    if (!account) {
      root.innerHTML = `<div class="gh-section"><p class="gh-note">${esc(t('Чтобы поручить задачу агенту, подключите GitHub.'))}</p><div data-account></div></div>`;
      mountAccount(root.querySelector<HTMLElement>('[data-account]')!, ctx, life.child(), { compact: true });
      return;
    }
    const tasks = p.agentTasks ?? [];
    root.innerHTML = `<div class="gh-section stack">
      <p class="gh-note">${esc(t('Опишите задачу — Codevia создаст issue в {repo} и передаст его агенту. Агент работает в облаке и открывает pull request; его изменения можно посмотреть и забрать в разделе «Проект».', { repo: `${link.owner}/${link.repo}` }))}</p>
      <div class="segmented" role="group" aria-label="${esc(t('Агент'))}">${(Object.keys(AGENTS) as Array<keyof typeof AGENTS>)
        .map((k) => `<button type="button" data-agent="${k}" class="${agent === k ? 'active' : ''}" aria-pressed="${agent === k}">${esc(AGENTS[k].name)}</button>`)
        .join('')}</div>
      <div class="field"><label class="field-label" for="ag-title">${esc(t('Задача'))}</label>
        <input id="ag-title" class="text-input" maxlength="200" placeholder="${esc(t('Например: добавить форму обратной связи'))}"></div>
      <div class="field"><label class="field-label" for="ag-body">${esc(t('Подробности'))}</label>
        <textarea id="ag-body" class="text-input textarea" rows="5" placeholder="${esc(t('Что именно сделать, какие файлы, как проверить результат'))}"></textarea></div>
      <p class="form-help">${esc(t('Агент видит код на GitHub (ветка {branch}). Неотправленные изменения отправьте сначала в разделе «Проект».', { branch: link.branch }))}</p>
      <div data-status></div>
      <button class="btn primary full" data-send>${icon('send', 'sm')} ${esc(t('Поручить {agent}', { agent: AGENTS[agent].name }))}</button>
      <details class="pub-more"><summary>${esc(t('Как подключить агента к репозиторию'))}</summary>
        <p class="form-help">${esc(t(AGENTS[agent].setupText))}</p>
        <button class="btn secondary tiny" data-setup>${icon('external', 'sm')} ${esc(t('Открыть инструкцию'))}</button>
        <p class="form-help">${esc(t('Без этого issue всё равно создаётся, но агент на него не ответит.'))}</p>
      </details>
      <h3 class="section-heading">${esc(t('Задачи агентам'))} <span class="muted">${tasks.length}</span></h3>
      <div data-tasks>${tasks.length ? spinnerLine(t('Загрузка…')) : `<p class="form-help">${esc(t('Задач пока нет.'))}</p>`}</div>
    </div>`;
    root.querySelectorAll<HTMLElement>('[data-agent]').forEach((b) =>
      b.addEventListener('click', () => {
        agent = b.dataset.agent as keyof typeof AGENTS;
        draw();
      }),
    );
    root.querySelector('[data-setup]')!.addEventListener('click', () => ctx.openExternal(AGENTS[agent].setup));
    root.querySelector('[data-send]')!.addEventListener('click', () => void send());
    if (tasks.length) void loadTasks(tasks);
  };

  const send = async () => {
    const p = ctx.project();
    const link = p?.github;
    if (!p || !link) return;
    const title = root.querySelector<HTMLInputElement>('#ag-title')!.value.trim();
    const details = root.querySelector<HTMLTextAreaElement>('#ag-body')!.value.trim();
    const status = root.querySelector<HTMLElement>('[data-status]')!;
    if (!title) {
      status.innerHTML = callout(esc(t('Опишите задачу в одном предложении.')), 'warning');
      return;
    }
    const btn = root.querySelector<HTMLButtonElement>('[data-send]')!;
    btn.disabled = true;
    status.innerHTML = spinnerLine(t('Создаём issue…'));
    try {
      const api = authedClient();
      const issue = await api.createIssue(link.owner, link.repo, { title, body: issueBody(details || title, link.branch) });
      await api.commentIssue(link.owner, link.repo, issue.number, mentionComment(agent));
      const task: AgentTask = { issue: issue.number, title, agent, createdAt: new Date().toISOString(), url: issue.html_url };
      await ctx.updateMeta({ agentTasks: [task, ...(ctx.project()?.agentTasks ?? [])].slice(0, 50) });
      ctx.haptic('success');
      ctx.toast(t('Задача #{n} передана {agent}', { n: issue.number, agent: AGENTS[agent].name }), 'success');
      draw();
    } catch (e) {
      btn.disabled = false;
      renderError(status, e, { retry: () => void send(), manageAccess: manageAccess() });
    }
  };

  const loadTasks = async (tasks: AgentTask[]) => {
    const link = ctx.project()?.github;
    const host = root.querySelector<HTMLElement>('[data-tasks]');
    if (!link || !host) return;
    const api = authedClient();
    const rows = await Promise.all(
      tasks.slice(0, 15).map(async (task) => {
        try {
          const [issue, prs] = await Promise.all([api.getIssue(link.owner, link.repo, task.issue), api.linkedPullRequests(link.owner, link.repo, task.issue)]);
          return { task, issue, prs, error: null as unknown };
        } catch (error) {
          return { task, issue: null, prs: [], error };
        }
      }),
    );
    if (life.dead || !root.contains(host)) return;
    host.innerHTML = `<div class="list" role="list">${rows
      .map(({ task, issue, prs, error }) => {
        const state = error ? t('не удалось загрузить') : issue?.state === 'closed' ? t('закрыта') : prs.length ? t('есть pull request') : issue && issue.comments > 1 ? t('агент отвечает') : t('ждёт агента');
        return `<div class="row" role="listitem"><div class="row-static"><span class="tool-ico">${icon(prs.some((x) => x.merged) ? 'check' : 'branch')}</span>
          <span class="row-main"><span class="row-title">#${task.issue} ${esc(task.title)}</span>
          <span class="row-description">${esc(AGENTS[task.agent].name)} · ${esc(state)}</span>
          <span class="btn-row">${`<button class="btn ghost tiny" data-url="${esc(task.url)}">${esc(t('Issue'))}</button>`}${prs
            .map((pr) => `<button class="btn secondary tiny" data-url="${esc(pr.html_url)}">${icon('branch', 'sm')} PR #${pr.number}${pr.merged ? ` · ${esc(t('слит'))}` : pr.state === 'closed' ? ` · ${esc(t('закрыт'))}` : ''}</button>`)
            .join('')}</span></span></div></div>`;
      })
      .join('')}</div>`;
    host.querySelectorAll<HTMLElement>('[data-url]').forEach((b) => b.addEventListener('click', () => ctx.openExternal(b.dataset.url!)));
  };

  life.onDispose(
    onAccountChange((a) => {
      account = a;
      draw();
    }),
  );
  root.innerHTML = spinnerLine(t('Загрузка…'));
  void currentAccount().then((a) => {
    account = a;
    draw();
  });
  return () => life.dispose();
}
