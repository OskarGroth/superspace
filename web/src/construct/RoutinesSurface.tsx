// Calm ADHD-First `Routines` Surface inside `Tasks` (`Now` · `Milestones` · `Routines`).
// Solid 2 component backed by plain-TS `routinesStore` (zero Solid inside `web/src/state/`).
//
// Invariants:
// - Never destructures props; never writes reactive state in memos, effect compute fns, or component body.
// - Inline borderless open-canvas layout separated by whisper 0.5px hairlines (zero boxed cards/pills).
// - Natural-language schedule input with live debounced `/api/routines/parse-schedule` preview.
// - Quiet by default: completed clean runs stay out of `Tasks → Now` while preserving clickable thread history.
// - Full Dark Obsidian & Light Opal parity; zero ALL-CAPS tracked labels; zero keycap badges.

import { createEffect, createMemo, createSignal, For, onSettled, Show } from 'solid-js';
import {
  BACKENDS,
  type BackendId,
  type ParseRoutineScheduleResult,
  type RoutineRecord,
  type RoutineSessionMode,
  type SessionSummary,
  type StartOptions,
} from '../../../shared/types.ts';
import { fromStore } from '../adapter.ts';
import { ago, backendLabel } from '../format.ts';
import {
  archiveRoutine,
  basenameOfPath,
  createRoutine,
  describeRoutineStatus,
  formatNextRunTime,
  formatRunStatusLabel,
  loadRoutineRuns,
  parseRoutineSchedulePreview,
  refreshRoutines,
  ROUTINE_QUICK_PRESETS,
  routinesStore,
  runRoutineNow,
  runStatusTone,
  setEditingRoutineId,
  setRoutineComposerOpen,
  setRoutineExpanded,
  toggleRoutineEnabled,
  updateRoutine,
} from '../state/routines.ts';
import { routinesUpdates } from '../state/sessions.ts';
import { PlusIcon } from './icons.tsx';

export interface RoutinesSurfaceProps {
  sessions: Map<string, SessionSummary>;
  spaceId: string;
  now: number;
  connected: boolean;
  onOpenThread: (sessionId: string) => void;
}

interface RoutineFormProps {
  mode: 'create' | 'edit';
  initial?: RoutineRecord;
  folders: Array<{ name: string; path: string }>;
  startOptions: StartOptions | null;
  spaceId: string;
  now: number;
  connected: boolean;
  onCancel: () => void;
  onSaved: () => void;
}

function RoutineForm(props: RoutineFormProps) {
  const [title, setTitle] = createSignal('');
  const [scheduleText, setScheduleText] = createSignal('every weekday at 9');
  const [prompt, setPrompt] = createSignal('');
  const [cwd, setCwd] = createSignal('');
  const [backend, setBackend] = createSignal<BackendId>('claude');
  const [profile, setProfile] = createSignal('');
  const [sessionMode, setSessionMode] = createSignal<RoutineSessionMode>('fresh_worktree');
  const [skipWhenQuotaTight, setSkipWhenQuotaTight] = createSignal(true);
  const [checkCommand, setCheckCommand] = createSignal('');
  const [enabled, setEnabled] = createSignal(true);
  // Snapshot `props.initial.revision` ONCE when opening edit mode so concurrent SSE refreshes
  // never mask a real 409 conflict and silently clobber remote edits/pauses!
  const [initialRevision, setInitialRevision] = createSignal<number | undefined>(undefined);

  const [parseState, setParseState] = createSignal<ParseRoutineScheduleResult | null>(null);
  const [parsing, setParsing] = createSignal(false);
  const [submitting, setSubmitting] = createSignal(false);
  const [formError, setFormError] = createSignal<string | null>(null);

  let scheduleInputEl: HTMLInputElement | undefined;
  let parseReqSeq = 0;

  // Hydrate initial form values once after mount (never write signals inside component body).
  onSettled(() => {
    const init = props.initial;
    if (init) {
      setTitle(init.title);
      setScheduleText(init.scheduleText);
      setPrompt(init.prompt);
      setCwd(init.cwd);
      setBackend(init.backend);
      setProfile(init.profile ?? '');
      setSessionMode(init.sessionMode);
      setSkipWhenQuotaTight(init.skipWhenQuotaTight);
      setCheckCommand(init.checkCommand ?? '');
      setEnabled(init.enabled);
      setInitialRevision(init.revision);
    } else {
      const firstFolder = props.folders[0]?.path ?? '';
      if (firstFolder) setCwd(firstFolder);
    }
    queueMicrotask(() => {
      scheduleInputEl?.focus();
    });
  });

  // Backfill default folder if startOptions/folders arrive while `cwd` is still blank in create mode.
  createEffect(
    () => (props.mode === 'create' && !cwd() ? (props.folders[0]?.path ?? '') : ''),
    (fallbackFolder) => {
      if (fallbackFolder && !cwd()) {
        setCwd(fallbackFolder);
      }
    },
  );

  // Live debounced `/api/routines/parse-schedule` preview as user edits schedule text.
  createEffect(
    () => ({ text: scheduleText().trim(), connected: props.connected }),
    ({ text, connected }) => {
      if (!text) {
        setParseState(null);
        setParsing(false);
        return;
      }
      if (!connected) return;
      const seq = ++parseReqSeq;
      setParsing(true);
      const timer = setTimeout(() => {
        void parseRoutineSchedulePreview(text)
          .then((res) => {
            if (seq === parseReqSeq) {
              setParseState(res);
              setParsing(false);
            }
          })
          .catch(() => {
            if (seq === parseReqSeq) {
              setParsing(false);
            }
          });
      }, 180);
      return () => clearTimeout(timer);
    },
  );

  const profileChoices = createMemo<string[]>(() => {
    const opts = props.startOptions;
    if (!opts) return [];
    const list = backend() === 'claude' ? opts.profiles : backend() === 'codex' ? (opts.codexProfiles ?? []) : [];
    return list.map((p) => p.name);
  });

  const effectiveCwd = createMemo(() => cwd().trim() || props.folders[0]?.path || '');

  const handleSubmit = async (e: SubmitEvent) => {
    e.preventDefault();
    if (submitting() || !props.connected) return;
    const cleanSchedule = scheduleText().trim();
    const cleanPrompt = prompt().trim();
    const cleanCwd = effectiveCwd();
    if (!cleanSchedule) {
      setFormError('Enter a schedule like "every weekday at 9" or "0 2 * * 1-5".');
      return;
    }
    if (!cleanPrompt) {
      setFormError('Enter instructions for what this routine should do.');
      return;
    }
    if (!cleanCwd) {
      setFormError('Choose a repository or folder for this routine.');
      return;
    }

    setSubmitting(true);
    setFormError(null);
    const cleanTitle = title().trim();
    const cleanCheck = checkCommand().trim();
    const cleanProfile = profile().trim();

    try {
      if (props.mode === 'edit' && props.initial) {
        await updateRoutine(props.initial.id, {
          title: cleanTitle || undefined,
          prompt: cleanPrompt,
          cwd: cleanCwd,
          backend: backend(),
          profile: cleanProfile || null,
          sessionMode: sessionMode(),
          scheduleText: cleanSchedule,
          enabled: enabled(),
          skipWhenQuotaTight: skipWhenQuotaTight(),
          checkCommand: cleanCheck || null,
          expectedRevision: initialRevision() ?? props.initial.revision,
        });
      } else {
        await createRoutine({
          spaceId: props.spaceId,
          ...(cleanTitle ? { title: cleanTitle } : {}),
          prompt: cleanPrompt,
          cwd: cleanCwd,
          backend: backend(),
          ...(cleanProfile ? { profile: cleanProfile } : {}),
          sessionMode: sessionMode(),
          scheduleText: cleanSchedule,
          enabled: enabled(),
          skipWhenQuotaTight: skipWhenQuotaTight(),
          ...(cleanCheck ? { checkCommand: cleanCheck } : {}),
        });
      }
      props.onSaved();
    } catch (err) {
      setFormError(err instanceof Error ? err.message : 'Could not save routine.');
    } finally {
      setSubmitting(false);
    }
  };

  return (
    <form
      class="routine-composer"
      onSubmit={(e) => void handleSubmit(e)}
      onKeyDown={(e) => {
        if (e.key === 'Escape') {
          e.preventDefault();
          e.stopPropagation();
          props.onCancel();
        }
      }}
    >
      <div class="routine-composer-head">
        <span class="routine-composer-heading">
          {props.mode === 'edit' ? 'Edit routine' : 'New routine'}
        </span>
        <button type="button" class="routine-ghost-btn" onClick={() => props.onCancel()}>
          Cancel
        </button>
      </div>

      {/* Natural-language schedule input + quick presets + live preview */}
      <div class="routine-field">
        <label class="routine-label" for="routine-schedule-input">
          Schedule
        </label>
        <input
          ref={(el) => (scheduleInputEl = el)}
          id="routine-schedule-input"
          type="text"
          class="routine-input"
          placeholder="Every weekday at 9, every night at 2am, or 0 2 * * 1-5"
          maxlength={160}
          value={scheduleText()}
          disabled={submitting() || !props.connected}
          onInput={(e) => {
            setScheduleText(e.currentTarget.value);
            if (formError()) setFormError(null);
          }}
        />
        <div class="routine-presets" role="group" aria-label="Schedule presets">
          <For each={ROUTINE_QUICK_PRESETS}>
            {(preset) => (
              <button
                type="button"
                class={['routine-preset-chip', { 'is-active': scheduleText().trim().toLowerCase() === preset.scheduleText }]}
                disabled={submitting()}
                onClick={() => setScheduleText(preset.scheduleText)}
              >
                {preset.label}
              </button>
            )}
          </For>
        </div>
        <Show when={parseState()}>
          {(parsed) => (
            <Show
              when={parsed().ok}
              fallback={
                <p class="routine-schedule-preview is-invalid" role="status">
                  {(() => {
                    const p = parsed();
                    return p.ok ? '' : p.error;
                  })()}
                </p>
              }
            >
              <p class="routine-schedule-preview is-valid" role="status">
                {(() => {
                  const p = parsed();
                  return p.ok
                    ? `${p.scheduleSpec.label} · ${formatNextRunTime(p.nextRunAt, props.now)}`
                    : '';
                })()}
              </p>
            </Show>
          )}
        </Show>
        <Show when={parsing() && !parseState()}>
          <p class="routine-schedule-preview">Checking schedule…</p>
        </Show>
      </div>

      {/* Prompt */}
      <div class="routine-field">
        <label class="routine-label" for="routine-prompt-input">
          Prompt
        </label>
        <textarea
          id="routine-prompt-input"
          class="routine-textarea"
          rows={3}
          maxlength={1200}
          placeholder="Check flaky tests and fix any regressions cleanly…"
          value={prompt()}
          disabled={submitting() || !props.connected}
          onInput={(e) => {
            setPrompt(e.currentTarget.value);
            if (formError()) setFormError(null);
          }}
        />
      </div>

      {/* Optional concise title */}
      <div class="routine-field">
        <label class="routine-label" for="routine-title-input">
          Title (optional)
        </label>
        <input
          id="routine-title-input"
          type="text"
          class="routine-input"
          maxlength={120}
          placeholder="Derived from prompt if left blank"
          value={title()}
          disabled={submitting() || !props.connected}
          onInput={(e) => setTitle(e.currentTarget.value)}
        />
      </div>

      {/* Repo / Folder + Backend + Profile */}
      <div class="routine-grid-row">
        <div class="routine-field">
          <label class="routine-label" for="routine-cwd-select">
            Repository
          </label>
          <Show
            when={props.folders.length > 0}
            fallback={
              <input
                id="routine-cwd-select"
                type="text"
                class="routine-input"
                placeholder="/path/to/repo"
                value={cwd()}
                disabled={submitting()}
                onInput={(e) => setCwd(e.currentTarget.value)}
              />
            }
          >
            <select
              id="routine-cwd-select"
              class="routine-select"
              value={effectiveCwd()}
              disabled={submitting()}
              onChange={(e) => setCwd(e.currentTarget.value)}
            >
              <For each={props.folders}>
                {(folder) => <option value={folder.path}>{folder.name}</option>}
              </For>
            </select>
          </Show>
        </div>

        <div class="routine-field">
          <label class="routine-label" for="routine-backend-select">
            Backend
          </label>
          <select
            id="routine-backend-select"
            class="routine-select"
            value={backend()}
            disabled={submitting()}
            onChange={(e) => {
              setBackend(e.currentTarget.value as BackendId);
              setProfile('');
            }}
          >
            <For each={BACKENDS}>
              {(id) => <option value={id}>{backendLabel(id)}</option>}
            </For>
          </select>
        </div>

        <Show when={profileChoices().length > 1}>
          <div class="routine-field">
            <label class="routine-label" for="routine-profile-select">
              Profile
            </label>
            <select
              id="routine-profile-select"
              class="routine-select"
              value={profile()}
              disabled={submitting()}
              onChange={(e) => setProfile(e.currentTarget.value)}
            >
              <option value="">Default</option>
              <For each={profileChoices()}>
                {(name) => <option value={name}>{name}</option>}
              </For>
            </select>
          </div>
        </Show>
      </div>

      {/* Session isolation segmented control */}
      <div class="routine-field">
        <span class="routine-label">Isolation</span>
        <div class="routine-seg-track" role="group" aria-label="Session isolation mode">
          <button
            type="button"
            class={['routine-seg-btn', { 'is-active': sessionMode() === 'fresh_worktree' }]}
            aria-pressed={sessionMode() === 'fresh_worktree' ? 'true' : 'false'}
            disabled={submitting()}
            onClick={() => setSessionMode('fresh_worktree')}
          >
            Fresh worktree
          </button>
          <button
            type="button"
            class={['routine-seg-btn', { 'is-active': sessionMode() === 'rolling_session' }]}
            aria-pressed={sessionMode() === 'rolling_session' ? 'true' : 'false'}
            disabled={submitting()}
            onClick={() => setSessionMode('rolling_session')}
          >
            Rolling session
          </button>
        </div>
      </div>

      {/* Optional verification command */}
      <div class="routine-field">
        <label class="routine-label" for="routine-check-input">
          Verification command (optional)
        </label>
        <input
          id="routine-check-input"
          type="text"
          class="routine-input routine-mono-input"
          maxlength={500}
          placeholder="e.g. npm test"
          value={checkCommand()}
          disabled={submitting() || !props.connected}
          onInput={(e) => setCheckCommand(e.currentTarget.value)}
        />
      </div>

      {/* Toggles + Submit */}
      <div class="routine-composer-footer">
        <div class="routine-toggles">
          <label class="work-capture-check">
            <input
              type="checkbox"
              checked={skipWhenQuotaTight()}
              disabled={submitting()}
              onChange={(e) => setSkipWhenQuotaTight(e.currentTarget.checked)}
            />
            <span>Skip when quota tight</span>
          </label>
          <label class="work-capture-check">
            <input
              type="checkbox"
              checked={enabled()}
              disabled={submitting()}
              onChange={(e) => setEnabled(e.currentTarget.checked)}
            />
            <span>Enabled</span>
          </label>
        </div>

        <button
          type="submit"
          class="routine-primary-btn"
          disabled={submitting() || !props.connected || (parseState() !== null && !parseState()!.ok)}
        >
          {submitting()
            ? 'Saving…'
            : props.mode === 'edit'
              ? 'Save changes'
              : 'Create routine'}
        </button>
      </div>

      <Show when={formError()}>
        {(err) => (
          <div class="flow-banner is-error" role="alert">
            <span>{err()}</span>
            <button type="button" class="flow-quiet-btn" onClick={() => setFormError(null)}>
              Dismiss
            </button>
          </div>
        )}
      </Show>
    </form>
  );
}

interface RoutineRowProps {
  routineId: string;
  folders: Array<{ name: string; path: string }>;
  startOptions: StartOptions | null;
  spaceId: string;
  now: number;
  connected: boolean;
  onOpenThread: (sessionId: string) => void;
  onError: (msg: string) => void;
}

function RoutineRow(props: RoutineRowProps) {
  const ui = fromStore(routinesStore);
  const [loadingRuns, setLoadingRuns] = createSignal(false);

  const routine = createMemo(() => ui().routines.find((r) => r.id === props.routineId));
  const recentRuns = createMemo(() => ui().recentRuns[props.routineId] ?? []);
  const expandedRuns = createMemo(() => ui().expandedRuns[props.routineId]);
  const historyOpen = createMemo(() => Boolean(ui().expandedIds[props.routineId]));
  const busy = createMemo(() => Boolean(ui().busyIds[props.routineId]));
  const editing = createMemo(() => ui().editingId === props.routineId);

  const status = createMemo(() => {
    const r = routine();
    return r ? describeRoutineStatus(r) : { label: '', tone: 'neutral' as const, isDraft: false };
  });
  const runsToShow = createMemo(() => expandedRuns() ?? recentRuns());
  const modeLabel = createMemo(() =>
    routine()?.sessionMode === 'fresh_worktree' ? 'Worktree' : 'Rolling',
  );
  const backendDisplay = createMemo(() => {
    const r = routine();
    if (!r) return '';
    const base = backendLabel(r.backend);
    return r.profile ? `${base} · ${r.profile}` : base;
  });

  const handleToggleHistory = () => {
    const next = !historyOpen();
    setRoutineExpanded(props.routineId, next);
    if (next && props.connected) {
      setLoadingRuns(true);
      void loadRoutineRuns(props.routineId, 20)
        .catch(() => {})
        .finally(() => setLoadingRuns(false));
    }
  };

  const handleToggleEnabled = () => {
    const r = routine();
    if (!r || busy() || !props.connected) return;
    void toggleRoutineEnabled(r).catch((err) => {
      props.onError(err instanceof Error ? err.message : 'Could not update routine.');
    });
  };

  const handleRunNow = () => {
    if (busy() || !props.connected) return;
    void runRoutineNow(props.routineId).catch((err) => {
      props.onError(err instanceof Error ? err.message : 'Could not run routine.');
    });
  };

  const handleArchive = () => {
    const r = routine();
    if (!r || busy() || !props.connected) return;
    void archiveRoutine(r).catch((err) => {
      props.onError(err instanceof Error ? err.message : 'Could not archive routine.');
    });
  };

  return (
    <Show when={routine()}>
      {(r) => (
        <div class="routine-row-wrap" data-routine-id={props.routineId}>
          <Show
            when={!editing()}
            fallback={
              <RoutineForm
                mode="edit"
                initial={r()}
                folders={props.folders}
                startOptions={props.startOptions}
                spaceId={props.spaceId}
                now={props.now}
                connected={props.connected}
                onCancel={() => setEditingRoutineId(null)}
                onSaved={() => setEditingRoutineId(null)}
              />
            }
          >
            <div class={['routine-row', { 'is-paused': !r().enabled }]}>
              <span
                class={['routine-dot', `is-tone-${status().tone}`]}
                aria-hidden="true"
              />

              <div class="routine-row-body">
                <div class="routine-row-top">
                  <span class="routine-row-title" title={r().title}>
                    {r().title}
                  </span>
                  <span class={['routine-status-copy', `is-tone-${status().tone}`]}>
                    {status().label}
                  </span>
                </div>

                <div class="routine-row-meta">
                  <span>{r().scheduleSpec.label}</span>
                  <span class="routine-meta-sep" aria-hidden="true">·</span>
                  <span>
                    {r().enabled
                      ? formatNextRunTime(r().nextRunAt, props.now)
                      : status().isDraft
                        ? 'Draft'
                        : 'Paused'}
                  </span>
                  <span class="routine-meta-sep" aria-hidden="true">·</span>
                  <span>{backendDisplay()}</span>
                  <span class="routine-meta-sep" aria-hidden="true">·</span>
                  <span class="routine-mode-tag">{modeLabel()}</span>
                  <span class="routine-meta-sep" aria-hidden="true">·</span>
                  <span title={r().cwd}>{basenameOfPath(r().cwd)}</span>
                </div>

                <Show when={r().lastSummary}>
                  {(summary) => (
                    <p class="routine-row-summary" title={summary()}>
                      {summary()}
                    </p>
                  )}
                </Show>

                <div class="routine-row-actions">
                  <button
                    type="button"
                    class="routine-action-btn"
                    disabled={busy() || !props.connected || r().lastRunStatus === 'running'}
                    onClick={handleRunNow}
                  >
                    Run now
                  </button>
                  <button
                    type="button"
                    class={['routine-action-btn', { 'is-arm': !r().enabled }]}
                    disabled={busy() || !props.connected}
                    onClick={handleToggleEnabled}
                  >
                    {r().enabled ? 'Pause' : 'Enable'}
                  </button>
                  <button
                    type="button"
                    class="routine-action-btn"
                    aria-expanded={historyOpen() ? 'true' : 'false'}
                    onClick={handleToggleHistory}
                  >
                    {historyOpen()
                      ? 'Hide runs'
                      : recentRuns().length > 0
                        ? `Runs (${recentRuns().length})`
                        : 'Runs'}
                  </button>
                  <button
                    type="button"
                    class="routine-action-btn"
                    disabled={busy() || !props.connected}
                    onClick={() => setEditingRoutineId(props.routineId)}
                  >
                    Edit
                  </button>
                  <button
                    type="button"
                    class="routine-action-btn is-muted"
                    disabled={busy() || !props.connected}
                    onClick={handleArchive}
                  >
                    Archive
                  </button>
                </div>
              </div>
            </div>

            <Show when={historyOpen()}>
              <div class="routine-runs-panel" aria-label="Recent runs">
                <Show
                  when={!loadingRuns() || runsToShow().length > 0}
                  fallback={<p class="routine-runs-empty">Loading runs…</p>}
                >
                  <Show
                    when={runsToShow().length > 0}
                    fallback={<p class="routine-runs-empty">No runs yet.</p>}
                  >
                    <For each={runsToShow()}>
                      {(run) => (
                        <div class="routine-run-item">
                          <span
                            class={['routine-dot', 'is-sm', `is-tone-${runStatusTone(run.status)}`]}
                            aria-hidden="true"
                          />
                          <div class="routine-run-info">
                            <div class="routine-run-top">
                              <span class="routine-run-status">{formatRunStatusLabel(run.status)}</span>
                              <span class="routine-meta-sep" aria-hidden="true">·</span>
                              <span class="routine-run-trigger">{run.trigger}</span>
                              <span class="routine-meta-sep" aria-hidden="true">·</span>
                              <span class="routine-run-time">{ago(run.startedAt, props.now)}</span>
                            </div>
                            <Show when={run.summary || run.reason}>
                              <p class="routine-run-note">{run.summary || run.reason}</p>
                            </Show>
                          </div>
                          <Show when={run.sessionId}>
                            {(sid) => (
                              <button
                                type="button"
                                class="routine-thread-btn"
                                onClick={() => props.onOpenThread(sid())}
                              >
                                Open thread
                              </button>
                            )}
                          </Show>
                        </div>
                      )}
                    </For>
                  </Show>
                </Show>
              </div>
            </Show>
          </Show>
        </div>
      )}
    </Show>
  );
}

export function RoutinesSurface(props: RoutinesSurfaceProps) {
  const ui = fromStore(routinesStore);
  const updates = fromStore(routinesUpdates);
  const [startOptions, setStartOptions] = createSignal<StartOptions | null>(null);
  const [actionError, setActionError] = createSignal<string | null>(null);

  // Stable string ID list so SSE refreshes NEVER unmount RoutineRow / RoutineForm or wipe unsaved edits!
  const routineIds = createMemo(() => ui().routines.map((r) => r.id));

  onSettled(() => {
    void refreshRoutines({ space: props.spaceId });
    void fetch('/api/options', { cache: 'no-store' })
      .then((res) => (res.ok ? res.json() : null))
      .then((data: StartOptions | null) => {
        if (data) setStartOptions(data);
      })
      .catch(() => {});
  });

  // Live SSE sync whenever the host broadcasts `{ type: 'routines_updated' }`.
  createEffect(
    () => updates().seq,
    (seq) => {
      if (seq > 0) {
        void refreshRoutines({ space: props.spaceId });
      }
    },
  );

  // Merge known folders from `/api/options` and active sessions for the repo picker.
  const folderChoices = createMemo<Array<{ name: string; path: string }>>(() => {
    const seen = new Map<string, { name: string; path: string }>();
    const opts = startOptions();
    if (opts?.folders) {
      for (const f of opts.folders) {
        if (!f.path || seen.has(f.path)) continue;
        seen.set(f.path, { name: basenameOfPath(f.path), path: f.path });
      }
    }
    for (const s of props.sessions.values()) {
      if (s.archived) continue;
      const pPath = s.project?.path || s.cwd;
      if (!pPath || seen.has(pPath)) continue;
      seen.set(pPath, { name: s.project?.name || basenameOfPath(pPath), path: pPath });
    }
    return [...seen.values()];
  });

  return (
    <div class="routines-surface" role="tabpanel" aria-label="Routines">
      <Show when={actionError()}>
        {(err) => (
          <div class="flow-banner is-error" role="alert">
            <span>{err()}</span>
            <button type="button" class="flow-quiet-btn" onClick={() => setActionError(null)}>
              Dismiss
            </button>
          </div>
        )}
      </Show>

      <Show when={ui().error}>
        {(err) => (
          <div class="flow-banner is-error" role="alert">
            <span>{err()}</span>
            <button
              type="button"
              class="flow-quiet-btn"
              onClick={() => void refreshRoutines({ space: props.spaceId })}
            >
              Retry
            </button>
          </div>
        )}
      </Show>

      <Show when={ui().composerOpen}>
        <RoutineForm
          mode="create"
          folders={folderChoices()}
          startOptions={startOptions()}
          spaceId={props.spaceId}
          now={props.now}
          connected={props.connected}
          onCancel={() => setRoutineComposerOpen(false)}
          onSaved={() => setRoutineComposerOpen(false)}
        />
      </Show>

      <Show
        when={!ui().loading || ui().loaded}
        fallback={
          <div class="flow-zero" role="status">
            <p class="flow-zero-sub">Loading routines…</p>
          </div>
        }
      >
        <Show
          when={ui().routines.length > 0}
          fallback={
            <Show when={!ui().composerOpen}>
              <div class="flow-zero">
                <p class="flow-zero-title">No routines scheduled yet</p>
                <p class="flow-zero-sub">
                  Routines run quietly in isolated worktrees and surface in Now only when they produce changes or need you.
                </p>
                <button
                  type="button"
                  class="routine-empty-cta"
                  disabled={!props.connected}
                  onClick={() => setRoutineComposerOpen(true)}
                >
                  <PlusIcon size={14} />
                  <span>New routine</span>
                </button>
              </div>
            </Show>
          }
        >
          <div class="routines-toolbar">
            <span class="routines-count">
              {ui().routines.filter((r) => r.enabled).length} active · {ui().routines.length} total
            </span>
            <Show when={!ui().composerOpen}>
              <button
                type="button"
                class="routine-new-inline-btn"
                disabled={!props.connected}
                onClick={() => setRoutineComposerOpen(true)}
              >
                <PlusIcon size={13} />
                <span>New routine</span>
              </button>
            </Show>
          </div>

          <div class="routines-list">
            <For each={routineIds()}>
              {(id) => (
                <RoutineRow
                  routineId={id}
                  folders={folderChoices()}
                  startOptions={startOptions()}
                  spaceId={props.spaceId}
                  now={props.now}
                  connected={props.connected}
                  onOpenThread={props.onOpenThread}
                  onError={(msg) => setActionError(msg)}
                />
              )}
            </For>
          </div>
        </Show>
      </Show>
    </div>
  );
}
