import { createEffect, createMemo, For, Match, onSettled, Show, Switch } from 'solid-js';
import { highlightCode, markdownToHtml } from './markdown.ts';
import { MAX_VISUAL_BYTES, splitVisualBlocks } from './sandbox.ts';
import { SandboxFrame } from './SandboxFrame.tsx';

const STREAM_RENDER_INTERVAL_MS = 65;

/**
 * Rendered markdown is an island: sanitised HTML inserted into a host element, with
 * no Solid inside it. When `streaming` is true, updates coalesce to ~15fps and defer
 * Shiki highlighting until the message commits, preventing O(N^2) token-by-token jank.
 */
function MarkdownIsland(props: { text: string; streaming?: boolean }) {
  let host: HTMLDivElement | undefined;
  let version = 0;
  let lastRenderAt = 0;
  let pendingTimer: ReturnType<typeof setTimeout> | undefined;
  let latestText = '';
  let latestStreaming = false;

  const commit = (text: string, streaming: boolean) => {
    const mine = ++version;
    lastRenderAt = Date.now();
    if (!host) return;
    host.innerHTML = markdownToHtml(text);
    if (!streaming) {
      highlightCode(host, () => mine === version);
    }
  };

  createEffect(
    () => ({ text: props.text, streaming: Boolean(props.streaming) }),
    ({ text, streaming }) => {
      latestText = text;
      latestStreaming = streaming;
      if (!streaming) {
        if (pendingTimer !== undefined) {
          clearTimeout(pendingTimer);
          pendingTimer = undefined;
        }
        commit(text, false);
        return;
      }
      const elapsed = Date.now() - lastRenderAt;
      if (elapsed >= STREAM_RENDER_INTERVAL_MS) {
        if (pendingTimer !== undefined) {
          clearTimeout(pendingTimer);
          pendingTimer = undefined;
        }
        commit(text, true);
      } else if (pendingTimer === undefined) {
        pendingTimer = setTimeout(() => {
          pendingTimer = undefined;
          commit(latestText, latestStreaming);
        }, STREAM_RENDER_INTERVAL_MS - elapsed);
      }
    },
  );

  onSettled(() => {
    const el = host;
    const copyTimers = new Set<ReturnType<typeof setTimeout>>();
    const onClick = (ev: MouseEvent) => {
      const btn = (ev.target as HTMLElement | null)?.closest<HTMLButtonElement>('button.md-file-chip');
      if (!btn || !el?.contains(btn)) return;
      const copyTarget = btn.dataset.fileCopy;
      if (!copyTarget) return;
      // Let an enclosing driven Conversation + OrbitalStage open the in-app read-only File Viewer first.
      const openEv = new CustomEvent('superspace:open-file', {
        bubbles: true,
        cancelable: true,
        detail: { target: copyTarget },
      });
      btn.dispatchEvent(openEv);
      if (openEv.defaultPrevented) return;
      // Fallback for external/outside-workspace paths or read-only views: copy path cleanly.
      void navigator.clipboard?.writeText(copyTarget).catch(() => {});
      btn.dataset.copied = 'true';
      const t = setTimeout(() => {
        copyTimers.delete(t);
        if (btn.isConnected) delete btn.dataset.copied;
      }, 1200);
      copyTimers.add(t);
    };
    el?.addEventListener('click', onClick);
    return () => {
      version++;
      el?.removeEventListener('click', onClick);
      for (const t of copyTimers) clearTimeout(t);
      copyTimers.clear();
      if (pendingTimer !== undefined) {
        clearTimeout(pendingTimer);
        pendingTimer = undefined;
      }
    };
  });

  return <div class="markdown" ref={(el) => (host = el)} />;
}

/**
 * Renders markdown, optionally splitting out closed `superspace-ui` / `inline-vis` fenced visual
 * blocks as sibling opaque-origin `<SandboxFrame>` islands. Visual blocks are opt-in and NEVER
 * enabled inside approval/plan cards (`PlanCard`).
 */
export function Markdown(props: { text: string; allowVisuals?: boolean; streaming?: boolean }) {
  const segments = createMemo(() => (props.allowVisuals ? splitVisualBlocks(props.text) : [{ kind: 'md' as const, text: props.text }]));
  return (
    <Show
      when={props.allowVisuals && segments().some((s) => s.kind !== 'md')}
      fallback={<MarkdownIsland text={props.text} streaming={props.streaming} />}
    >
      <div class="markdown-segments">
        <For each={segments()}>
          {(seg) => (
            <Switch>
              <Match when={seg.kind === 'md' ? seg : undefined}>
                {(s) => <MarkdownIsland text={s().text} streaming={props.streaming} />}
              </Match>
              <Match when={seg.kind === 'ui' ? seg : undefined}>
                {(s) => (
                  <SandboxFrame
                    html={s().html}
                    title={s().title}
                    height={s().height}
                    interactive={s().interactive}
                  />
                )}
              </Match>
              <Match when={seg.kind === 'mermaid' ? seg : undefined}>
                {(s) => <SandboxFrame html="" mermaid={s().code} title={s().title} height={s().height} />}
              </Match>
              <Match when={seg.kind === 'ui-pending'}>
                <div class="sandbox-placeholder">Rendering visual…</div>
              </Match>
              <Match when={seg.kind === 'ui-oversized' ? seg : undefined}>
                {(s) => (
                  <div class="sandbox-placeholder">
                    Visual omitted ({Math.round(s().bytes / 1024)} KiB exceeds {Math.round(MAX_VISUAL_BYTES / 1024)} KiB limit).
                  </div>
                )}
              </Match>
            </Switch>
          )}
        </For>
      </div>
    </Show>
  );
}
