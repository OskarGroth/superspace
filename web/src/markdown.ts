// Markdown from session content → safe HTML. Transcripts are untrusted: raw HTML in them
// is dropped, the result is always sanitised, remote images are never loaded, and links
// open in a new tab without a referrer. Code blocks are highlighted by Shiki afterwards.

import { unified } from 'unified';
import remarkParse from 'remark-parse';
import remarkGfm from 'remark-gfm';
import remarkRehype from 'remark-rehype';
import rehypeSanitize, { defaultSchema } from 'rehype-sanitize';
import rehypeStringify from 'rehype-stringify';
import { visit } from 'unist-util-visit';
import type { Element, Root } from 'hast';

function hasControlChar(s: string): boolean {
  for (let i = 0; i < s.length; i++) {
    const c = s.charCodeAt(i);
    if (c <= 0x1f || c === 0x7f) return true;
  }
  return false;
}

/** Parses a safe workspace-relative markdown link (e.g. `web/src/App.tsx#L10-L20`) into `path:10-20`, or undefined. */
export function parseSafeRelativeFileHref(raw: string): string | undefined {
  if (!raw || raw.length > 1024 || raw.startsWith('#') || raw.startsWith('/') || raw.startsWith('//')) return undefined;
  // Reject any URL scheme (http:, https:, mailto:, javascript:, file:, etc.).
  if (/^[a-z][a-z0-9+.-]*:/i.test(raw)) return undefined;
  let pathPart = raw;
  let hashPart = '';
  const hashIdx = pathPart.indexOf('#');
  if (hashIdx >= 0) {
    hashPart = pathPart.slice(hashIdx + 1);
    pathPart = pathPart.slice(0, hashIdx);
  }
  const qIdx = pathPart.indexOf('?');
  if (qIdx >= 0) pathPart = pathPart.slice(0, qIdx);
  try {
    pathPart = decodeURIComponent(pathPart);
  } catch {
    return undefined;
  }
  if (pathPart.startsWith('./')) pathPart = pathPart.slice(2);
  if (!pathPart || pathPart.startsWith('/') || pathPart.includes('\\') || hasControlChar(pathPart)) return undefined;
  const segments = pathPart.split('/');
  if (segments.some((s) => !s || s === '.' || s === '..')) return undefined;
  const last = segments[segments.length - 1] ?? '';
  const lineMatch = /^L(\d+)(?:-L?(\d+))?$/i.exec(hashPart);
  const looksLikeFile = /\.[a-z0-9]{1,10}$/i.test(last) || last === 'Dockerfile' || last === 'Makefile';
  if (!looksLikeFile && !lineMatch) return undefined;
  if (lineMatch) {
    const start = lineMatch[1];
    const end = lineMatch[2];
    return end ? `${pathPart}:${start}-${end}` : `${pathPart}:${start}`;
  }
  return pathPart;
}

/**
 * Resolves a clicked file chip target (`path[:start[-end]]`) against a session's `cwd` into
 * a safe session-relative workspace path + optional 1-based line range. Returns `undefined`
 * if the path is outside `sessionCwd` or contains traversal/control characters.
 */
export function parseFileChipTarget(
  target: string,
  sessionCwd?: string,
): { path: string; startLine?: number; endLine?: number } | undefined {
  if (!target || target.length > 1024 || hasControlChar(target)) return undefined;
  let rawPath = target.trim();
  let startLine: number | undefined;
  let endLine: number | undefined;
  const lineMatch = /:(\d+)(?:-(\d+))?$/.exec(rawPath);
  if (lineMatch) {
    const s = Number.parseInt(lineMatch[1]!, 10);
    const e = lineMatch[2] ? Number.parseInt(lineMatch[2], 10) : s;
    if (Number.isInteger(s) && s >= 1 && s <= 1_000_000) {
      startLine = s;
      endLine = Number.isInteger(e) && e >= s && e <= 1_000_000 ? e : s;
      rawPath = rawPath.slice(0, lineMatch.index);
    }
  }
  if (!rawPath || rawPath.includes('\\')) return undefined;
  let relPath = rawPath;
  if (rawPath.startsWith('/')) {
    if (!sessionCwd) return undefined;
    const normCwd = sessionCwd.length > 1 && sessionCwd.endsWith('/') ? sessionCwd.slice(0, -1) : sessionCwd;
    if (!rawPath.startsWith(normCwd + '/')) return undefined;
    relPath = rawPath.slice(normCwd.length + 1);
  } else if (relPath.startsWith('./')) {
    relPath = relPath.slice(2);
  }
  const segs = relPath.split('/');
  if (!segs.length || segs.some((s) => !s || s === '.' || s === '..')) return undefined;
  return {
    path: segs.join('/'),
    ...(startLine ? { startLine } : {}),
    ...(endLine ? { endLine } : {}),
  };
}

/** Parses a `file:///path#L10-L20` href into a clean copy target (`path:10-20`), or undefined if invalid. */
export function parseSafeFileHref(raw: string): string | undefined {
  if (!raw.startsWith('file://') || raw.length > 1024) return undefined;
  let pathPart = raw.slice('file://'.length);
  let hashPart = '';
  const hashIdx = pathPart.indexOf('#');
  if (hashIdx >= 0) {
    hashPart = pathPart.slice(hashIdx + 1);
    pathPart = pathPart.slice(0, hashIdx);
  }
  try {
    pathPart = decodeURIComponent(pathPart);
  } catch {
    return undefined;
  }
  if (!pathPart.startsWith('/') || pathPart.startsWith('//') || hasControlChar(pathPart)) return undefined;
  const lineMatch = /^L(\d+)(?:-L?(\d+))?$/i.exec(hashPart);
  if (lineMatch) {
    const start = lineMatch[1];
    const end = lineMatch[2];
    return end ? `${pathPart}:${start}-${end}` : `${pathPart}:${start}`;
  }
  return pathPart;
}

const sanitizeSchema = {
  ...defaultSchema,
  protocols: {
    ...defaultSchema.protocols,
    // Allow `file` strictly into post-sanitize `presentation()`, which immediately replaces every
    // `file://` anchor with a non-navigating copy chip (zero `file://` hrefs remain in the DOM).
    href: [...(defaultSchema.protocols?.href ?? ['http', 'https', 'mailto']), 'file'],
  },
};

/** Our rules, applied after sanitising (so the attributes they add are our own). */
function presentation() {
  return (tree: Root) => {
    visit(tree, 'element', (node: Element, index, parent) => {
      if (node.tagName === 'a') {
        const href = typeof node.properties?.href === 'string' ? node.properties.href.trim() : '';
        if (!href && parent && index !== undefined) {
          // Links whose href was stripped by rehypeSanitize (e.g. disallowed protocol): render as plain text span.
          parent.children[index] = {
            type: 'element',
            tagName: 'span',
            properties: {},
            children: node.children,
          };
          return;
        }
        if (/^file:/i.test(href) && parent && index !== undefined) {
          const copyTarget = parseSafeFileHref(href);
          if (copyTarget) {
            parent.children[index] = {
              type: 'element',
              tagName: 'button',
              properties: {
                type: 'button',
                className: ['md-file-chip'],
                dataFileCopy: copyTarget,
                title: `Open file: ${copyTarget}`,
              },
              children: node.children,
            };
          } else {
            // Any other file-scheme URI (uppercase, relative, UNC, control chars): strip to plain span so zero file: href survives.
            parent.children[index] = {
              type: 'element',
              tagName: 'span',
              properties: {},
              children: node.children,
            };
          }
          return;
        }
        const relTarget = parent && index !== undefined ? parseSafeRelativeFileHref(href) : undefined;
        if (relTarget && parent && index !== undefined) {
          parent.children[index] = {
            type: 'element',
            tagName: 'button',
            properties: {
              type: 'button',
              className: ['md-file-chip'],
              dataFileCopy: relTarget,
              title: `Open file: ${relTarget}`,
            },
            children: node.children,
          };
          return;
        }
        node.properties = { ...node.properties, target: '_blank', rel: ['noreferrer', 'noopener'] };
      } else if (node.tagName === 'img' && parent && index !== undefined) {
        const alt = typeof node.properties?.alt === 'string' ? node.properties.alt : '';
        parent.children[index] = { type: 'element', tagName: 'span', properties: { className: ['muted'] }, children: [{ type: 'text', value: `[image${alt ? `: ${alt}` : ''}]` }] };
      } else if (node.tagName === 'code' && parent?.type === 'element' && parent.tagName !== 'pre') {
        node.properties = { ...node.properties, className: ['inline-code'] };
      } else if (node.tagName === 'pre') {
        node.properties = { ...node.properties, className: ['code-block'] };
      }
    });
  };
}

const processor = unified().use(remarkParse).use(remarkGfm).use(remarkRehype).use(rehypeSanitize, sanitizeSchema).use(presentation).use(rehypeStringify);

export function markdownToHtml(text: string): string {
  return String(processor.processSync(text));
}

// Shiki loads on first use and highlights each code block once.
const highlighted = new Map<string, string>();
let shiki: Promise<typeof import('shiki')> | undefined;

const EXT_TO_LANG: Record<string, string> = {
  ts: 'typescript',
  mts: 'typescript',
  cts: 'typescript',
  tsx: 'tsx',
  js: 'javascript',
  mjs: 'javascript',
  cjs: 'javascript',
  jsx: 'jsx',
  json: 'json',
  jsonc: 'jsonc',
  css: 'css',
  scss: 'scss',
  html: 'html',
  htm: 'html',
  xml: 'xml',
  svg: 'xml',
  md: 'markdown',
  mdx: 'mdx',
  py: 'python',
  rs: 'rust',
  go: 'go',
  swift: 'swift',
  kt: 'kotlin',
  java: 'java',
  c: 'c',
  h: 'c',
  cpp: 'cpp',
  cc: 'cpp',
  hpp: 'cpp',
  cs: 'csharp',
  rb: 'ruby',
  php: 'php',
  sh: 'bash',
  bash: 'bash',
  zsh: 'bash',
  fish: 'fish',
  sql: 'sql',
  yml: 'yaml',
  yaml: 'yaml',
  toml: 'toml',
  ini: 'ini',
  dockerfile: 'dockerfile',
  graphql: 'graphql',
  gql: 'graphql',
  vue: 'vue',
  svelte: 'svelte',
  astro: 'astro',
  lua: 'lua',
  zig: 'zig',
  nix: 'nix',
};

export function langFromPath(path: string): string {
  const base = path.slice(path.lastIndexOf('/') + 1).toLowerCase();
  if (base === 'dockerfile') return 'dockerfile';
  if (base === 'makefile') return 'makefile';
  const dot = base.lastIndexOf('.');
  if (dot < 0) return 'text';
  return EXT_TO_LANG[base.slice(dot + 1)] ?? 'text';
}

/** Highlights a full source file with Shiki (cached by lang+content; returns undefined for oversized files). */
export async function highlightFileCode(text: string, path: string): Promise<string | undefined> {
  if (text.length > 120_000) return undefined;
  const lang = langFromPath(path);
  const key = `file\0${lang}\0${text}`;
  const cached = highlighted.get(key);
  if (cached) return cached;
  shiki ??= import('shiki');
  const { codeToHtml, bundledLanguages } = await shiki;
  const html = await codeToHtml(text, {
    lang: lang in bundledLanguages ? lang : 'text',
    themes: { light: 'github-light', dark: 'github-dark' },
    defaultColor: false,
  });
  if (highlighted.size > 200) highlighted.clear();
  highlighted.set(key, html);
  return html;
}

/** Replaces each `pre > code` block in `root` with Shiki's highlighted version, when it lands. */
export function highlightCode(root: HTMLElement, isCurrent: () => boolean): void {
  for (const pre of root.querySelectorAll('pre.code-block')) {
    const code = pre.querySelector('code');
    const text = (code?.textContent ?? '').replace(/\n$/, '');
    if (!code || text.length > 50_000) continue;
    const lang = /language-([\w+-]+)/.exec(code.className)?.[1] ?? 'text';
    const key = `${lang}\0${text}`;
    const swap = (html: string) => {
      if (!isCurrent() || !pre.isConnected) return;
      const wrap = document.createElement('div');
      wrap.className = 'shiki-wrap';
      wrap.innerHTML = html; // Shiki's own output, built from escaped text.
      pre.replaceWith(wrap);
    };
    const cached = highlighted.get(key);
    if (cached) {
      swap(cached);
      continue;
    }
    shiki ??= import('shiki');
    shiki
      .then(async ({ codeToHtml, bundledLanguages }) => {
        const html = await codeToHtml(text, {
          lang: lang in bundledLanguages ? lang : 'text',
          themes: { light: 'github-light', dark: 'github-dark' },
          defaultColor: false,
        });
        highlighted.set(key, html);
        swap(html);
      })
      .catch(() => {});
  }
}
