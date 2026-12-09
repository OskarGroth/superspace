// Native Tier-1 Instant Surface Renderer (Milestone 14B).
// Renders structured `SurfacePayload` blocks (metrics, compare, bars, steps, kv, callout)
// directly onto the open obsidian canvas — zero outer pane box, zero enclosing card border.

import { createMemo, For, Match, Show, Switch } from 'solid-js';
import type {
  Artifact,
  SurfaceBarItem,
  SurfaceBlock,
  SurfaceCompareRow,
  SurfaceKvItem,
  SurfaceMetricItem,
  SurfacePayload,
  SurfaceStepItem,
  SurfaceStepStatus,
  SurfaceTone,
} from '../../../shared/types.ts';
import './surfacePane.css';

/**
 * Safely parses and validates a Tier-1 `surface` artifact's JSON payload.
 * Returns `undefined` for empty, malformed, non-object, or empty-block inputs.
 */
export function parseSurfacePayload(content?: string): SurfacePayload | undefined {
  if (typeof content !== 'string' || !content.trim()) return undefined;
  let parsed: unknown;
  try {
    parsed = JSON.parse(content);
  } catch {
    return undefined;
  }
  if (!parsed || typeof parsed !== 'object' || Array.isArray(parsed)) return undefined;
  const raw = parsed as Record<string, unknown>;
  if (!Array.isArray(raw.blocks) || raw.blocks.length === 0) return undefined;

  const validTones = new Set<string>(['neutral', 'accent', 'good', 'warn', 'bad']);
  const validStatuses = new Set<string>(['done', 'active', 'pending', 'blocked']);

  const asTone = (v: unknown): SurfaceTone | undefined =>
    typeof v === 'string' && validTones.has(v) ? (v as SurfaceTone) : undefined;

  const asStepStatus = (v: unknown): SurfaceStepStatus | undefined =>
    typeof v === 'string' && validStatuses.has(v) ? (v as SurfaceStepStatus) : undefined;

  const asTrimmed = (v: unknown): string | undefined =>
    typeof v === 'string' && v.trim() ? v.trim() : undefined;

  const blocks: SurfaceBlock[] = [];

  for (const entry of raw.blocks) {
    if (!entry || typeof entry !== 'object' || Array.isArray(entry)) continue;
    const b = entry as Record<string, unknown>;
    const title = asTrimmed(b.title);

    if (b.kind === 'metrics' && Array.isArray(b.items)) {
      const items: SurfaceMetricItem[] = [];
      for (const it of b.items) {
        if (!it || typeof it !== 'object' || Array.isArray(it)) continue;
        const m = it as Record<string, unknown>;
        const label = asTrimmed(m.label);
        const value = asTrimmed(m.value);
        if (!label || !value) continue;
        const delta = asTrimmed(m.delta);
        const tone = asTone(m.tone);
        items.push({
          label,
          value,
          ...(delta ? { delta } : {}),
          ...(tone ? { tone } : {}),
        });
      }
      if (items.length > 0) {
        blocks.push({ kind: 'metrics', ...(title ? { title } : {}), items });
      }
      continue;
    }

    if (b.kind === 'compare' && Array.isArray(b.columns) && Array.isArray(b.rows)) {
      const columns = b.columns
        .map((c) => asTrimmed(c))
        .filter((c): c is string => c !== undefined);
      if (columns.length === 0) continue;

      const rows: SurfaceCompareRow[] = [];
      for (const r of b.rows) {
        if (!r || typeof r !== 'object' || Array.isArray(r)) continue;
        const row = r as Record<string, unknown>;
        const label = asTrimmed(row.label);
        if (!label || !Array.isArray(row.cells)) continue;
        const cells = row.cells.map((c) => (typeof c === 'string' ? c : c == null ? '' : String(c)));
        const highlight =
          typeof row.highlight === 'number' &&
          Number.isInteger(row.highlight) &&
          row.highlight >= 0 &&
          row.highlight < columns.length
            ? row.highlight
            : undefined;
        rows.push({
          label,
          cells,
          ...(highlight !== undefined ? { highlight } : {}),
        });
      }
      if (rows.length > 0) {
        blocks.push({ kind: 'compare', ...(title ? { title } : {}), columns, rows });
      }
      continue;
    }

    if (b.kind === 'bars' && Array.isArray(b.items)) {
      const items: SurfaceBarItem[] = [];
      for (const it of b.items) {
        if (!it || typeof it !== 'object' || Array.isArray(it)) continue;
        const bar = it as Record<string, unknown>;
        const label = asTrimmed(bar.label);
        if (!label || typeof bar.value !== 'number' || !Number.isFinite(bar.value)) continue;
        const max =
          typeof bar.max === 'number' && Number.isFinite(bar.max) && bar.max > 0 ? bar.max : undefined;
        const display = asTrimmed(bar.display);
        const tone = asTone(bar.tone);
        items.push({
          label,
          value: bar.value,
          ...(max !== undefined ? { max } : {}),
          ...(display ? { display } : {}),
          ...(tone ? { tone } : {}),
        });
      }
      if (items.length > 0) {
        blocks.push({ kind: 'bars', ...(title ? { title } : {}), items });
      }
      continue;
    }

    if (b.kind === 'steps' && Array.isArray(b.items)) {
      const items: SurfaceStepItem[] = [];
      for (const it of b.items) {
        if (!it || typeof it !== 'object' || Array.isArray(it)) continue;
        const step = it as Record<string, unknown>;
        const stepTitle = asTrimmed(step.title);
        const status = asStepStatus(step.status);
        if (!stepTitle || !status) continue;
        const detail = asTrimmed(step.detail);
        items.push({
          title: stepTitle,
          status,
          ...(detail ? { detail } : {}),
        });
      }
      if (items.length > 0) {
        blocks.push({ kind: 'steps', ...(title ? { title } : {}), items });
      }
      continue;
    }

    if (b.kind === 'kv' && Array.isArray(b.items)) {
      const items: SurfaceKvItem[] = [];
      for (const it of b.items) {
        if (!it || typeof it !== 'object' || Array.isArray(it)) continue;
        const kv = it as Record<string, unknown>;
        const key = asTrimmed(kv.key);
        if (!key || typeof kv.value !== 'string') continue;
        items.push({
          key,
          value: kv.value,
          ...(kv.mono === true ? { mono: true } : {}),
        });
      }
      if (items.length > 0) {
        blocks.push({ kind: 'kv', ...(title ? { title } : {}), items });
      }
      continue;
    }

    if (b.kind === 'callout') {
      const body = asTrimmed(b.body);
      if (!body) continue;
      const tone = asTone(b.tone);
      blocks.push({
        kind: 'callout',
        ...(title ? { title } : {}),
        body,
        ...(tone ? { tone } : {}),
      });
    }
  }

  if (blocks.length === 0) return undefined;
  const subtitle = asTrimmed(raw.subtitle);
  return {
    ...(subtitle ? { subtitle } : {}),
    blocks,
  };
}

function clampPercent(value: number, max: number): number {
  if (!Number.isFinite(value) || !Number.isFinite(max) || max <= 0) return 0;
  return Math.max(0, Math.min(100, (value / max) * 100));
}

function BlockHeading(props: { title?: string }) {
  return (
    <Show when={props.title}>
      {(t) => <h3 class="ss-surface-block-title">{t()}</h3>}
    </Show>
  );
}

function MetricsBlock(props: { block: Extract<SurfaceBlock, { kind: 'metrics' }> }) {
  const entries = createMemo(() =>
    props.block.items.map((item, idx) => ({ key: `${idx}:${item.label}`, item })),
  );

  return (
    <section class="ss-surface-block" aria-label={props.block.title ?? 'Metrics'}>
      <BlockHeading title={props.block.title} />
      <div class="ss-surface-metrics">
        <For each={entries()} keyed={(e) => e.key}>
          {(entry) => (
            <div class="ss-surface-metric">
              <span class="ss-surface-metric-label">
                <Show when={entry().item.tone && entry().item.tone !== 'neutral'}>
                  <span
                    class={[
                      'ss-surface-metric-dot',
                      {
                        'is-accent': entry().item.tone === 'accent',
                        'is-good': entry().item.tone === 'good',
                        'is-warn': entry().item.tone === 'warn',
                        'is-bad': entry().item.tone === 'bad',
                      },
                    ]}
                    aria-hidden="true"
                  />
                </Show>
                <span>{entry().item.label}</span>
              </span>
              <span
                class={[
                  'ss-surface-metric-value',
                  {
                    'is-accent': entry().item.tone === 'accent',
                    'is-good': entry().item.tone === 'good',
                    'is-warn': entry().item.tone === 'warn',
                    'is-bad': entry().item.tone === 'bad',
                  },
                ]}
              >
                {entry().item.value}
              </span>
              <Show when={entry().item.delta}>
                {(d) => (
                  <span
                    class={[
                      'ss-surface-metric-delta',
                      {
                        'is-accent': entry().item.tone === 'accent',
                        'is-good': entry().item.tone === 'good',
                        'is-warn': entry().item.tone === 'warn',
                        'is-bad': entry().item.tone === 'bad',
                      },
                    ]}
                  >
                    {d()}
                  </span>
                )}
              </Show>
            </div>
          )}
        </For>
      </div>
    </section>
  );
}

function CompareBlock(props: { block: Extract<SurfaceBlock, { kind: 'compare' }> }) {
  const colEntries = createMemo(() =>
    props.block.columns.map((col, idx) => ({ key: `col:${idx}:${col}`, col, idx })),
  );
  const rowEntries = createMemo(() =>
    props.block.rows.map((row, idx) => ({
      key: `row:${idx}:${row.label}`,
      label: row.label,
      highlight: row.highlight,
      cells: props.block.columns.map((_, cIdx) => ({
        key: `cell:${idx}:${cIdx}`,
        value: row.cells[cIdx] ?? '—',
        highlighted: row.highlight === cIdx,
      })),
    })),
  );

  return (
    <section class="ss-surface-block" aria-label={props.block.title ?? 'Comparison'}>
      <BlockHeading title={props.block.title} />
      <div class="ss-surface-compare-wrap">
        <table class="ss-surface-compare">
          <thead>
            <tr>
              <th scope="col" aria-label="Metric" />
              <For each={colEntries()} keyed={(c) => c.key}>
                {(entry) => <th scope="col">{entry().col}</th>}
              </For>
            </tr>
          </thead>
          <tbody>
            <For each={rowEntries()} keyed={(r) => r.key}>
              {(row) => (
                <tr>
                  <th scope="row">{row().label}</th>
                  <For each={row().cells} keyed={(c) => c.key}>
                    {(cell) => (
                      <td class={{ 'is-highlight': cell().highlighted }}>
                        {cell().value}
                      </td>
                    )}
                  </For>
                </tr>
              )}
            </For>
          </tbody>
        </table>
      </div>
    </section>
  );
}

function BarsBlock(props: { block: Extract<SurfaceBlock, { kind: 'bars' }> }) {
  const fallbackMax = createMemo(() => {
    let hi = 0;
    for (const item of props.block.items) {
      if (item.value > hi) hi = item.value;
    }
    return hi > 100 ? hi : 100;
  });

  const entries = createMemo(() => {
    const defMax = fallbackMax();
    return props.block.items.map((item, idx) => {
      const denom = item.max !== undefined && item.max > 0 ? item.max : defMax;
      return {
        key: `${idx}:${item.label}`,
        label: item.label,
        display: item.display ?? String(item.value),
        pct: clampPercent(item.value, denom),
        tone: item.tone ?? 'accent',
      };
    });
  });

  return (
    <section class="ss-surface-block" aria-label={props.block.title ?? 'Bars'}>
      <BlockHeading title={props.block.title} />
      <div class="ss-surface-bars">
        <For each={entries()} keyed={(e) => e.key}>
          {(entry) => (
            <div class="ss-surface-bar-row">
              <div class="ss-surface-bar-meta">
                <span class="ss-surface-bar-label" title={entry().label}>
                  {entry().label}
                </span>
                <span class="ss-surface-bar-val">{entry().display}</span>
              </div>
              <div
                class="ss-surface-bar-track"
                role="progressbar"
                aria-label={entry().label}
                aria-valuemin={0}
                aria-valuemax={100}
                aria-valuenow={Math.round(entry().pct)}
              >
                <div
                  class={[
                    'ss-surface-bar-fill',
                    {
                      'is-neutral': entry().tone === 'neutral',
                      'is-accent': entry().tone === 'accent',
                      'is-good': entry().tone === 'good',
                      'is-warn': entry().tone === 'warn',
                      'is-bad': entry().tone === 'bad',
                    },
                  ]}
                  style={{ width: `${entry().pct.toFixed(2)}%` }}
                />
              </div>
            </div>
          )}
        </For>
      </div>
    </section>
  );
}

function StepsBlock(props: { block: Extract<SurfaceBlock, { kind: 'steps' }> }) {
  const entries = createMemo(() =>
    props.block.items.map((item, idx) => ({ key: `${idx}:${item.title}`, item })),
  );

  return (
    <section class="ss-surface-block" aria-label={props.block.title ?? 'Steps'}>
      <BlockHeading title={props.block.title} />
      <ol class="ss-surface-steps">
        <For each={entries()} keyed={(e) => e.key}>
          {(entry) => (
            <li
              class={[
                'ss-surface-step',
                {
                  'is-done': entry().item.status === 'done',
                  'is-active': entry().item.status === 'active',
                  'is-pending': entry().item.status === 'pending',
                  'is-blocked': entry().item.status === 'blocked',
                },
              ]}
            >
              <span
                class={[
                  'ss-surface-step-dot',
                  {
                    'is-done': entry().item.status === 'done',
                    'is-active': entry().item.status === 'active',
                    'is-pending': entry().item.status === 'pending',
                    'is-blocked': entry().item.status === 'blocked',
                  },
                ]}
                aria-hidden="true"
              />
              <div class="ss-surface-step-body">
                <div class="ss-surface-step-head">
                  <span class="ss-surface-step-title">{entry().item.title}</span>
                  <Show when={entry().item.status === 'active' || entry().item.status === 'blocked'}>
                    <span
                      class={[
                        'ss-surface-step-tag',
                        {
                          'is-active': entry().item.status === 'active',
                          'is-blocked': entry().item.status === 'blocked',
                        },
                      ]}
                    >
                      {entry().item.status === 'active' ? 'Active' : 'Blocked'}
                    </span>
                  </Show>
                </div>
                <Show when={entry().item.detail}>
                  {(d) => <p class="ss-surface-step-detail">{d()}</p>}
                </Show>
              </div>
            </li>
          )}
        </For>
      </ol>
    </section>
  );
}

function KvBlock(props: { block: Extract<SurfaceBlock, { kind: 'kv' }> }) {
  const entries = createMemo(() => {
    const lastIdx = props.block.items.length - 1;
    return props.block.items.map((item, idx) => ({
      key: `${idx}:${item.key}`,
      item,
      isLast: idx === lastIdx,
    }));
  });

  return (
    <section class="ss-surface-block" aria-label={props.block.title ?? 'Details'}>
      <BlockHeading title={props.block.title} />
      <dl class="ss-surface-kv">
        <For each={entries()} keyed={(e) => e.key}>
          {(entry) => (
            <>
              <dt class={['ss-surface-kv-key', { 'is-last': entry().isLast }]}>
                {entry().item.key}
              </dt>
              <dd
                class={[
                  'ss-surface-kv-val',
                  { 'is-mono': entry().item.mono === true, 'is-last': entry().isLast },
                ]}
              >
                {entry().item.value}
              </dd>
            </>
          )}
        </For>
      </dl>
    </section>
  );
}

function CalloutBlock(props: { block: Extract<SurfaceBlock, { kind: 'callout' }> }) {
  return (
    <section
      class={[
        'ss-surface-callout',
        {
          'is-accent': props.block.tone === 'accent',
          'is-good': props.block.tone === 'good',
          'is-warn': props.block.tone === 'warn',
          'is-bad': props.block.tone === 'bad',
        },
      ]}
      aria-label={props.block.title ?? 'Note'}
    >
      <Show when={props.block.title}>
        {(t) => <div class="ss-surface-callout-title">{t()}</div>}
      </Show>
      <p class="ss-surface-callout-body">{props.block.body}</p>
    </section>
  );
}

export interface SurfacePaneProps {
  artifact: Artifact;
  mode?: 'pane' | 'tile';
}

export function SurfacePane(props: SurfacePaneProps) {
  const payload = createMemo(() => parseSurfacePayload(props.artifact.content));
  const mode = createMemo(() => props.mode ?? 'pane');

  const keyedBlocks = createMemo(() => {
    const p = payload();
    if (!p) return [];
    return p.blocks.map((block, idx) => ({
      key: `${idx}:${block.kind}:${block.title ?? ''}`,
      block,
    }));
  });

  const tileHighlights = createMemo(() => {
    const p = payload();
    if (!p) return [];
    const pills: { key: string; label: string; value?: string }[] = [];
    for (let i = 0; i < p.blocks.length; i++) {
      const b = p.blocks[i]!;
      if (b.kind === 'metrics') {
        for (let j = 0; j < b.items.length && pills.length < 3; j++) {
          const m = b.items[j]!;
          pills.push({ key: `m:${i}:${j}`, label: m.label, value: m.value });
        }
      }
    }
    if (pills.length === 0) {
      for (let i = 0; i < p.blocks.length && pills.length < 3; i++) {
        const b = p.blocks[i]!;
        pills.push({ key: `b:${i}:${b.kind}`, label: b.title ?? b.kind });
      }
    }
    return pills;
  });

  return (
    <Show
      when={payload()}
      fallback={<div class="surface-empty muted">Empty or invalid surface payload.</div>}
    >
      {(p) => (
        <Show
          when={mode() === 'pane'}
          fallback={
            <div class="ss-surface-tile">
              <Show when={p().subtitle}>
                {(sub) => <p class="ss-surface-tile-sub">{sub()}</p>}
              </Show>
              <div class="ss-surface-tile-pills">
                <For each={tileHighlights()} keyed={(item) => item.key}>
                  {(item) => (
                    <span class="ss-surface-tile-pill">
                      <span>{item().label}</span>
                      <Show when={item().value}>
                        {(v) => <strong>{v()}</strong>}
                      </Show>
                    </span>
                  )}
                </For>
              </div>
            </div>
          }
        >
          <div class="ss-surface-pane" data-allow-scroll="true">
            <Show when={p().subtitle}>
              {(sub) => <p class="ss-surface-subtitle">{sub()}</p>}
            </Show>
            <For each={keyedBlocks()} keyed={(entry) => entry.key}>
              {(entry) => (
                <Switch>
                  <Match
                    when={entry().block.kind === 'metrics' ? (entry().block as Extract<SurfaceBlock, { kind: 'metrics' }>) : undefined}
                  >
                    {(b) => <MetricsBlock block={b()} />}
                  </Match>
                  <Match
                    when={entry().block.kind === 'compare' ? (entry().block as Extract<SurfaceBlock, { kind: 'compare' }>) : undefined}
                  >
                    {(b) => <CompareBlock block={b()} />}
                  </Match>
                  <Match
                    when={entry().block.kind === 'bars' ? (entry().block as Extract<SurfaceBlock, { kind: 'bars' }>) : undefined}
                  >
                    {(b) => <BarsBlock block={b()} />}
                  </Match>
                  <Match
                    when={entry().block.kind === 'steps' ? (entry().block as Extract<SurfaceBlock, { kind: 'steps' }>) : undefined}
                  >
                    {(b) => <StepsBlock block={b()} />}
                  </Match>
                  <Match
                    when={entry().block.kind === 'kv' ? (entry().block as Extract<SurfaceBlock, { kind: 'kv' }>) : undefined}
                  >
                    {(b) => <KvBlock block={b()} />}
                  </Match>
                  <Match
                    when={entry().block.kind === 'callout' ? (entry().block as Extract<SurfaceBlock, { kind: 'callout' }>) : undefined}
                  >
                    {(b) => <CalloutBlock block={b()} />}
                  </Match>
                </Switch>
              )}
            </For>
          </div>
        </Show>
      )}
    </Show>
  );
}
