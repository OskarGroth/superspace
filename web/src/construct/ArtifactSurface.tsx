// Unified Artifact Surface Registry.
// Decouples *what* an artifact renders from *where* a layout projects it
// (Spaces Tiling Strip, Mission Control, Focus Mode, Mobile Deck, or Spatial Canvas).

import { createMemo, Match, Show, Switch } from 'solid-js';
import type { JSX } from '@solidjs/web';
import type { Artifact, ArtifactIntent, MissionSnapshot, MissionTaskStatus, SessionSummary, WidgetManifest, WidgetProjection } from '../../../shared/types.ts';
import { fromStore } from '../adapter.ts';
import { ago, backendLabel, plainTitle } from '../format.ts';
import { sessions as sessionsState } from '../state/sessions.ts';
import { Markdown } from '../Markdown.tsx';
import { SandboxFrame } from '../SandboxFrame.tsx';
import { Changes } from '../Changes.tsx';
import { Conversation } from '../Conversation.tsx';
import { TaskList } from '../Entries.tsx';
import { StatusDot } from '../StatusDot.tsx';
import { DecisionIcon, FilePreviewIcon, FileTextIcon, GitDiffIcon, GlobeIcon, LayersIcon, SparklesIcon } from './icons.tsx';
import { ArtifactReviewBar, ChildBlockers, DecisionPane, InlinePending, type ReviewSubmitFn } from './DecisionPane.tsx';
import { FilePreviewPane } from './FilePreviewPane.tsx';
import { MissionBoard } from './MissionBoard.tsx';
import { PreviewPane } from './PreviewPane.tsx';
import { SurfacePane } from './SurfacePane.tsx';
import { parseTerminalPayload, TerminalPane } from './TerminalPane.tsx';
import { WidgetPane } from './WidgetPane.tsx';
import { noteDrafts } from './noteDrafts.ts';

export { backendLabel, InlinePending };

export function artifactTitle(artifact: Artifact, session?: SessionSummary): string {
  return plainTitle((artifact.kind === 'thread' ? session?.title : undefined) || artifact.title || 'Untitled');
}

export function ArtifactGlyph(props: { artifact: Artifact; session?: SessionSummary; size?: number }) {
  return (
    <Show
      when={props.artifact.kind === 'thread' ? props.session : undefined}
      fallback={
        <Switch fallback={<FileTextIcon size={props.size ?? 14} class="acard-icon" />}>
          <Match when={props.artifact.kind === 'diff'}>
            <GitDiffIcon size={props.size ?? 14} class="acard-icon" />
          </Match>
          <Match when={props.artifact.kind === 'visual'}>
            <SparklesIcon size={props.size ?? 14} class="acard-icon" />
          </Match>
          <Match when={props.artifact.kind === 'surface'}>
            <LayersIcon size={props.size ?? 14} class="acard-icon" />
          </Match>
          <Match when={props.artifact.kind === 'decision'}>
            <DecisionIcon size={props.size ?? 14} class="acard-icon" />
          </Match>
          <Match when={props.artifact.kind === 'preview'}>
            <GlobeIcon size={props.size ?? 14} class="acard-icon" />
          </Match>
          <Match when={props.artifact.kind === 'file'}>
            <FilePreviewIcon size={props.size ?? 14} class="acard-icon" />
          </Match>
          <Match when={props.artifact.kind === 'swiftui'}>
            <SparklesIcon size={props.size ?? 14} class="acard-icon" />
          </Match>
        </Switch>
      }
    >
      {(s) => <StatusDot status={s().status} />}
    </Show>
  );
}

/** Editable / previewable Markdown document surface (1:1) backed by generation-tracked `noteDrafts`. */
export function DocumentPane(props: {
  artifact: Artifact;
  onUpdateContent: (content: string) => Promise<void>;
  onReview?: ReviewSubmitFn;
}) {
  const allDrafts = fromStore(noteDrafts.store);
  const entry = createMemo(() => allDrafts()[props.artifact.id]);
  const editing = createMemo(() => entry() !== undefined);
  const draft = createMemo(() => entry()?.draft ?? props.artifact.content ?? '');
  const saving = createMemo(() => entry()?.saving === true);
  const saveError = createMemo(() => entry()?.error);

  const startEdit = () => {
    noteDrafts.edit(props.artifact.id, entry()?.draft ?? props.artifact.content ?? '');
  };

  const commit = () => {
    if (saving()) return;
    const id = props.artifact.id;
    const currentDraft = draft();
    const persisted = props.artifact.content ?? '';
    const saveFn = props.onUpdateContent;
    void noteDrafts.save(id, currentDraft, persisted, saveFn);
  };

  const cancel = () => {
    noteDrafts.cancel(props.artifact.id);
  };

  return (
    <div class="surface-doc" data-allow-scroll="true">
      <div class="surface-doc-bar">
        <span class="muted">Markdown note</span>
        <div class="surface-doc-actions">
          <Show when={editing()}>
            <button class="surface-inline-btn" disabled={saving()} onClick={cancel}>
              Cancel
            </button>
          </Show>
          <button
            class="surface-inline-btn"
            disabled={saving()}
            onClick={() => {
              if (editing()) commit();
              else startEdit();
            }}
          >
            {editing() ? (saving() ? 'Saving…' : saveError() ? 'Retry' : 'Done') : 'Edit'}
          </button>
        </div>
      </div>
      <Show when={saveError()}>
        {(msg) => (
          <div class="surface-doc-error" role="alert">
            <span>{msg()}</span>
            <button class="surface-inline-btn" disabled={saving()} onClick={commit}>
              Retry
            </button>
          </div>
        )}
      </Show>
      <Show
        when={editing()}
        fallback={
          <div class="surface-doc-read">
            <Show
              when={props.artifact.content?.trim()}
              fallback={<p class="muted">Empty note — click Edit to write.</p>}
            >
              {(c) => <Markdown text={c()} allowVisuals />}
            </Show>
          </div>
        }
      >
        <textarea
          class="surface-doc-editor"
          value={draft()}
          disabled={saving()}
          placeholder="Write Markdown notes, decisions, or briefs…"
          onInput={(e) => noteDrafts.edit(props.artifact.id, e.currentTarget.value)}
          onKeyDown={(e) => {
            if (e.key === 'Enter' && (e.metaKey || e.ctrlKey)) {
              e.preventDefault();
              commit();
            }
          }}
          onBlur={() => {
            if (!saving() && !saveError()) commit();
          }}
        />
      </Show>
      <ArtifactReviewBar artifact={props.artifact} onReview={props.onReview} />
    </div>
  );
}

export interface SurfaceMissionContext {
  snapshot: MissionSnapshot;
  spaceId: string;
  onCreateTask: (input: { title: string; description?: string; ownerSession?: string }) => Promise<void>;
  onUpdateTask: (id: string, patch: { status?: MissionTaskStatus; outcomeNote?: string }) => Promise<void>;
  onDeleteTask: (id: string) => Promise<void>;
  onDismissAlert: (id: string) => Promise<void>;
}

export interface SurfaceWidgetContext {
  widgets: WidgetManifest[];
  projections: Record<string, WidgetProjection>;
  safeMode: boolean;
  onSetEnabled: (id: string, enabled: boolean) => Promise<void>;
  onRollback: (id: string) => Promise<void>;
  onDelete: (id: string) => Promise<void>;
}

function parseWidgetArtifactId(content?: string): string | undefined {
  if (!content) return undefined;
  try {
    const raw = JSON.parse(content) as { widgetId?: unknown } | null;
    return typeof raw?.widgetId === 'string' && raw.widgetId.trim() ? raw.widgetId.trim() : undefined;
  } catch {
    return undefined;
  }
}

export interface ArtifactSurfaceProps {
  artifact: Artifact;
  session?: SessionSummary;
  /** All known sessions (for surfacing blocked child sessions inside parent thread panes). */
  sessions?: SessionSummary[];
  /** Session IDs currently open on the stage (skipped in ChildBlockers so cards never duplicate). */
  openSessionIds?: ReadonlySet<string>;
  now: number;
  /** 'pane' renders crisp 1:1 interactive UI; 'tile' renders a lightweight overview preview. */
  mode: 'pane' | 'tile';
  embedded?: boolean;
  headerLeft?: JSX.Element;
  headerRight?: JSX.Element;
  headerEnd?: JSX.Element;
  missionCtx?: SurfaceMissionContext;
  widgetCtx?: SurfaceWidgetContext;
  onUpdateContent: (content: string) => Promise<void>;
  onSelectSession?: (sessionId: string) => void;
  onOpenCompanionSession?: (sessionId: string) => void;
  onPeekArtifact?: (artifactId: string) => void;
  onReview?: ReviewSubmitFn;
  onSendIntent?: (sourceTitle: string, intent: ArtifactIntent, expectedTargetSessionId?: string) => void;
  targetSessionId?: string;
  targetSessionTitle?: string;
}

/**
 * Canonical renderer for any Superspace artifact.
 * Add new artifact kinds (terminal, browser-preview, widget) in one place here
 * and every layout projection (Spaces Strip, Mission Control, Canvas, Mobile) supports them immediately.
 */
export function ArtifactSurface(props: ArtifactSurfaceProps) {
  const feed = fromStore(sessionsState);
  const allSessions = createMemo(() => props.sessions ?? feed().sessions ?? []);

  return (
    <Show
      when={props.mode === 'pane'}
      fallback={
        /* Lightweight tile preview for Mission Control & overview grids (0 heavy iframes) */
        <div class="surface-tile">
          <Show when={props.artifact.kind === 'thread' ? props.session : undefined}>
            {(s) => (
              <>
                <div class="surface-tile-meta">
                  <span>{s().project.name}</span>
                  <span>·</span>
                  <span>{ago(s().lastActivity, props.now)}</span>
                  <Show when={s().waitingFor}>
                    {(w) => <span class="acard-waiting-tag">Waiting for {w()}</span>}
                  </Show>
                </div>
                <Show
                  when={s().status === 'working' && s().glance ? s().glance : undefined}
                  fallback={
                    <Show when={s().outcome}>
                      {(o) => <p class="surface-tile-text">{o()}</p>}
                    </Show>
                  }
                >
                  {(g) => <p class="surface-tile-glance">{g()}</p>}
                </Show>
                <Show when={s().checklist?.length}>
                  <TaskList
                    todos={s().checklist!.map((c) => ({
                      content: c.text,
                      status: c.state === 'done' ? 'completed' : c.state === 'doing' ? 'in_progress' : 'pending',
                    }))}
                  />
                </Show>
              </>
            )}
          </Show>
          <Show when={props.artifact.kind === 'decision'}>
            <DecisionPane artifact={props.artifact} mode="tile" />
          </Show>
          <Show when={props.artifact.kind === 'document'}>
            <div class="surface-tile-doc">
              <Show when={props.artifact.reviewState || props.artifact.requestFeedback}>
                <span
                  class={[
                    'review-pill',
                    {
                      review: props.artifact.reviewState === 'review' || (!!props.artifact.requestFeedback && !props.artifact.reviewState),
                      approved: props.artifact.reviewState === 'approved',
                      changes: props.artifact.reviewState === 'changes_requested',
                    },
                  ]}
                >
                  {props.artifact.reviewState === 'approved'
                    ? 'Approved'
                    : props.artifact.reviewState === 'changes_requested'
                      ? 'Changes requested'
                      : 'Review'}
                </span>
              </Show>
              <Show when={props.artifact.content?.trim()} fallback={<span class="muted">Empty Markdown note</span>}>
                {(c) => <Markdown text={c().slice(0, 320)} />}
              </Show>
            </div>
          </Show>
          <Show when={props.artifact.kind === 'diff'}>
            <div class="surface-tile-placeholder muted">Live git worktree diff inspector</div>
          </Show>
          <Show when={props.artifact.kind === 'visual'}>
            <div class="surface-tile-placeholder muted">
              {props.artifact.interactive ? 'Interactive artifact' : 'Sandboxed visual'}
            </div>
          </Show>
          <Show when={props.artifact.kind === 'surface'}>
            <SurfacePane artifact={props.artifact} mode="tile" />
          </Show>
          <Show when={props.artifact.kind === 'preview'}>
            <PreviewPane artifact={props.artifact} mode="tile" />
          </Show>
          <Show when={props.artifact.kind === 'file'}>
            <FilePreviewPane artifact={props.artifact} mode="tile" />
          </Show>
          <Show when={props.artifact.kind === 'terminal'}>
            <div class="surface-tile-placeholder muted">Interactive PTY terminal</div>
          </Show>
          <Show when={props.artifact.kind === 'widget'}>
            <div class="surface-tile-placeholder muted">Sandboxed live widget</div>
          </Show>
          <Show when={props.artifact.kind === 'mission'}>
            <div class="surface-tile-placeholder muted">Host-owned mission board</div>
          </Show>
          <Show when={props.artifact.kind === 'swiftui'}>
            <div class="surface-tile-placeholder muted">SwiftUI preview (run on Mac app)</div>
          </Show>
        </div>
      }
    >
      {/* Crisp 1:1 interactive pane surface */}
      <div class="surface-pane" data-allow-scroll="true">
        <Switch>
          <Match when={props.artifact.kind === 'thread' && props.session}>
            <div class="surface-thread-wrap">
              <Show when={props.session?.id} keyed>
                {(_id) => (
                  <Show when={props.session}>
                    {(s) => (
                      <Conversation
                        session={s()}
                        embedded={props.embedded}
                        headerLeft={props.headerLeft}
                        headerRight={props.headerRight}
                        headerEnd={props.headerEnd}
                        onOpenCompanionSession={props.onOpenCompanionSession}
                        childBlockers={
                          <ChildBlockers
                            parentId={s().id}
                            sessions={allSessions()}
                            excludeSessionIds={props.openSessionIds}
                            onSelectSession={props.onSelectSession}
                          />
                        }
                      />
                    )}
                  </Show>
                )}
              </Show>
            </div>
          </Match>
          <Match when={props.artifact.kind === 'thread' && !props.session}>
            <div class="surface-empty muted">Loading conversation…</div>
          </Match>
          <Match when={props.artifact.kind === 'diff' && props.artifact.sessionId}>
            <div class="surface-diff-wrap">
              <Show when={props.artifact.sessionId} keyed>
                {(sid) => <Changes sessionId={sid} />}
              </Show>
            </div>
          </Match>
          <Match when={props.artifact.kind === 'document'}>
            <Show when={props.artifact.id} keyed>
              {(_docId) => (
                <DocumentPane
                  artifact={props.artifact}
                  onUpdateContent={(c) => props.onUpdateContent(c)}
                  onReview={props.onReview}
                />
              )}
            </Show>
          </Match>
          <Match when={props.artifact.kind === 'decision'}>
            <Show when={props.artifact.id} keyed>
              {(_decId) => (
                <DecisionPane
                  artifact={props.artifact}
                  mode="pane"
                  onReview={props.onReview}
                  onPeekArtifact={props.onPeekArtifact}
                />
              )}
            </Show>
          </Match>
          <Match when={props.artifact.kind === 'visual'}>
            <div class="surface-visual-wrap">
              <SandboxFrame
                html={props.artifact.content || '<p style="font-family:system-ui;padding:16px;opacity:.6">Empty visual</p>'}
                title={props.artifact.title}
                interactive={props.artifact.interactive}
                appearance={props.artifact.appearance}
                fillPane
                onIntent={
                  props.onSendIntent
                    ? (intent, expectedTargetSessionId) =>
                        props.onSendIntent?.(props.artifact.title, intent, expectedTargetSessionId)
                    : undefined
                }
                targetSessionId={props.targetSessionId}
                targetSessionTitle={props.targetSessionTitle}
              />
            </div>
          </Match>
          <Match when={props.artifact.kind === 'surface'}>
            <Show when={props.artifact.id} keyed>
              {(_surfId) => <SurfacePane artifact={props.artifact} mode="pane" />}
            </Show>
          </Match>
          <Match when={props.artifact.kind === 'swiftui'}>
            <div class="surface-document-wrap" style={{ padding: '16px', overflow: 'auto', height: '100%' }}>
              <div class="muted" style={{ 'font-size': '12px', 'margin-bottom': '10px' }}>
                SwiftUI artifact · open in the Superspace Mac app to compile & run interactively
              </div>
              <pre style={{ margin: 0, 'font-size': '12.5px', 'line-height': '1.5', 'white-space': 'pre-wrap', 'word-break': 'break-word' }}>
                <code>{props.artifact.content || '// Empty SwiftUI artifact'}</code>
              </pre>
            </div>
          </Match>
          <Match when={props.artifact.kind === 'preview'}>
            <Show when={props.artifact.id} keyed>
              {(_prevId) => (
                <PreviewPane
                  artifact={props.artifact}
                  mode="pane"
                  onUpdateContent={(c) => props.onUpdateContent(c)}
                />
              )}
            </Show>
          </Match>
          <Match when={props.artifact.kind === 'file'}>
            <Show when={props.artifact.id} keyed>
              {(_fileId) => <FilePreviewPane artifact={props.artifact} mode="pane" />}
            </Show>
          </Match>
          <Match when={props.artifact.kind === 'terminal'}>
            <Show when={props.artifact.id} keyed>
              {(_termId) => {
                const target = parseTerminalPayload(props.artifact.content);
                return (
                  <TerminalPane
                    terminalId={target?.terminalId}
                    sessionId={target?.sessionId ?? props.artifact.sessionId}
                    cwd={target?.cwd}
                  />
                );
              }}
            </Show>
          </Match>
          <Match when={props.artifact.kind === 'mission'}>
            <Show
              when={props.missionCtx}
              fallback={<div class="surface-empty muted">Mission board is loading…</div>}
            >
              {(ctx) => (
                <MissionBoard
                  snapshot={ctx().snapshot}
                  sessions={allSessions()}
                  spaceId={ctx().spaceId}
                  onCreateTask={ctx().onCreateTask}
                  onUpdateTask={ctx().onUpdateTask}
                  onDeleteTask={ctx().onDeleteTask}
                  onDismissAlert={ctx().onDismissAlert}
                  onOpenSession={props.onSelectSession}
                />
              )}
            </Show>
          </Match>
          <Match when={props.artifact.kind === 'widget'}>
            <Show
              when={(() => {
                const wid = parseWidgetArtifactId(props.artifact.content);
                const wctx = props.widgetCtx;
                if (!wid || !wctx) return undefined;
                const found = wctx.widgets.find((w) => w.id === wid);
                return found ? { widget: found, ctx: wctx } : undefined;
              })()}
              fallback={<div class="surface-empty muted">Widget not found or removed.</div>}
            >
              {(entry) => (
                <WidgetPane
                  widget={entry().widget}
                  projection={entry().ctx.projections[entry().widget.id] ?? {}}
                  safeMode={entry().ctx.safeMode}
                  onSetEnabled={entry().ctx.onSetEnabled}
                  onRollback={entry().ctx.onRollback}
                  onDelete={entry().ctx.onDelete}
                  onIntent={
                    props.onSendIntent
                      ? (intent, expectedTargetSessionId) =>
                          props.onSendIntent?.(props.artifact.title, intent, expectedTargetSessionId)
                      : undefined
                  }
                  targetSessionId={props.targetSessionId}
                  targetSessionTitle={props.targetSessionTitle}
                />
              )}
            </Show>
          </Match>
        </Switch>
      </div>
    </Show>
  );
}
