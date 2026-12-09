// Renderers for `extension` entries: things a session shows that aren't messages or tool
// calls (a chart, a preview, a table an agent made). Kept pure TypeScript (no JSX imports) so
// host/Node tests can import `rows.ts` cleanly; UI startup registers built-in TSX renderers
// via `registerExtension(...)` (see `web/src/main.tsx` and `web/src/SandboxFrame.tsx`).
//
// Security boundary (AGENTS.md & docs/SECURITY.md): any agent-generated HTML runs inside an
// opaque-origin `<iframe sandbox="">` (zero scripts, zero same-origin, strict CSP) with zero
// access to Superspace's storage, pairing key, DOM, or external network.

import type { JSX } from '@solidjs/web';

export type ExtensionRenderer = (data: unknown) => JSX.Element;

export const extensionRenderers = new Map<string, ExtensionRenderer>();

export function registerExtension(name: string, renderer: ExtensionRenderer): void {
  extensionRenderers.set(name, renderer);
}

/** Whether an entry of this extension can be shown. */
export const canRender = (extension: string) => extensionRenderers.has(extension);
