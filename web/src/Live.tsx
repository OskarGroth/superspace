// The parts of a conversation that exist only for sessions Superspace drives:
// the reply streaming in, permission and question cards, and the composer.

import { createEffect, createMemo, createSignal, For, Match, onSettled, Show, Switch, untrack } from 'solid-js';
import type { BackendId, BackendOption, CommandOption, GoalVerifyChoice, LiveState, ModelOption, PendingRequest, ProfileOption, SessionSummary, ThreadSwitchResult, ThreadSwitchState } from '../../shared/types.ts';
import { parseLeadingMentions } from '../../shared/mentions.ts';
import { GoalCreateForm } from './GoalStrip.tsx';
import { Markdown } from './Markdown.tsx';
import { ApiError, post, requestIds, sessionPath } from './api.ts';
import { formatElapsed } from './rows.ts';
import { MODE_LABEL, Settings, startOptions } from './settings.tsx';
import { launchSessionCouncil, startSessionGoal } from './state/goals.ts';
import { mentionsFor } from './state/mentions.ts';
import { nextPrimaryPermissionMode } from './state/permissionPrefs.ts';
import { Popover } from './Popover.tsx';
import { fromStore } from './adapter.ts';
import { outboxFor } from './state/outbox.ts';
import { AttachButton, AttachedFiles, messageInput, Suggestions } from './input.tsx';
import { VoiceButton } from './VoiceButton.tsx';
import { select } from './state/route.ts';
import { backendLabel } from './format.ts';
import { ProactiveQuotaBanner } from './construct/QuotaSection.tsx';
import {
  quota as quotaStore,
  quotaClock,
  quotaFor,
  quotaProviderName,
  quotaWatermark,
  selectEffectiveQuota,
} from './state/quota.ts';
import {
  rankCarryTargets,
  selectContinueCandidates,
  type CarryReason,
  type RankedCarryTarget,
} from './state/carryTargets.ts';
import {
  clearCarryDraft,
  clearReviewDraft,
  clearSavedComposerDraft,
  deliverCarryDraft,
  peekCarryDraft,
  peekReviewDraft,
  peekSavedComposerDraft,
  saveComposerDraft,
  subscribeCarryDraft,
  subscribeReviewDraft,
  type CarryDraft,
} from './state/drafts.ts';
import { formatFullPendingInput } from './state/triage.ts';
import { DesktopApprovalCrop } from './DesktopSupervisionBar.tsx';
import { isDesktopApprovalRequest } from './state/desktopSupervision.ts';
import './approvalSafety.css';

export function StreamingRow(props: { live: LiveState }) {
  const text = createMemo(() => props.live.partial?.text ?? '');
  const isWorking = createMemo(() => props.live.phase === 'working');
  const isThinking = createMemo(() => props.live.partial?.thinking === true);
  const thoughtPreview = createMemo(() => props.live.thoughtPreview?.trim() ?? '');
  const focusText = createMemo(() => props.live.focus?.trim() ?? '');
  const activeTools = createMemo(() => props.live.activeTools ?? []);
  const [thoughtOpen, setThoughtOpen] = createSignal(false);
  const [now, setNow] = createSignal(Date.now());

  // Tick a lightweight 1s clock ONLY while this turn is actively running.
  createEffect(
    () => isWorking(),
    (working) => {
      if (!working) {
        setThoughtOpen(false);
        return;
      }
      setNow(Date.now());
      const timer = setInterval(() => setNow(Date.now()), 1000);
      return () => clearInterval(timer);
    },
  );

  const elapsed = createMemo(() => {
    const anchor = isThinking()
      ? (props.live.phaseStartedAt ?? props.live.turnStartedAt)
      : (props.live.turnStartedAt ?? props.live.phaseStartedAt);
    return anchor ? formatElapsed(Math.max(0, now() - anchor)) : undefined;
  });

  const pulseLabel = createMemo(() => {
    const base = isThinking() ? 'Thinking' : 'Working';
    const e = elapsed();
    return e ? `${base} ${e}` : `${base}…`;
  });

  const showRow = createMemo(
    () => isWorking() && (Boolean(text()) || props.live.pending.length === 0 || activeTools().length > 0 || Boolean(focusText())),
  );

  return (
    <Show when={showRow()}>
      <div class="row live-pulse-row">
        <Show when={focusText()}>
          {(f) => (
            <div class="live-focus-line">
              <span class="live-pulse-dot" aria-hidden="true" />
              <span class="live-focus-text">{f()}</span>
            </div>
          )}
        </Show>
        <Show when={activeTools().length > 0}>
          <div class="live-active-tools" aria-live="polite">
            <For each={activeTools().slice(0, 4)} keyed={(t) => t.id}>
              {(tool) => {
                const toolElapsed = createMemo(() => formatElapsed(Math.max(0, now() - tool().startedAt)));
                return (
                  <div class="live-active-tool">
                    <span class="tool-state running" aria-hidden="true" />
                    <span class="tool-name">{tool().name}</span>
                    <Show when={tool().summary}>
                      {(sum) => <span class="tool-summary">{sum()}</span>}
                    </Show>
                    <Show when={toolElapsed()}>
                      {(te) => <span class="live-tool-elapsed">{te()}</span>}
                    </Show>
                  </div>
                );
              }}
            </For>
            <Show when={activeTools().length > 4}>
              <div class="muted small">+{activeTools().length - 4} more running</div>
            </Show>
          </div>
        </Show>
        <Show
          when={text()}
          fallback={
            <div class="live-pulse-status">
              <Show
                when={thoughtPreview()}
                fallback={
                  <div class="working-indicator live-timer">
                    <span class="live-pulse-dot" aria-hidden="true" />
                    <span>{pulseLabel()}</span>
                  </div>
                }
              >
                <button
                  type="button"
                  class="working-indicator live-timer live-thought-toggle"
                  aria-expanded={thoughtOpen() ? 'true' : 'false'}
                  onClick={() => setThoughtOpen((v) => !v)}
                >
                  <span class={['chevron', { down: thoughtOpen() }]} aria-hidden="true" />
                  <span>{pulseLabel()}</span>
                </button>
                <Show when={thoughtOpen()}>
                  <div class="thinking-text live-thought-preview">{thoughtPreview()}</div>
                </Show>
              </Show>
            </div>
          }
        >
          <div class="assistant streaming">
            <Markdown text={text()} streaming />
          </div>
        </Show>
      </div>
    </Show>
  );
}

/** Busy and error state for a button's request, with a synchronous re-entry guard. */
function action() {
  const [busy, setBusy] = createSignal(false);
  const [error, setError] = createSignal<string>();
  let inFlight = false;
  const run = async <T,>(fn: () => Promise<T>): Promise<T | undefined> => {
    if (inFlight) return undefined;
    inFlight = true;
    setBusy(true);
    setError(undefined);
    try {
      return await fn();
    } catch (err) {
      setError((err as Error).message);
      return undefined;
    } finally {
      inFlight = false;
      setBusy(false);
    }
  };
  return { busy, error, run };
}

export type AnswerOutcome = 'confirmed' | 'checking' | 'resolved-elsewhere';

export interface PendingCardProps {
  sessionId: string;
  request: PendingRequest;
  mode?: 'thread' | 'triage';
  /** Working directory of the session, surfaced as context in triage mode when not already in input. */
  cwd?: string;
  /** False during the brief post-mount arming guard in triage mode to prevent stray double-taps. */
  armed?: boolean;
  /** Optional heading ref target so triage can focus the card title safely without focusing Allow. */
  titleRef?: (el: HTMLDivElement) => void;
  /** Invoked when a triage answer reaches a terminal or pending-confirmation outcome. */
  onOutcome?: (outcome: AnswerOutcome, label: string) => void;
}

const answerRequest = (
  sessionId: string,
  requestId: string,
  body: unknown,
  expectedRevision?: string,
) =>
  post<{ ok: true; confirmed?: boolean }>(sessionPath(sessionId, `requests/${encodeURIComponent(requestId)}`), {
    answer: body,
    ...(expectedRevision ? { expectedRevision } : {}),
  });

function inputSummary(p: PendingRequest): string {
  const i = p.input as Record<string, unknown>;
  const v = i.command ?? i.file_path ?? i.url ?? i.pattern ?? i.query ?? Object.values(i).find((x) => typeof x === 'string');
  return typeof v === 'string' ? v : JSON.stringify(i, null, 2);
}

function requestIdentity(sessionId: string, req: PendingRequest): string {
  return `${sessionId}::${req.requestId}::${req.revision ?? ''}`;
}

function PermissionCard(props: PendingCardProps) {
  const { busy, error, run } = action();
  const [moreOpen, setMoreOpen] = createSignal(false);
  let denyBtn: HTMLButtonElement | undefined;
  let pointerDownId: string | undefined;

  const isTriage = createMemo(() => props.mode === 'triage');
  const armed = createMemo(() => props.armed !== false);
  const description = createMemo(() => {
    const d = props.request.description;
    if (!d) return '';
    // Preserve acronyms like "MCP Tool ..." instead of turning them into "mCP Tool ...".
    const normalized = /^[A-Z]{2,}/.test(d) ? d : `${d.charAt(0).toLowerCase()}${d.slice(1)}`;
    return ` to ${normalized}`;
  });
  const defaultToNo = createMemo(() => props.request.defaultToNo === true);
  const inputTruncated = createMemo(() => props.request.inputTruncated === true);
  const allowAlways = createMemo(() => (!props.request.suppressAlwaysAllowRule ? props.request.always : undefined));
  const hasMore = createMemo(() => !!(props.request.session || allowAlways()));
  const mcpServer = createMemo(() => props.request.mcpServer);
  const mcpUntrusted = createMemo(() => {
    const s = mcpServer();
    return !!s && s.source !== 'sdk';
  });
  const networkContext = createMemo(() => props.request.networkContext);
  const isShellTool = createMemo(() => /^(bash|shell|exec|terminal|run_command|execute)/i.test(props.request.toolName));
  const isDesktopRequest = createMemo(() => isDesktopApprovalRequest(props.request));
  const showCwdRow = createMemo(() => {
    if (!props.cwd) return false;
    if (!isTriage() && !isShellTool()) return false;
    const inp = props.request.input as Record<string, unknown>;
    return typeof inp.cwd !== 'string' || !inp.cwd.trim();
  });
  const hasMeta = createMemo(
    () => !!(mcpServer() || networkContext() || props.request.blockedPath || props.request.decisionReason || showCwdRow()),
  );
  const inputText = createMemo(() =>
    isTriage() ? formatFullPendingInput(props.request.input) : inputSummary(props.request),
  );
  const allowDisabled = createMemo(() => busy() || !armed() || (isTriage() && inputTruncated()));
  const denyDisabled = createMemo(() => busy() || !armed());

  const rememberPointer = () => {
    pointerDownId = requestIdentity(props.sessionId, props.request);
  };

  const submit = (body: unknown, label: string) => {
    const snapSessionId = props.sessionId;
    const snapReq = props.request;
    const onOutcome = props.onOutcome;
    const curId = requestIdentity(snapSessionId, snapReq);
    // Cancel activation if the active request changed between pointerdown and click.
    if (pointerDownId && pointerDownId !== curId) {
      pointerDownId = undefined;
      return;
    }
    pointerDownId = undefined;
    void run(async () => {
      try {
        const res = await answerRequest(snapSessionId, snapReq.requestId, body, snapReq.revision);
        onOutcome?.(res?.confirmed === false ? 'checking' : 'confirmed', label);
      } catch (err) {
        if (err instanceof ApiError && err.status === 409 && onOutcome) {
          onOutcome('resolved-elsewhere', 'Resolved elsewhere');
          return;
        }
        throw err;
      }
    });
  };

  onSettled(() => {
    if (props.request.defaultToNo) denyBtn?.focus();
  });

  return (
    <div
      class={[
        'card',
        'needs-you',
        {
          'approval-default-no': defaultToNo(),
          'triage-request-surface': isTriage(),
        },
      ]}
    >
      <div class="card-title" tabindex={-1} ref={(el) => props.titleRef?.(el)}>
        <Show
          when={props.request.title}
          fallback={
            <>
              Allow <strong>{props.request.toolName}</strong>
              {description()}?
            </>
          }
        >
          {(title) => title()}
        </Show>
      </div>
      <Show when={hasMeta()}>
        <div class="approval-meta">
          <Show when={mcpServer() || networkContext()}>
            <div class="approval-badges">
              <Show when={mcpServer()}>
                {(server) => (
                  <span class={['approval-badge', { 'approval-badge-untrusted': mcpUntrusted() }]}>
                    {mcpUntrusted() ? `External MCP · ${server().source}: ${server().name}` : `MCP · sdk: ${server().name}`}
                  </span>
                )}
              </Show>
              <Show when={networkContext()}>
                {(net) => (
                  <span class="approval-badge approval-badge-network">
                    Network · {[net().protocol, net().host].filter(Boolean).join(' · ')}
                  </span>
                )}
              </Show>
            </div>
          </Show>
          <Show when={props.request.blockedPath}>
            {(path) => (
              <div class="approval-meta-row">
                <span class="approval-meta-label">Path</span>
                <code class="approval-path-pill">{path()}</code>
              </div>
            )}
          </Show>
          <Show when={showCwdRow() && props.cwd}>
            {(cwd) => (
              <div class="approval-meta-row">
                <span class="approval-meta-label">Folder</span>
                <code class="approval-path-pill">{cwd()}</code>
              </div>
            )}
          </Show>
          <Show when={props.request.decisionReason}>
            {(reason) => <div class="approval-reason muted small">{reason()}</div>}
          </Show>
        </div>
      </Show>
      <Show when={isDesktopRequest()}>
        <DesktopApprovalCrop requestId={props.request.requestId} />
      </Show>
      <Show
        when={
          Boolean(inputText()) &&
          !(
            props.request.blockedPath &&
            inputText().trim() === props.request.blockedPath.trim()
          )
        }
      >
        <pre class={['code-block', 'card-input', { 'triage-full-input': isTriage() }]}>{inputText()}</pre>
      </Show>
      <Show when={inputTruncated()}>
        <div class="approval-safety-note" role="alert">
          {isTriage()
            ? 'Input was truncated by the host — open the full thread to inspect before allowing.'
            : 'Part of this input was truncated for display.'}
        </div>
      </Show>
      <Show when={defaultToNo()}>
        <div class="approval-safety-note">Confirm carefully — defaults to Deny</div>
      </Show>
      <Show when={error()}>
        <div class="card-error">{error()}</div>
      </Show>
      <div class="card-actions">
        <Show
          when={isTriage()}
          fallback={
            <Show
              when={defaultToNo()}
              fallback={
                <>
                  <button
                    type="button"
                    class="btn primary"
                    disabled={allowDisabled()}
                    onPointerDown={rememberPointer}
                    onClick={() => submit({ behavior: 'allow' }, 'Allowed once')}
                  >
                    Allow
                  </button>
                  <button
                    type="button"
                    class="btn"
                    disabled={denyDisabled()}
                    onPointerDown={rememberPointer}
                    onClick={() => submit({ behavior: 'deny' }, 'Denied')}
                  >
                    Deny
                  </button>
                </>
              }
            >
              <button
                type="button"
                ref={(el) => (denyBtn = el)}
                class="btn approval-deny-emphasis"
                disabled={denyDisabled()}
                onPointerDown={rememberPointer}
                onClick={() => submit({ behavior: 'deny' }, 'Denied')}
              >
                Deny
              </button>
              <button
                type="button"
                class="btn"
                disabled={allowDisabled()}
                onPointerDown={rememberPointer}
                onClick={() => submit({ behavior: 'allow' }, 'Allowed once')}
              >
                Allow
              </button>
            </Show>
          }
        >
          {/* Triage keeps button positions strictly invariant (Deny left, Allow once right) so muscle memory never flips. */}
          <button
            type="button"
            ref={(el) => (denyBtn = el)}
            class={['btn', { 'approval-deny-emphasis': defaultToNo() }]}
            disabled={denyDisabled()}
            onPointerDown={rememberPointer}
            onClick={() => submit({ behavior: 'deny' }, 'Denied')}
          >
            Deny
          </button>
          <button
            type="button"
            class={['btn', { primary: !defaultToNo() }]}
            disabled={allowDisabled()}
            onPointerDown={rememberPointer}
            onClick={() => submit({ behavior: 'allow' }, 'Allowed once')}
          >
            Allow once
          </button>
        </Show>
        <Show when={props.request.canCancelTurn}>
          <button
            type="button"
            class="btn approval-cancel-btn"
            disabled={denyDisabled()}
            onPointerDown={rememberPointer}
            onClick={() => submit({ behavior: 'deny', cancel: true }, 'Denied & stopped turn')}
          >
            Deny &amp; stop turn
          </button>
        </Show>
        <Show when={hasMore()}>
          <Show
            when={isTriage()}
            fallback={
              <Popover class="card-more" up title="More ways to allow" label="More">
                <Show when={props.request.session}>
                  <button
                    type="button"
                    class="menu-item"
                    disabled={allowDisabled()}
                    onPointerDown={rememberPointer}
                    onClick={() => submit({ behavior: 'allow', remember: 'session' }, 'Allowed for this session')}
                  >
                    Allow for this session
                    <span class="menu-detail">{props.request.session}</span>
                  </button>
                </Show>
                <Show when={allowAlways()}>
                  {(detail) => (
                    <button
                      type="button"
                      class="menu-item"
                      disabled={allowDisabled()}
                      onPointerDown={rememberPointer}
                      onClick={() => submit({ behavior: 'allow', remember: 'always' }, 'Always allowed')}
                    >
                      Always allow
                      <span class="menu-detail">{detail()}</span>
                    </button>
                  )}
                </Show>
              </Popover>
            }
          >
            <button
              type="button"
              class="btn triage-scope-toggle"
              aria-expanded={moreOpen() ? 'true' : 'false'}
              disabled={allowDisabled()}
              onClick={() => setMoreOpen((v) => !v)}
            >
              {moreOpen() ? 'Hide scope options' : 'More scopes'}
            </button>
          </Show>
        </Show>
      </div>
      <Show when={isTriage() && moreOpen() && hasMore()}>
        <div class="triage-scope-panel" role="region" aria-label="Broader permission scopes">
          <div class="triage-scope-hint">Review scope before granting broader permission:</div>
          <Show when={props.request.session}>
            <button
              type="button"
              class="menu-item triage-scope-item"
              disabled={allowDisabled()}
              onPointerDown={rememberPointer}
              onClick={() => submit({ behavior: 'allow', remember: 'session' }, 'Allowed for this session')}
            >
              <span>Allow for this session</span>
              <span class="menu-detail">{props.request.session}</span>
            </button>
          </Show>
          <Show when={allowAlways()}>
            {(detail) => (
              <button
                type="button"
                class="menu-item triage-scope-item"
                disabled={allowDisabled()}
                onPointerDown={rememberPointer}
                onClick={() => submit({ behavior: 'allow', remember: 'always' }, 'Always allowed')}
              >
                <span>Always allow</span>
                <span class="menu-detail">{detail()}</span>
              </button>
            )}
          </Show>
        </div>
      </Show>
    </div>
  );
}

/** Claude's plan (ExitPlanMode): approve it and pick how to continue, or keep planning. */
function PlanCard(props: PendingCardProps) {
  const { busy, error, run } = action();
  let feedback: HTMLTextAreaElement | undefined;
  let pointerDownId: string | undefined;
  const isTriage = createMemo(() => props.mode === 'triage');
  const armed = createMemo(() => props.armed !== false);
  const disabled = createMemo(() => busy() || !armed());

  const rememberPointer = () => {
    pointerDownId = requestIdentity(props.sessionId, props.request);
  };

  const submitPlan = (body: unknown, label: string) => {
    const snapSessionId = props.sessionId;
    const snapReq = props.request;
    const onOutcome = props.onOutcome;
    const curId = requestIdentity(snapSessionId, snapReq);
    if (pointerDownId && pointerDownId !== curId) {
      pointerDownId = undefined;
      return;
    }
    pointerDownId = undefined;
    void run(async () => {
      try {
        const res = await answerRequest(snapSessionId, snapReq.requestId, body, snapReq.revision);
        onOutcome?.(res?.confirmed === false ? 'checking' : 'confirmed', label);
      } catch (err) {
        if (err instanceof ApiError && err.status === 409 && onOutcome) {
          onOutcome('resolved-elsewhere', 'Resolved elsewhere');
          return;
        }
        throw err;
      }
    });
  };

  return (
    <div class={['card', 'needs-you', 'plan-card', { 'triage-request-surface': isTriage() }]}>
      <div class="card-title" tabindex={-1} ref={(el) => props.titleRef?.(el)}>
        Ready to go ahead with this plan?
      </div>
      <div class="plan-body">
        <Markdown text={props.request.plan ?? ''} />
      </div>
      {/* Uncontrolled, like the question cards' "Other…" field. */}
      <textarea ref={(el) => (feedback = el)} class="other" rows={1} placeholder="What should change? (for Keep planning)" />
      <Show when={error()}>
        <div class="card-error">{error()}</div>
      </Show>
      <div class="card-actions">
        <Show
          when={isTriage()}
          fallback={
            <>
              <button
                type="button"
                class="btn primary"
                disabled={disabled()}
                onPointerDown={rememberPointer}
                onClick={() => submitPlan({ behavior: 'allow', mode: 'acceptEdits' }, 'Approved plan (accept edits)')}
              >
                Approve, accept edits
              </button>
              <button
                type="button"
                class="btn"
                disabled={disabled()}
                onPointerDown={rememberPointer}
                onClick={() => submitPlan({ behavior: 'allow', mode: 'default' }, 'Approved plan (ask before edits)')}
              >
                Approve, ask before edits
              </button>
            </>
          }
        >
          {/* In triage, the safer supervised mode is primary so quick approval never widens execution scope silently. */}
          <button
            type="button"
            class="btn primary"
            disabled={disabled()}
            onPointerDown={rememberPointer}
            onClick={() => submitPlan({ behavior: 'allow', mode: 'default' }, 'Approved plan (ask before edits)')}
          >
            Approve, ask before edits
          </button>
          <button
            type="button"
            class="btn"
            disabled={disabled()}
            onPointerDown={rememberPointer}
            onClick={() => submitPlan({ behavior: 'allow', mode: 'acceptEdits' }, 'Approved plan (accept edits)')}
          >
            Approve, accept edits
          </button>
        </Show>
        <button
          type="button"
          class="btn"
          disabled={disabled()}
          onPointerDown={rememberPointer}
          onClick={() =>
            submitPlan(
              { behavior: 'deny', message: feedback?.value.trim() || 'Keep planning; the plan is not approved yet.' },
              'Sent back to planning',
            )
          }
        >
          Keep planning
        </button>
      </div>
    </div>
  );
}

function QuestionCard(props: PendingCardProps) {
  const questions = createMemo(() => props.request.questions ?? []);
  const [picked, setPicked] = createSignal<Record<string, string[]>>({});
  const [other, setOther] = createSignal<Record<string, string>>({});
  const { busy, error, run } = action();
  let pointerDownId: string | undefined;
  const isTriage = createMemo(() => props.mode === 'triage');
  const armed = createMemo(() => props.armed !== false);

  const toggle = (q: string, label: string, multi: boolean) =>
    setPicked((p) => {
      const cur = p[q] ?? [];
      return { ...p, [q]: multi ? (cur.includes(label) ? cur.filter((l) => l !== label) : [...cur, label]) : [label] };
    });
  const answers = createMemo(() =>
    Object.fromEntries(
      questions().map((q) => {
        const chosen = [...(picked()[q.question] ?? [])];
        const free = other()[q.question]?.trim();
        if (free) chosen.push(free);
        return [q.question, chosen.join(', ')];
      }),
    ),
  );
  const complete = createMemo(() => questions().length > 0 && questions().every((q) => answers()[q.question]));

  const rememberPointer = () => {
    pointerDownId = requestIdentity(props.sessionId, props.request);
  };

  const submitQuestion = (body: unknown, label: string) => {
    const snapSessionId = props.sessionId;
    const snapReq = props.request;
    const onOutcome = props.onOutcome;
    const curId = requestIdentity(snapSessionId, snapReq);
    if (pointerDownId && pointerDownId !== curId) {
      pointerDownId = undefined;
      return;
    }
    pointerDownId = undefined;
    void run(async () => {
      try {
        const res = await answerRequest(snapSessionId, snapReq.requestId, body, snapReq.revision);
        onOutcome?.(res?.confirmed === false ? 'checking' : 'confirmed', label);
      } catch (err) {
        if (err instanceof ApiError && err.status === 409 && onOutcome) {
          onOutcome('resolved-elsewhere', 'Resolved elsewhere');
          return;
        }
        throw err;
      }
    });
  };

  return (
    <div class={['card', 'needs-you', { 'triage-request-surface': isTriage() }]}>
      <div class="triage-focus-anchor" tabindex={-1} ref={(el) => props.titleRef?.(el)} />
      {/* Keyed by text: live updates bring new objects, and the "Other…" field must survive them. */}
      <For each={questions()} keyed={(q) => q.question}>
        {(question) => (
          <fieldset class="question">
            <legend class="card-title">{question().question}</legend>
            <div class="options">
              <For each={question().options} keyed={(o) => o.value ?? o.label}>
                {(option) => (
                  <button
                    type="button"
                    class={['option', { on: picked()[question().question]?.includes(option().value ?? option().label) ?? false }]}
                    aria-pressed={picked()[question().question]?.includes(option().value ?? option().label) ? 'true' : 'false'}
                    onClick={() => toggle(question().question, option().value ?? option().label, question().multiSelect)}
                  >
                    <span class="option-label">{option().label}</span>
                    <Show when={option().description}>
                      <span class="option-desc">{option().description}</span>
                    </Show>
                  </button>
                )}
              </For>
            </div>
            {/* Uncontrolled: a value binding could rewrite the field while it's being typed in. */}
            <input
              class="other"
              placeholder="Other…"
              onInput={(e) => {
                const v = e.currentTarget.value;
                setOther((o) => ({ ...o, [question().question]: v }));
                if (v && !question().multiSelect) setPicked((p) => ({ ...p, [question().question]: [] }));
              }}
            />
          </fieldset>
        )}
      </For>
      <Show when={error()}>
        <div class="card-error">{error()}</div>
      </Show>
      <div class="card-actions">
        <button
          type="button"
          class="btn primary"
          disabled={busy() || !armed() || !complete()}
          onPointerDown={rememberPointer}
          onClick={() => submitQuestion({ behavior: 'answer', answers: answers() }, 'Answered')}
        >
          Answer
        </button>
        <button
          type="button"
          class="btn"
          disabled={busy() || !armed()}
          onPointerDown={rememberPointer}
          onClick={() => submitQuestion({ behavior: 'deny', message: 'Skipped the question.' }, 'Declined question')}
        >
          {isTriage() ? 'Decline question' : 'Skip'}
        </button>
      </div>
    </div>
  );
}

/** A request whose turn ended before it was answered: it can only be declined. */
function EndedCard(props: PendingCardProps) {
  const { busy, error, run } = action();
  const isTriage = createMemo(() => props.mode === 'triage');
  const armed = createMemo(() => props.armed !== false);

  const decline = () => {
    const snapSessionId = props.sessionId;
    const snapReq = props.request;
    const onOutcome = props.onOutcome;
    void run(async () => {
      try {
        const res = await answerRequest(snapSessionId, snapReq.requestId, { behavior: 'deny' }, snapReq.revision);
        onOutcome?.(res?.confirmed === false ? 'checking' : 'confirmed', 'Declined ended request');
      } catch (err) {
        if (err instanceof ApiError && err.status === 409 && onOutcome) {
          onOutcome('resolved-elsewhere', 'Resolved elsewhere');
          return;
        }
        throw err;
      }
    });
  };

  return (
    <div class={['card', 'needs-you', { 'triage-request-surface': isTriage() }]}>
      <div class="card-title" tabindex={-1} ref={(el) => props.titleRef?.(el)}>
        <Switch fallback={<>A request to use <strong>{props.request.toolName}</strong></>}>
          <Match when={props.request.kind === 'question'}>A question</Match>
          <Match when={props.request.kind === 'plan'}>A plan</Match>
        </Switch>{' '}
        was still open when its turn ended.
      </div>
      <div class="muted small">It can no longer be approved. Declining clears it cleanly.</div>
      <Show when={error()}>
        <div class="card-error">{error()}</div>
      </Show>
      <div class="card-actions">
        <button type="button" class="btn" disabled={busy() || !armed()} onClick={decline}>
          Decline
        </button>
      </div>
    </div>
  );
}

/** Single-request dispatcher shared by inline thread views and the focused TriageQueue deck. */
export function PendingCard(props: PendingCardProps) {
  return (
    <Switch
      fallback={
        <PermissionCard
          sessionId={props.sessionId}
          request={props.request}
          mode={props.mode}
          cwd={props.cwd}
          armed={props.armed}
          titleRef={props.titleRef}
          onOutcome={props.onOutcome}
        />
      }
    >
      <Match when={props.request.ended}>
        <EndedCard
          sessionId={props.sessionId}
          request={props.request}
          mode={props.mode}
          armed={props.armed}
          titleRef={props.titleRef}
          onOutcome={props.onOutcome}
        />
      </Match>
      <Match when={props.request.kind === 'question'}>
        <QuestionCard
          sessionId={props.sessionId}
          request={props.request}
          mode={props.mode}
          armed={props.armed}
          titleRef={props.titleRef}
          onOutcome={props.onOutcome}
        />
      </Match>
      <Match when={props.request.kind === 'plan'}>
        <PlanCard
          sessionId={props.sessionId}
          request={props.request}
          mode={props.mode}
          armed={props.armed}
          titleRef={props.titleRef}
          onOutcome={props.onOutcome}
        />
      </Match>
    </Switch>
  );
}

export function PendingCards(props: { sessionId: string; live: LiveState; cwd?: string }) {
  return (
    <Show when={props.live.pending.length > 0}>
      <div class="pending">
        <For each={props.live.pending} keyed={(p) => `${p.requestId}:${p.revision ?? ''}`}>
          {(p) => <PendingCard sessionId={props.sessionId} request={p()} mode="thread" cwd={props.cwd} />}
        </For>
      </div>
    </Show>
  );
}

const HOST_COMMANDS: CommandOption[] = [
  { name: 'ss goal', description: 'Start a bounded autonomous Goal Contract' },
  { name: 'ss council', description: 'Launch parallel blind read-only council across other models' },
];

export function Composer(props: { session: SessionSummary; live?: LiveState }) {
  let field: HTMLTextAreaElement | undefined;
  // The field is uncontrolled (see QuestionCard); this tracks its current text for Send + inline @mention hints.
  const [composerText, setComposerText] = createSignal('');
  const hasText = createMemo(() => Boolean(composerText().trim()));
  const [bypassMention, setBypassMention] = createSignal(false);
  const { busy, error, run } = action();
  const working = createMemo(() => props.live?.phase === 'working');
  // One composer per session (the conversation is recreated when the session changes).
  const sessionId = untrack(() => props.session.id);
  // Not-read messages already sent again from here, so one can't be sent twice.
  const [resent, setResent] = createSignal<ReadonlySet<string>>(new Set());
  const outbox = outboxFor(sessionId);
  const waiting = fromStore(outbox.store);
  // Slash commands and skills: asked for again until the session has reported them.
  const [commands, setCommands] = createSignal<CommandOption[]>([]);
  const loadCommands = (): Promise<void> =>
    commands().length
      ? Promise.resolve()
      : fetch(sessionPath(sessionId, 'commands'))
          .then((r) => (r.ok ? r.json() : []))
          .then((list: CommandOption[]) => void setCommands(list), () => {});
  const allCommands = createMemo<CommandOption[]>(() =>
    props.session.reviewOf ? commands() : [...HOST_COMMANDS, ...commands()],
  );
  const input = messageInput({
    commands: allCommands,
    files: (q) => fetch(`${sessionPath(sessionId, 'files')}?q=${encodeURIComponent(q)}`).then((r) => (r.ok ? r.json() : [])),
    mentions: () => !props.session.reviewOf,
  });
  const parsedMention = createMemo(() =>
    !props.session.reviewOf ? parseLeadingMentions(composerText()) : null,
  );
  const parsedMentionHandlesKey = createMemo(
    () => parsedMention()?.targets.map((t) => t.handle).join(' ') ?? '',
  );
  createEffect(
    () => parsedMentionHandlesKey(),
    () => {
      setBypassMention(false);
    },
    { defer: true },
  );
  const mentionHasAttachments = createMemo(() => Boolean(parsedMention() && input.files().length > 0 && !bypassMention()));
  const activeMention = createMemo(() => (bypassMention() || input.files().length > 0 ? null : parsedMention()));
  const mentionHandlesSummary = createMemo(() => {
    const m = parsedMention();
    if (!m) return '';
    return m.targets.map((t) => t.handle).join(' & ');
  });
  const [failedMentionDraft, setFailedMentionDraft] = createSignal<{ text: string; clientId: string }>();
  const restorableFailedDraft = createMemo(() => {
    const d = failedMentionDraft();
    return d && composerText().trim() !== d.text.trim() ? d : undefined;
  });
  const mentionClientIdFor = requestIds();
  const ready = () => hasText() || input.files().length > 0;
  let draftSaveTimer: ReturnType<typeof setTimeout> | undefined;
  const flushDraftSave = () => {
    if (draftSaveTimer !== undefined) {
      clearTimeout(draftSaveTimer);
      draftSaveTimer = undefined;
    }
    saveComposerDraft(sessionId, {
      text: field?.value ?? '',
      attachments: input.attachments(),
    });
  };
  const scheduleDraftSave = () => {
    if (draftSaveTimer !== undefined) clearTimeout(draftSaveTimer);
    draftSaveTimer = setTimeout(() => {
      draftSaveTimer = undefined;
      saveComposerDraft(sessionId, {
        text: field?.value ?? '',
        attachments: input.attachments(),
      });
    }, 350);
  };
  const clearFieldAndDraft = () => {
    if (draftSaveTimer !== undefined) {
      clearTimeout(draftSaveTimer);
      draftSaveTimer = undefined;
    }
    clearSavedComposerDraft(sessionId);
    if (field && field.value) {
      field.value = '';
    }
    setComposerText('');
    setBypassMention(false);
  };
  const acceptCarriedDraft = (carried: CarryDraft): boolean => {
    if (!field || field.value.trim() || input.files().length > 0) return false;
    if (carried.text.trim()) {
      field.value = carried.text;
      setComposerText(carried.text);
    }
    if (carried.attachments.length > 0) {
      input.restore(carried.attachments);
    }
    flushDraftSave();
    return true;
  };
  const acceptReviewDraft = (text: string): boolean => {
    const trimmed = text.trim();
    if (!field || !trimmed) return false;
    const current = field.value.trimEnd();
    field.value = current ? `${current}\n\n${trimmed}` : trimmed;
    setComposerText(field.value);
    flushDraftSave();
    field.focus();
    const len = field.value.length;
    try {
      field.setSelectionRange(len, len);
    } catch {
      // Some mobile inputs disallow selection range changes before layout.
    }
    return true;
  };
  onSettled(() => {
    const saved = peekSavedComposerDraft(sessionId);
    // Restore non-destructively so a subsequent hard reload without editing still retains the draft.
    if (saved) acceptCarriedDraft(saved);
    const carried = peekCarryDraft(sessionId);
    if (carried && acceptCarriedDraft(carried)) clearCarryDraft(sessionId);
    const review = peekReviewDraft(sessionId);
    if (review && acceptReviewDraft(review)) clearReviewDraft(sessionId);
    const unsubDraft = subscribeCarryDraft(sessionId, acceptCarriedDraft);
    const unsubReview = subscribeReviewDraft(sessionId, acceptReviewDraft);
    const onPageHide = () => flushDraftSave();
    window.addEventListener('pagehide', onPageHide);
    window.addEventListener('beforeunload', onPageHide);
    field?.focus();
    void loadCommands();
    return () => {
      window.removeEventListener('pagehide', onPageHide);
      window.removeEventListener('beforeunload', onPageHide);
      flushDraftSave();
      unsubDraft();
      unsubReview();
    };
  });
  const peekDraftForCarry = (): CarryDraft => ({
    text: field?.value ?? '',
    attachments: input.attachments(),
  });
  const clearDraftAfterCarry = (): void => {
    clearFieldAndDraft();
    if (input.files().length > 0) {
      input.clear();
    }
  };
  // Host-owned Goal sheet & 1-click Council state (human-origin typed actions, never collides with native CLI /goal).
  let goalInput: HTMLTextAreaElement | undefined;
  const [goalOpen, setGoalOpen] = createSignal(false);
  const [goalObjective, setGoalObjective] = createSignal('');
  const [goalVerification, setGoalVerification] = createSignal('');
  const [goalCheckCommand, setGoalCheckCommand] = createSignal('');
  const [goalMaxTurns, setGoalMaxTurns] = createSignal(10);
  const [goalVerifyChoice, setGoalVerifyChoice] = createSignal<'' | GoalVerifyChoice>('');
  const [availableBackends, setAvailableBackends] = createSignal<BackendOption[]>([]);
  const [hostActionBusy, setHostActionBusy] = createSignal(false);
  const [hostActionError, setHostActionError] = createSignal<string>();

  const closeGoalSheet = () => {
    setGoalOpen(false);
    setGoalObjective('');
    setGoalVerification('');
    setGoalCheckCommand('');
    setGoalVerifyChoice('');
    setHostActionError(undefined);
  };

  createEffect(
    () => props.session.id,
    () => {
      closeGoalSheet();
    },
    { defer: true },
  );

  const openGoalSheet = (prefill?: string) => {
    setHostActionError(undefined);
    const seed = (prefill ?? field?.value ?? '').trim();
    if (seed) setGoalObjective(seed);
    setGoalOpen(true);
    queueMicrotask(() => goalInput?.focus());
    void startOptions(false).then((o) => {
      setAvailableBackends(o.backends ?? []);
    }, () => {});
  };

  const submitGoal = async () => {
    const objective = goalObjective().trim();
    if (!objective || hostActionBusy()) return;
    setHostActionBusy(true);
    setHostActionError(undefined);
    try {
      const verifyBackend = goalVerifyChoice() || undefined;
      await startSessionGoal(props.session.id, {
        objective,
        verification: goalVerification().trim() || undefined,
        checkCommand: goalCheckCommand().trim() || undefined,
        maxTurns: goalMaxTurns(),
        verifyBackend,
      });
      closeGoalSheet();
      if (field && field.value.trim()) {
        clearFieldAndDraft();
      }
    } catch (err) {
      setHostActionError((err as Error).message || 'Could not start Goal');
    } finally {
      setHostActionBusy(false);
    }
  };

  const runCouncilNow = async () => {
    if (hostActionBusy()) return;
    setHostActionBusy(true);
    setHostActionError(undefined);
    try {
      await launchSessionCouncil(props.session.id);
    } catch (err) {
      setHostActionError((err as Error).message || 'Could not start Council');
    } finally {
      setHostActionBusy(false);
    }
  };

  const send = () => {
    const t = field?.value.trim() ?? '';
    if (!field || (!t && !input.files().length)) return;
    // Explicit namespaced Superspace host commands (`/ss goal`, `/ss council`): never intercept raw `/goal` for native CLIs.
    if (!props.session.reviewOf && !input.files().length) {
      const goalMatch = /^\/ss\s+goal(?:\s+([\s\S]+))?$/i.exec(t);
      if (goalMatch) {
        clearFieldAndDraft();
        openGoalSheet(goalMatch[1] ?? '');
        return;
      }
      if (/^\/ss\s+council$/i.test(t)) {
        clearFieldAndDraft();
        void runCouncilNow();
        return;
      }
    }
    // Do NOT silently reroute a leading @Model mention with attachments to the parent session.
    if (mentionHasAttachments()) {
      setHostActionError('Inline @mentions don’t support attachments yet — remove attachments or click "Send normally ×".');
      return;
    }
    // Inline cross-model @mention submission (strict read-only sidekick, unless user toggled "Send normally ×").
    const mentionParsed = activeMention();
    if (mentionParsed && !input.files().length) {
      if (hostActionBusy()) return;
      const rawPrompt = field.value;
      const parentBackend = props.session.backend ?? 'claude';
      // Only inherit parent profile when ALL resolved targets use the same backend as the parent.
      const inheritProfile =
        props.session.profile && mentionParsed.targets.every((target) => target.backend === parentBackend)
          ? props.session.profile
          : undefined;
      const pendingFailed = failedMentionDraft();
      const clientId =
        pendingFailed && pendingFailed.text === rawPrompt
          ? pendingFailed.clientId
          : mentionClientIdFor({ text: rawPrompt.trim(), profile: inheritProfile ?? '' });
      clearFieldAndDraft();
      setFailedMentionDraft(undefined);
      setHostActionBusy(true);
      setHostActionError(undefined);
      void mentionsFor(sessionId)
        .submit(rawPrompt, {
          clientId,
          ...(inheritProfile ? { profile: inheritProfile } : {}),
        })
        .catch((err) => {
          setHostActionError((err as Error).message || 'Could not send inline mention');
          if (field && !field.value.trim()) {
            field.value = rawPrompt;
            setComposerText(rawPrompt);
            setFailedMentionDraft({ text: rawPrompt, clientId });
          } else {
            // Preserve failed draft non-destructively when the user already began typing a new message.
            setFailedMentionDraft({ text: rawPrompt, clientId });
          }
        })
        .finally(() => {
          setHostActionBusy(false);
        });
      return;
    }
    const attachments = input.attachments();
    clearFieldAndDraft();
    outbox.send(t, attachments);
    input.clear();
  };
  const hostQuota = fromStore(quotaStore);
  const now = fromStore(quotaClock);
  const effectiveQuota = createMemo(() => {
    const backend = props.session.backend ?? 'claude';
    const snap = hostQuota().snapshot;
    const hostMatch = quotaFor(snap, backend, props.session.profile, now());
    const wm = quotaWatermark(snap, backend, props.session.profile);
    return selectEffectiveQuota(props.live?.quota, hostMatch, now(), wm);
  });
  const carryReason = createMemo<CarryReason | undefined>(() => {
    if (props.live?.phase === 'working' || props.live?.phase === 'starting' || (props.live?.pending.length ?? 0) > 0) {
      return undefined;
    }
    if (props.live?.limit) return 'limit';
    const q = effectiveQuota();
    if (!q) return undefined;
    if (q.status === 'limited') return 'host-limited';
    if (q.status === 'warning' && !q.stale) return 'warning';
    return undefined;
  });
  const bannerResetsAtMs = createMemo(() => {
    const liveResetSec = props.live?.limit?.resetsAt;
    if (liveResetSec !== undefined) return liveResetSec * 1000;
    return effectiveQuota()?.resetsAt;
  });
  const bannerProviderLabel = createMemo(() =>
    quotaProviderName(props.session.backend ?? 'claude', props.session.profile),
  );
  const queuedMessages = createMemo(() => {
    const liveQueued = props.live?.queued ?? [];
    if (!liveQueued.length) return [];
    const outboxCids = new Set(waiting().map((w) => w.clientId));
    return liveQueued.filter((m) => !m.cid || !outboxCids.has(m.cid));
  });
  return (
    <div class="composer">
      <Show when={waiting().length > 0}>
        <div class="outbox">
          <For each={waiting()} keyed={(i) => i.clientId}>
            {(item) => (
              <div class="outbox-item">
                <span class="outbox-text">
                  {item().text}
                  <Show when={item().attachments?.length}>
                    <span class="muted"> · {item().attachments!.length === 1 ? '1 file' : `${item().attachments!.length} files`}</span>
                  </Show>
                </span>
                <Show when={item().error} fallback={<span class="outbox-state muted">Sending…</span>}>
                  <span class="outbox-state">
                    <span class="card-error">{item().error}</span>
                    <button class="link" onClick={() => outbox.retry(item().clientId)}>
                      Retry
                    </button>
                    <button class="link" onClick={() => outbox.discard(item().clientId)}>
                      Discard
                    </button>
                  </span>
                </Show>
              </div>
            )}
          </For>
        </div>
      </Show>
      <Show when={queuedMessages().length > 0}>
        <div class="outbox" aria-live="polite">
          <For each={queuedMessages()}>
            {(m) => (
              <div class="outbox-item outbox-queued">
                <span class="outbox-text">{m.text || '(attachments only)'}</span>
                <span class="outbox-state queued-pill">Queued</span>
              </div>
            )}
          </For>
        </div>
      </Show>
      <Show when={error()}>
        <div class="card-error">{error()}</div>
      </Show>
      <Show when={props.live?.error}>
        <div class="card-error">
          {props.live?.error}
          <Show when={props.live?.limit?.resetsAt}>
            {(at) => <> · resets {new Date(at() * 1000).toLocaleString(undefined, { weekday: 'short', day: 'numeric', month: 'short', hour: 'numeric', minute: '2-digit' })}</>}
          </Show>
        </div>
      </Show>
      {/* Superspace refused something this agent asked of the other sessions, or holds their mail: it needs Oskar. */}
      <Show when={props.live?.agentNote}>
        <div class="card-error">{props.live?.agentNote}</div>
      </Show>
      <Show when={carryReason()}>
        {(reason) => (
          <ProactiveQuotaBanner
            quota={effectiveQuota()}
            reason={reason()}
            resetsAtMs={bannerResetsAtMs()}
            label={bannerProviderLabel()}
          >
            <Show when={!props.session.reviewOf}>
              <ContinueElsewhere
                session={props.session}
                live={props.live}
                sourceQuota={effectiveQuota()}
                reason={reason()}
                peekDraft={peekDraftForCarry}
                clearDraft={clearDraftAfterCarry}
              />
            </Show>
          </ProactiveQuotaBanner>
        )}
      </Show>
      {/* Messages claude stopped before reading: nothing is dropped silently. */}
      <Show when={props.live?.lost?.length}>
        <div class="outbox">
          <div class="muted small">
            Claude stopped before reading {props.live!.lost!.length === 1 ? 'this message' : 'these messages'}.{' '}
            <button class="link" onClick={() => void post(sessionPath(props.session.id, 'lost/dismiss')).catch(() => {})}>
              Dismiss
            </button>
          </div>
          <For each={props.live!.lost!}>
            {(m) => {
              const resendKey = m.cid ?? `${m.at ?? 0}:${m.text}`;
              return (
                <div class="outbox-item">
                  <span class="outbox-text">{m.text || '(attachments only)'}</span>
                  <span class="outbox-state">
                    <span class="muted">Not read</span>
                    <Show when={m.text && !resent().has(resendKey)}>
                      <button
                        class="link"
                        onClick={() => {
                          setResent((r) => new Set(r).add(resendKey));
                          outbox.send(m.text);
                        }}
                      >
                        Send again
                      </button>
                    </Show>
                  </span>
                </div>
              );
            }}
          </For>
        </div>
      </Show>
      <Show when={props.live?.outdated}>
        <div class="banner quiet">
          This session still runs on an older version of Superspace, so it can’t be driven from here. End it; your next message continues it.{' '}
          <button class="link" disabled={busy()} onClick={() => run(() => post(sessionPath(props.session.id, 'stop')))}>
            End session
          </button>
        </div>
      </Show>
      <Show when={goalOpen() && !props.session.reviewOf}>
        <GoalCreateForm
          builderBackend={props.session.backend ?? 'claude'}
          objective={goalObjective()}
          verification={goalVerification()}
          checkCommand={goalCheckCommand()}
          maxTurns={goalMaxTurns()}
          verifyChoice={goalVerifyChoice()}
          availableBackends={availableBackends()}
          quotaSnapshot={hostQuota().snapshot}
          now={now()}
          busy={hostActionBusy()}
          objectiveRef={(el) => (goalInput = el)}
          onObjective={setGoalObjective}
          onVerification={setGoalVerification}
          onCheckCommand={setGoalCheckCommand}
          onMaxTurns={setGoalMaxTurns}
          onVerifyChoice={setGoalVerifyChoice}
          onSubmit={() => void submitGoal()}
          onCancel={() => closeGoalSheet()}
        />
      </Show>
      <Show when={hostActionError()}>
        <div class="composer-host-err">{hostActionError()}</div>
      </Show>
      <Show when={restorableFailedDraft()}>
        {(draft) => (
          <div class="composer-mention-failed" role="status">
            <span>Previous inline mention failed to send.</span>
            <span class="composer-mention-failed-actions">
              <button
                type="button"
                class="composer-mention-hint-toggle"
                onClick={() => {
                  if (!field) return;
                  field.value = draft().text;
                  setComposerText(draft().text);
                  field.focus();
                }}
              >
                Restore draft
              </button>
              <button
                type="button"
                class="composer-mention-hint-toggle"
                onClick={() => setFailedMentionDraft(undefined)}
              >
                Dismiss
              </button>
            </span>
          </div>
        )}
      </Show>
      <Show when={parsedMention()}>
        <div class="composer-mention-hint" role="status">
          <Show
            when={!bypassMention()}
            fallback={
              <>
                <span class="composer-mention-hint-main">
                  <span>Sending literally to {backendLabel(props.session.backend)}</span>
                </span>
                <button
                  type="button"
                  class="composer-mention-hint-toggle"
                  onClick={() => setBypassMention(false)}
                >
                  Ask inline
                </button>
              </>
            }
          >
            <span class="composer-mention-hint-main">
              <span class="composer-mention-hint-dot" aria-hidden="true" />
              <Show
                when={!mentionHasAttachments()}
                fallback={<span>Inline @mentions don’t support attachments — remove them or send normally</span>}
              >
                <span>
                  Asking <span class="composer-mention-hint-handles">{mentionHandlesSummary()}</span> · Read-only inline
                </span>
              </Show>
            </span>
            <button
              type="button"
              class="composer-mention-hint-toggle"
              onClick={() => setBypassMention(true)}
            >
              Send normally ×
            </button>
          </Show>
        </div>
      </Show>
      <div class="composer-box" onDragOver={(e) => e.preventDefault()} onDrop={input.drop}>
        <Suggestions input={input} field={() => field} />
        <AttachedFiles input={input} />
        <div class="composer-row">
          <AttachButton input={input} />
          <textarea
            ref={(el) => (field = el)}
            id={`composer-input-${sessionId}`}
            name="message"
            rows={1}
            title={props.session.reviewOf ? '/ for commands, @ for files' : '/ for commands, @ for models or files'}
            placeholder={
              props.session.reviewOf
                ? 'Ask a read-only follow-up question'
                : props.live?.phase === 'exited'
                  ? `Message ${backendLabel(props.session.backend)} to resume`
                  : working()
                    ? 'Queue a message'
                    : `Message ${backendLabel(props.session.backend)}`
            }
            onInput={(e) => {
              const el = e.currentTarget;
              setComposerText(el.value);
              scheduleDraftSave();
              input.update(el);
              // A session reports its commands only once it has started: ask again when needed.
              if (el.value.startsWith('/') && !commands().length) void loadCommands().then(() => input.update(el));
            }}
            onChange={(e) => {
              setComposerText(e.currentTarget.value);
              scheduleDraftSave();
            }}
            onKeyUp={(e) => setComposerText(e.currentTarget.value)}
            onPaste={input.paste}
            // Late, so a tap on a suggestion (which may blur the field first on a phone) still lands.
            onBlur={() => setTimeout(input.close, 200)}
            onKeyDown={(e) => {
              if (input.key(e, e.currentTarget)) return;
              // On a phone, Return makes a new line; the Send button sends.
              if (e.key === 'Enter' && !e.shiftKey && !e.isComposing && !matchMedia('(pointer: coarse)').matches) {
                e.preventDefault();
                send();
              }
            }}
          />
          <Show when={working()}>
            <button type="button" class="btn stop" disabled={busy()} onClick={() => run(() => post(sessionPath(props.session.id, 'interrupt')))}>
              Stop
            </button>
          </Show>
          <VoiceButton
            hint={props.session.project.name}
            onError={(msg) => setHostActionError(msg)}
            onTranscript={(text) => {
              if (!field) return;
              const val = field.value;
              const start = field.selectionStart ?? val.length;
              const end = field.selectionEnd ?? val.length;
              const before = val.slice(0, start);
              const after = val.slice(end);
              const needLead = before.length > 0 && !/\s$/.test(before);
              const needTrail = after.length > 0 && !/^\s/.test(after);
              const inserted = `${needLead ? ' ' : ''}${text}${needTrail ? ' ' : ''}`;
              field.value = before + inserted + after;
              const caret = before.length + inserted.length;
              field.setSelectionRange(caret, caret);
              field.focus();
              setComposerText(field.value);
              scheduleDraftSave();
            }}
          />
          <button
            type="button"
            class="send"
            aria-label="Send"
            title={ready() ? 'Send' : 'Type a message to send'}
            disabled={!ready()}
            onClick={send}
          >
            ↑
          </button>
        </div>
      </div>
      <Show
        when={!props.session.reviewOf}
        fallback={
          <div class="composer-settings">
            <span class="muted small">Read-only second opinion · follow-ups stay read-only</span>
          </div>
        }
      >
        <div class="composer-footer-row">
          <SessionControls sessionId={props.session.id} backend={props.session.backend} live={props.live} />
          <div class="composer-host-chips">
            <button
              type="button"
              class={['composer-host-chip', { active: goalOpen() }]}
              disabled={hostActionBusy()}
              title="Start a bounded autonomous Goal Contract (/ss goal)"
              onClick={() => (goalOpen() ? closeGoalSheet() : openGoalSheet())}
            >
              Goal
            </button>
            <button
              type="button"
              class="composer-host-chip"
              disabled={hostActionBusy() || working() || (props.live?.pending.length ?? 0) > 0}
              title="Launch parallel blind read-only council across the other model families (/ss council)"
              onClick={() => void runCouncilNow()}
            >
              Council
            </button>
          </div>
        </div>
      </Show>
    </div>
  );
}

/** Mode, model and effort of a running session; a stopped one uses them when it starts again. */
function SessionControls(props: { sessionId: string; backend?: BackendId; live?: LiveState }) {
  const [models, setModels] = createSignal<ModelOption[]>([]);
  const [busy, setBusy] = createSignal(false);
  const [error, setError] = createSignal<string>();
  const [statusNote, setStatusNote] = createSignal<string>();
  let disposed = false;
  let statusTimer: ReturnType<typeof setTimeout> | undefined;
  const flashStatus = (msg: string) => {
    if (disposed) return;
    setStatusNote(msg);
    if (statusTimer !== undefined) clearTimeout(statusTimer);
    statusTimer = setTimeout(() => {
      statusTimer = undefined;
      if (!disposed) setStatusNote(undefined);
    }, 2400);
  };
  // Fresh: the list improves once any session for this backend has reported its own models.
  onSettled(() => {
    const b = props.backend ?? 'claude';
    void startOptions(true).then(
      (o) => {
        if (!disposed) setModels(o.backends?.find((x) => x.id === b)?.models ?? o.models);
      },
      () => {},
    );
    const onCycle = (ev: Event) => {
      const detail = (ev as CustomEvent<{ sessionId?: string }>).detail;
      if (!detail || detail.sessionId !== props.sessionId || busy()) return;
      void change(props.sessionId, { permissionMode: nextPrimaryPermissionMode(mode()) });
    };
    window.addEventListener('superspace:cycle-mode', onCycle);
    return () => {
      disposed = true;
      window.removeEventListener('superspace:cycle-mode', onCycle);
      if (statusTimer !== undefined) {
        clearTimeout(statusTimer);
        statusTimer = undefined;
      }
    };
  });
  const settings = () => props.live?.settings ?? {};
  /** True once the host has it; false (with the reason shown) when refused. */
  const change = async (sessionId: string, c: Record<string, unknown>): Promise<boolean> => {
    setBusy(true);
    setError(undefined);
    setStatusNote(undefined);
    try {
      await post(sessionPath(sessionId, 'settings'), c);
      if (disposed) return true;
      if (typeof c.permissionMode === 'string') {
        const label = MODE_LABEL[c.permissionMode as keyof typeof MODE_LABEL] ?? c.permissionMode;
        flashStatus(`Mode: ${label}`);
      }
      return true;
    } catch (err) {
      if (!disposed) setError((err as Error).message);
      return false;
    } finally {
      if (!disposed) setBusy(false);
    }
  };
  // A stopped session runs with what was chosen; a running one with what the runner reports.
  const mode = () => (props.live?.phase === 'exited' ? undefined : props.live?.permissionMode) ?? settings().permissionMode ?? 'default';
  return (
    <div class="composer-settings">
      <Settings
        mode={mode()}
        model={settings().model ?? 'default'}
        effort={settings().effort ?? ''}
        models={models()}
        modelTitle={props.live?.model ? `Model: ${props.live.model}` : 'Model'}
        disabled={busy()}
        error={error()}
        onMode={(permissionMode) => change(props.sessionId, { permissionMode })}
        onModel={(model) => change(props.sessionId, { model })}
        onEffort={(effort) => change(props.sessionId, { effort: effort || null })}
      />
      <Show when={error()}>
        <span class="composer-settings-err" role="status">
          {error()}
        </span>
      </Show>
      <Show when={!error() && statusNote()}>
        {(note) => (
          <span class="composer-settings-note" role="status">
            {note()}
          </span>
        )}
      </Show>
    </div>
  );
}

/**
 * Quota-aware explicit carry-over: ranks ready Claude profiles and other backends by headroom,
 * never suggests an already-limited target, and switches in-thread via `POST /api/threads/:id/switch`
 * so the unified timeline and delta-resume continuity stay intact.
 */
function ContinueElsewhere(props: {
  session: SessionSummary;
  live?: LiveState;
  sourceQuota?: ReturnType<typeof selectEffectiveQuota>;
  reason: CarryReason;
  peekDraft?: () => CarryDraft;
  clearDraft?: () => void;
}) {
  const { busy, error, run } = action();
  const idFor = requestIds();
  const hostQuota = fromStore(quotaStore);
  const now = fromStore(quotaClock);
  const [profiles, setProfiles] = createSignal<ProfileOption[]>([]);
  const [codexProfiles, setCodexProfiles] = createSignal<ProfileOption[]>([]);
  const [backends, setBackends] = createSignal<BackendOption[]>([]);
  const [threadState, setThreadState] = createSignal<ThreadSwitchState | undefined>(undefined);
  let disposed = false;

  const blocked = () =>
    busy() ||
    props.live?.phase === 'working' ||
    props.live?.phase === 'starting' ||
    (props.live?.pending.length ?? 0) > 0;

  onSettled(() => {
    const sid = props.session.id;
    void startOptions(false).then(
      (o) => {
        if (disposed || props.session.id !== sid) return;
        setProfiles(o.profiles ?? []);
        setCodexProfiles(o.codexProfiles ?? []);
        setBackends(o.backends ?? []);
      },
      () => {},
    );
    void fetch(`/api/threads/${encodeURIComponent(sid)}/segments`, { cache: 'no-store' })
      .then((r) => (r.ok ? (r.json() as Promise<ThreadSwitchState>) : undefined))
      .then((st) => {
        if (st && !disposed && props.session.id === sid) setThreadState(st);
      })
      .catch(() => {});
    return () => {
      disposed = true;
    };
  });

  // If this session is an older inactive segment in a switched thread, link to the active segment instead.
  const movedToActive = createMemo(() => {
    const st = threadState();
    if (!st || st.activeSessionId === props.session.id) return undefined;
    return {
      sessionId: st.activeSessionId,
      label: quotaProviderName(st.activeBackend, st.activeProfile),
    };
  });

  const ranked = createMemo(() =>
    rankCarryTargets({
      backends: backends(),
      profiles: profiles(),
      codexProfiles: codexProfiles(),
      snapshot: hostQuota().snapshot,
      segments: threadState()?.segments,
      excludeBackend: props.session.backend ?? 'claude',
      excludeProfile: props.session.profile,
      now: now(),
    }),
  );

  const selection = createMemo(() =>
    selectContinueCandidates(ranked(), props.sourceQuota, props.reason),
  );

  const primary = createMemo(() => selection().eligible[0]);
  const secondary = createMemo(() => selection().eligible[1]);

  const carryTo = (target: RankedCarryTarget) => {
    const sid = props.session.id;
    const peekDraft = props.peekDraft;
    const clearDraft = props.clearDraft;
    const threadId = threadState()?.threadId ?? sid;
    const key = `switch:${threadId}:${target.backend}:${target.profileName}`;
    void run(async () => {
      const result = await post<ThreadSwitchResult>(
        `/api/threads/${encodeURIComponent(threadId)}/switch`,
        {
          targetBackend: target.backend,
          ...((target.backend === 'claude' || target.backend === 'codex') && target.profile ? { profile: target.profile } : {}),
          clientId: idFor(key),
        },
      );
      if (disposed || untrack(() => props.session.id) !== sid) return;
      const draft = peekDraft?.();
      if (draft && (draft.text.trim() || draft.attachments.length > 0)) {
        // Clear the source draft ONLY if the target accepted it (never discard if an open target already has a draft).
        if (deliverCarryDraft(result.activeSessionId, draft)) {
          clearDraft?.();
        }
      }
      select(result.activeSessionId);
    });
  };

  return (
    <Show
      when={!movedToActive()}
      fallback={
        <div class="continue-elsewhere">
          <span class="continue-elsewhere-meta">Continued in {movedToActive()!.label}</span>
          <button type="button" class="link" onClick={() => select(movedToActive()!.sessionId)}>
            Jump to active segment
          </button>
        </div>
      }
    >
      <Show when={primary() || selection().allLimited}>
        <div class="continue-elsewhere">
          <Show
            when={primary()}
            fallback={
              <span class="continue-elsewhere-meta">
                All accounts limited
                <Show when={selection().earliestReset?.resetText}>
                  {(reset) => <> · earliest: {selection().earliestReset!.label} ({reset()})</>}
                </Show>
              </span>
            }
          >
            {(top) => (
              <>
                <button
                  type="button"
                  class="btn small primary"
                  disabled={blocked()}
                  title={top().detailTitle}
                  onClick={() => carryTo(top())}
                >
                  Continue in {top().label}
                  <Show when={top().headroomText}>
                    {(h) => <> · {h()}</>}
                  </Show>
                </button>
                <Show when={secondary()}>
                  {(alt) => (
                    <button
                      type="button"
                      class="link"
                      disabled={blocked()}
                      title={alt().detailTitle}
                      onClick={() => carryTo(alt())}
                    >
                      or {alt().label}
                      <Show when={alt().headroomText}>
                        {(h) => <> ({h()})</>}
                      </Show>
                    </button>
                  )}
                </Show>
              </>
            )}
          </Show>
          <Show when={error()}>
            <span class="card-error">{error()}</span>
          </Show>
        </div>
      </Show>
    </Show>
  );
}
