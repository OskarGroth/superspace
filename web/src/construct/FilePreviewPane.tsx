// Workspace File Preview surface for `file` artifacts (images, video, audio, PDF, HTML, SVG,
// Mermaid, and code/text files inside a bound session's workspace).
//
// Security:
// - `.html`, `.svg`, and `.mermaid` payloads are ALWAYS fetched as JSON via `?meta=1` and
//   rendered strictly inside an opaque-origin `<SandboxFrame>` (never served raw on origin).
// - Binary media (`image`, `video`, `audio`) loads via the session file endpoint (matching
//   `Entries.tsx`'s `/api/sessions/:id/images/:key` pattern so Range requests work natively),
//   and PDFs load via a fetched Blob URL revoked on cleanup.

import { createEffect, createMemo, createSignal, Match, onSettled, Show, Switch } from 'solid-js';
import type { Artifact, FilePreviewKind, FilePreviewMeta } from '../../../shared/types.ts';
import { sessionPath } from '../api.ts';
import { highlightFileCode } from '../markdown.ts';
import { SandboxFrame } from '../SandboxFrame.tsx';
import { key, unpaired } from '../state/key.ts';
import { parseFilePreviewPayload, type ParsedFileTarget } from './filePreviewPayload.ts';
import './filePreview.css';

export { parseFilePreviewPayload, type ParsedFileTarget };

function escapeHtml(s: string): string {
  return s.replaceAll('&', '&amp;').replaceAll('<', '&lt;').replaceAll('>', '&gt;');
}

function plainCodeHtml(text: string): string {
  const lines = text.replace(/\n$/, '').split('\n');
  const body = lines.map((l) => `<span class="line">${escapeHtml(l)}</span>`).join('\n');
  return `<pre class="shiki fprev-plain-pre"><code>${body}</code></pre>`;
}

/** Read-only Shiki code island with line numbers and optional `#Lstart-Lend` highlight + jump. */
function HighlightedCodeIsland(props: {
  text: string;
  path: string;
  startLine?: number;
  endLine?: number;
  jumpSeq?: number;
}) {
  let host: HTMLDivElement | undefined;
  let version = 0;

  const markAndScroll = (el: HTMLElement, start?: number, end?: number, shouldScroll = true) => {
    const lineEls = el.querySelectorAll<HTMLElement>('.line');
    let firstHit: HTMLElement | undefined;
    const lo = start ?? 0;
    const hi = end ?? start ?? 0;
    for (let i = 0; i < lineEls.length; i++) {
      const lineNo = i + 1;
      const hit = lo > 0 && lineNo >= lo && lineNo <= hi;
      lineEls[i]!.classList.toggle('is-highlighted', hit);
      if (hit && !firstHit) firstHit = lineEls[i];
    }
    if (shouldScroll && firstHit) {
      firstHit.scrollIntoView({ block: 'center', behavior: 'instant' });
    }
  };

  createEffect(
    () => [props.text, props.path] as const,
    ([text, path]) => {
      const mine = ++version;
      const el = host;
      if (!el) return;
      // Frame-0 plain lines so line numbers & line jumps work instantaneously before Shiki resolves.
      el.innerHTML = plainCodeHtml(text);
      markAndScroll(el, props.startLine, props.endLine, true);
      void highlightFileCode(text, path)
        .then((html) => {
          if (!html || mine !== version || !el.isConnected) return;
          el.innerHTML = html;
          markAndScroll(el, props.startLine, props.endLine, true);
        })
        .catch(() => {});
    },
  );

  createEffect(
    () => [props.startLine, props.endLine, props.jumpSeq ?? 0] as const,
    ([start, end]) => {
      if (!host) return;
      markAndScroll(host, start, end, true);
    },
  );

  onSettled(() => () => {
    version++;
  });

  return <div class="fprev-code-island" ref={(el) => (host = el)} />;
}

function formatBytes(bytes: number): string {
  if (!Number.isFinite(bytes) || bytes < 0) return '0 B';
  if (bytes < 1024) return `${bytes} B`;
  if (bytes < 1024 * 1024) return `${(bytes / 1024).toFixed(1)} KB`;
  return `${(bytes / (1024 * 1024)).toFixed(1)} MB`;
}

function fileBasename(relPath: string): string {
  const parts = relPath.split('/');
  return parts[parts.length - 1] || relPath;
}

function kindLabel(kind?: FilePreviewKind): string {
  switch (kind) {
    case 'image':
      return 'Image';
    case 'video':
      return 'Video';
    case 'audio':
      return 'Audio';
    case 'pdf':
      return 'PDF';
    case 'html':
      return 'HTML';
    case 'svg':
      return 'SVG';
    case 'mermaid':
      return 'Mermaid';
    case 'code':
      return 'Code';
    default:
      return 'File';
  }
}

function authHeaders(): HeadersInit | undefined {
  const k = key();
  return k ? { 'x-superspace-key': k } : undefined;
}

export function FilePreviewPane(props: { artifact: Artifact; mode: 'pane' | 'tile' }) {
  const target = createMemo(() => parseFilePreviewPayload(props.artifact.content));
  const sessionId = createMemo(() => props.artifact.sessionId);

  const fileUrl = createMemo(() => {
    const sid = sessionId();
    const t = target();
    if (!sid || !t) return undefined;
    return `${sessionPath(sid, 'file')}?path=${encodeURIComponent(t.path)}`;
  });

  const metaUrl = createMemo(() => {
    const u = fileUrl();
    return u ? `${u}&meta=1` : undefined;
  });

  const [meta, setMeta] = createSignal<FilePreviewMeta | undefined>(undefined);
  const [loading, setLoading] = createSignal(false);
  const [error, setError] = createSignal<string | undefined>(undefined);
  const [refreshRev, setRefreshRev] = createSignal(0);

  const [imgZoomed, setImgZoomed] = createSignal(false);
  const [imgDims, setImgDims] = createSignal<{ w: number; h: number } | undefined>(undefined);
  const [mediaError, setMediaError] = createSignal<string | undefined>(undefined);
  const [pdfDownloading, setPdfDownloading] = createSignal(false);
  const [pdfError, setPdfError] = createSignal<string | undefined>(undefined);
  const [copiedPath, setCopiedPath] = createSignal(false);
  let copyTimer: ReturnType<typeof setTimeout> | undefined;

  onSettled(() => () => {
    if (copyTimer !== undefined) clearTimeout(copyTimer);
  });

  const displayPath = createMemo(() => {
    const base = meta()?.path ?? target()?.path ?? props.artifact.title;
    const start = target()?.startLine;
    const end = target()?.endLine;
    if (!start) return base;
    return end && end > start ? `${base}:${start}-${end}` : `${base}:${start}`;
  });

  const copyPath = () => {
    const p = displayPath();
    if (!p) return;
    void navigator.clipboard?.writeText(p).catch(() => {});
    setCopiedPath(true);
    if (copyTimer !== undefined) clearTimeout(copyTimer);
    copyTimer = setTimeout(() => {
      copyTimer = undefined;
      setCopiedPath(false);
    }, 1200);
  };

  // Fetch JSON preview metadata whenever active in `pane` mode.
  createEffect(
    () => [props.mode, metaUrl(), refreshRev()] as const,
    ([mode, url]) => {
      if (mode !== 'pane') return;
      setImgZoomed(false);
      setImgDims(undefined);
      setMediaError(undefined);
      if (!url) {
        setMeta(undefined);
        setLoading(false);
        setError(!target() ? 'Invalid file preview payload.' : 'No session bound to this file preview.');
        return;
      }

      const ac = new AbortController();
      setLoading(true);
      setError(undefined);

      void (async () => {
        try {
          const res = await fetch(url, { headers: authHeaders(), signal: ac.signal });
          if (res.status === 401) unpaired.set(true);
          const data = (await res.json().catch(() => ({}))) as Partial<FilePreviewMeta> & { error?: string };
          if (ac.signal.aborted) return;
          if (!res.ok) {
            setMeta(undefined);
            setError(data.error ?? `Unable to load file preview (${res.status})`);
          } else {
            setMeta(data as FilePreviewMeta);
            setError(undefined);
          }
        } catch (err: unknown) {
          if (ac.signal.aborted) return;
          setMeta(undefined);
          setError(err instanceof Error ? err.message : 'Unable to load file preview');
        } finally {
          if (!ac.signal.aborted) setLoading(false);
        }
      })();

      return () => ac.abort();
    },
  );

  // Explicitly download verified PDF attachment on user click (never embedded in an unsandboxed iframe).
  const downloadPdf = async () => {
    const url = fileUrl();
    const m = meta();
    if (!url || !m || pdfDownloading()) return;
    setPdfDownloading(true);
    setPdfError(undefined);
    try {
      const res = await fetch(url, { headers: authHeaders() });
      if (res.status === 401) unpaired.set(true);
      if (!res.ok) {
        const data = (await res.json().catch(() => ({}))) as { error?: string };
        setPdfError(data.error ?? `Unable to download PDF (${res.status})`);
        return;
      }
      const bytes = await res.arrayBuffer();
      const blobUrl = URL.createObjectURL(new Blob([bytes], { type: 'application/pdf' }));
      const link = document.createElement('a');
      link.href = blobUrl;
      link.download = m.name || 'document.pdf';
      link.rel = 'noopener noreferrer';
      document.body.appendChild(link);
      link.click();
      link.remove();
      setTimeout(() => URL.revokeObjectURL(blobUrl), 1000);
    } catch (err: unknown) {
      setPdfError(err instanceof Error ? err.message : 'Unable to download PDF');
    } finally {
      setPdfDownloading(false);
    }
  };

  const mediaUrl = createMemo(() => {
    const u = fileUrl();
    const rev = refreshRev();
    return u ? (rev > 0 ? `${u}&v=${rev}` : u) : undefined;
  });

  return (
    <Show
      when={props.mode === 'pane'}
      fallback={
        <div class="fprev-tile">
          <div class="fprev-tile-head">
            <span class="fprev-kind-pill">{kindLabel(target()?.kind)}</span>
            <span class="fprev-tile-name">{target() ? fileBasename(target()!.path) : props.artifact.title}</span>
          </div>
          <Show when={target()?.path}>
            {(p) => <div class="fprev-tile-path">{p()}</div>}
          </Show>
        </div>
      }
    >
      <div class="fprev-pane" data-allow-scroll="true">
        <div class="fprev-bar">
          <div class="fprev-bar-left">
            <span class="fprev-kind-pill">{kindLabel(meta()?.kind ?? target()?.kind)}</span>
            <span class="fprev-path" title={displayPath()}>
              {displayPath()}
            </span>
          </div>
          <div class="fprev-bar-right">
            <Show when={imgDims()}>
              {(d) => <span class="fprev-stat">{d().w} × {d().h}</span>}
            </Show>
            <Show when={meta()}>
              {(m) => <span class="fprev-stat">{formatBytes(m().size)}</span>}
            </Show>
            <Show when={meta()?.kind === 'pdf' && fileUrl()}>
              <button
                type="button"
                class="fprev-btn"
                disabled={pdfDownloading()}
                onClick={() => void downloadPdf()}
              >
                {pdfDownloading() ? 'Downloading…' : 'Download PDF'}
              </button>
            </Show>
            <button type="button" class="fprev-btn" onClick={copyPath}>
              {copiedPath() ? 'Copied' : 'Copy path'}
            </button>
            <button type="button" class="fprev-btn" onClick={() => setRefreshRev((n) => n + 1)}>
              Refresh
            </button>
          </div>
        </div>

        <Show when={loading() && !meta()}>
          <div class="fprev-state muted">Loading preview…</div>
        </Show>

        <Show when={error()}>
          {(msg) => (
            <div class="fprev-state fprev-error" role="alert">
              <p>{msg()}</p>
              <button type="button" class="fprev-btn" onClick={() => setRefreshRev((n) => n + 1)}>
                Retry
              </button>
            </div>
          )}
        </Show>

        <Show when={meta()}>
          {(m) => (
            <div class="fprev-body">
              <Switch>
                <Match when={m().kind === 'image'}>
                  <div class={['fprev-image-stage', { zoomed: imgZoomed() }]}>
                    <Show
                      when={!mediaError() && mediaUrl()}
                      fallback={<div class="fprev-state fprev-error">{mediaError() ?? 'Image unavailable.'}</div>}
                    >
                      {(src) => (
                        <button
                          type="button"
                          class="fprev-image-btn"
                          title={imgZoomed() ? 'Click to fit' : 'Click to inspect 1:1'}
                          onClick={() => setImgZoomed((z) => !z)}
                        >
                          <img
                            class={['fprev-image', { zoomed: imgZoomed() }]}
                            src={src()}
                            alt={m().name}
                            onLoad={(e) => {
                              const el = e.currentTarget;
                              if (el.naturalWidth && el.naturalHeight) {
                                setImgDims({ w: el.naturalWidth, h: el.naturalHeight });
                              }
                            }}
                            onError={() => setMediaError('Failed to decode image.')}
                          />
                        </button>
                      )}
                    </Show>
                  </div>
                </Match>

                <Match when={m().kind === 'video'}>
                  <div class="fprev-media-stage">
                    <Show
                      when={!mediaError() && mediaUrl()}
                      fallback={<div class="fprev-state fprev-error">{mediaError() ?? 'Video unavailable.'}</div>}
                    >
                      {(src) => (
                        <video
                          class="fprev-video"
                          controls
                          playsinline
                          preload="metadata"
                          src={src()}
                          onError={() => setMediaError('Browser could not decode this video format.')}
                        />
                      )}
                    </Show>
                  </div>
                </Match>

                <Match when={m().kind === 'audio'}>
                  <div class="fprev-media-stage">
                    <div class="fprev-audio-card">
                      <div class="fprev-audio-title">{m().name}</div>
                      <div class="fprev-audio-meta">
                        {m().mime} · {formatBytes(m().size)}
                      </div>
                      <Show
                        when={!mediaError() && mediaUrl()}
                        fallback={<div class="fprev-state fprev-error">{mediaError() ?? 'Audio unavailable.'}</div>}
                      >
                        {(src) => (
                          <audio
                            class="fprev-audio"
                            controls
                            preload="metadata"
                            src={src()}
                            onError={() => setMediaError('Browser could not decode this audio format.')}
                          />
                        )}
                      </Show>
                    </div>
                  </div>
                </Match>

                <Match when={m().kind === 'pdf'}>
                  <div class="fprev-media-stage">
                    <div class="fprev-audio-card">
                      <div class="fprev-audio-title">{m().name}</div>
                      <div class="fprev-audio-meta">
                        Verified PDF · {formatBytes(m().size)} · {m().path}
                      </div>
                      <p class="muted small" style={{ margin: '6px 0 12px' }}>
                        PDF documents are downloaded outside Superspace’s origin rather than rendered in an unsandboxed frame.
                      </p>
                      <Show when={pdfError()}>
                        {(msg) => <div class="fprev-error">{msg()}</div>}
                      </Show>
                      <button
                        type="button"
                        class="fprev-btn"
                        disabled={pdfDownloading()}
                        onClick={() => void downloadPdf()}
                      >
                        {pdfDownloading() ? 'Downloading…' : 'Download PDF'}
                      </button>
                    </div>
                  </div>
                </Match>

                <Match when={target()?.viewSource && typeof m().text === 'string'}>
                  <div class="fprev-code-stage">
                    <Show when={m().truncated}>
                      <div class="fprev-truncation-banner">
                        Showing first 512 KB of {formatBytes(m().size)} file.
                      </div>
                    </Show>
                    <HighlightedCodeIsland
                      text={m().text ?? ''}
                      path={m().path}
                      startLine={target()?.startLine}
                      endLine={target()?.endLine}
                      jumpSeq={props.artifact.updatedAt}
                    />
                  </div>
                </Match>

                <Match when={m().kind === 'html'}>
                  <div class="fprev-sandbox-stage">
                    <SandboxFrame html={m().text ?? ''} interactive fillPane title={m().name} />
                  </div>
                </Match>

                <Match when={m().kind === 'svg'}>
                  <div class="fprev-sandbox-stage">
                    <SandboxFrame html={m().text ?? ''} fillPane title={m().name} />
                  </div>
                </Match>

                <Match when={m().kind === 'mermaid'}>
                  <div class="fprev-sandbox-stage">
                    <SandboxFrame html="" mermaid={m().text ?? ''} fillPane title={m().name} />
                  </div>
                </Match>

                <Match when={m().kind === 'code'}>
                  <div class="fprev-code-stage">
                    <Show when={m().truncated}>
                      <div class="fprev-truncation-banner">
                        Showing first 512 KB of {formatBytes(m().size)} file.
                      </div>
                    </Show>
                    <HighlightedCodeIsland
                      text={m().text ?? ''}
                      path={m().path}
                      startLine={target()?.startLine}
                      endLine={target()?.endLine}
                      jumpSeq={props.artifact.updatedAt}
                    />
                  </div>
                </Match>
              </Switch>
            </div>
          )}
        </Show>
      </div>
    </Show>
  );
}
