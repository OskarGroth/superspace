// Inline Cross-Model @Mention Reply Cards rendered inside a parent conversation.
// Solid 2 strict: never destructure props, never write signals inside reactive compute scopes,
// and always render reply markdown through the sanitized `<Markdown>` island.

import { createEffect, createMemo, createSignal, For, Show } from 'solid-js';
import type { BackendId, InlineMentionRecord, LiveState } from '../../shared/types.ts';
import { ApiError } from './api.ts';
import { backendLabel } from './format.ts';
import { Markdown } from './Markdown.tsx';
import { mentionsFor, type SessionMentionsState } from './state/mentions.ts';
import { select } from './state/route.ts';

function statusLabel(status: InlineMentionRecord['status']): string {
  if (status === 'running') return 'Thinking…';
  if (status === 'completed') return 'Done';
  if (status === 'failed') return 'Failed';
  return 'Dismissed';
}

function MentionCard(props: {
  sessionId: string;
  mention: InlineMentionRecord;
  parentBackend?: BackendId;
  parentPhase?: LiveState['phase'];
  onOpenSession?: (sessionId: string) => void;
}) {
  const [busy, setBusy] = createSignal(false);
  const [error, setError] = createSignal<string>();
  const [needsResumeConfirm, setNeedsResumeConfirm] = createSignal(false);

  const parentName = createMemo(() => backendLabel(props.parentBackend));
  const subtitle = createMemo(() => {
    const parts: string[] = [backendLabel(props.mention.backend)];
    if (props.mention.model) parts.push(props.mention.model);
    if (props.mention.reusedSession) parts.push('Same sidekick');
    return parts.join(' · ');
  });
  const canForward = createMemo(
    () =>
      props.mention.status === 'completed' &&
      Boolean(props.mention.replyText?.trim()) &&
      !props.mention.forwardedAt,
  );
  const parentExited = createMemo(() => props.parentPhase === 'exited');

  const doForward = async (allowResume: boolean) => {
    if (busy()) return;
    const store = mentionsFor(props.sessionId);
    setBusy(true);
    setError(undefined);
    try {
      await store.forward(props.mention.id, { allowResume });
      setNeedsResumeConfirm(false);
    } catch (err) {
      const msg = (err as Error)?.message || 'Could not forward reply';
      if (err instanceof ApiError && err.status === 409 && !allowResume && /ended|resume/i.test(msg)) {
        setNeedsResumeConfirm(true);
      }
      setError(msg);
    } finally {
      setBusy(false);
    }
  };

  const doDismiss = async () => {
    if (busy()) return;
    const store = mentionsFor(props.sessionId);
    setBusy(true);
    setError(undefined);
    try {
      await store.dismiss(props.mention.id);
    } catch (err) {
      setError((err as Error)?.message || 'Could not dismiss mention');
    } finally {
      setBusy(false);
    }
  };

  const openChild = () => {
    const childId = props.mention.childSessionId;
    if (props.onOpenSession) props.onOpenSession(childId);
    else select(childId);
  };

  return (
    <article class="inline-mention-card" aria-label={`Inline reply from ${props.mention.handle}`}>
      <header class="inline-mention-head">
        <div class="inline-mention-identity">
          <span class="inline-mention-handle">{props.mention.handle}</span>
          <span class="inline-mention-meta">{subtitle()}</span>
        </div>
        <span
          class={[
            'inline-mention-status',
            {
              'is-running': props.mention.status === 'running',
              'is-failed': props.mention.status === 'failed',
            },
          ]}
        >
          <Show when={props.mention.status === 'running'}>
            <span class="inline-mention-status-dot" aria-hidden="true" />
          </Show>
          <span>{statusLabel(props.mention.status)}</span>
        </span>
      </header>

      <div class="inline-mention-quote">
        <Show when={props.mention.replyToExcerpt}>
          {(excerpt) => (
            <div class="inline-mention-reply-to" title={excerpt()}>
              Replying to {excerpt()}
            </div>
          )}
        </Show>
        <div class="inline-mention-prompt">{props.mention.prompt}</div>
      </div>

      <Show
        when={props.mention.replyText?.trim()}
        fallback={
          <Show
            when={props.mention.status === 'failed'}
            fallback={<div class="inline-mention-thinking">Thinking in read-only mode…</div>}
          >
            <div class="inline-mention-error">{props.mention.error || 'Failed to reply'}</div>
          </Show>
        }
      >
        {(text) => (
          <div class="inline-mention-body">
            <Markdown text={text()} streaming={props.mention.status === 'running'} />
          </div>
        )}
      </Show>

      <Show when={props.mention.status === 'failed' && props.mention.replyText?.trim() && props.mention.error}>
        {(errMsg) => <div class="inline-mention-error">{errMsg()}</div>}
      </Show>

      <Show when={error()}>
        {(errMsg) => (
          <div class="inline-mention-error" role="alert">
            {errMsg()}
          </div>
        )}
      </Show>

      <footer class="inline-mention-actions">
        <Show when={props.mention.forwardedAt}>
          <span class="inline-mention-forwarded">Forwarded to {parentName()}</span>
        </Show>
        <Show when={canForward()}>
          <Show
            when={needsResumeConfirm() || parentExited()}
            fallback={
              <button
                type="button"
                class="inline-mention-btn primary"
                disabled={busy()}
                onClick={() => void doForward(false)}
              >
                Send to {parentName()}
              </button>
            }
          >
            <button
              type="button"
              class="inline-mention-btn primary"
              disabled={busy()}
              onClick={() => void doForward(true)}
            >
              Resume &amp; send to {parentName()}
            </button>
          </Show>
        </Show>
        <button type="button" class="inline-mention-btn quiet" onClick={openChild}>
          Open thread
        </button>
        <button
          type="button"
          class="inline-mention-btn quiet"
          disabled={busy()}
          onClick={() => void doDismiss()}
        >
          Dismiss
        </button>
      </footer>
    </article>
  );
}

export function InlineMentions(props: {
  sessionId: string;
  parentBackend?: BackendId;
  parentPhase?: LiveState['phase'];
  onOpenSession?: (sessionId: string) => void;
}) {
  const [state, setState] = createSignal<SessionMentionsState>({ mentions: [], loaded: false });

  createEffect(
    () => props.sessionId,
    (sid) => {
      const store = mentionsFor(sid);
      setState(store.store.get());
      const unsub = store.store.subscribe(() => setState(store.store.get()));
      const close = store.open();
      return () => {
        unsub();
        close();
      };
    },
  );

  const visible = createMemo(() => state().mentions.filter((m) => m.status !== 'dismissed'));

  return (
    <Show when={visible().length > 0}>
      <section class="inline-mentions" aria-label="Inline cross-model replies">
        <For each={visible()} keyed={(m) => m.id}>
          {(mention) => (
            <MentionCard
              sessionId={props.sessionId}
              mention={mention()}
              parentBackend={props.parentBackend}
              parentPhase={props.parentPhase}
              onOpenSession={props.onOpenSession}
            />
          )}
        </For>
      </section>
    </Show>
  );
}
