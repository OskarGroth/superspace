// Quiet Obsidian Sci-Fi Design Kit for sandboxed Superspace artifacts & widgets.
// Zero-network, self-contained CSS injected into `buildSandboxedDocument` and
// `buildInteractiveDocument` so every agent-generated HTML/SVG/JS surface inherits
// one cohesive Ex Machina / visionOS / Teenage Engineering operating-system language.

const DARK_TOKENS = `  --ss-bg: #0a0c10;
  --ss-surface: rgba(255, 255, 255, 0.032);
  --ss-surface-2: rgba(255, 255, 255, 0.055);
  --ss-hairline: rgba(255, 255, 255, 0.08);
  --ss-hairline-strong: rgba(255, 255, 255, 0.16);
  --ss-text: #f2f4f8;
  --ss-text-2: rgba(242, 244, 248, 0.72);
  --ss-muted: rgba(242, 244, 248, 0.48);
  --ss-accent: #7ea6ff;
  --ss-amber: #f5b860;
  --ss-good: #4ade80;
  --ss-bad: #f87171;
  --ss-accent-soft: rgba(126, 166, 255, 0.13);
  --ss-amber-soft: rgba(245, 184, 96, 0.14);
  --ss-good-soft: rgba(74, 222, 128, 0.13);
  --ss-bad-soft: rgba(248, 113, 113, 0.14);
  --ss-bar-track: rgba(255, 255, 255, 0.075);
  --ss-control-bg: rgba(255, 255, 255, 0.045);
  --ss-control-hover: rgba(255, 255, 255, 0.09);
  --ss-scroll-thumb: rgba(255, 255, 255, 0.16);`;

const LIGHT_TOKENS = `  --ss-bg: #f8f9fb;
  --ss-surface: rgba(15, 23, 42, 0.03);
  --ss-surface-2: rgba(15, 23, 42, 0.055);
  --ss-hairline: rgba(15, 23, 42, 0.09);
  --ss-hairline-strong: rgba(15, 23, 42, 0.18);
  --ss-text: #111827;
  --ss-text-2: rgba(17, 24, 39, 0.72);
  --ss-muted: rgba(17, 24, 39, 0.52);
  --ss-accent: #0071e3;
  --ss-amber: #c96a00;
  --ss-good: #1d7a37;
  --ss-bad: #c0362c;
  --ss-accent-soft: rgba(0, 113, 227, 0.1);
  --ss-amber-soft: rgba(201, 106, 0, 0.12);
  --ss-good-soft: rgba(29, 122, 55, 0.11);
  --ss-bad-soft: rgba(192, 54, 44, 0.11);
  --ss-bar-track: rgba(15, 23, 42, 0.08);
  --ss-control-bg: rgba(15, 23, 42, 0.04);
  --ss-control-hover: rgba(15, 23, 42, 0.085);
  --ss-scroll-thumb: rgba(15, 23, 42, 0.18);`;

const FONT_TOKENS = `  --ss-sans: -apple-system, BlinkMacSystemFont, "SF Pro Text", "SF Pro Display", system-ui, sans-serif;
  --ss-mono: ui-monospace, "SF Mono", SFMono-Regular, Menlo, Monaco, Consolas, monospace;`;

const KIT_RULES = `
* {
  box-sizing: border-box;
}

html, body {
  margin: 0;
  padding: 0;
  background: transparent;
  color: var(--ss-text);
  font: 13.5px/1.52 var(--ss-sans);
  letter-spacing: -0.01em;
  -webkit-font-smoothing: antialiased;
  -moz-osx-font-smoothing: grayscale;
  scrollbar-width: thin;
  scrollbar-color: var(--ss-scroll-thumb) transparent;
}

::-webkit-scrollbar {
  width: 6px;
  height: 6px;
}

::-webkit-scrollbar-track {
  background: transparent;
}

::-webkit-scrollbar-thumb {
  background: var(--ss-scroll-thumb);
  border-radius: 999px;
}

h1, h2, h3, h4 {
  margin: 0 0 8px;
  font-weight: 600;
  letter-spacing: -0.02em;
  color: var(--ss-text);
  line-height: 1.28;
}

h1 { font-size: 19px; }
h2 { font-size: 15.5px; }
h3 { font-size: 13.5px; }
h4 { font-size: 12.5px; color: var(--ss-text-2); }

p {
  margin: 0 0 10px;
  color: var(--ss-text-2);
}

code, pre, .ss-mono {
  font-family: var(--ss-mono);
  font-variant-numeric: tabular-nums;
}

code {
  font-size: 12px;
  padding: 1px 5px;
  border-radius: 5px;
  background: var(--ss-surface-2);
  color: var(--ss-text);
}

pre {
  margin: 0;
  padding: 10px 12px;
  border-radius: 10px;
  border: 0.5px solid var(--ss-hairline);
  background: var(--ss-surface);
  font-size: 12px;
  line-height: 1.5;
  overflow: auto;
}

pre code {
  padding: 0;
  background: transparent;
}

canvas, svg {
  max-width: 100%;
  display: block;
}

svg {
  height: auto;
}

/* ---- Layout primitives ---- */

.ss-stack {
  display: flex;
  flex-direction: column;
  gap: 14px;
}

.ss-row,
.row {
  display: flex;
  align-items: center;
  gap: 8px;
  flex-wrap: wrap;
}

.ss-grid,
.grid {
  display: grid;
  grid-template-columns: repeat(auto-fit, minmax(140px, 1fr));
  gap: 12px;
}

.ss-grid-2 {
  display: grid;
  grid-template-columns: repeat(2, minmax(0, 1fr));
  gap: 12px;
}

.ss-grid-3 {
  display: grid;
  grid-template-columns: repeat(3, minmax(0, 1fr));
  gap: 12px;
}

.ss-divider {
  height: 0.5px;
  width: 100%;
  border: 0;
  margin: 4px 0;
  background: var(--ss-hairline);
}

/* ---- Precision panels & telemetry (open hairline bands — zero boxed mini-dashboard chrome) ---- */

.ss-panel,
.card {
  background: transparent;
  border: none;
  border-top: 0.5px solid var(--ss-hairline);
  border-radius: 0;
  padding: 12px 0;
}

.ss-metric {
  display: flex;
  flex-direction: column;
  gap: 4px;
  min-width: 0;
}

.ss-label {
  font-size: 12px;
  font-weight: 500;
  letter-spacing: -0.01em;
  color: var(--ss-muted);
  line-height: 1.35;
}

.ss-value {
  font-size: 22px;
  font-weight: 600;
  letter-spacing: -0.025em;
  font-variant-numeric: tabular-nums;
  color: var(--ss-text);
  line-height: 1.2;
}

.ss-delta {
  display: inline-flex;
  align-items: center;
  gap: 4px;
  font-size: 11.5px;
  font-weight: 500;
  font-variant-numeric: tabular-nums;
  color: var(--ss-muted);
}

.ss-delta.is-good { color: var(--ss-good); }
.ss-delta.is-warn { color: var(--ss-amber); }
.ss-delta.is-bad { color: var(--ss-bad); }
.ss-delta.is-accent { color: var(--ss-accent); }

/* ---- Pills, status dots & buttons ---- */

.ss-pill,
.badge {
  display: inline-flex;
  align-items: center;
  gap: 5px;
  padding: 2px 9px;
  border-radius: 999px;
  border: 0.5px solid var(--ss-hairline);
  background: var(--ss-surface-2);
  color: var(--ss-text-2);
  font-size: 11px;
  font-weight: 500;
  letter-spacing: 0.01em;
  line-height: 1.5;
  font-variant-numeric: tabular-nums;
}

.ss-pill.is-good {
  background: var(--ss-good-soft);
  border-color: transparent;
  color: var(--ss-good);
}

.ss-pill.is-warn {
  background: var(--ss-amber-soft);
  border-color: transparent;
  color: var(--ss-amber);
}

.ss-pill.is-bad {
  background: var(--ss-bad-soft);
  border-color: transparent;
  color: var(--ss-bad);
}

.ss-pill.is-accent {
  background: var(--ss-accent-soft);
  border-color: transparent;
  color: var(--ss-accent);
}

.ss-dot {
  display: inline-block;
  width: 6px;
  height: 6px;
  border-radius: 999px;
  flex-shrink: 0;
  background: var(--ss-muted);
}

.ss-dot.is-good { background: var(--ss-good); }
.ss-dot.is-warn { background: var(--ss-amber); }
.ss-dot.is-bad { background: var(--ss-bad); }
.ss-dot.is-accent { background: var(--ss-accent); }

button,
.ss-btn {
  display: inline-flex;
  align-items: center;
  justify-content: center;
  gap: 6px;
  font: inherit;
  font-size: 12.5px;
  font-weight: 500;
  letter-spacing: -0.01em;
  color: var(--ss-text);
  background: var(--ss-control-bg);
  border: 0.5px solid var(--ss-hairline-strong);
  border-radius: 999px;
  padding: 5px 13px;
  cursor: pointer;
  transition: background 140ms ease, border-color 140ms ease, color 140ms ease, opacity 140ms ease;
}

button:hover:not(:disabled),
.ss-btn:hover:not(:disabled) {
  background: var(--ss-control-hover);
  border-color: var(--ss-hairline-strong);
}

button:active:not(:disabled),
.ss-btn:active:not(:disabled) {
  opacity: 0.86;
}

button:disabled,
.ss-btn:disabled {
  opacity: 0.42;
  cursor: default;
}

button.primary,
.ss-btn.is-primary {
  background: var(--ss-text);
  border-color: transparent;
  color: #0a0c10;
  font-weight: 550;
}

:root[data-theme="light"] button.primary,
:root[data-theme="light"] .ss-btn.is-primary {
  background: #111827;
  color: #ffffff;
}

button.primary:hover:not(:disabled),
.ss-btn.is-primary:hover:not(:disabled) {
  background: var(--ss-text);
  opacity: 0.88;
}

/* ---- Native inputs & controls ---- */

input,
select,
textarea {
  font: inherit;
  font-size: 13px;
  color: var(--ss-text);
  background: var(--ss-surface);
  border: 0.5px solid var(--ss-hairline-strong);
  border-radius: 8px;
  padding: 6px 10px;
  transition: border-color 140ms ease, background 140ms ease;
}

input::placeholder,
textarea::placeholder {
  color: var(--ss-muted);
}

input:hover:not(:disabled),
select:hover:not(:disabled),
textarea:hover:not(:disabled) {
  background: var(--ss-surface-2);
}

input[type="range"] {
  padding: 0;
  border: 0;
  background: transparent;
  accent-color: var(--ss-text);
  cursor: pointer;
}

input:focus-visible,
select:focus-visible,
textarea:focus-visible,
button:focus-visible,
.ss-btn:focus-visible {
  outline: 1.5px solid var(--ss-accent);
  outline-offset: 2px;
}

/* ---- Telemetry bars ---- */

.ss-bar {
  position: relative;
  width: 100%;
  height: 5px;
  border-radius: 999px;
  background: var(--ss-bar-track);
  overflow: hidden;
}

.ss-bar-fill {
  height: 100%;
  border-radius: 999px;
  background: var(--ss-accent);
  transition: width 240ms cubic-bezier(0.22, 1, 0.36, 1);
}

.ss-bar-fill.is-good { background: var(--ss-good); }
.ss-bar-fill.is-warn { background: var(--ss-amber); }
.ss-bar-fill.is-bad { background: var(--ss-bad); }
.ss-bar-fill.is-accent { background: var(--ss-accent); }

/* ---- Tables, specs & callouts ---- */

table,
.ss-table {
  border-collapse: collapse;
  width: 100%;
  font-size: 12.5px;
  font-variant-numeric: tabular-nums;
}

th,
td,
.ss-table th,
.ss-table td {
  padding: 8px 10px;
  text-align: left;
  border-bottom: 0.5px solid var(--ss-hairline);
}

th,
.ss-table th {
  font-size: 12px;
  font-weight: 500;
  letter-spacing: -0.01em;
  color: var(--ss-muted);
  border-bottom-color: var(--ss-hairline-strong);
}

tbody tr:last-child td,
.ss-table tbody tr:last-child td {
  border-bottom-color: transparent;
}

.ss-kv {
  display: grid;
  grid-template-columns: minmax(96px, auto) minmax(0, 1fr);
  column-gap: 16px;
  row-gap: 0;
  font-size: 12.5px;
}

.ss-kv > * {
  padding: 7px 0;
  border-bottom: 0.5px solid var(--ss-hairline);
}

.ss-kv > :nth-child(odd) {
  color: var(--ss-muted);
  font-weight: 500;
}

.ss-kv > :nth-child(even) {
  color: var(--ss-text);
  font-variant-numeric: tabular-nums;
  word-break: break-word;
}

.ss-callout {
  padding: 10px 14px;
  border-left: 2px solid var(--ss-hairline-strong);
  border-radius: 0 8px 8px 0;
  background: var(--ss-surface);
  color: var(--ss-text-2);
  font-size: 13px;
  line-height: 1.5;
}

.ss-callout.is-accent {
  border-left-color: var(--ss-accent);
  background: var(--ss-accent-soft);
}

.ss-callout.is-warn {
  border-left-color: var(--ss-amber);
  background: var(--ss-amber-soft);
}

.ss-callout.is-bad {
  border-left-color: var(--ss-bad);
  background: var(--ss-bad-soft);
}

.ss-callout.is-good {
  border-left-color: var(--ss-good);
  background: var(--ss-good-soft);
}

@media (prefers-reduced-motion: reduce) {
  *,
  *::before,
  *::after {
    animation-duration: 0.01ms !important;
    animation-iteration-count: 1 !important;
    transition-duration: 0.01ms !important;
    scroll-behavior: auto !important;
  }
}`;

const KIT_LAYER_END = `
}`;

/**
 * Returns ONLY the optional `--ss-*` CSS custom property declarations for `appearance: "custom"`
 * canvases — zero resets, zero base element rules, and zero forced color-scheme so custom
 * landing pages, brand mockups, or games have a clean authored canvas while still being able
 * to reference Superspace tokens if they choose to.
 */
export function buildObsidianTokensCss(scheme: 'light' | 'dark'): string {
  const initialTokens = scheme === 'light' ? LIGHT_TOKENS : DARK_TOKENS;
  return `:root {
${initialTokens}
${FONT_TOKENS}
}

:root[data-theme="dark"] {
${DARK_TOKENS}
}

:root[data-theme="light"] {
${LIGHT_TOKENS}
}`;
}

/**
 * Returns the complete zero-network Quiet Obsidian Design Kit stylesheet for `appearance: "system"`
 * artifacts & widgets, wrapped in `@layer superspace-kit` (with zero `!important` inside the layer)
 * so any normal unlayered author `<style>` overrides the kit cleanly without specificity wars.
 */
export function buildObsidianKitCss(scheme: 'light' | 'dark', extraLayerCss = ''): string {
  const tokens = buildObsidianTokensCss(scheme);
  const splitIdx = KIT_RULES.indexOf('@media (prefers-reduced-motion: reduce)');
  const layeredRules = splitIdx >= 0 ? KIT_RULES.slice(0, splitIdx).trimEnd() : KIT_RULES;
  const reducedMotion = splitIdx >= 0 ? KIT_RULES.slice(splitIdx) : '';
  return `${tokens}

@layer superspace-kit {
${layeredRules}
${extraLayerCss}${KIT_LAYER_END}

${reducedMotion}`;
}
