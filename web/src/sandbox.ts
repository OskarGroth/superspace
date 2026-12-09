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

import { defaultTreeAdapter, parseFragment, serialize, type DefaultTreeAdapterTypes } from 'parse5';
import type { ArtifactIntent } from '../../shared/types.ts';
import { buildObsidianKitCss } from './obsidianKit.ts';

export const MAX_VISUAL_BYTES = 256 * 1024;
export const MAX_INTENT_ACTION_CHARS = 80;
export const MAX_INTENT_DETAIL_CHARS = 600;
export const MAX_INTENT_RAW_ACTION_CHARS = 512;
export const MAX_INTENT_RAW_DETAIL_CHARS = 4096;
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

const SAFE_CSS_VALUE = /^[#a-zA-Z0-9(),.%\s/+_-]{1,120}$/;
const SAFE_FRAGMENT_REF = /^#[a-zA-Z0-9_-]{1,100}$/;
const SAFE_DATA_IMAGE = /^data:image\/(png|jpeg|jpg|gif|webp);base64,[A-Za-z0-9+/=\s]+$/i;
const SAFE_DATA_MEDIA = /^data:(?:image\/(?:png|jpeg|jpg|gif|webp|avif|svg\+xml)|audio\/[a-z0-9.+-]+|video\/[a-z0-9.+-]+|font\/[a-z0-9.+-]+)(?:;[a-z0-9=.+-]+)*,/i;
const SAFE_BLOB_URL = /^blob:/i;
const SAFE_DATA_ATTR = /^data-[a-z0-9_-]{1,64}$/;
const SAFE_TOKEN_RE = /^[a-zA-Z0-9_-]{8,128}$/;
const MAX_HTML_DEPTH = 64;
const MAX_HTML_NODES = 10_000;

const HTML_NS = 'http://www.w3.org/1999/xhtml';
const SVG_NS = 'http://www.w3.org/2000/svg';

const ALLOWED_HTML_TAGS = new Set([
  'div', 'span', 'p', 'br', 'hr', 'section', 'article', 'aside', 'header', 'footer', 'main', 'nav',
  'h1', 'h2', 'h3', 'h4', 'h5', 'h6',
  'ul', 'ol', 'li', 'dl', 'dt', 'dd',
  'table', 'thead', 'tbody', 'tfoot', 'tr', 'th', 'td', 'caption', 'colgroup', 'col',
  'pre', 'code', 'kbd', 'samp', 'var', 'blockquote', 'figure', 'figcaption',
  'strong', 'em', 'b', 'i', 'u', 's', 'small', 'sub', 'sup', 'mark', 'abbr', 'time', 'del', 'ins',
  'details', 'summary', 'progress', 'meter', 'img', 'a', 'style',
]);

const ALLOWED_SVG_TAGS = new Set([
  'svg', 'g', 'path', 'circle', 'ellipse', 'rect', 'line', 'polyline', 'polygon',
  'text', 'tspan', 'defs', 'lineargradient', 'radialgradient', 'stop',
  'clippath', 'mask', 'pattern', 'marker', 'title', 'desc', 'symbol', 'use',
]);

const ALLOWED_GLOBAL_ATTRS = new Set([
  'id', 'class', 'title', 'role', 'lang', 'dir',
  'aria-label', 'aria-labelledby', 'aria-describedby', 'aria-hidden',
  'width', 'height', 'colspan', 'rowspan', 'scope', 'headers',
  'open', 'value', 'min', 'max', 'low', 'high', 'optimum', 'alt', 'datetime', 'start', 'reversed',
  'style',
]);

const ALLOWED_SVG_ATTRS = new Set([
  'viewbox', 'xmlns', 'preserveaspectratio',
  'x', 'y', 'x1', 'y1', 'x2', 'y2', 'cx', 'cy', 'r', 'rx', 'ry', 'd', 'points',
  'fill', 'fill-opacity', 'fill-rule',
  'stroke', 'stroke-width', 'stroke-opacity', 'stroke-linecap', 'stroke-linejoin', 'stroke-dasharray', 'stroke-dashoffset',
  'opacity', 'transform', 'font-size', 'font-family', 'font-weight', 'text-anchor',
  'dominant-baseline', 'alignment-baseline', 'letter-spacing',
  'offset', 'stop-color', 'stop-opacity', 'gradientunits', 'gradienttransform', 'spreadmethod',
  'clip-path', 'clip-rule', 'mask', 'marker-start', 'marker-mid', 'marker-end',
  'markerwidth', 'markerheight', 'refx', 'refy', 'orient', 'pathlength', 'vector-effect',
]);

function decodeCssEscapes(css: string): string {
  return css.replace(/\\([0-9a-fA-F]{1,6}[ \t\r\n\f]?|[^\r\n\f])/g, (_, seq: string) => {
    if (/^[0-9a-fA-F]/.test(seq)) {
      const cp = parseInt(seq.trim(), 16);
      if (cp > 0 && cp <= 0x10ffff) return String.fromCodePoint(cp);
      return '';
    }
    return seq;
  });
}

function sanitizeCss(raw: string, allowBlob = false): string {
  let out = raw;
  for (let pass = 0; pass < 5; pass++) {
    const prev = out;
    // Strip comments (including unclosed trailing comments) and decode backslash escapes before filtering.
    out = out.replace(/\/\*[\s\S]*?(?:\*\/|$)/g, '');
    out = decodeCssEscapes(out);
    // Prevent breaking out of <style> raw text elements.
    out = out.replace(/<\s*\//g, ' ');
    // Strip external stylesheet / namespace directives.
    out = out.replace(/@(?:import|charset|namespace)\b[^;{}]*(?:;|\{[^}]*\})?/gi, '');
    // Block CSS image-set(...) / -webkit-image-set(...) external URL lists.
    out = out.replace(/(?:-webkit-)?image-set\s*\([^)]*(?:\)|$)/gi, 'none');
    // Allow only local SVG #id fragment references or inline raster data:image/* (or blob: in interactive mode) inside url(...).
    out = out.replace(/url\s*\(([^)]*)(?:\)|$)/gi, (_m, inner: string) => {
      const trimmed = inner.trim().replace(/^(['"])([\s\S]*)\1$/, '$2').trim();
      if (SAFE_FRAGMENT_REF.test(trimmed)) return `url(${trimmed})`;
      if (SAFE_DATA_IMAGE.test(trimmed)) return `url("${trimmed.replace(/\s+/g, '')}")`;
      if (allowBlob && SAFE_BLOB_URL.test(trimmed)) return `url("${trimmed}")`;
      return 'none';
    });
    // Neutralize legacy CSS script hooks.
    out = out.replace(/expression\s*\(/gi, 'blocked(');
    out = out.replace(/(?:-moz-binding|behavior)\s*:[^;{}]*/gi, '');
    if (out === prev) break;
  }
  return out;
}

const SVG_URL_ATTRS = new Set(['fill', 'stroke', 'clip-path', 'mask', 'marker-start', 'marker-mid', 'marker-end']);

type Parse5Parent = DefaultTreeAdapterTypes.ParentNode;
type Parse5Child = DefaultTreeAdapterTypes.ChildNode;

function sanitizeAttrs(
  attrs: DefaultTreeAdapterTypes.Element['attrs'],
  tag: string,
  ns: string,
): DefaultTreeAdapterTypes.Element['attrs'] {
  const clean: DefaultTreeAdapterTypes.Element['attrs'] = [];
  for (const attr of attrs) {
    const name = attr.name.toLowerCase();
    const val = attr.value.trim();

    if (name === 'style') {
      const cleanCss = sanitizeCss(attr.value);
      if (cleanCss.trim()) clean.push({ ...attr, value: cleanCss });
      continue;
    }
    if (name === 'href') {
      if ((tag === 'a' && ns === HTML_NS) || (tag === 'use' && ns === SVG_NS)) {
        if (SAFE_FRAGMENT_REF.test(val)) clean.push({ ...attr, value: val });
      }
      continue;
    }
    if (name === 'xlink:href' || (attr.prefix === 'xlink' && name === 'href')) {
      if (tag === 'use' && ns === SVG_NS && SAFE_FRAGMENT_REF.test(val)) {
        clean.push({ ...attr, value: val });
      }
      continue;
    }
    if (name === 'src') {
      if (tag === 'img' && ns === HTML_NS && SAFE_DATA_IMAGE.test(val)) {
        clean.push({ ...attr, value: val.replace(/\s+/g, '') });
      }
      continue;
    }
    if (ALLOWED_GLOBAL_ATTRS.has(name) || SAFE_DATA_ATTR.test(name) || (ns === SVG_NS && ALLOWED_SVG_ATTRS.has(name))) {
      // Unconditionally sanitize SVG paint/clip/mask URL attributes so escaped `u\72l(...)` cannot bypass filtering.
      if (ns === SVG_NS && SVG_URL_ATTRS.has(name)) {
        clean.push({ ...attr, value: sanitizeCss(attr.value) });
      } else {
        clean.push({ ...attr });
      }
    }
  }
  return clean;
}

/**
 * Iterative parser-based HTML/SVG/CSS allowlist sanitizer for agent-provided visuals embedded inside
 * a zero-script `sandbox=""` srcdoc iframe. Rebuilds a brand-new AST with strict tag/attribute
 * allowlisting (never unwrapping disallowed raw-text containers like `<xmp>`/`<noembed>`), bounded
 * depth (`MAX_HTML_DEPTH`) and node count (`MAX_HTML_NODES`) so deep nesting cannot overflow the stack.
 */
export function sanitizeVisualHtml(raw: string): string {
  const srcRoot = parseFragment(raw);
  const dstRoot = defaultTreeAdapter.createDocumentFragment();
  let nodeCount = 0;

  // Iterative stack avoids JS call-stack overflow on deeply nested inputs (e.g. 5,000 nested <div>s).
  const stack: { srcChildren: Parse5Child[]; index: number; dstParent: Parse5Parent; depth: number }[] = [
    { srcChildren: srcRoot.childNodes, index: 0, dstParent: dstRoot, depth: 0 },
  ];

  while (stack.length > 0 && nodeCount < MAX_HTML_NODES) {
    const frame = stack[stack.length - 1]!;
    if (frame.index >= frame.srcChildren.length) {
      stack.pop();
      continue;
    }
    const node = frame.srcChildren[frame.index++]!;

    if (defaultTreeAdapter.isTextNode(node)) {
      defaultTreeAdapter.insertText(frame.dstParent, node.value);
      nodeCount += 1;
      continue;
    }
    if (!defaultTreeAdapter.isElementNode(node)) continue;

    const ns = node.namespaceURI;
    const tag = node.tagName.toLowerCase();
    const allowed =
      (ns === HTML_NS && ALLOWED_HTML_TAGS.has(tag)) ||
      (ns === SVG_NS && ALLOWED_SVG_TAGS.has(tag));

    // Drop any disallowed element and its entire subtree (prevents <xmp>/<noembed>/<noframes>/<plaintext> unwrapping bypasses).
    if (!allowed) continue;

    // Enforce bounded depth so neither AST traversal nor parse5.serialize can ever overflow the stack.
    if (frame.depth >= MAX_HTML_DEPTH) continue;

    const cleanEl = defaultTreeAdapter.createElement(node.tagName, ns, sanitizeAttrs(node.attrs, tag, ns));
    defaultTreeAdapter.appendChild(frame.dstParent, cleanEl);
    nodeCount += 1;

    if (tag === 'style' && ns === HTML_NS) {
      const cssText = node.childNodes
        .filter((c) => defaultTreeAdapter.isTextNode(c))
        .map((c) => c.value)
        .join('');
      const cleanCss = sanitizeCss(cssText);
      if (cleanCss.trim()) defaultTreeAdapter.insertText(cleanEl, cleanCss);
      continue;
    }

    if (node.childNodes.length > 0) {
      stack.push({ srcChildren: node.childNodes, index: 0, dstParent: cleanEl, depth: frame.depth + 1 });
    }
  }

  return serialize(dstRoot);
}

// ---- Interactive sandboxed artifact sanitization & document builder -------------------------

const INTERACTIVE_BLOCKED_TAGS = new Set([
  'meta',
  'base',
  'iframe',
  'frame',
  'frameset',
  'object',
  'embed',
  'applet',
  'link',
  'portal',
  'xmp',
  'noembed',
  'noframes',
  'plaintext',
]);

const INTERACTIVE_URL_ATTRS = new Set([
  'src',
  'href',
  'xlink:href',
  'action',
  'formaction',
  'poster',
  'data',
  'srcset',
  'ping',
  'background',
]);

function isSafeInteractiveUrl(attrName: string, val: string): boolean {
  const v = val.trim();
  if (!v) return false;
  if (SAFE_FRAGMENT_REF.test(v)) return attrName === 'href' || attrName === 'xlink:href';
  if (attrName === 'src' || attrName === 'poster') {
    return SAFE_DATA_MEDIA.test(v) || SAFE_BLOB_URL.test(v);
  }
  return false;
}

/**
 * Defensively sanitizes HTML for an interactive artifact (`sandbox="allow-scripts"`, zero-network
 * CSP). Strips `<meta>`, `<base>`, `<iframe>`, `<object>`, `<embed>`, `<link>`, external `<script src=...>`,
 * and external URL attributes while preserving inline `<script>`, `<style>`, `<canvas>`, `<svg>`,
 * and interactive HTML controls.
 */
export function sanitizeInteractiveHtml(raw: string): string {
  const srcRoot = parseFragment(raw);
  const dstRoot = defaultTreeAdapter.createDocumentFragment();
  let nodeCount = 0;

  const stack: { srcChildren: Parse5Child[]; index: number; dstParent: Parse5Parent; depth: number }[] = [
    { srcChildren: srcRoot.childNodes, index: 0, dstParent: dstRoot, depth: 0 },
  ];

  while (stack.length > 0 && nodeCount < MAX_HTML_NODES) {
    const frame = stack[stack.length - 1]!;
    if (frame.index >= frame.srcChildren.length) {
      stack.pop();
      continue;
    }
    const node = frame.srcChildren[frame.index++]!;

    if (defaultTreeAdapter.isTextNode(node)) {
      defaultTreeAdapter.insertText(frame.dstParent, node.value);
      nodeCount += 1;
      continue;
    }
    if (!defaultTreeAdapter.isElementNode(node)) continue;

    const ns = node.namespaceURI;
    const tag = node.tagName.toLowerCase();
    if (INTERACTIVE_BLOCKED_TAGS.has(tag)) continue;
    if (frame.depth >= MAX_HTML_DEPTH) continue;

    // External scripts (`<script src=...>`) are dropped completely; inline `<script>` is preserved.
    if (tag === 'script' && node.attrs.some((a) => a.name.toLowerCase() === 'src')) {
      continue;
    }

    const cleanAttrs: DefaultTreeAdapterTypes.Element['attrs'] = [];
    for (const attr of node.attrs) {
      const name = attr.name.toLowerCase();
      if (name === 'style') {
        const cleanCss = sanitizeCss(attr.value, true);
        if (cleanCss.trim()) cleanAttrs.push({ ...attr, value: cleanCss });
        continue;
      }
      if (INTERACTIVE_URL_ATTRS.has(name) || (attr.prefix === 'xlink' && name === 'href')) {
        const key = attr.prefix === 'xlink' ? 'xlink:href' : name;
        if (isSafeInteractiveUrl(key, attr.value)) {
          cleanAttrs.push({ ...attr, value: attr.value.trim() });
        }
        continue;
      }
      if (ns === SVG_NS && SVG_URL_ATTRS.has(name)) {
        cleanAttrs.push({ ...attr, value: sanitizeCss(attr.value, true) });
        continue;
      }
      cleanAttrs.push({ ...attr });
    }

    const cleanEl = defaultTreeAdapter.createElement(node.tagName, ns, cleanAttrs);
    defaultTreeAdapter.appendChild(frame.dstParent, cleanEl);
    nodeCount += 1;

    if (tag === 'style' && ns === HTML_NS) {
      const cssText = node.childNodes
        .filter((c) => defaultTreeAdapter.isTextNode(c))
        .map((c) => c.value)
        .join('');
      const cleanCss = sanitizeCss(cssText, true);
      if (cleanCss.trim()) defaultTreeAdapter.insertText(cleanEl, cleanCss);
      continue;
    }

    if (tag === 'script') {
      const jsText = node.childNodes
        .filter((c) => defaultTreeAdapter.isTextNode(c))
        .map((c) => c.value)
        .join('');
      if (jsText) defaultTreeAdapter.insertText(cleanEl, jsText);
      continue;
    }

    if (node.childNodes.length > 0) {
      stack.push({ srcChildren: node.childNodes, index: 0, dstParent: cleanEl, depth: frame.depth + 1 });
    }
  }

  return serialize(dstRoot);
}

export const SANDBOX_CSP =
  "default-src 'none'; style-src 'unsafe-inline'; img-src data:; font-src 'none'; connect-src 'none'; frame-src 'none'; object-src 'none'; form-action 'none'; base-uri 'none';";

export const INTERACTIVE_SANDBOX_CSP =
  "default-src 'none'; script-src 'unsafe-inline'; style-src 'unsafe-inline'; img-src data: blob:; font-src data:; connect-src 'none'; frame-src 'none'; object-src 'none'; form-action 'none'; base-uri 'none'; require-trusted-types-for 'script'; trusted-types default;";

function chartPaletteVars(scheme: 'light' | 'dark'): string {
  if (scheme === 'dark') {
    return [
      '  --chart-1: #0a84ff;',
      '  --chart-2: #30d158;',
      '  --chart-3: #ff9f0a;',
      '  --chart-4: #bf5af2;',
      '  --chart-5: #ff375f;',
      '  --chart-6: #64d2ff;',
    ].join('\n');
  }
  return [
    '  --chart-1: #0071e3;',
    '  --chart-2: #248a3d;',
    '  --chart-3: #c96a00;',
    '  --chart-4: #8944ab;',
    '  --chart-5: #d70015;',
    '  --chart-6: #007aff;',
  ].join('\n');
}

function serializeThemeVars(themeVars: Record<string, string>): string {
  return Object.entries(themeVars)
    .filter(([k, v]) => /^--[a-z0-9-]+$/i.test(k) && SAFE_CSS_VALUE.test(v.trim()))
    .map(([k, v]) => `  ${k}: ${v.trim()};`)
    .join('\n');
}

/**
 * Builds a complete HTML document for `iframe.srcdoc` with strict zero-script, zero-network CSP
 * placed FIRST in `<head>`, Superspace's active light/dark theme CSS custom properties injected
 * safely, and sanitized HTML. Used uniformly across all static visual & Mermaid projections (`sandbox=""`).
 */
export function buildSandboxedDocument(
  rawHtml: string,
  themeVars: Record<string, string>,
  colorScheme: 'light' | 'dark' = 'light',
): string {
  const scheme = colorScheme === 'dark' ? 'dark' : 'light';
  const varsCss = serializeThemeVars(themeVars);
  const safeHtml = sanitizeVisualHtml(rawHtml);

  return `<!doctype html>
<html data-theme="${scheme}">
<head>
<meta charset="utf-8">
<meta http-equiv="Content-Security-Policy" content="${SANDBOX_CSP}">
<meta name="referrer" content="no-referrer">
<style>
:root {
  color-scheme: ${scheme};
${chartPaletteVars(scheme)}
${varsCss}
}
${buildObsidianKitCss(scheme)}
.sp-root {
  padding: 14px 16px;
}
</style>
</head>
<body>
<div class="sp-root">${safeHtml}</div>
</body>
</html>`;
}

/**
 * Builds a complete HTML document for an interactive sandboxed artifact (`<iframe sandbox="allow-scripts">`,
 * NEVER `allow-same-origin`). Places a strict zero-network CSP `<meta>` first in `<head>`, injects
 * Superspace's theme variables + calm Apple-quiet base styles, and includes a tiny host bootstrap script
 * for live theme updates (without reloading `srcdoc`) and verified `ResizeObserver` height reporting.
 */
export function buildInteractiveDocument(
  rawHtml: string,
  themeVars: Record<string, string>,
  scheme: 'light' | 'dark',
  token: string,
): string {
  const normScheme = scheme === 'dark' ? 'dark' : 'light';
  const safeToken = SAFE_TOKEN_RE.test(token) ? token : 'invalid-token';
  const varsCss = serializeThemeVars(themeVars);
  const safeHtml = sanitizeInteractiveHtml(rawHtml);

  const bootstrap = `(() => {
  // Capture pristine intrinsics before any untrusted artifact script runs so prototype tampering
  // (e.g. overriding String.prototype.replace / RegExp.prototype.exec / Array.prototype.pop)
  // can never bypass sandbox guards.
  const apply = Reflect.apply;
  const defineProp = Object.defineProperty;
  const getOwnDesc = Object.getOwnPropertyDescriptor;
  const regExec = RegExp.prototype.exec;
  const strSlice = String.prototype.slice;
  const strTrim = String.prototype.trim;
  const strLastIndexOf = String.prototype.lastIndexOf;
  const jsonStringify = JSON.stringify;
  const parentWin = window.parent;
  const parentPost = parentWin && typeof parentWin.postMessage === 'function' ? parentWin.postMessage : null;
  const navUserActivation = typeof navigator !== 'undefined' ? navigator.userActivation : undefined;
  const uaIsActiveGet =
    typeof UserActivation !== 'undefined' && UserActivation.prototype
      ? (getOwnDesc(UserActivation.prototype, 'isActive') || {}).get
      : undefined;
  const TypeErr = TypeError;

  const coerceString = (v) => (typeof v === 'string' ? v : (v == null ? '' : '' + v));

  // 1. Neutralize non-CSP outbound channels (WebRTC STUN/TURN, sendBeacon, popups) before any untrusted script runs.
  for (const k of ['RTCPeerConnection', 'webkitRTCPeerConnection', 'mozRTCPeerConnection', 'RTCDataChannel']) {
    try { defineProp(window, k, { value: undefined, writable: false, configurable: false }); } catch {}
  }
  try { defineProp(window, 'open', { value: () => null, writable: false, configurable: false }); } catch {}
  try {
    if (typeof navigator !== 'undefined' && 'sendBeacon' in navigator) {
      defineProp(navigator, 'sendBeacon', { value: () => false, writable: false, configurable: false });
    }
  } catch {}

  // 2. Prevent untrusted scripts from creating nested about:srcdoc/about:blank iframes (which would get
  //    a fresh unpatched window.RTCPeerConnection). Enforced via intrinsic-only sanitization across BOTH
  //    Chromium Trusted Types ('default' policy) AND direct HTML/DOM insertion sink wrappers (for Safari/Firefox
  //    and defense-in-depth in Chromium).
  const FORBIDDEN_TAG_RE = /^(?:iframe|frame|frameset|object|embed|fencedframe|portal|script|base|meta)$/i;
  const FORBIDDEN_OPEN_RE = /<\\s*\\/?\\s*(?:[a-z0-9_.-]+:)?(?:iframe|frame|frameset|object|embed|fencedframe|portal|script|base|meta)(?=[\\s/>]|$)/i;
  const stripDangerousHtml = (raw) => {
    let s = coerceString(raw);
    let out = '';
    let guard = 0;
    while (guard++ < 1024) {
      const m = apply(regExec, FORBIDDEN_OPEN_RE, [s]);
      if (!m) {
        out += s;
        break;
      }
      out += apply(strSlice, s, [0, m.index]) + '&lt;' + apply(strSlice, s, [m.index + 1, m.index + m[0].length]);
      s = apply(strSlice, s, [m.index + m[0].length]);
    }
    if (guard >= 1024) return '';
    return out;
  };
  try {
    if (window.trustedTypes && typeof window.trustedTypes.createPolicy === 'function') {
      window.trustedTypes.createPolicy('default', {
        createHTML: (input) => stripDangerousHtml(input),
        createScript: () => '',
        createScriptURL: () => { throw new TypeErr('Blocked by Superspace sandbox'); },
      });
    }
  } catch {}
  const wrapHtmlSetter = (proto, prop) => {
    try {
      const desc = proto ? getOwnDesc(proto, prop) : undefined;
      if (desc && typeof desc.set === 'function') {
        const origSet = desc.set;
        const origGet = desc.get;
        defineProp(proto, prop, {
          get: origGet,
          set: function(v) {
            return apply(origSet, this, [stripDangerousHtml(v)]);
          },
          configurable: false,
          enumerable: desc.enumerable,
        });
      }
    } catch {}
  };
  if (typeof Element !== 'undefined') {
    wrapHtmlSetter(Element.prototype, 'innerHTML');
    wrapHtmlSetter(Element.prototype, 'outerHTML');
    try {
      const origInsertAdj = Element.prototype.insertAdjacentHTML;
      if (typeof origInsertAdj === 'function') {
        defineProp(Element.prototype, 'insertAdjacentHTML', {
          value: function(position, text) {
            return apply(origInsertAdj, this, [coerceString(position), stripDangerousHtml(text)]);
          },
          writable: false,
          configurable: false,
        });
      }
    } catch {}
  }
  if (typeof ShadowRoot !== 'undefined') {
    wrapHtmlSetter(ShadowRoot.prototype, 'innerHTML');
  }
  try {
    if (typeof Range !== 'undefined' && typeof Range.prototype.createContextualFragment === 'function') {
      const origFrag = Range.prototype.createContextualFragment;
      defineProp(Range.prototype, 'createContextualFragment', {
        value: function(html) {
          return apply(origFrag, this, [stripDangerousHtml(html)]);
        },
        writable: false,
        configurable: false,
      });
    }
  } catch {}
  try {
    if (typeof DOMParser !== 'undefined' && typeof DOMParser.prototype.parseFromString === 'function') {
      const origParse = DOMParser.prototype.parseFromString;
      defineProp(DOMParser.prototype, 'parseFromString', {
        value: function(str, type) {
          return apply(origParse, this, [stripDangerousHtml(str), coerceString(type)]);
        },
        writable: false,
        configurable: false,
      });
    }
  } catch {}
  try {
    const origCreateElement = Document.prototype.createElement;
    defineProp(Document.prototype, 'createElement', {
      value: function(tagName, options) {
        const t = apply(strTrim, coerceString(tagName), []);
        if (apply(regExec, FORBIDDEN_TAG_RE, [t]) !== null) {
          return apply(origCreateElement, this, ['span']);
        }
        return apply(origCreateElement, this, [t, options]);
      },
      writable: false,
      configurable: false,
    });
    const origCreateElementNS = Document.prototype.createElementNS;
    defineProp(Document.prototype, 'createElementNS', {
      value: function(ns, qualifiedName, options) {
        const q = apply(strTrim, coerceString(qualifiedName), []);
        const colon = apply(strLastIndexOf, q, [':']);
        const local = colon >= 0 ? apply(strSlice, q, [colon + 1]) : q;
        if (apply(regExec, FORBIDDEN_TAG_RE, [local]) !== null) {
          return apply(origCreateElement, this, ['span']);
        }
        return apply(origCreateElementNS, this, [ns, q, options]);
      },
      writable: false,
      configurable: false,
    });
  } catch {}
  try {
    if (typeof HTMLIFrameElement !== 'undefined') {
      defineProp(HTMLIFrameElement.prototype, 'srcdoc', { get: () => '', set: () => {}, configurable: false });
      defineProp(HTMLIFrameElement.prototype, 'src', { get: () => '', set: () => {}, configurable: false });
      defineProp(HTMLIFrameElement.prototype, 'contentWindow', { get: () => null, configurable: false });
      defineProp(HTMLIFrameElement.prototype, 'contentDocument', { get: () => null, configurable: false });
    }
    if (typeof HTMLObjectElement !== 'undefined') {
      defineProp(HTMLObjectElement.prototype, 'data', { get: () => '', set: () => {}, configurable: false });
      defineProp(HTMLObjectElement.prototype, 'contentWindow', { get: () => null, configurable: false });
      defineProp(HTMLObjectElement.prototype, 'contentDocument', { get: () => null, configurable: false });
    }
    if (typeof HTMLEmbedElement !== 'undefined') {
      defineProp(HTMLEmbedElement.prototype, 'src', { get: () => '', set: () => {}, configurable: false });
    }
  } catch {}
  try {
    for (const fn of ['write', 'writeln']) {
      defineProp(Document.prototype, fn, { value: () => {}, writable: false, configurable: false });
    }
    if ('execCommand' in Document.prototype) {
      defineProp(Document.prototype, 'execCommand', { value: () => false, writable: false, configurable: false });
    }
    if ('parseHTMLUnsafe' in Document) {
      defineProp(Document, 'parseHTMLUnsafe', { value: () => { throw new TypeErr('Blocked'); }, writable: false, configurable: false });
    }
    if (typeof Element !== 'undefined' && 'setHTMLUnsafe' in Element.prototype) {
      defineProp(Element.prototype, 'setHTMLUnsafe', { value: () => {}, writable: false, configurable: false });
    }
    if (typeof ShadowRoot !== 'undefined' && 'setHTMLUnsafe' in ShadowRoot.prototype) {
      defineProp(ShadowRoot.prototype, 'setHTMLUnsafe', { value: () => {}, writable: false, configurable: false });
    }
  } catch {}

  const TOKEN = ${JSON.stringify(safeToken)};
  try {
    defineProp(window, 'superspaceEmit', {
      value: function superspaceEmit(action, detail) {
        if (uaIsActiveGet && navUserActivation) {
          try {
            if (!apply(uaIsActiveGet, navUserActivation, [])) return false;
          } catch {
            return false;
          }
        }
        if (typeof navigator !== 'undefined' && navigator.userActivation && !navigator.userActivation.isActive) {
          return false;
        }
        if (typeof action !== 'string' || action.length > ${MAX_INTENT_RAW_ACTION_CHARS}) return false;
        const cleanAction = apply(strSlice, apply(strTrim, action, []), [0, ${MAX_INTENT_ACTION_CHARS}]);
        if (!cleanAction) return false;
        let cleanDetail;
        if (typeof detail === 'string') {
          if (detail.length > ${MAX_INTENT_RAW_DETAIL_CHARS}) return false;
          const trimmedDetail = apply(strSlice, apply(strTrim, detail, []), [0, ${MAX_INTENT_DETAIL_CHARS}]);
          if (trimmedDetail) cleanDetail = trimmedDetail;
        } else if (detail !== undefined && detail !== null) {
          try {
            const serialized = apply(jsonStringify, undefined, [detail]);
            if (typeof serialized === 'string') {
              const trimmedDetail = apply(strSlice, apply(strTrim, serialized, []), [0, ${MAX_INTENT_DETAIL_CHARS}]);
              if (trimmedDetail) cleanDetail = trimmedDetail;
            }
          } catch {}
        }
        if (!parentPost || !parentWin) return false;
        try {
          const payload = cleanDetail !== undefined
            ? { type: 'superspace-intent', token: TOKEN, action: cleanAction, detail: cleanDetail }
            : { type: 'superspace-intent', token: TOKEN, action: cleanAction };
          apply(parentPost, parentWin, [payload, '*']);
          return true;
        } catch {
          return false;
        }
      },
      writable: false,
      configurable: false,
    });
  } catch {}
  const SAFE_KEY = /^--[a-z0-9-]+$/i;
  const SAFE_VAL = /^[#a-zA-Z0-9(),.%\\s/+_-]{1,120}$/;
  const LIGHT_CHARTS = ['#0071e3', '#248a3d', '#c96a00', '#8944ab', '#d70015', '#007aff'];
  const DARK_CHARTS = ['#0a84ff', '#30d158', '#ff9f0a', '#bf5af2', '#ff375f', '#64d2ff'];
  window.addEventListener('message', (e) => {
    if (e.source !== window.parent) return;
    const d = e.data;
    if (!d || typeof d !== 'object' || d.type !== 'superspace-theme') return;
    const root = document.documentElement;
    const nextScheme = d.scheme === 'dark' ? 'dark' : 'light';
    root.dataset.theme = nextScheme;
    root.style.colorScheme = nextScheme;
    const charts = nextScheme === 'dark' ? DARK_CHARTS : LIGHT_CHARTS;
    for (let i = 0; i < charts.length; i++) root.style.setProperty('--chart-' + (i + 1), charts[i]);
    if (d.vars && typeof d.vars === 'object') {
      for (const [k, v] of Object.entries(d.vars)) {
        if (typeof v === 'string' && SAFE_KEY.test(k) && SAFE_VAL.test(v.trim())) {
          root.style.setProperty(k, v.trim());
        }
      }
    }
  });
  let raf = 0;
  let lastH = 0;
  const measureAndPost = () => {
    raf = 0;
    const el = document.getElementById('sp-root') || document.body || document.documentElement;
    if (!el) return;
    const rectH = el.getBoundingClientRect ? el.getBoundingClientRect().height : 0;
    const scrollH = el.scrollHeight || 0;
    const h = Math.ceil(Math.max(rectH, scrollH));
    if (h > 0 && h !== lastH) {
      lastH = h;
      try { window.parent.postMessage({ type: 'superspace-height', token: TOKEN, height: h }, '*'); } catch {}
    }
  };
  const schedule = () => { if (!raf) raf = requestAnimationFrame(measureAndPost); };
  const start = () => {
    const target = document.getElementById('sp-root') || document.body || document.documentElement;
    if (typeof ResizeObserver === 'function' && target) {
      const ro = new ResizeObserver(schedule);
      ro.observe(target);
      if (document.body && document.body !== target) ro.observe(document.body);
    }
    schedule();
  };
  if (document.readyState === 'loading') document.addEventListener('DOMContentLoaded', start, { once: true });
  else start();
  window.addEventListener('load', schedule, { once: true });
})();`;

  return `<!doctype html>
<html data-theme="${normScheme}">
<head>
<meta charset="utf-8">
<meta http-equiv="Content-Security-Policy" content="${INTERACTIVE_SANDBOX_CSP}">
<meta name="referrer" content="no-referrer">
<style>
:root {
  color-scheme: ${normScheme};
${chartPaletteVars(normScheme)}
${varsCss}
}
${buildObsidianKitCss(normScheme)}
#sp-root {
  padding: 16px 18px;
}
</style>
</head>
<body>
<script>${bootstrap}</script>
<div id="sp-root" class="sp-root">${safeHtml}</div>
</body>
</html>`;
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
