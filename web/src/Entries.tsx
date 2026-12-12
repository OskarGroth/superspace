import { createEffect, createMemo, createSignal, For, Match, Show, Switch, untrack } from 'solid-js';
import type { JSX } from '@solidjs/web';
import type { Entry, Page, SessionSummary } from '../../shared/types.ts';
import { Markdown } from './Markdown.tsx';
import { backendLabel, plainTitle } from './format.ts';
import { select } from './state/route.ts';
import { sessions as sessionsState } from './state/sessions.ts';
import { fromStore } from './adapter.ts';
import { DiffView, editDiffs } from './Diff.tsx';
import { canRender, extensionRenderers } from './extensions.ts';
import { classifyToolUse, pairTurnToolResults } from './rows.ts';

export type ToolResult = Extract<Entry, { kind: 'tool-result' }>;
type ToolUse = Extract<Entry, { kind: 'tool-use' }>;
type Of<K extends Entry['kind']> = Extract<Entry, { kind: K }>;

interface EntryProps {
  entry: Entry;
  results: Map<string, ToolResult>;
  session: SessionSummary;
  /** Part of the turn still running: a tool call without a result is in progress, not lost. */
  live?: boolean;
  /** Opens a spawned worker thread beside the parent instead of replacing the view. */
  onOpenCompanionSession?: (sessionId: string) => void;
}

const as = <K extends Entry['kind']>(entry: Entry, kind: K): Of<K> | undefined => (entry.kind === kind ? (entry as Of<K>) : undefined);

export function EntryView(props: EntryProps) {
  return (
    <div class="row">
      <Switch>
        <Match when={fromAgent(props.entry)}>{(e) => <AgentInput entry={e()} />}</Match>
        <Match when={as(props.entry, 'user')}>
          {(e) => (
            <div class="user-msg">
              <Show when={e().command} fallback={<div class="user-text">{e().text}</div>}>
                <code class="command">{e().command}</code>
              </Show>
              <Show when={e().images > 0}>
                <Images sessionId={props.session.id} count={e().images} keys={e().imageKeys} />
              </Show>
              <Show when={e().files?.length}>
                <div class="muted small">{e().files!.join(' · ')}</div>
              </Show>
            </div>
          )}
        </Match>
        <Match when={as(props.entry, 'assistant')}>
          {(e) => (
            <div class="assistant">
              <Markdown text={e().text} allowVisuals />
            </div>
          )}
        </Match>
        <Match when={as(props.entry, 'thinking')}>
          {(e) => (
            <Collapsible id={e().id} label="Thinking" class="thinking">
              <div class="thinking-text">{e().text}</div>
            </Collapsible>
          )}
        </Match>
        <Match when={as(props.entry, 'compact-summary')}>
          {(e) => (
            <Collapsible id={e().id} label="Summary of earlier conversation" class="thinking">
              <Markdown text={e().text} />
            </Collapsible>
          )}
        </Match>
        <Match when={as(props.entry, 'notice')}>{(e) => <div class={['notice', `notice-${e().tone}`]}>{e().text}</div>}</Match>
        <Match when={as(props.entry, 'tool-use')}>
          {(e) => (
            <ToolCall
              use={e()}
              result={props.results.get(e().id)}
              session={props.session}
              live={props.live ?? false}
              onOpenCompanionSession={props.onOpenCompanionSession}
            />
          )}
        </Match>
        <Match when={as(props.entry, 'tool-result')}>{(e) => <ResultBody result={e()} sessionId={props.session.id} />}</Match>
        <Match when={as(props.entry, 'extension')}>{(e) => extensionRenderers.get(e().extension)?.(e().data)}</Match>
      </Switch>
    </div>
  );
}

type FromAgent = Of<'user'> & { from: NonNullable<Of<'user'>['from']> };
const fromAgent = (entry: Entry): FromAgent | undefined => (entry.kind === 'user' && entry.from ? (entry as FromAgent) : undefined);

const NOTICE_WORDS = { turn: 'finished its turn', 'needs-you': 'is waiting for you', 'not-read': 'didn’t read a message' } as const;

/** A link to another Superspace session, by the title it had when it wrote. */
function SessionLink(props: { id: string; title?: string }) {
  return (
    <a class="session-link" href={`#/s/${encodeURIComponent(props.id)}`}>
      {props.title ? plainTitle(props.title) : 'Another session'}
    </a>
  );
}

/**
 * Input from another Superspace session rather than from Oskar: a message on the agents' side with
 * who sent it beneath, or a notice as one quiet line that opens to what it says.
 */
function AgentInput(props: { entry: FromAgent }) {
  return (
    <Show
      when={props.entry.from.notice}
      fallback={
        <div class="agent-msg">
          <div class="agent-text">
            <Markdown text={props.entry.text} />
          </div>
          <div class="agent-from">
            From <SessionLink id={props.entry.from.session} title={props.entry.from.title} />
          </div>
        </div>
      }
    >
      {(event) => (
        <Collapsible
          id={props.entry.id}
          class="agent-notice"
          label={`${props.entry.from.title ? plainTitle(props.entry.from.title) : 'Another session'} ${NOTICE_WORDS[event()]}`}
        >
          <div class="agent-notice-text">
            {/* Its first line says what the label already does. */}
            <Markdown text={props.entry.text.split('\n\n').slice(1).join('\n\n')} />
            <SessionLink id={props.entry.from.session} title={`Open ${props.entry.from.title ? plainTitle(props.entry.from.title) : 'it'}`} />
          </div>
        </Collapsible>
      )}
    </Show>
  );
}

// Open/closed state outlives rows that the virtualized list unmounts while scrolling.
const openState = new Map<string, boolean>();

export function Collapsible(props: {
  id: string;
  label: JSX.Element;
  detail?: JSX.Element;
  trailing?: JSX.Element;
  afterHead?: JSX.Element;
  controller?: { epoch: number; open: boolean };
  class?: JSX.ClassValue;
  open?: boolean;
  children: JSX.Element;
}) {
  // Opened or closed once by its initial props; user clicks or an explicit controller epoch decide after that.
  const [open, setOpenState] = createSignal(untrack(() => openState.get(props.id) ?? props.open ?? false));
  let lastEpoch = untrack(() => props.controller?.epoch ?? 0);

  createEffect(
    () => props.controller,
    (ctrl) => {
      if (!ctrl || ctrl.epoch === lastEpoch) return;
      lastEpoch = ctrl.epoch;
      openState.set(props.id, ctrl.open);
      setOpenState(ctrl.open);
    },
  );

  const toggle = () => {
    const next = !open();
    openState.set(props.id, next);
    setOpenState(next);
  };
  const headButton = () => (
    <button type="button" class="collapsible-head" onClick={toggle} aria-expanded={open() ? 'true' : 'false'}>
      <span class={['chevron', { down: open() }]} />
      <span class="collapsible-label">{props.label}</span>
      <Show when={props.detail}>
        <span class="collapsible-detail">{props.detail}</span>
      </Show>
    </button>
  );
  return (
    <div class={['collapsible', props.class, { open: open() }]}>
      <Show when={props.trailing} fallback={headButton()}>
        <div class="collapsible-bar">
          {headButton()}
          <div class="collapsible-trailing">{props.trailing}</div>
        </div>
      </Show>
      <Show when={props.afterHead}>
        {props.afterHead}
      </Show>
      <Show when={open()}>
        <div class="collapsible-body">{props.children}</div>
      </Show>
    </div>
  );
}

function shortPath(path: unknown, cwd: string): string {
  const p = String(path ?? '');
  return cwd && p.startsWith(cwd + '/') ? p.slice(cwd.length + 1) : p;
}

function firstLine(v: unknown, max = 120): string {
  const s = String(v ?? '').split('\n')[0];
  return s.length > max ? s.slice(0, max) + '…' : s;
}

/** Display name and one-line summary for a tool call. */
function describe(use: ToolUse, cwd: string, backend?: SessionSummary['backend'], isReview = false): { name: string; summary: string } {
  const { name: toolName, input: i, isHostSuperspace, hostTool, externalServer } = classifyToolUse(use, backend, isReview);
  if (externalServer) {
    const firstArg = Object.values(i).find((v) => typeof v === 'string');
    return { name: `${externalServer} · ${toolName}`, summary: firstArg ? firstLine(firstArg) : '' };
  }
  const ssName = isHostSuperspace ? (hostTool ?? '') : '';
  // Superspace's own host tools across Claude, Codex, and Antigravity.
  if (ssName === 'send_message') return { name: 'Message', summary: firstLine(i.text) };
  if (ssName === 'start_session') return { name: 'Worker', summary: firstLine(i.title || i.brief) };
  if (ssName === 'list_sessions') return { name: 'Sessions', summary: '' };
  if (ssName === 'read_session') return { name: 'Read session', summary: firstLine(i.id) };
  if (ssName === 'goal') return { name: 'Goal', summary: firstLine(i.action ? `${i.action}${i.evidence ? ` · ${i.evidence}` : i.question ? ` · ${i.question}` : ''}` : '') };
  if (ssName === 'present_artifact') return { name: 'Artifact', summary: firstLine(i.title || i.path || i.kind) };
  if (ssName === 'patch_artifact') return { name: 'Patch artifact', summary: firstLine(i.id || i.title) };
  if (ssName === 'list_artifacts') return { name: 'Artifacts', summary: '' };
  if (ssName === 'read_artifact') return { name: 'Read artifact', summary: firstLine(i.id) };
  if (ssName === 'mission_tasks') return { name: 'Mission tasks', summary: firstLine(i.title || i.action) };
  if (ssName === 'propose_widget') return { name: 'Widget', summary: firstLine(i.name) };
  if (ssName === 'get_workspace') return { name: 'Workspace', summary: '' };
  if (ssName === 'mutate_workspace') return { name: 'Layout', summary: firstLine(i.title || i.mode) };
  if (ssName === 'list_client_apps') return { name: 'Mac apps', summary: '' };
  if (ssName === 'present_client_app') return { name: 'Show app', summary: firstLine(i.appName) };
  if (ssName === 'submit_brief') return { name: 'Spoken brief', summary: firstLine(i.text) };
  if (ssName === 'list_backends') return { name: 'Backends', summary: '' };
  if (ssName === 'stop_session') return { name: 'Stop worker', summary: firstLine(i.reason || i.id) };
  if (toolName === 'update_focus') return { name: 'Focus', summary: firstLine(i.focus) };
  if (toolName === 'update_steps') {
    const list = Array.isArray(i.steps) ? i.steps : [];
    return {
      name: 'Steps',
      summary: list.length ? `${list.filter((s: any) => s?.status === 'done' || s?.status === 'completed').length}/${list.length} done` : '',
    };
  }
  const mcp = toolName.match(/^mcp__(.+?)__(.+)$/);
  if (mcp) {
    const firstArg = Object.values(i).find((v) => typeof v === 'string');
    return { name: `${mcp[1]} · ${mcp[2]}`, summary: firstArg ? firstLine(firstArg) : '' };
  }
  switch (toolName) {
    case 'Bash':
      return { name: 'Bash', summary: firstLine(i.description || i.command) };
    case 'Read':
    case 'Write':
    case 'Edit':
    case 'MultiEdit':
    case 'NotebookEdit':
      return { name: toolName, summary: shortPath(i.file_path ?? i.notebook_path, cwd) };
    case 'Grep':
    case 'Glob':
      return { name: toolName, summary: firstLine(i.pattern) };
    case 'WebFetch':
      return { name: 'Fetch', summary: firstLine(i.url) };
    case 'WebSearch':
      return { name: 'Search', summary: firstLine(i.query) };
    case 'Agent':
    case 'Task':
      return { name: i.subagent_type ? `Subagent · ${i.subagent_type}` : 'Subagent', summary: firstLine(i.description || i.prompt) };
    case 'AskUserQuestion':
      return { name: 'Question', summary: firstLine(Array.isArray(i.questions) ? i.questions[0]?.question : '') };
    case 'TodoWrite': {
      const todos = todosOf(use.input);
      return { name: 'Tasks', summary: todos.length ? `${todos.filter((t) => t.status === 'completed').length}/${todos.length} done` : '' };
    }
    default: {
      const first = Object.values(i).find((v) => typeof v === 'string');
      return { name: toolName, summary: first ? firstLine(first) : '' };
    }
  }
}

/** Calm single-line live row for a child worker spawned via `start_session`. */
function ChildWorkerRow(props: {
  use: ToolUse;
  result?: ToolResult;
  session: SessionSummary;
  live: boolean;
  onOpenCompanionSession?: (sessionId: string) => void;
}) {
  const feed = fromStore(sessionsState);
  const input = createMemo(() => classifyToolUse(props.use, props.session.backend, Boolean(props.session.reviewOf)).input);
  const childSession = createMemo(() => {
    const list = feed().sessions ?? [];
    const text = props.result?.text ?? '';
    const idMatch = text.match(/\b([0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12})\b/i);
    if (idMatch) {
      const exact = list.find((s) => s.id === idMatch[1]);
      if (exact) return exact;
    }
    const title = typeof input().title === 'string' ? input().title.trim() : '';
    if (title) {
      return list.find((s) => s.parent === props.session.id && plainTitle(s.title) === title);
    }
    return undefined;
  });
  const label = createMemo(() => {
    const c = childSession();
    const b = backendLabel(c?.backend ?? (typeof input().backend === 'string' ? (input().backend as any) : props.session.backend));
    const title = c ? plainTitle(c.title) : firstLine(input().title || input().brief || 'Worker', 72);
    return `${b} · ${title}`;
  });
  const statusLabel = createMemo(() => {
    if (props.result?.isError) return { text: 'refused', tone: 'error' as const };
    const c = childSession();
    if (!c) return { text: props.result ? 'started' : props.live ? 'starting…' : 'started', tone: 'muted' as const };
    if (c.status === 'waiting') return { text: 'needs you', tone: 'warn' as const };
    if (c.status === 'working') return { text: 'working', tone: 'live' as const };
    if (c.status === 'idle') return { text: 'turn ended', tone: 'done' as const };
    return { text: 'ended', tone: 'muted' as const };
  });
  return (
    <div class="child-worker-row">
      <button
        type="button"
        class={['child-worker-btn', `tone-${statusLabel().tone}`]}
        disabled={!childSession()}
        title={childSession() ? 'Open worker thread' : label()}
        onClick={() => {
          const c = childSession();
          if (!c) return;
          if (props.onOpenCompanionSession) props.onOpenCompanionSession(c.id);
          else select(c.id);
        }}
      >
        <span class={['tool-state', statusLabel().tone === 'live' ? 'running' : statusLabel().tone === 'error' ? 'error' : 'done']} />
        <span class="child-worker-label">{label()}</span>
        <span class={['child-worker-status', `tone-${statusLabel().tone}`]}>{statusLabel().text}</span>
        <Show when={childSession()}>
          <span class="child-worker-chev" aria-hidden="true">›</span>
        </Show>
      </button>
    </div>
  );
}

function ToolCall(props: {
  use: ToolUse;
  result?: ToolResult;
  session: SessionSummary;
  live: boolean;
  onOpenCompanionSession?: (sessionId: string) => void;
}) {
  // Show compact 1-line child row for successful/in-flight worker spawns; preserve full expandable
  // Collapsible view when a spawn was refused/errored so quota/security details stay inspectable.
  const isReview = () => Boolean(props.session.reviewOf);
  const unwrapped = createMemo(() => classifyToolUse(props.use, props.session.backend, isReview()));
  const isChildSpawn = () =>
    unwrapped().isHostSuperspace &&
    unwrapped().hostTool === 'start_session' &&
    !props.result?.isError;
  const described = createMemo(() => describe(props.use, props.session.cwd, props.session.backend, isReview()));
  const diffs = createMemo(() => editDiffs(props.use, props.result, Boolean(unwrapped().externalServer)));
  const state = createMemo(() => (!props.result ? (props.live ? 'running' : 'unknown') : props.result.isError ? 'error' : 'done'));
  const stats = createMemo(() => diffs()?.reduce((a, d) => ({ add: a.add + d.added, del: a.del + d.removed }), { add: 0, del: 0 }));
  const isAgent = createMemo(() => !unwrapped().externalServer && (unwrapped().name === 'Agent' || unwrapped().name === 'Task'));
  const isArtifactTool = createMemo(
    () => unwrapped().isHostSuperspace && unwrapped().hostTool === 'present_artifact',
  );
  const detail = createMemo(() =>
    state() === 'unknown' ? (
      <span class="muted">Outcome unknown</span>
    ) : stats() ? (
      <span class="diffstat">
        <span class="add">+{stats()!.add}</span> <span class="del">−{stats()!.del}</span>
      </span>
    ) : isAgent() ? (
      <span class={['child-worker-status', state() === 'running' ? 'tone-live' : state() === 'error' ? 'tone-error' : 'tone-done']}>
        {state() === 'running' ? 'running…' : state() === 'error' ? 'failed' : 'finished'}
      </span>
    ) : isArtifactTool() ? (
      <span class={['child-worker-status', state() === 'running' ? 'tone-live' : state() === 'error' ? 'tone-error' : 'tone-done']}>
        {state() === 'running' ? 'presenting…' : state() === 'error' ? 'failed' : 'presented'}
      </span>
    ) : undefined,
  );
  return (
    <Show
      when={!isChildSpawn()}
      fallback={
        <ChildWorkerRow
          use={props.use}
          result={props.result}
          session={props.session}
          live={props.live}
          onOpenCompanionSession={props.onOpenCompanionSession}
        />
      }
    >
      <Collapsible
        id={props.use.id}
        class={['tool', `tool-${state()}`]}
        open={!!stats() && stats()!.add + stats()!.del <= 40 && !props.result?.isError}
        label={
          <>
            <span class={['tool-state', state()]} />
            <span class="tool-name">{described().name}</span>
            <span class="tool-summary">{described().summary}</span>
          </>
        }
        detail={detail()}
      >
        <Show when={diffs()} fallback={<ToolInput use={props.use} backend={props.session.backend} isReview={isReview()} />}>
          {(list) => <For each={list()}>{(d) => <DiffView diff={d} />}</For>}
        </Show>
        <Show when={isAgent()}>
          <Subagent toolUseId={props.use.toolUseId} agentId={props.result?.agentId} running={!props.result && props.live} session={props.session} />
        </Show>
        <Show when={props.result && (!diffs() || props.result.isError) ? props.result : undefined}>{(r) => <ResultBody result={r()} sessionId={props.session.id} />}</Show>
      </Collapsible>
    </Show>
  );
}

function ToolInput(props: { use: ToolUse; backend?: SessionSummary['backend']; isReview?: boolean }) {
  const unwrapped = createMemo(() => classifyToolUse(props.use, props.backend, Boolean(props.isReview)));
  const input = createMemo(() => unwrapped().input);
  const isNative = () => !unwrapped().externalServer;
  return (
    <Switch fallback={<pre class="code-block">{JSON.stringify(input(), null, 2)}</pre>}>
      <Match when={isNative() && unwrapped().name === 'Bash' && typeof input().command === 'string'}>
        <pre class="code-block">$ {input().command}</pre>
      </Match>
      <Match when={isNative() && (unwrapped().name === 'Agent' || unwrapped().name === 'Task') && typeof input().prompt === 'string'}>
        <div class="tool-prompt">
          <Markdown text={input().prompt} />
        </div>
      </Match>
      <Match when={isNative() && unwrapped().name === 'TodoWrite'}>
        <TaskList todos={todosOf(input())} />
      </Match>
      <Match when={Object.keys(input()).length === 0}>{null}</Match>
    </Switch>
  );
}

export interface Todo {
  content: string;
  status: 'pending' | 'in_progress' | 'completed';
  activeForm?: string;
}

export function todosOf(input: unknown): Todo[] {
  const todos = (input as { todos?: unknown })?.todos;
  if (!Array.isArray(todos)) return [];
  return todos
    .filter((t) => typeof t?.content === 'string')
    .map((t) => ({ content: t.content, status: t.status === 'completed' || t.status === 'in_progress' ? t.status : 'pending', activeForm: typeof t.activeForm === 'string' ? t.activeForm : undefined }));
}

/** Unified task/steps checklist with crisp SVG status glyphs and calm working pulse. */
export function TaskList(props: { todos: Todo[] }) {
  return (
    <ul class="tasks">
      <For each={props.todos}>
        {(t) => (
          <li class={['task', `task-${t.status}`]}>
            <span class="task-mark" aria-label={t.status === 'completed' ? 'Done' : t.status === 'in_progress' ? 'In progress' : 'To do'}>
              <Switch>
                <Match when={t.status === 'completed'}>
                  <svg viewBox="0 0 14 14" width="14" height="14" aria-hidden="true">
                    <circle cx="7" cy="7" r="5.5" fill="none" stroke="currentColor" stroke-width="1.25" opacity="0.55" />
                    <path d="M4.5 7.2 6.2 8.9 9.7 5.2" fill="none" stroke="currentColor" stroke-width="1.4" stroke-linecap="round" stroke-linejoin="round" />
                  </svg>
                </Match>
                <Match when={t.status === 'in_progress'}>
                  <svg class="task-glyph-working" viewBox="0 0 14 14" width="14" height="14" aria-hidden="true">
                    <circle class="task-dot-1" cx="4.8" cy="4.8" r="1.35" fill="currentColor" />
                    <circle class="task-dot-2" cx="9.2" cy="4.8" r="1.35" fill="currentColor" />
                    <circle class="task-dot-3" cx="9.2" cy="9.2" r="1.35" fill="currentColor" />
                    <circle class="task-dot-4" cx="4.8" cy="9.2" r="1.35" fill="currentColor" />
                  </svg>
                </Match>
                <Match when={t.status === 'pending'}>
                  <svg viewBox="0 0 14 14" width="14" height="14" aria-hidden="true">
                    <circle cx="7" cy="7" r="5.5" fill="none" stroke="currentColor" stroke-width="1.2" opacity="0.4" />
                  </svg>
                </Match>
              </Switch>
            </span>
            <span class="task-text">{t.status === 'in_progress' && t.activeForm ? t.activeForm : t.content}</span>
          </li>
        )}
      </For>
    </ul>
  );
}

/** Thumbnails of a message's or result's images, opening full size; a count when they can't load. */
function Images(props: { sessionId: string; count: number; keys?: string[] }) {
  // Each image that can't load (e.g. one from a subagent's transcript) is left out; the count shows if none load.
  const [failed, setFailed] = createSignal(0);
  const label = () => (props.count === 1 ? '1 image' : `${props.count} images`);
  return (
    <Show when={props.keys?.length && failed() < props.keys.length} fallback={<div class="muted small">{label()}</div>}>
      <div class="images">
        <For each={props.keys}>
          {(key) => {
            const src = `/api/sessions/${encodeURIComponent(props.sessionId)}/images/${key}`;
            return (
              <a href={src} target="_blank" rel="noopener">
                <img
                  src={src}
                  alt=""
                  loading="lazy"
                  onError={(e) => {
                    (e.currentTarget.parentElement as HTMLElement).hidden = true;
                    setFailed((n) => n + 1);
                  }}
                />
              </a>
            );
          }}
        </For>
      </div>
    </Show>
  );
}

function ResultBody(props: { result: ToolResult; sessionId: string }) {
  return (
    <Show when={props.result.text || props.result.images} fallback={<div class="muted small result-empty">No output</div>}>
      <div class={['result', { 'result-error': props.result.isError }]}>
        <Show when={props.result.text}>
          <pre class="code-block">{props.result.text}</pre>
        </Show>
        <Show when={props.result.images > 0}>
          <Images sessionId={props.sessionId} count={props.result.images} keys={props.result.imageKeys} />
        </Show>
      </div>
    </Show>
  );
}

function Subagent(props: { toolUseId: string; agentId?: string; running: boolean; session: SessionSummary }) {
  const key = untrack(() => `agent:${props.toolUseId}`);
  const [open, setOpenState] = createSignal(openState.get(key) ?? false);
  const [page, setPage] = createSignal<Page | null | undefined>(undefined);
  const toggle = () => {
    const next = !open();
    openState.set(key, next);
    setOpenState(next);
  };
  // A plain string, so the effect reruns only when one of these actually changes.
  createEffect(
    () => JSON.stringify({ open: open(), running: props.running, session: props.session.id, tool: props.toolUseId, agent: props.agentId ?? '' }),
    (key) => {
      const q = JSON.parse(key) as { open: boolean; running: boolean; session: string; tool: string; agent: string };
      if (!q.open) return;
      let current = true;
      const load = () =>
        fetch(`/api/sessions/${encodeURIComponent(q.session)}/subagents/${encodeURIComponent(q.tool)}${q.agent ? `?agent=${encodeURIComponent(q.agent)}` : ''}`)
          .then((r) => (r.ok ? r.json() : null))
          .then(
            (p) => current && setPage(p),
            () => current && setPage(null),
          );
      void load();
      // While the subagent runs, refresh its transcript every couple of seconds.
      const timer = q.running ? setInterval(load, 2000) : undefined;
      return () => {
        current = false;
        clearInterval(timer);
      };
    },
  );
  const view = createMemo(() => {
    const entries = (page()?.entries ?? []).filter((e) => e.kind !== 'extension' || canRender(e.extension));
    const { visible, results } = pairTurnToolResults(entries);
    return { rows: visible, results };
  });
  return (
    <div class="subagent">
      <button class="collapsible-head" onClick={toggle}>
        <span class={['chevron', { down: open() }]} />
        <span class="collapsible-label">Subagent run</span>
      </button>
      <Show when={open()}>
        <div class="subagent-body">
          <Show when={page() === undefined}>
            <div class="muted small">Loading…</div>
          </Show>
          <Show when={page() === null}>
            <div class="muted small">Subagent transcript not available</div>
          </Show>
          <For each={view().rows} keyed={(e) => e.id}>
            {(e) => <EntryView entry={e()} results={view().results} session={props.session} />}
          </For>
        </div>
      </Show>
    </div>
  );
}
