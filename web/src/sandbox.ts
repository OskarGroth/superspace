// Pure helpers for agent-generated inline visual blocks (` ```superspace-ui ` / ` ```inline-vis `),
// interactive sandboxed artifacts (` ```superspace-app ` / ` ```html-preview `), pure-TS Mermaid
// diagrams (` ```mermaid `), and structured HTML extension entries.
//
// Security boundaries:
// - Static visuals & Mermaid run inside an opaque-origin `<iframe sandbox="">` (zero scripts,
//   zero same-origin, zero navigation, zero network) with parser-based HTML/SVG/CSS allowlisting.
// - Interactive artifacts run inside an opaque-origin `<iframe sandbox="allow-scripts">`
//   (NEVER `allow-same-origin` — opaque `null` origin, zero access to Superspace storage, pairing
//   key, cookies, or parent DOM) with a strict zero-network CSP `<meta>` placed first in `<head>`.

import type { ArtifactIntent } from '../../shared/types.ts';
import {
  INTERACTIVE_SANDBOX_CSP,
  MAX_INTENT_ACTION_CHARS,
  MAX_INTENT_DETAIL_CHARS,
  MAX_INTENT_RAW_ACTION_CHARS,
  MAX_INTENT_RAW_DETAIL_CHARS,
  MAX_VISUAL_BYTES,
  SANDBOX_CSP,
  buildInteractiveDocument,
  buildSandboxedDocument,
  buildVisualDocument,
  sanitizeInteractiveHtml,
  sanitizeVisualHtml,
} from '../../shared/visualSandbox.ts';

export {
  INTERACTIVE_SANDBOX_CSP,
  MAX_INTENT_ACTION_CHARS,
  MAX_INTENT_DETAIL_CHARS,
  MAX_INTENT_RAW_ACTION_CHARS,
  MAX_INTENT_RAW_DETAIL_CHARS,
  MAX_VISUAL_BYTES,
  SANDBOX_CSP,
  buildInteractiveDocument,
  buildSandboxedDocument,
  buildVisualDocument,
  sanitizeInteractiveHtml,
  sanitizeVisualHtml,
};
export const INTENT_RATE_LIMIT_MS = 250;
export const INTENT_INITIAL_ARM_MS = 250;
export const INTENT_REPLACE_ARM_MS = 600;
export const DEFAULT_VISUAL_HEIGHT = 280;
export const MIN_VISUAL_HEIGHT = 100;
export const MAX_VISUAL_HEIGHT = 900;

const BIDI_ZERO_WIDTH_RE = /[\u061c\u200b-\u200f\u2028-\u202e\u2060-\u206f\ufeff]+/g;

function cleanIntentText(raw: string, maxLen: number): string {
  const limit = Math.min(raw.length, maxLen * 8);
  let out = '';
  for (let i = 0; i < limit; i++) {
    const code = raw.charCodeAt(i);
    out += code <= 0x1f || (code >= 0x7f && code <= 0x9f) ? ' ' : raw[i];
  }
  return out.replace(BIDI_ZERO_WIDTH_RE, ' ').replace(/\s+/g, ' ').trim().slice(0, maxLen);
}

/**
 * Validates and sanitizes an untrusted `superspace-intent` payload coming from a sandboxed
 * opaque-origin iframe. Rejects oversized inputs and non-string wire details up front to prevent
 * host-thread DoS, strips ASCII controls and the complete Unicode bidi-control set, and caps lengths.
 */
export function parseArtifactIntent(raw: unknown): ArtifactIntent | undefined {
  if (!raw || typeof raw !== 'object' || Array.isArray(raw)) return undefined;
  const rec = raw as Record<string, unknown>;
  if (typeof rec.action !== 'string' || rec.action.length > MAX_INTENT_RAW_ACTION_CHARS) return undefined;
  const action = cleanIntentText(rec.action, MAX_INTENT_ACTION_CHARS);
  if (!action) return undefined;

  let detail: string | undefined;
  if (rec.detail !== undefined && rec.detail !== null) {
    if (typeof rec.detail !== 'string' || rec.detail.length > MAX_INTENT_RAW_DETAIL_CHARS) return undefined;
    const cleaned = cleanIntentText(rec.detail, MAX_INTENT_DETAIL_CHARS);
    if (cleaned) detail = cleaned;
  }
  return detail ? { action, detail } : { action };
}

/** Formats an explicitly human-confirmed artifact intent into a clean host-tagged session message. */
export function formatArtifactIntentMessage(sourceTitle: string, intent: ArtifactIntent): string {
  const title = cleanIntentText(sourceTitle || 'Artifact', 80) || 'Artifact';
  const action = cleanIntentText(intent.action, MAX_INTENT_ACTION_CHARS);
  const detail = intent.detail ? cleanIntentText(intent.detail, MAX_INTENT_DETAIL_CHARS) : '';
  return detail ? `[Artifact: ${title}] ${action} — ${detail}` : `[Artifact: ${title}] ${action}`;
}

export type MarkdownSegment =
  | { kind: 'md'; text: string }
  | { kind: 'ui'; html: string; title?: string; height?: number; interactive?: boolean }
  | { kind: 'mermaid'; code: string; title?: string; height?: number }
  | { kind: 'ui-pending' }
  | { kind: 'ui-oversized'; bytes: number };

const VISUAL_FENCE_OPEN =
  /^([`~]{3,})[ \t]*(superspace-ui|inline-vis|superspace-app|html-preview|mermaid)(?:[ \t]+([^\n]*))?$/;
const ANY_FENCE_OPEN = /^([`~]{3,})/;

function parseFenceMeta(info: string | undefined): { title?: string; height?: number } {
  if (!info) return {};
  const titleMatch = /title="([^"]{1,80})"/.exec(info);
  const heightMatch = /height="?(\d{2,4})"?/.exec(info);
  const rawHeight = heightMatch ? Number(heightMatch[1]) : undefined;
  const height = rawHeight !== undefined && Number.isFinite(rawHeight) ? clampVisualHeight(rawHeight) : undefined;
  return {
    ...(titleMatch?.[1]?.trim() ? { title: titleMatch[1].trim() } : {}),
    ...(height !== undefined ? { height } : {}),
  };
}

export function clampVisualHeight(h: number): number {
  if (!Number.isFinite(h)) return DEFAULT_VISUAL_HEIGHT;
  return Math.max(MIN_VISUAL_HEIGHT, Math.min(MAX_VISUAL_HEIGHT, Math.round(h)));
}

/**
 * Splits assistant markdown into alternating regular markdown segments, closed visual HTML blocks
 * (static `superspace-ui` / `inline-vis` and interactive `superspace-app` / `html-preview`), and
 * `mermaid` diagram blocks. Respects outer code fences so examples inside ```` ```markdown ````
 * stay plain code.
 */
export function splitVisualBlocks(text: string): MarkdownSegment[] {
  if (
    !text.includes('superspace-ui') &&
    !text.includes('inline-vis') &&
    !text.includes('superspace-app') &&
    !text.includes('html-preview') &&
    !text.includes('mermaid')
  ) {
    return [{ kind: 'md', text }];
  }

  const lines = text.split('\n');
  const segments: MarkdownSegment[] = [];
  let mdLines: string[] = [];
  let inOuterFence: { ch: string; len: number } | undefined;

  const flushMd = () => {
    if (!mdLines.length) return;
    const joined = mdLines.join('\n');
    mdLines = [];
    if (joined.trim()) segments.push({ kind: 'md', text: joined });
  };

  for (let i = 0; i < lines.length; i++) {
    const line = lines[i];

    if (inOuterFence) {
      mdLines.push(line);
      const closeRe = new RegExp(`^${inOuterFence.ch}{${inOuterFence.len},}[ \\t]*$`);
      if (closeRe.test(line)) inOuterFence = undefined;
      continue;
    }

    const vis = VISUAL_FENCE_OPEN.exec(line);
    if (vis) {
      const fenceStr = vis[1];
      const lang = vis[2];
      const fenceCh = fenceStr[0];
      const fenceLen = fenceStr.length;
      const closeRe = new RegExp(`^${fenceCh}{${fenceLen},}[ \\t]*$`);
      const bodyLines: string[] = [];
      let closed = false;
      for (let j = i + 1; j < lines.length; j++) {
        if (closeRe.test(lines[j])) {
          closed = true;
          i = j;
          break;
        }
        bodyLines.push(lines[j]);
      }
      flushMd();
      if (!closed) {
        segments.push({ kind: 'ui-pending' });
        break;
      }
      const body = bodyLines.join('\n').trim();
      const bytes = new TextEncoder().encode(body).byteLength;
      if (bytes > MAX_VISUAL_BYTES) {
        segments.push({ kind: 'ui-oversized', bytes });
      } else if (body) {
        const meta = parseFenceMeta(vis[3]);
        if (lang === 'mermaid') {
          segments.push({ kind: 'mermaid', code: body, ...meta });
        } else if (lang === 'superspace-app' || lang === 'html-preview') {
          segments.push({ kind: 'ui', html: body, ...meta, interactive: true });
        } else {
          segments.push({ kind: 'ui', html: body, ...meta });
        }
      }
      continue;
    }

    const other = ANY_FENCE_OPEN.exec(line);
    if (other) {
      inOuterFence = { ch: other[1][0], len: other[1].length };
    }
    mdLines.push(line);
  }

  flushMd();
  return segments.length ? segments : [{ kind: 'md', text }];
}

// ---- Zero-dependency pure-TS Mermaid-to-SVG renderer ----------------------------------------

function escapeXml(text: string): string {
  return text
    .replace(/&/g, '&amp;')
    .replace(/</g, '&lt;')
    .replace(/>/g, '&gt;')
    .replace(/"/g, '&quot;')
    .replace(/'/g, '&#39;');
}

function unquoteLabel(raw: string): string {
  const t = raw.trim();
  if ((t.startsWith('"') && t.endsWith('"')) || (t.startsWith("'") && t.endsWith("'"))) {
    return t.slice(1, -1).trim();
  }
  return t;
}

type NodeShape = 'rect' | 'rounded' | 'diamond' | 'circle' | 'state-start' | 'state-end';
type EdgeStyle = 'solid' | 'dotted' | 'thick' | 'line';

interface GraphNode {
  id: string;
  label: string;
  shape: NodeShape;
}

interface GraphEdge {
  from: string;
  to: string;
  label?: string;
  style: EdgeStyle;
}

function parseNodeToken(token: string): GraphNode | undefined {
  const s = token.trim();
  if (!s) return undefined;
  let m: RegExpExecArray | null;
  if ((m = /^([A-Za-z0-9_.-]+)\s*\(\((.+)\)\)$/.exec(s))) {
    return { id: m[1], label: unquoteLabel(m[2]), shape: 'circle' };
  }
  if ((m = /^([A-Za-z0-9_.-]+)\s*\(\[(.+)\]\)$/.exec(s))) {
    return { id: m[1], label: unquoteLabel(m[2]), shape: 'rounded' };
  }
  if ((m = /^([A-Za-z0-9_.-]+)\s*\((.+)\)$/.exec(s))) {
    return { id: m[1], label: unquoteLabel(m[2]), shape: 'rounded' };
  }
  if ((m = /^([A-Za-z0-9_.-]+)\s*\{(.+)\}$/.exec(s))) {
    return { id: m[1], label: unquoteLabel(m[2]), shape: 'diamond' };
  }
  if ((m = /^([A-Za-z0-9_.-]+)\s*\[(.+)\]$/.exec(s))) {
    return { id: m[1], label: unquoteLabel(m[2]), shape: 'rect' };
  }
  if (/^[A-Za-z0-9_.-]+$/.test(s)) {
    return { id: s, label: s, shape: 'rect' };
  }
  return undefined;
}

function registerNode(map: Map<string, GraphNode>, node: GraphNode): void {
  const existing = map.get(node.id);
  if (!existing) {
    map.set(node.id, node);
    return;
  }
  // Prefer explicit shape/label over bare ID fallback.
  if (existing.label === existing.id && node.label !== node.id) existing.label = node.label;
  if (existing.shape === 'rect' && node.shape !== 'rect') existing.shape = node.shape;
}

function renderLayeredGraphSvg(
  nodes: GraphNode[],
  edges: GraphEdge[],
  dir: 'TD' | 'TB' | 'LR' | 'RL' | 'BT',
  ariaLabel: string,
): string {
  const horizontal = dir === 'LR' || dir === 'RL';
  const reversed = dir === 'RL' || dir === 'BT';

  // Compute topological rank safely (handles cycles via visited set).
  const adj = new Map<string, string[]>();
  const indeg = new Map<string, number>();
  for (const n of nodes) {
    adj.set(n.id, []);
    indeg.set(n.id, 0);
  }
  for (const e of edges) {
    adj.get(e.from)?.push(e.to);
    indeg.set(e.to, (indeg.get(e.to) ?? 0) + 1);
  }

  const rank = new Map<string, number>();
  const queue: string[] = [];
  for (const n of nodes) {
    if ((indeg.get(n.id) ?? 0) === 0) {
      rank.set(n.id, 0);
      queue.push(n.id);
    }
  }
  if (queue.length === 0 && nodes.length > 0) {
    rank.set(nodes[0].id, 0);
    queue.push(nodes[0].id);
  }

  const maxRankCap = Math.max(nodes.length * 2, 16);
  let head = 0;
  while (head < queue.length && head < maxRankCap * 8) {
    const u = queue[head++]!;
    const ru = rank.get(u) ?? 0;
    for (const v of adj.get(u) ?? []) {
      const nextR = Math.min(ru + 1, maxRankCap);
      const prevR = rank.get(v);
      if (prevR === undefined || (nextR > prevR && nextR <= nodes.length)) {
        rank.set(v, nextR);
        queue.push(v);
      }
    }
  }
  for (const n of nodes) {
    if (!rank.has(n.id)) rank.set(n.id, 0);
  }

  // Group into layers.
  const maxRank = Math.max(0, ...rank.values());
  const layers: GraphNode[][] = Array.from({ length: maxRank + 1 }, () => []);
  for (const n of nodes) {
    const r = rank.get(n.id) ?? 0;
    const idx = reversed ? maxRank - r : r;
    layers[idx]!.push(n);
  }

  // Compute node boxes.
  interface Box {
    node: GraphNode;
    cx: number;
    cy: number;
    w: number;
    h: number;
  }
  const sizeOf = (n: GraphNode): { w: number; h: number } => {
    if (n.shape === 'state-start' || n.shape === 'state-end') return { w: 24, h: 24 };
    const textW = Math.min(260, Math.max(64, n.label.length * 7.6 + 28));
    if (n.shape === 'circle') {
      const d = Math.max(54, Math.min(130, textW * 0.85));
      return { w: d, h: d };
    }
    if (n.shape === 'diamond') {
      return { w: Math.max(96, textW + 26), h: Math.max(56, Math.min(92, textW * 0.48 + 20)) };
    }
    return { w: textW, h: 42 };
  };

  const pad = 28;
  const layerGap = horizontal ? 74 : 58;
  const itemGap = 28;
  const boxes = new Map<string, Box>();

  // Measure each layer's primary & cross extents.
  const layerDepths = layers.map((layer) =>
    layer.reduce((m, n) => Math.max(m, horizontal ? sizeOf(n).w : sizeOf(n).h), 40),
  );
  const layerSpans = layers.map((layer) => {
    if (layer.length === 0) return 0;
    const sum = layer.reduce((acc, n) => acc + (horizontal ? sizeOf(n).h : sizeOf(n).w), 0);
    return sum + Math.max(0, layer.length - 1) * itemGap;
  });

  const maxSpan = Math.max(140, ...layerSpans);
  let cursor = pad;
  for (let li = 0; li < layers.length; li++) {
    const layer = layers[li]!;
    const depth = layerDepths[li]!;
    const span = layerSpans[li]!;
    let cross = pad + (maxSpan - span) / 2;
    for (const n of layer) {
      const { w, h } = sizeOf(n);
      if (horizontal) {
        const cx = cursor + depth / 2;
        const cy = cross + h / 2;
        boxes.set(n.id, { node: n, cx, cy, w, h });
        cross += h + itemGap;
      } else {
        const cx = cross + w / 2;
        const cy = cursor + depth / 2;
        boxes.set(n.id, { node: n, cx, cy, w, h });
        cross += w + itemGap;
      }
    }
    cursor += depth + (li < layers.length - 1 ? layerGap : 0);
  }

  const totalW = Math.ceil(horizontal ? cursor + pad : maxSpan + pad * 2);
  const totalH = Math.ceil(horizontal ? maxSpan + pad * 2 : cursor + pad);

  const edgeParts: string[] = [];
  for (const e of edges) {
    const a = boxes.get(e.from);
    const b = boxes.get(e.to);
    if (!a || !b) continue;
    let x1 = a.cx;
    let y1 = a.cy;
    let x2 = b.cx;
    let y2 = b.cy;
    let d: string;
    let lx: number;
    let ly: number;

    if (a === b) {
      // Self-loop.
      const rx = a.cx + a.w / 2;
      const topY = a.cy - a.h / 2;
      d = `M ${rx} ${a.cy - 6} C ${rx + 36} ${topY - 26}, ${rx + 36} ${a.cy + a.h / 2 + 22}, ${rx} ${a.cy + 6}`;
      lx = rx + 30;
      ly = a.cy;
    } else if (horizontal) {
      const goRight = b.cx >= a.cx;
      x1 = a.cx + (goRight ? a.w / 2 : -a.w / 2);
      x2 = b.cx + (goRight ? -b.w / 2 : b.w / 2);
      const midX = (x1 + x2) / 2;
      d = `M ${x1.toFixed(1)} ${y1.toFixed(1)} C ${midX.toFixed(1)} ${y1.toFixed(1)}, ${midX.toFixed(1)} ${y2.toFixed(1)}, ${x2.toFixed(1)} ${y2.toFixed(1)}`;
      lx = midX;
      ly = (y1 + y2) / 2 - 8;
    } else {
      const goDown = b.cy >= a.cy;
      y1 = a.cy + (goDown ? a.h / 2 : -a.h / 2);
      y2 = b.cy + (goDown ? -b.h / 2 : b.h / 2);
      const midY = (y1 + y2) / 2;
      d = `M ${x1.toFixed(1)} ${y1.toFixed(1)} C ${x1.toFixed(1)} ${midY.toFixed(1)}, ${x2.toFixed(1)} ${midY.toFixed(1)}, ${x2.toFixed(1)} ${y2.toFixed(1)}`;
      lx = (x1 + x2) / 2;
      ly = midY;
    }

    const strokeW = e.style === 'thick' ? '2.4' : '1.5';
    const dash = e.style === 'dotted' ? ' stroke-dasharray="5 4"' : '';
    const marker = e.style === 'line' ? '' : ' marker-end="url(#mmd-arrow)"';
    edgeParts.push(
      `<path d="${d}" fill="none" stroke="var(--muted, #6e6e73)" stroke-width="${strokeW}"${dash}${marker} />`,
    );
    if (e.label) {
      const safeLbl = escapeXml(e.label);
      const lw = Math.max(28, e.label.length * 6.8 + 14);
      edgeParts.push(
        `<rect x="${(lx - lw / 2).toFixed(1)}" y="${(ly - 10).toFixed(1)}" width="${lw.toFixed(1)}" height="20" rx="6" fill="var(--surface, #ffffff)" stroke="var(--line, rgba(0,0,0,0.1))" stroke-width="1" />` +
          `<text x="${lx.toFixed(1)}" y="${(ly + 3.5).toFixed(1)}" text-anchor="middle" font-size="11.5" fill="var(--text-2, #424245)">${safeLbl}</text>`,
      );
    }
  }

  const nodeParts: string[] = [];
  for (const box of boxes.values()) {
    const { node, cx, cy, w, h } = box;
    const x = cx - w / 2;
    const y = cy - h / 2;
    const safeLabel = escapeXml(node.label);

    if (node.shape === 'state-start') {
      nodeParts.push(`<circle cx="${cx.toFixed(1)}" cy="${cy.toFixed(1)}" r="9" fill="var(--accent, #0071e3)" />`);
      continue;
    }
    if (node.shape === 'state-end') {
      nodeParts.push(
        `<circle cx="${cx.toFixed(1)}" cy="${cy.toFixed(1)}" r="10" fill="none" stroke="var(--text, #1d1d1f)" stroke-width="1.8" />` +
          `<circle cx="${cx.toFixed(1)}" cy="${cy.toFixed(1)}" r="5.5" fill="var(--text, #1d1d1f)" />`,
      );
      continue;
    }

    if (node.shape === 'circle') {
      nodeParts.push(
        `<circle cx="${cx.toFixed(1)}" cy="${cy.toFixed(1)}" r="${(w / 2).toFixed(1)}" fill="var(--surface, #ffffff)" stroke="var(--accent, #0071e3)" stroke-width="1.5" />`,
      );
    } else if (node.shape === 'diamond') {
      const pts = `${cx.toFixed(1)},${y.toFixed(1)} ${(x + w).toFixed(1)},${cy.toFixed(1)} ${cx.toFixed(1)},${(y + h).toFixed(1)} ${x.toFixed(1)},${cy.toFixed(1)}`;
      nodeParts.push(
        `<polygon points="${pts}" fill="var(--surface, #ffffff)" stroke="var(--accent, #0071e3)" stroke-width="1.5" stroke-linejoin="round" />`,
      );
    } else {
      const rx = node.shape === 'rounded' ? '14' : '8';
      nodeParts.push(
        `<rect x="${x.toFixed(1)}" y="${y.toFixed(1)}" width="${w.toFixed(1)}" height="${h.toFixed(1)}" rx="${rx}" fill="var(--surface, #ffffff)" stroke="var(--line, rgba(0,0,0,0.18))" stroke-width="1.3" />`,
      );
    }
    nodeParts.push(
      `<text x="${cx.toFixed(1)}" y="${(cy + 4.5).toFixed(1)}" text-anchor="middle" font-size="13" font-weight="500" fill="var(--text, #1d1d1f)">${safeLabel}</text>`,
    );
  }

  return `<svg xmlns="http://www.w3.org/2000/svg" role="img" aria-label="${escapeXml(ariaLabel)}" viewBox="0 0 ${totalW} ${totalH}" width="${totalW}" height="${totalH}" style="margin:0 auto;font-family:-apple-system,BlinkMacSystemFont,'SF Pro Text',system-ui,sans-serif">
<defs>
  <marker id="mmd-arrow" viewBox="0 0 10 10" refX="8.5" refY="5" markerWidth="7" markerHeight="7" orient="auto">
    <path d="M 1 1.5 L 9 5 L 1 8.5 z" fill="var(--muted, #6e6e73)" />
  </marker>
</defs>
<g>${edgeParts.join('')}</g>
<g>${nodeParts.join('')}</g>
</svg>`;
}

function parseFlowchart(lines: string[], dir: 'TD' | 'TB' | 'LR' | 'RL' | 'BT'): { svg?: string; error?: string } {
  const nodes = new Map<string, GraphNode>();
  const edges: GraphEdge[] = [];

  // Match edge operators including labeled forms.
  const EDGE_RE =
    /\s*(-->\|([^|]+)\||-\.->\|([^|]+)\||==>\|([^|]+)\||--\s+([^->\n]+?)\s+-->|-\.\s+([^->\n]+?)\s+\.->|==\s+([^=>\n]+?)\s+==>|-->|-\.->|==>|---)\s*/;

  for (const rawLine of lines) {
    const line = rawLine.trim().replace(/;+$/, '');
    if (
      !line ||
      line.startsWith('%%') ||
      /^(?:subgraph\b|end$|direction\b|style\b|classDef\b|class\b|linkStyle\b|click\b)/i.test(line)
    ) {
      continue;
    }

    // Split chained edges: A --> B -->|yes| C
    let remaining = line;
    let firstMatch = EDGE_RE.exec(remaining);
    if (!firstMatch) {
      const single = parseNodeToken(remaining);
      if (single) registerNode(nodes, single);
      continue;
    }

    let prevNode: GraphNode | undefined;
    while (firstMatch) {
      const leftStr = remaining.slice(0, firstMatch.index).trim();
      const op = firstMatch[1];
      const lbl = firstMatch[2] ?? firstMatch[3] ?? firstMatch[4] ?? firstMatch[5] ?? firstMatch[6] ?? firstMatch[7];
      const style: EdgeStyle = op.startsWith('-.') ? 'dotted' : op.startsWith('==') ? 'thick' : op === '---' ? 'line' : 'solid';

      const fromNode = leftStr ? parseNodeToken(leftStr) : prevNode;
      if (fromNode) registerNode(nodes, fromNode);

      remaining = remaining.slice(firstMatch.index + firstMatch[0].length);
      const nextMatch = EDGE_RE.exec(remaining);
      const rightStr = (nextMatch ? remaining.slice(0, nextMatch.index) : remaining).trim();
      const toNode = parseNodeToken(rightStr);
      if (toNode) registerNode(nodes, toNode);

      if (fromNode && toNode) {
        edges.push({
          from: fromNode.id,
          to: toNode.id,
          ...(lbl?.trim() ? { label: unquoteLabel(lbl) } : {}),
          style,
        });
      }
      prevNode = toNode;
      if (!nextMatch) break;
      remaining = remaining.slice(nextMatch.index);
      firstMatch = EDGE_RE.exec(remaining);
    }
  }

  if (nodes.size === 0) return { error: 'No flowchart nodes found.' };
  return { svg: renderLayeredGraphSvg([...nodes.values()], edges, dir, 'Mermaid flowchart') };
}

function parseSequence(lines: string[]): { svg?: string; error?: string } {
  const participants: { id: string; label: string }[] = [];
  const pIndex = new Map<string, number>();
  const messages: { from: number; to: number; text: string; dashed: boolean }[] = [];

  const ensureP = (id: string, label?: string): number => {
    const cleanId = id.trim();
    const existing = pIndex.get(cleanId);
    if (existing !== undefined) {
      if (label) participants[existing]!.label = label;
      return existing;
    }
    const idx = participants.length;
    participants.push({ id: cleanId, label: label ?? cleanId });
    pIndex.set(cleanId, idx);
    return idx;
  };

  for (const rawLine of lines) {
    const line = rawLine.trim();
    if (!line || line.startsWith('%%')) continue;
    const pMatch = /^(?:participant|actor)\s+([A-Za-z0-9_.-]+)(?:\s+as\s+(.+))?$/i.exec(line);
    if (pMatch) {
      ensureP(pMatch[1], pMatch[2] ? unquoteLabel(pMatch[2]) : undefined);
      continue;
    }
    const msgMatch = /^([A-Za-z0-9_.-]+)\s*(-->>|->>|-->|->|-x|--x)[+-]?\s*([A-Za-z0-9_.-]+)\s*:\s*(.*)$/.exec(line);
    if (msgMatch) {
      const from = ensureP(msgMatch[1]);
      const to = ensureP(msgMatch[3]);
      messages.push({
        from,
        to,
        text: msgMatch[4].trim(),
        dashed: msgMatch[2].startsWith('--'),
      });
    }
  }

  if (participants.length === 0) return { error: 'No sequence diagram participants found.' };

  const colW = 160;
  const padX = 28;
  const headerH = 38;
  const topY = 20;
  const rowH = 44;
  const totalW = Math.max(320, padX * 2 + (participants.length - 1) * colW + 120);
  const bodyH = Math.max(1, messages.length) * rowH + 24;
  const bottomBoxY = topY + headerH + bodyH;
  const totalH = bottomBoxY + headerH + 20;

  const xOf = (idx: number) => padX + 60 + idx * colW;
  const parts: string[] = [];

  // Lifelines + header/footer boxes.
  for (let i = 0; i < participants.length; i++) {
    const p = participants[i]!;
    const cx = xOf(i);
    const bw = Math.min(144, Math.max(82, p.label.length * 7.6 + 24));
    const safeLbl = escapeXml(p.label);
    parts.push(
      `<line x1="${cx}" y1="${topY + headerH}" x2="${cx}" y2="${bottomBoxY}" stroke="var(--line, rgba(0,0,0,0.16))" stroke-width="1.4" stroke-dasharray="4 4" />`,
    );
    for (const by of [topY, bottomBoxY]) {
      parts.push(
        `<rect x="${(cx - bw / 2).toFixed(1)}" y="${by}" width="${bw.toFixed(1)}" height="${headerH}" rx="8" fill="var(--surface, #ffffff)" stroke="var(--line, rgba(0,0,0,0.18))" stroke-width="1.3" />` +
          `<text x="${cx}" y="${by + 23}" text-anchor="middle" font-size="13" font-weight="500" fill="var(--text, #1d1d1f)">${safeLbl}</text>`,
      );
    }
  }

  // Messages.
  for (let i = 0; i < messages.length; i++) {
    const m = messages[i]!;
    const y = topY + headerH + 28 + i * rowH;
    const x1 = xOf(m.from);
    const x2 = xOf(m.to);
    const dash = m.dashed ? ' stroke-dasharray="5 4"' : '';
    const safeTxt = escapeXml(m.text);

    if (m.from === m.to) {
      parts.push(
        `<path d="M ${x1} ${y - 6} L ${x1 + 38} ${y - 6} L ${x1 + 38} ${y + 12} L ${x1 + 2} ${y + 12}" fill="none" stroke="var(--accent, #0071e3)" stroke-width="1.5"${dash} marker-end="url(#mmd-arrow)" />` +
          `<text x="${x1 + 44}" y="${y + 5}" text-anchor="start" font-size="12" fill="var(--text-2, #424245)">${safeTxt}</text>`,
      );
    } else {
      const midX = (x1 + x2) / 2;
      parts.push(
        `<line x1="${x1}" y1="${y}" x2="${x2}" y2="${y}" stroke="var(--accent, #0071e3)" stroke-width="1.5"${dash} marker-end="url(#mmd-arrow)" />` +
          `<text x="${midX.toFixed(1)}" y="${y - 8}" text-anchor="middle" font-size="12" fill="var(--text-2, #424245)">${safeTxt}</text>`,
      );
    }
  }

  return {
    svg: `<svg xmlns="http://www.w3.org/2000/svg" role="img" aria-label="Mermaid sequence diagram" viewBox="0 0 ${totalW} ${totalH}" width="${totalW}" height="${totalH}" style="margin:0 auto;font-family:-apple-system,BlinkMacSystemFont,'SF Pro Text',system-ui,sans-serif">
<defs>
  <marker id="mmd-arrow" viewBox="0 0 10 10" refX="8.5" refY="5" markerWidth="7" markerHeight="7" orient="auto">
    <path d="M 1 1.5 L 9 5 L 1 8.5 z" fill="var(--accent, #0071e3)" />
  </marker>
</defs>
<g>${parts.join('')}</g>
</svg>`,
  };
}

function parseStateDiagram(lines: string[]): { svg?: string; error?: string } {
  const nodes = new Map<string, GraphNode>();
  const edges: GraphEdge[] = [];
  let dir: 'TD' | 'LR' = 'TD';

  const ensureState = (raw: string, role: 'from' | 'to'): string => {
    const t = raw.trim();
    if (t === '[*]') {
      const id = role === 'from' ? '__state_start__' : '__state_end__';
      if (!nodes.has(id)) {
        nodes.set(id, { id, label: '', shape: role === 'from' ? 'state-start' : 'state-end' });
      }
      return id;
    }
    if (!nodes.has(t)) {
      nodes.set(t, { id: t, label: t, shape: 'rounded' });
    }
    return t;
  };

  for (const rawLine of lines) {
    const line = rawLine.trim();
    if (!line || line.startsWith('%%')) continue;
    const dirMatch = /^direction\s+(LR|TD|TB)\b/i.exec(line);
    if (dirMatch) {
      dir = dirMatch[1].toUpperCase() === 'LR' ? 'LR' : 'TD';
      continue;
    }
    const aliasMatch = /^state\s+"([^"]+)"\s+as\s+([A-Za-z0-9_.-]+)$/.exec(line);
    if (aliasMatch) {
      nodes.set(aliasMatch[2], { id: aliasMatch[2], label: aliasMatch[1], shape: 'rounded' });
      continue;
    }
    const transMatch = /^(\[\*\]|[A-Za-z0-9_.-]+)\s*-->\s*(\[\*\]|[A-Za-z0-9_.-]+)(?:\s*:\s*(.+))?$/.exec(line);
    if (transMatch) {
      const from = ensureState(transMatch[1], 'from');
      const to = ensureState(transMatch[2], 'to');
      edges.push({
        from,
        to,
        ...(transMatch[3]?.trim() ? { label: transMatch[3].trim() } : {}),
        style: 'solid',
      });
      continue;
    }
    const descMatch = /^([A-Za-z0-9_.-]+)\s*:\s*(.+)$/.exec(line);
    if (descMatch) {
      nodes.set(descMatch[1], { id: descMatch[1], label: descMatch[2].trim(), shape: 'rounded' });
    }
  }

  if (nodes.size === 0) return { error: 'No states found in state diagram.' };
  return { svg: renderLayeredGraphSvg([...nodes.values()], edges, dir, 'Mermaid state diagram') };
}

function parsePie(firstLine: string, lines: string[]): { svg?: string; error?: string } {
  let title = '';
  const headerTitle = /^pie(?:\s+showData)?\s+title\s+(.+)$/i.exec(firstLine);
  if (headerTitle) title = headerTitle[1].trim();

  const slices: { label: string; value: number }[] = [];
  for (const rawLine of lines) {
    const line = rawLine.trim();
    if (!line || line.startsWith('%%')) continue;
    const tMatch = /^title\s+(.+)$/i.exec(line);
    if (tMatch) {
      title = tMatch[1].trim();
      continue;
    }
    const sMatch = /^"([^"]+)"\s*:\s*([0-9]+(?:\.[0-9]+)?)$/.exec(line);
    if (sMatch) {
      const value = Number(sMatch[2]);
      if (Number.isFinite(value) && value > 0) {
        slices.push({ label: sMatch[1], value });
      }
    }
  }

  const total = slices.reduce((sum, s) => sum + s.value, 0);
  if (slices.length === 0 || total <= 0) return { error: 'No positive pie slices found.' };

  const titleOffset = title ? 28 : 0;
  const r = 82;
  const cx = 110;
  const cy = titleOffset + 106;
  const legendX = 228;
  const legendStartY = titleOffset + 38;
  const legendH = slices.length * 24 + 24;
  const totalH = Math.max(cy + r + 24, legendStartY + legendH);
  const maxLabelW = slices.reduce((m, s) => Math.max(m, s.label.length * 7.2 + 80), 140);
  const totalW = Math.ceil(legendX + maxLabelW + 20);

  const parts: string[] = [];
  if (title) {
    parts.push(
      `<text x="${(totalW / 2).toFixed(1)}" y="22" text-anchor="middle" font-size="14" font-weight="600" fill="var(--text, #1d1d1f)">${escapeXml(title)}</text>`,
    );
  }

  let angle = -Math.PI / 2;
  for (let i = 0; i < slices.length; i++) {
    const s = slices[i]!;
    const frac = s.value / total;
    const color = `var(--chart-${(i % 6) + 1}, #0071e3)`;
    const pct = `${Math.round(frac * 100)}%`;

    if (slices.length === 1) {
      parts.push(`<circle cx="${cx}" cy="${cy}" r="${r}" fill="${color}" />`);
    } else {
      const nextAngle = angle + frac * Math.PI * 2;
      const x1 = cx + r * Math.cos(angle);
      const y1 = cy + r * Math.sin(angle);
      const x2 = cx + r * Math.cos(nextAngle);
      const y2 = cy + r * Math.sin(nextAngle);
      const largeArc = frac > 0.5 ? 1 : 0;
      const d = `M ${cx} ${cy} L ${x1.toFixed(2)} ${y1.toFixed(2)} A ${r} ${r} 0 ${largeArc} 1 ${x2.toFixed(2)} ${y2.toFixed(2)} Z`;
      parts.push(`<path d="${d}" fill="${color}" stroke="var(--surface, #ffffff)" stroke-width="1.5" />`);
      angle = nextAngle;
    }

    const ly = legendStartY + i * 24;
    parts.push(
      `<rect x="${legendX}" y="${ly - 10}" width="12" height="12" rx="3" fill="${color}" />` +
        `<text x="${legendX + 18}" y="${ly}" font-size="12.5" fill="var(--text, #1d1d1f)">${escapeXml(s.label)} <tspan fill="var(--muted, #6e6e73)">(${pct})</tspan></text>`,
    );
  }

  return {
    svg: `<svg xmlns="http://www.w3.org/2000/svg" role="img" aria-label="${escapeXml(title || 'Mermaid pie chart')}" viewBox="0 0 ${totalW} ${totalH}" width="${totalW}" height="${totalH}" style="margin:0 auto;font-family:-apple-system,BlinkMacSystemFont,'SF Pro Text',system-ui,sans-serif">
<g>${parts.join('')}</g>
</svg>`,
  };
}

/**
 * Pure-TS, zero-dependency Mermaid-to-SVG renderer for `flowchart` / `graph`, `sequenceDiagram`,
 * `stateDiagram` / `stateDiagram-v2`, and `pie` diagrams. Every label is strictly XML-escaped and
 * rendered with Superspace CSS theme variables for safe display inside a zero-script `<SandboxFrame>`.
 */
export function renderMermaidSvg(code: string): { svg?: string; error?: string } {
  const rawLines = code.split(/\r?\n/);
  let headerIdx = -1;
  for (let i = 0; i < rawLines.length; i++) {
    const t = rawLines[i]!.trim();
    if (!t || t.startsWith('%%')) continue;
    headerIdx = i;
    break;
  }
  if (headerIdx < 0) return { error: 'Empty Mermaid diagram.' };

  const header = rawLines[headerIdx]!.trim();
  const body = rawLines.slice(headerIdx + 1);

  const flowMatch = /^(?:flowchart|graph)(?:\s+(TD|TB|LR|RL|BT))?\b/i.exec(header);
  if (flowMatch) {
    const dir = (flowMatch[1]?.toUpperCase() as 'TD' | 'TB' | 'LR' | 'RL' | 'BT' | undefined) ?? 'TD';
    return parseFlowchart(body, dir);
  }
  if (/^sequenceDiagram\b/i.test(header)) {
    return parseSequence(body);
  }
  if (/^stateDiagram(?:-v2)?\b/i.test(header)) {
    return parseStateDiagram(body);
  }
  if (/^pie\b/i.test(header)) {
    return parsePie(header, body);
  }
  return { error: `Unsupported Mermaid diagram type: ${header.split(/\s+/)[0] ?? 'unknown'}` };
}
