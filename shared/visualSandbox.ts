// Single-source-of-truth pure-TS sanitizer & document builder for sandboxed visual artifacts.
// Shared identically between the Solid 2 web UI (`web/src/sandbox.ts`) and the native macOS
// Electron OSR helper (`apps/macos/osr-helper/visual-sandbox.mjs`, bundled via rolldown).
//
// Security boundaries (enforced identically for BOTH `appearance: "system"` and `appearance: "custom"`):
// - Static visuals (`interactive: false`) enforce `script-src 'none'` + zero-network CSP + strict
//   parse5 allowlist sanitization (zero scripts, zero event handlers, zero external URLs).
// - Interactive visuals (`interactive: true`) enforce zero-network CSP + Trusted Types `'default'`
//   policy + intrinsic-captured WebRTC/iframe/DOM-sink neutralization BEFORE any author script runs.

import { defaultTreeAdapter, parse, parseFragment, serialize, type DefaultTreeAdapterTypes } from 'parse5';
import { buildObsidianKitCss, buildObsidianTokensCss } from './obsidianKit.ts';
import {
  detectVisualAppearance,
  VISUAL_ASPECT_RATIOS,
  type VisualAppearance,
  type VisualAspectRatio,
  type VisualLintWarning,
} from './types.ts';

export const MAX_VISUAL_BYTES = 256 * 1024;
export const VISUAL_LINT_LARGE_BYTES = 200 * 1024;
export const MAX_INTENT_ACTION_CHARS = 80;
export const MAX_INTENT_DETAIL_CHARS = 600;
export const MAX_INTENT_RAW_ACTION_CHARS = 512;
export const MAX_INTENT_RAW_DETAIL_CHARS = 4096;

const SAFE_CSS_VALUE = /^[#a-zA-Z0-9(),.%\s/+_-]{1,120}$/;
const SAFE_FRAGMENT_REF = /^#[a-zA-Z0-9_-]{1,100}$/;
const SAFE_DATA_IMAGE = /^data:image\/(png|jpeg|jpg|gif|webp);base64,[A-Za-z0-9+/=\s]+$/i;
const SAFE_DATA_MEDIA =
  /^data:(?:image\/(?:png|jpeg|jpg|gif|webp|avif|svg\+xml)|audio\/[a-z0-9.+-]+|video\/[a-z0-9.+-]+|font\/[a-z0-9.+-]+)(?:;[a-z0-9=.+-]+)*,/i;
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

const SVG_URL_ATTRS = new Set(['fill', 'stroke', 'clip-path', 'mask', 'marker-start', 'marker-mid', 'marker-end']);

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

type Parse5Parent = DefaultTreeAdapterTypes.ParentNode;
type Parse5Child = DefaultTreeAdapterTypes.ChildNode;
type Parse5Element = DefaultTreeAdapterTypes.Element;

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
    out = out.replace(/\/\*[\s\S]*?(?:\*\/|$)/g, '');
    out = decodeCssEscapes(out);
    out = out.replace(/<\s*\//g, ' ');
    out = out.replace(/@(?:import|charset|namespace)\b[^;{}]*(?:;|\{[^}]*\})?/gi, '');
    out = out.replace(/(?:-webkit-)?image-set\s*\([^)]*(?:\)|$)/gi, 'none');
    out = out.replace(/url\s*\(([^)]*)(?:\)|$)/gi, (_m, inner: string) => {
      const trimmed = inner.trim().replace(/^(['"])([\s\S]*)\1$/, '$2').trim();
      if (SAFE_FRAGMENT_REF.test(trimmed)) return `url(${trimmed})`;
      if (SAFE_DATA_IMAGE.test(trimmed)) return `url("${trimmed.replace(/\s+/g, '')}")`;
      if (allowBlob && SAFE_BLOB_URL.test(trimmed)) return `url("${trimmed}")`;
      return 'none';
    });
    out = out.replace(/expression\s*\(/gi, 'blocked(');
    out = out.replace(/(?:-moz-binding|behavior)\s*:[^;{}]*/gi, '');
    if (out === prev) break;
  }
  return out;
}

function sanitizeAttrs(
  attrs: Parse5Element['attrs'],
  tag: string,
  ns: string,
): Parse5Element['attrs'] {
  const clean: Parse5Element['attrs'] = [];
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
      if (ns === SVG_NS && SVG_URL_ATTRS.has(name)) {
        clean.push({ ...attr, value: sanitizeCss(attr.value) });
      } else {
        clean.push({ ...attr });
      }
    }
  }
  return clean;
}

function isSafeInteractiveUrl(attrName: string, val: string): boolean {
  const v = val.trim();
  if (!v) return false;
  if (SAFE_FRAGMENT_REF.test(v)) return attrName === 'href' || attrName === 'xlink:href';
  if (attrName === 'src' || attrName === 'poster') {
    return SAFE_DATA_MEDIA.test(v) || SAFE_BLOB_URL.test(v);
  }
  return false;
}

function sanitizeInteractiveAttrs(attrs: Parse5Element['attrs'], ns: string): Parse5Element['attrs'] {
  const cleanAttrs: Parse5Element['attrs'] = [];
  for (const attr of attrs) {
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
  return cleanAttrs;
}

function sanitizeVisualNodes(srcChildren: Parse5Child[]): string {
  const dstRoot = defaultTreeAdapter.createDocumentFragment();
  let nodeCount = 0;

  const stack: { srcChildren: Parse5Child[]; index: number; dstParent: Parse5Parent; depth: number }[] = [
    { srcChildren, index: 0, dstParent: dstRoot, depth: 0 },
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

    if (!allowed) continue;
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

/**
 * Iterative parser-based HTML/SVG/CSS allowlist sanitizer for static visuals (`script-src 'none'`).
 */
export function sanitizeVisualHtml(raw: string): string {
  return sanitizeVisualNodes(parseFragment(raw).childNodes);
}

function sanitizeInteractiveNodes(srcChildren: Parse5Child[]): string {
  const dstRoot = defaultTreeAdapter.createDocumentFragment();
  let nodeCount = 0;

  const stack: { srcChildren: Parse5Child[]; index: number; dstParent: Parse5Parent; depth: number }[] = [
    { srcChildren, index: 0, dstParent: dstRoot, depth: 0 },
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

    if (tag === 'script' && node.attrs.some((a) => a.name.toLowerCase() === 'src')) {
      continue;
    }

    const cleanEl = defaultTreeAdapter.createElement(node.tagName, ns, sanitizeInteractiveAttrs(node.attrs, ns));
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

/**
 * Defensively sanitizes HTML for an interactive artifact (`sandbox="allow-scripts"`, zero-network CSP).
 */
export function sanitizeInteractiveHtml(raw: string): string {
  return sanitizeInteractiveNodes(parseFragment(raw).childNodes);
}

export const SANDBOX_CSP =
  "default-src 'none'; script-src 'none'; style-src 'unsafe-inline'; img-src data:; font-src 'none'; connect-src 'none'; frame-src 'none'; object-src 'none'; form-action 'none'; base-uri 'none';";

export const INTERACTIVE_SANDBOX_CSP =
  "default-src 'none'; script-src 'unsafe-inline'; style-src 'unsafe-inline'; img-src data: blob:; font-src data:; connect-src 'none'; frame-src 'none'; object-src 'none'; form-action 'none'; base-uri 'none'; require-trusted-types-for 'script'; trusted-types default;";

export const SANDBOX_PERMISSIONS_POLICY =
  'camera=(), microphone=(), geolocation=(), usb=(), hid=(), serial=(), clipboard-read=(), display-capture=()';

export interface VisualMetaHints {
  appearance?: VisualAppearance;
  aspectRatio?: VisualAspectRatio;
}

/**
 * Extracts declarative Superspace meta hints from raw authored HTML BEFORE sanitization strips `<meta>` tags:
 * - `<meta name="superspace-theme" content="none">` -> `{ appearance: 'custom' }`
 * - `<meta name="superspace-embed-aspect" content="1:1|4:3|16:9|2:1">` -> `{ aspectRatio }`
 */
export function extractVisualMetaHints(rawHtml: string): VisualMetaHints {
  if (!rawHtml || typeof rawHtml !== 'string') return {};
  const doc = parse(rawHtml);
  const hints: VisualMetaHints = {};
  const stack: Parse5Child[] = [...doc.childNodes];
  let visited = 0;

  while (stack.length > 0 && visited < MAX_HTML_NODES) {
    const node = stack.pop()!;
    visited += 1;
    if (!defaultTreeAdapter.isElementNode(node)) continue;
    const tag = node.tagName.toLowerCase();
    if (tag === 'meta') {
      const nameAttr = node.attrs.find((a) => a.name.toLowerCase() === 'name')?.value.trim().toLowerCase();
      const contentAttr = node.attrs.find((a) => a.name.toLowerCase() === 'content')?.value.trim().toLowerCase();
      if (nameAttr === 'superspace-theme' && contentAttr) {
        if (contentAttr === 'none' || contentAttr === 'custom') {
          hints.appearance = 'custom';
        } else if (contentAttr === 'system') {
          hints.appearance = 'system';
        }
      } else if (nameAttr === 'superspace-embed-aspect' && contentAttr) {
        if ((VISUAL_ASPECT_RATIOS as readonly string[]).includes(contentAttr)) {
          hints.aspectRatio = contentAttr as VisualAspectRatio;
        }
      }
    }
    if (node.childNodes && node.childNodes.length > 0) {
      for (let i = node.childNodes.length - 1; i >= 0; i--) {
        stack.push(node.childNodes[i]!);
      }
    }
  }
  return hints;
}

const LINT_DANGEROUS_TAGS = new Set([
  'iframe',
  'frame',
  'frameset',
  'object',
  'embed',
  'applet',
  'form',
  'base',
  'portal',
]);

const EXTERNAL_URL_RE = /^(?:https?:\/\/|\/\/)/i;
const CSS_EXTERNAL_URL_RE = /url\(\s*['"]?\s*(?:https?:\/\/|\/\/)/i;
const CSS_IMPORT_RE = /@import\b/i;
const NETWORK_API_RE = /\b(?:fetch\s*\(|XMLHttpRequest\b|new\s+WebSocket\b|WebSocket\s*\(|new\s+EventSource\b|EventSource\s*\(|sendBeacon\s*\()/;

/**
 * Produces strictly advisory publish-time lint warnings for authored visual HTML without ever
 * relaxing zero-network CSP, opaque-origin sandboxing, or Trusted Types.
 */
export function lintVisualHtml(rawHtml: string): VisualLintWarning[] {
  if (!rawHtml || typeof rawHtml !== 'string') return [];
  const warnings: VisualLintWarning[] = [];
  const seen = new Set<string>();
  const add = (code: VisualLintWarning['code'], message: string) => {
    const key = `${code}:${message}`;
    if (seen.has(key)) return;
    seen.add(key);
    warnings.push({ code, message });
  };

  const byteLen = new TextEncoder().encode(rawHtml).length;
  if (byteLen > VISUAL_LINT_LARGE_BYTES) {
    const kib = Math.round(byteLen / 1024);
    add('size_large', `Visual payload is ${kib} KiB (over the 200 KiB advisory budget; consider trimming inline data).`);
  }

  const doc = parse(rawHtml);
  const stack: Parse5Child[] = [...doc.childNodes];
  let visited = 0;
  const strippedTagsFound = new Set<string>();
  let foundExternalScript = false;
  let foundExternalStylesheet = false;
  let foundExternalUrl = false;
  let foundNetworkApi = false;

  while (stack.length > 0 && visited < MAX_HTML_NODES) {
    const node = stack.pop()!;
    visited += 1;
    if (!defaultTreeAdapter.isElementNode(node)) continue;
    const tag = node.tagName.toLowerCase();

    if (LINT_DANGEROUS_TAGS.has(tag)) {
      strippedTagsFound.add(`<${tag}>`);
    }

    if (tag === 'script') {
      const src = node.attrs.find((a) => a.name.toLowerCase() === 'src')?.value.trim();
      if (src) {
        foundExternalScript = true;
      } else {
        const js = node.childNodes
          .filter((c) => defaultTreeAdapter.isTextNode(c))
          .map((c) => c.value)
          .join('');
        if (NETWORK_API_RE.test(js)) {
          foundNetworkApi = true;
        }
      }
    } else if (tag === 'link') {
      const rel = node.attrs.find((a) => a.name.toLowerCase() === 'rel')?.value.toLowerCase() ?? '';
      const href = node.attrs.find((a) => a.name.toLowerCase() === 'href')?.value.trim() ?? '';
      if (rel.split(/\s+/).includes('stylesheet') && href) {
        foundExternalStylesheet = true;
      } else if (href && EXTERNAL_URL_RE.test(href)) {
        foundExternalUrl = true;
      }
    } else if (tag === 'style') {
      const css = node.childNodes
        .filter((c) => defaultTreeAdapter.isTextNode(c))
        .map((c) => c.value)
        .join('');
      if (CSS_IMPORT_RE.test(css)) {
        foundExternalStylesheet = true;
      }
      if (CSS_EXTERNAL_URL_RE.test(css)) {
        foundExternalUrl = true;
      }
    }

    for (const attr of node.attrs) {
      const name = attr.name.toLowerCase();
      const val = attr.value.trim();
      if (name === 'style' && CSS_EXTERNAL_URL_RE.test(val)) {
        foundExternalUrl = true;
      } else if (
        (name === 'src' || name === 'poster' || name === 'data' || name === 'background' || name === 'srcset' || (name === 'href' && tag !== 'link')) &&
        EXTERNAL_URL_RE.test(val)
      ) {
        if (!(tag === 'script' && name === 'src')) {
          foundExternalUrl = true;
        }
      } else if (name.startsWith('on') && NETWORK_API_RE.test(val)) {
        foundNetworkApi = true;
      }
    }

    if (node.childNodes && node.childNodes.length > 0) {
      for (let i = node.childNodes.length - 1; i >= 0; i--) {
        stack.push(node.childNodes[i]!);
      }
    }
  }

  if (foundExternalScript) {
    add('external_script', 'External <script src="..."> tags are stripped by Superspace’s zero-network sandbox; inline any needed JS.');
  }
  if (foundExternalStylesheet) {
    add('external_stylesheet', 'External stylesheets (<link rel="stylesheet"> / @import) are blocked in the zero-network sandbox; inline CSS in <style>.');
  }
  if (foundExternalUrl) {
    add('external_url', 'External http(s):// asset URLs are blocked by zero-network CSP; inline SVG or data: URIs instead.');
  }
  if (strippedTagsFound.size > 0) {
    const list = [...strippedTagsFound].sort().join(', ');
    add('stripped_tag', `Disallowed HTML tag(s) (${list}) will be stripped or neutralized by the visual sandbox.`);
  }
  if (foundNetworkApi) {
    add('network_api', 'Inline network APIs (fetch / XMLHttpRequest / WebSocket / EventSource) are blocked by connect-src \'none\'.');
  }

  return warnings;
}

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

function escapeAttrValue(val: string): string {
  return val.replace(/&/g, '&amp;').replace(/"/g, '&quot;').replace(/</g, '&lt;').replace(/>/g, '&gt;');
}

function serializeTagAttrs(attrs: Parse5Element['attrs']): string {
  if (!attrs.length) return '';
  return (
    ' ' +
    attrs
      .filter((a) => /^[a-z][a-z0-9_:-]*$/i.test(a.name))
      .map((a) => `${a.name}="${escapeAttrValue(a.value)}"`)
      .join(' ')
  );
}

/**
 * Extracts and sanitizes `<html>`, `<head>`, and `<body>` parts from a full HTML document
 * so `appearance: "custom"` preserves authored `<html lang/class/style>`, `<head><style>`,
 * and `<body class/style>` cleanly while still running every node through the exact same
 * parse5 sanitizer (never keeping `<meta>`, `<base>`, `<link>`, `<script src>`, or unsafe URLs).
 */
function extractSanitizedFullDocument(
  rawHtml: string,
  interactive: boolean,
): { htmlAttrs: string; headHtml: string; bodyAttrs: string; bodyHtml: string } {
  const doc = parse(rawHtml);
  const htmlEl = doc.childNodes.find(
    (n): n is Parse5Element => defaultTreeAdapter.isElementNode(n) && n.tagName.toLowerCase() === 'html',
  );
  const headEl = htmlEl?.childNodes.find(
    (n): n is Parse5Element => defaultTreeAdapter.isElementNode(n) && n.tagName.toLowerCase() === 'head',
  );
  const bodyEl = htmlEl?.childNodes.find(
    (n): n is Parse5Element => defaultTreeAdapter.isElementNode(n) && n.tagName.toLowerCase() === 'body',
  );

  const filterRootAttrs = (el: Parse5Element | undefined, tag: string): string => {
    if (!el || !el.attrs.length) return '';
    // Keep only safe presentation attributes on <html> and <body> (never event handlers on static visuals).
    const clean = interactive ? sanitizeInteractiveAttrs(el.attrs, HTML_NS) : sanitizeAttrs(el.attrs, tag, HTML_NS);
    return serializeTagAttrs(clean);
  };

  // In `<head>`, preserve only `<style>` (and inline `<script>` when interactive); strip `<meta>`, `<base>`, `<link>`, `<title>`.
  const headChildren = (headEl?.childNodes ?? []).filter((n) => {
    if (!defaultTreeAdapter.isElementNode(n)) return false;
    const t = n.tagName.toLowerCase();
    return t === 'style' || (interactive && t === 'script');
  });
  const headHtml = interactive ? sanitizeInteractiveNodes(headChildren) : sanitizeVisualNodes(headChildren);
  const bodyChildren = bodyEl?.childNodes ?? [];
  const bodyHtml = interactive ? sanitizeInteractiveNodes(bodyChildren) : sanitizeVisualNodes(bodyChildren);

  return {
    htmlAttrs: filterRootAttrs(htmlEl, 'html'),
    headHtml,
    bodyAttrs: filterRootAttrs(bodyEl, 'body'),
    bodyHtml,
  };
}

function buildInteractiveBootstrap(safeToken: string, isCustom: boolean): string {
  return `(() => {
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
  //    Chromium Trusted Types ('default' policy) AND direct HTML/DOM insertion sink wrappers.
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
  const IS_CUSTOM = ${isCustom ? 'true' : 'false'};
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
        if (!parentPost || !parentWin || parentWin === window) return false;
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
  const applyThemePayload = (d) => {
    if (!d || typeof d !== 'object') return;
    const root = document.documentElement;
    const nextScheme = d.scheme === 'dark' ? 'dark' : 'light';
    if (!IS_CUSTOM) {
      root.dataset.theme = nextScheme;
      root.style.colorScheme = nextScheme;
    }
    const charts = nextScheme === 'dark' ? DARK_CHARTS : LIGHT_CHARTS;
    for (let i = 0; i < charts.length; i++) root.style.setProperty('--chart-' + (i + 1), charts[i]);
    if (d.vars && typeof d.vars === 'object') {
      for (const [k, v] of Object.entries(d.vars)) {
        if (typeof v === 'string' && SAFE_KEY.test(k) && SAFE_VAL.test(v.trim())) {
          root.style.setProperty(k, v.trim());
        }
      }
    }
  };
  window.addEventListener('message', (e) => {
    if (e.source !== window.parent) return;
    const d = e.data;
    if (!d || typeof d !== 'object' || d.type !== 'superspace-theme') return;
    applyThemePayload(d);
  });
  let raf = 0;
  let lastH = 0;
  const measureAndPost = () => {
    raf = 0;
    if (!parentPost || !parentWin || parentWin === window) return;
    const el = document.getElementById('sp-root') || document.body || document.documentElement;
    if (!el) return;
    const rectH = el.getBoundingClientRect ? el.getBoundingClientRect().height : 0;
    const scrollH = el.scrollHeight || 0;
    const h = Math.ceil(Math.max(rectH, scrollH));
    if (h > 0 && h !== lastH) {
      lastH = h;
      try { apply(parentPost, parentWin, [{ type: 'superspace-height', token: TOKEN, height: h }, '*']); } catch {}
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
}

/**
 * Builds a complete HTML document for static visuals (`script-src 'none'`, zero-network CSP).
 * Supports both `appearance: "system"` (layered Quiet Obsidian/Nordic Design Kit) and
 * `appearance: "custom"` (clean authored canvas with optional `--ss-*` tokens only).
 */
export function buildSandboxedDocument(
  rawHtml: string,
  themeVars: Record<string, string>,
  colorScheme: 'light' | 'dark' = 'light',
  appearance?: VisualAppearance,
  opts?: { opaqueBackground?: boolean },
): string {
  const scheme = colorScheme === 'dark' ? 'dark' : 'light';
  const resolvedAppearance: VisualAppearance =
    appearance ?? extractVisualMetaHints(rawHtml).appearance ?? detectVisualAppearance(rawHtml);
  const varsCss = serializeThemeVars(themeVars);

  if (resolvedAppearance === 'custom') {
    const isFullDoc = detectVisualAppearance(rawHtml) === 'custom';
    if (isFullDoc) {
      const parts = extractSanitizedFullDocument(rawHtml, false);
      return `<!doctype html>
<html${parts.htmlAttrs}>
<head>
<meta charset="utf-8">
<meta http-equiv="Content-Security-Policy" content="${SANDBOX_CSP}">
<meta name="referrer" content="no-referrer">
<style>
${buildObsidianTokensCss(scheme)}
:root {
${chartPaletteVars(scheme)}
${varsCss}
}
</style>
${parts.headHtml}
</head>
<body${parts.bodyAttrs}>
${parts.bodyHtml}
</body>
</html>`;
    }
    const safeHtml = sanitizeVisualHtml(rawHtml);
    return `<!doctype html>
<html>
<head>
<meta charset="utf-8">
<meta http-equiv="Content-Security-Policy" content="${SANDBOX_CSP}">
<meta name="referrer" content="no-referrer">
<style>
${buildObsidianTokensCss(scheme)}
:root {
${chartPaletteVars(scheme)}
${varsCss}
}
</style>
</head>
<body>
${safeHtml}
</body>
</html>`;
  }

  const safeHtml = sanitizeVisualHtml(rawHtml);
  const extraLayer = [
    opts?.opaqueBackground ? 'html, body { background: var(--ss-bg); }' : '',
    '.sp-root { padding: 14px 16px; }',
  ]
    .filter(Boolean)
    .join('\n');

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
${buildObsidianKitCss(scheme, extraLayer)}
</style>
</head>
<body>
<div class="sp-root">${safeHtml}</div>
</body>
</html>`;
}

/**
 * Builds a complete HTML document for interactive visuals (`allow-scripts`, zero-network CSP,
 * Trusted Types + intrinsic-captured sandbox hardening BEFORE any author script runs).
 * Supports both `appearance: "system"` and `appearance: "custom"`.
 */
export function buildInteractiveDocument(
  rawHtml: string,
  themeVars: Record<string, string>,
  scheme: 'light' | 'dark',
  token: string,
  appearance?: VisualAppearance,
  opts?: { opaqueBackground?: boolean },
): string {
  const normScheme = scheme === 'dark' ? 'dark' : 'light';
  const resolvedAppearance: VisualAppearance =
    appearance ?? extractVisualMetaHints(rawHtml).appearance ?? detectVisualAppearance(rawHtml);
  const safeToken = SAFE_TOKEN_RE.test(token) ? token : 'invalid-token';
  const varsCss = serializeThemeVars(themeVars);
  const bootstrap = buildInteractiveBootstrap(safeToken, resolvedAppearance === 'custom');

  if (resolvedAppearance === 'custom') {
    const isFullDoc = detectVisualAppearance(rawHtml) === 'custom';
    if (isFullDoc) {
      const parts = extractSanitizedFullDocument(rawHtml, true);
      return `<!doctype html>
<html${parts.htmlAttrs}>
<head>
<meta charset="utf-8">
<meta http-equiv="Content-Security-Policy" content="${INTERACTIVE_SANDBOX_CSP}">
<meta name="referrer" content="no-referrer">
<style>
${buildObsidianTokensCss(normScheme)}
:root {
${chartPaletteVars(normScheme)}
${varsCss}
}
</style>
<script>${bootstrap}</script>
${parts.headHtml}
</head>
<body${parts.bodyAttrs}>
${parts.bodyHtml}
</body>
</html>`;
    }
    const safeHtml = sanitizeInteractiveHtml(rawHtml);
    return `<!doctype html>
<html>
<head>
<meta charset="utf-8">
<meta http-equiv="Content-Security-Policy" content="${INTERACTIVE_SANDBOX_CSP}">
<meta name="referrer" content="no-referrer">
<style>
${buildObsidianTokensCss(normScheme)}
:root {
${chartPaletteVars(normScheme)}
${varsCss}
}
</style>
<script>${bootstrap}</script>
</head>
<body>
${safeHtml}
</body>
</html>`;
  }

  const safeHtml = sanitizeInteractiveHtml(rawHtml);
  const extraLayer = [
    opts?.opaqueBackground ? 'html, body { background: var(--ss-bg); }' : '',
    '#sp-root { padding: 16px 18px; }',
  ]
    .filter(Boolean)
    .join('\n');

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
${buildObsidianKitCss(normScheme, extraLayer)}
</style>
</head>
<body>
<script>${bootstrap}</script>
<div id="sp-root" class="sp-root">${safeHtml}</div>
</body>
</html>`;
}

export interface BuildVisualDocumentOptions {
  rawHtml: string;
  interactive?: boolean;
  appearance?: VisualAppearance;
  scheme: 'light' | 'dark';
  themeVars?: Record<string, string>;
  token?: string;
  opaqueBackground?: boolean;
}

/** Unified entry point used by both web and the native macOS OSR helper. */
export function buildVisualDocument(opts: BuildVisualDocumentOptions): {
  html: string;
  csp: string;
  appearance: VisualAppearance;
  interactive: boolean;
} {
  const interactive = opts.interactive === true;
  const appearance: VisualAppearance =
    opts.appearance ?? extractVisualMetaHints(opts.rawHtml).appearance ?? detectVisualAppearance(opts.rawHtml);
  const themeVars = opts.themeVars ?? {};
  const html = interactive
    ? buildInteractiveDocument(
        opts.rawHtml,
        themeVars,
        opts.scheme,
        opts.token ?? 'macos-osr-visual',
        appearance,
        { opaqueBackground: opts.opaqueBackground },
      )
    : buildSandboxedDocument(opts.rawHtml, themeVars, opts.scheme, appearance, {
        opaqueBackground: opts.opaqueBackground,
      });
  return {
    html,
    csp: interactive ? INTERACTIVE_SANDBOX_CSP : SANDBOX_CSP,
    appearance,
    interactive,
  };
}
