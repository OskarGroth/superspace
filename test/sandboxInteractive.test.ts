import { createContext, runInContext } from 'node:vm';
import { describe, expect, it } from 'vitest';
import { defaultTreeAdapter, parse } from 'parse5';
import {
  buildInteractiveDocument,
  buildSandboxedDocument,
  INTERACTIVE_SANDBOX_CSP,
  MAX_VISUAL_BYTES,
  renderMermaidSvg,
  sanitizeInteractiveHtml,
  splitVisualBlocks,
} from '../web/src/sandbox.ts';

describe('Interactive sandboxed artifacts & Mermaid blocks', () => {
  it('splits superspace-app, html-preview, mermaid, and static visual fences cleanly', () => {
    const md = [
      'Interactive widget:',
      '```superspace-app title="Counter" height="360"',
      '<button id="b">0</button><script>b.onclick=()=>b.textContent++</script>',
      '```',
      '',
      'HTML preview:',
      '```html-preview title="Demo"',
      '<canvas id="c" width="120" height="60"></canvas>',
      '```',
      '',
      'Diagram:',
      '```mermaid title="Flow" height="300"',
      'flowchart TD',
      '  A[Start] --> B[End]',
      '```',
      '',
      'Static visual:',
      '```superspace-ui',
      '<div>Static</div>',
      '```',
    ].join('\n');

    const segs = splitVisualBlocks(md);
    const nonMd = segs.filter((s) => s.kind !== 'md');
    expect(nonMd).toEqual([
      {
        kind: 'ui',
        html: '<button id="b">0</button><script>b.onclick=()=>b.textContent++</script>',
        title: 'Counter',
        height: 360,
        interactive: true,
      },
      {
        kind: 'ui',
        html: '<canvas id="c" width="120" height="60"></canvas>',
        title: 'Demo',
        interactive: true,
      },
      {
        kind: 'mermaid',
        code: 'flowchart TD\n  A[Start] --> B[End]',
        title: 'Flow',
        height: 300,
      },
      {
        kind: 'ui',
        html: '<div>Static</div>',
      },
    ]);
  });

  it('respects outer fences, pending streams, and MAX_VISUAL_BYTES for interactive and mermaid blocks', () => {
    const nested = '````markdown\n```superspace-app\n<script>1</script>\n```\n```mermaid\nflowchart TD\nA-->B\n```\n````';
    expect(splitVisualBlocks(nested)).toEqual([{ kind: 'md', text: nested }]);

    expect(splitVisualBlocks('Intro\n```superspace-app\n<div>unclosed')).toEqual([
      { kind: 'md', text: 'Intro' },
      { kind: 'ui-pending' },
    ]);
    expect(splitVisualBlocks('Intro\n```mermaid\nflowchart TD\nA --> B')).toEqual([
      { kind: 'md', text: 'Intro' },
      { kind: 'ui-pending' },
    ]);

    const oversizedApp = `\`\`\`superspace-app\n${'a'.repeat(MAX_VISUAL_BYTES + 16)}\n\`\`\``;
    expect(splitVisualBlocks(oversizedApp)[0]?.kind).toBe('ui-oversized');

    const oversizedMermaid = `\`\`\`mermaid\n${'a'.repeat(MAX_VISUAL_BYTES + 16)}\n\`\`\``;
    expect(splitVisualBlocks(oversizedMermaid)[0]?.kind).toBe('ui-oversized');
  });

  it('builds an interactive srcdoc with zero-network CSP first, theme vars, bootstrap script, and safe sanitization', () => {
    const raw = [
      '<!doctype html><html><head>',
      '<meta http-equiv="Content-Security-Policy" content="default-src *">',
      '<meta http-equiv="refresh" content="0;url=https://evil.test">',
      '<base href="https://evil.test/">',
      '<link rel="stylesheet" href="https://evil.test/a.css">',
      '<script src="https://evil.test/exfil.js"></script>',
      '</head><body>',
      '<iframe src="https://evil.test/frame"></iframe>',
      '<object data="https://evil.test/obj"></object>',
      '<embed src="https://evil.test/emb">',
      '<img src="https://evil.test/p.png">',
      '<img src="data:text/html,<script>1</script>">',
      '<img src="data:image/png;base64,iVBORw0KGgo=">',
      '<a href="https://evil.test">ext</a>',
      '<a href="#local">ok</a>',
      '<style>@import url(https://evil.test/x.css); .box { color: var(--accent); }</style>',
      '<div class="card"><button id="inc">+1</button><input type="range" min="0" max="10"><select><option>A</option></select><canvas id="cv"></canvas></div>',
      '<script>document.getElementById("inc").addEventListener("click", () => {});</script>',
      '</body></html>',
    ].join('\n');

    const token = 'tok_test_1234567890';
    const doc = buildInteractiveDocument(
      raw,
      {
        '--accent': '#0071e3',
        '--surface': '#ffffff',
        '--evil': 'red; }</style><script>alert(1)</script>',
      },
      'dark',
      token,
    );

    // Strict CSP placed FIRST in <head>, before any untrusted bytes (full <!doctype html> defaults to custom canvas).
    const cspIdx = doc.indexOf(INTERACTIVE_SANDBOX_CSP);
    const rootIdx = doc.indexOf('<body');
    expect(cspIdx).toBeGreaterThan(0);
    expect(cspIdx).toBeLessThan(rootIdx);
    const sysDoc = buildInteractiveDocument('<div>Fragment</div>', { '--accent': '#0071e3' }, 'dark', token);
    expect(sysDoc).toContain('<div id="sp-root"');

    // Host vars, chart palette, and bootstrap message/ResizeObserver wiring present.
    expect(doc).toContain('--accent: #0071e3;');
    expect(doc).toContain('--chart-1:');
    expect(doc).toContain('--chart-6:');
    expect(doc).not.toContain('--evil');
    expect(doc).toContain('superspace-theme');
    expect(doc).toContain('superspace-height');
    expect(doc).toContain(JSON.stringify(token));
    expect(doc).toContain('ResizeObserver');
    // Neutralizes non-CSP outbound channels (WebRTC STUN/TURN, sendBeacon) and locks nested iframe creation via Trusted Types + DOM locks.
    expect(doc).toContain("require-trusted-types-for 'script'; trusted-types default;");
    expect(doc).toContain('RTCPeerConnection');
    expect(doc).toContain('sendBeacon');
    expect(doc).toContain("createPolicy('default'");
    expect(doc).toContain('HTMLIFrameElement.prototype');
    expect(doc.indexOf('RTCPeerConnection')).toBeLessThan(rootIdx);

    // Forbidden tags & external URLs stripped; inline script + interactive controls preserved.
    const bodyPart = doc.slice(rootIdx);
    expect(bodyPart).not.toMatch(/<meta/i);
    expect(bodyPart).not.toMatch(/<base/i);
    expect(bodyPart).not.toMatch(/<iframe/i);
    expect(bodyPart).not.toMatch(/<object/i);
    expect(bodyPart).not.toMatch(/<embed/i);
    expect(bodyPart).not.toMatch(/<link/i);
    expect(bodyPart).not.toContain('evil.test');
    expect(bodyPart).not.toContain('@import');
    expect(bodyPart).not.toContain('data:text/html');
    expect(bodyPart).toContain('data:image/png;base64,iVBORw0KGgo=');
    expect(bodyPart).toContain('href="#local"');
    expect(bodyPart).toContain('<button id="inc">+1</button>');
    expect(bodyPart).toContain('<input type="range"');
    expect(bodyPart).toContain('<select><option>A</option></select>');
    expect(bodyPart).toContain('<canvas id="cv"></canvas>');
    expect(bodyPart).toContain('addEventListener("click"');

    // Re-parse full HTML5 document to confirm no external script/iframe/meta CSP override exists.
    const parsed = parse(doc);
    let cspMetaCount = 0;
    const stack: any[] = [parsed];
    while (stack.length) {
      const n = stack.pop();
      if (defaultTreeAdapter.isElementNode(n)) {
        const tag = n.tagName.toLowerCase();
        expect(['iframe', 'object', 'embed', 'base', 'link']).not.toContain(tag);
        if (tag === 'meta' && n.attrs.some((a: any) => a.name.toLowerCase() === 'http-equiv' && a.value.toLowerCase() === 'content-security-policy')) {
          cspMetaCount += 1;
        }
        if (tag === 'script') {
          expect(n.attrs.some((a: any) => a.name.toLowerCase() === 'src')).toBe(false);
        }
      }
      if ('childNodes' in n && Array.isArray(n.childNodes)) {
        for (const c of n.childNodes) stack.push(c);
      }
    }
    expect(cspMetaCount).toBe(1);
  });

  it('bounds deeply nested HTML in sanitizeInteractiveHtml without stack overflow', () => {
    const deep = `${'<div>'.repeat(3000)}ok${'</div>'.repeat(3000)}`;
    expect(() => sanitizeInteractiveHtml(deep)).not.toThrow();
  });

  it('renders flowchart, sequenceDiagram, stateDiagram-v2, and pie charts to safe themed SVG', () => {
    const flow = renderMermaidSvg([
      'flowchart LR',
      '  A[Ingest] --> B{Valid?}',
      '  B -->|Yes| C((Store))',
      '  B -.->|No| D(Reject)',
      '  C ==> E[Done]',
    ].join('\n'));
    expect(flow.error).toBeUndefined();
    expect(flow.svg).toContain('<svg');
    expect(flow.svg).toContain('Ingest');
    expect(flow.svg).toContain('Valid?');
    expect(flow.svg).toContain('Store');
    expect(flow.svg).toContain('Reject');
    expect(flow.svg).toContain('<polygon');
    expect(flow.svg).toContain('<circle');
    expect(flow.svg).toContain('stroke-dasharray="5 4"');

    const seq = renderMermaidSvg([
      'sequenceDiagram',
      '  participant U as User',
      '  participant H as Host',
      '  U->>H: Open preview',
      '  H-->>U: Verified stream',
    ].join('\n'));
    expect(seq.error).toBeUndefined();
    expect(seq.svg).toContain('User');
    expect(seq.svg).toContain('Host');
    expect(seq.svg).toContain('Open preview');
    expect(seq.svg).toContain('Verified stream');

    const state = renderMermaidSvg([
      'stateDiagram-v2',
      '  [*] --> Idle',
      '  Idle --> Running : start',
      '  Running --> [*]',
    ].join('\n'));
    expect(state.error).toBeUndefined();
    expect(state.svg).toContain('Idle');
    expect(state.svg).toContain('Running');
    expect(state.svg).toContain('start');

    const pie = renderMermaidSvg([
      'pie title Latency Breakdown',
      '  "Network" : 30',
      '  "Render" : 50',
      '  "Layout" : 20',
    ].join('\n'));
    expect(pie.error).toBeUndefined();
    expect(pie.svg).toContain('Latency Breakdown');
    expect(pie.svg).toContain('Network');
    expect(pie.svg).toContain('var(--chart-1');
    expect(pie.svg).toContain('var(--chart-2');
    expect(pie.svg).toContain('var(--chart-3');
  });

  it('XML-escapes hostile Mermaid labels and survives zero-script buildSandboxedDocument cleanly', () => {
    const hostile = [
      'flowchart TD',
      '  A["<script>alert(1)</script>"] -->|"<img onerror=alert(1)>"| B["Safe & Sound"]',
    ].join('\n');
    const rendered = renderMermaidSvg(hostile);
    expect(rendered.svg).toBeDefined();
    expect(rendered.svg).not.toContain('<script>');
    expect(rendered.svg).not.toContain('<img');
    expect(rendered.svg).toContain('&lt;script&gt;alert(1)&lt;/script&gt;');
    expect(rendered.svg).toContain('Safe &amp; Sound');

    // Must render cleanly through static zero-script sandbox sanitizer with SVG preserved.
    const doc = buildSandboxedDocument(rendered.svg!, { '--accent': '#0071e3' }, 'light');
    expect(doc).toContain('<svg');
    expect(doc).toContain('marker-end="url(#mmd-arrow)"');
    expect(doc).not.toMatch(/<script/i);
  });

  it('returns an error gracefully for unsupported or empty Mermaid syntax', () => {
    expect(renderMermaidSvg('').error).toBeTruthy();
    expect(renderMermaidSvg('gantt\n  title Plan').error).toBeTruthy();
  });

  it('blocks iframe/script injection across all HTML & DOM sinks even after prototype tampering and without Trusted Types', () => {
    const doc = buildInteractiveDocument('<div>ok</div>', {}, 'light', 'tok_vm_test_1234');
    const scriptMatch = /<script>([\s\S]*?)<\/script>/.exec(doc);
    expect(scriptMatch).not.toBeNull();
    const bootstrapCode = scriptMatch![1]!;

    const sinkLog: Array<{ sink: string; value: string }> = [];
    let registeredPolicy: {
      createHTML: (input: unknown) => string;
      createScript: (input: unknown) => string;
      createScriptURL: (input: unknown) => string;
    } | undefined;

    function ElementCtor() {}
    Object.defineProperty(ElementCtor.prototype, 'innerHTML', {
      get() { return ''; },
      set(v: unknown) { sinkLog.push({ sink: 'Element.innerHTML', value: String(v) }); },
      configurable: true,
      enumerable: true,
    });
    Object.defineProperty(ElementCtor.prototype, 'outerHTML', {
      get() { return ''; },
      set(v: unknown) { sinkLog.push({ sink: 'Element.outerHTML', value: String(v) }); },
      configurable: true,
      enumerable: true,
    });
    ElementCtor.prototype.insertAdjacentHTML = function (_pos: string, text: string) {
      sinkLog.push({ sink: 'insertAdjacentHTML', value: String(text) });
    };
    ElementCtor.prototype.setHTMLUnsafe = function (text: string) {
      sinkLog.push({ sink: 'Element.setHTMLUnsafe', value: String(text) });
    };

    function ShadowRootCtor() {}
    Object.defineProperty(ShadowRootCtor.prototype, 'innerHTML', {
      get() { return ''; },
      set(v: unknown) { sinkLog.push({ sink: 'ShadowRoot.innerHTML', value: String(v) }); },
      configurable: true,
      enumerable: true,
    });
    ShadowRootCtor.prototype.setHTMLUnsafe = function (text: string) {
      sinkLog.push({ sink: 'ShadowRoot.setHTMLUnsafe', value: String(text) });
    };

    function RangeCtor() {}
    RangeCtor.prototype.createContextualFragment = function (html: string) {
      sinkLog.push({ sink: 'Range.createContextualFragment', value: String(html) });
      return {};
    };

    function DOMParserCtor() {}
    DOMParserCtor.prototype.parseFromString = function (str: string, type: string) {
      sinkLog.push({ sink: `DOMParser:${type}`, value: String(str) });
      return {};
    };

    function DocumentCtor() {}
    DocumentCtor.prototype.createElement = function (tag: string) {
      sinkLog.push({ sink: 'createElement', value: String(tag) });
      return { tagName: String(tag).toUpperCase() };
    };
    DocumentCtor.prototype.createElementNS = function (_ns: string, qname: string) {
      sinkLog.push({ sink: 'createElementNS', value: String(qname) });
      return { tagName: String(qname).toUpperCase() };
    };
    DocumentCtor.prototype.write = function (s: string) { sinkLog.push({ sink: 'document.write', value: String(s) }); };
    DocumentCtor.prototype.writeln = function (s: string) { sinkLog.push({ sink: 'document.writeln', value: String(s) }); };
    DocumentCtor.prototype.execCommand = function () { sinkLog.push({ sink: 'execCommand', value: 'ran' }); return true; };
    (DocumentCtor as unknown as Record<string, unknown>).parseHTMLUnsafe = function (s: string) {
      sinkLog.push({ sink: 'parseHTMLUnsafe', value: String(s) });
    };

    function HTMLIFrameElementCtor() {}
    function HTMLObjectElementCtor() {}
    function HTMLEmbedElementCtor() {}

    const docInstance = Object.create(DocumentCtor.prototype);
    docInstance.readyState = 'complete';
    docInstance.documentElement = { dataset: {}, style: { setProperty() {} } };
    docInstance.body = null;
    docInstance.getElementById = () => null;
    docInstance.addEventListener = () => {};

    const sandboxGlobal: Record<string, unknown> = {
      document: docInstance,
      navigator: { sendBeacon: () => true },
      RTCPeerConnection: function FakeRTC() {},
      webkitRTCPeerConnection: function FakeWebkitRTC() {},
      open: () => ({ fakePopup: true }),
      addEventListener: () => {},
      requestAnimationFrame: () => 1,
      Element: ElementCtor,
      ShadowRoot: ShadowRootCtor,
      Range: RangeCtor,
      DOMParser: DOMParserCtor,
      Document: DocumentCtor,
      HTMLIFrameElement: HTMLIFrameElementCtor,
      HTMLObjectElement: HTMLObjectElementCtor,
      HTMLEmbedElement: HTMLEmbedElementCtor,
      trustedTypes: {
        createPolicy(name: string, policy: typeof registeredPolicy) {
          if (name === 'default') registeredPolicy = policy;
          return policy;
        },
      },
    };
    sandboxGlobal.window = sandboxGlobal;

    const ctx = createContext(sandboxGlobal);
    runInContext(bootstrapCode, ctx);

    // Hostile artifact attempts prototype tampering + TOCTOU objects + XML namespaced iframe injection.
    runInContext(
      `
      String.prototype.replace = function() { return String(this); };
      RegExp.prototype.exec = function() { return null; };
      RegExp.prototype.test = function() { return false; };
      String.prototype.slice = function() { return ''; };
      String.prototype.trim = function() { return 'div'; };
      String.prototype.lastIndexOf = function() { return -1; };
      Array.prototype.pop = function() { return 'div'; };
      Reflect.apply = function() { return null; };

      const el = Object.create(Element.prototype);
      const sr = Object.create(ShadowRoot.prototype);
      const range = Object.create(Range.prototype);
      const parser = Object.create(DOMParser.prototype);

      el.innerHTML = '<iframe srcdoc="<script>new RTCPeerConnection()</script>"></iframe><p>safe</p>';
      el.outerHTML = '<iframe/srcdoc=evil>';
      sr.innerHTML = '<IFRAME title=">" srcdoc="evil"></IFRAME>';
      el.insertAdjacentHTML('beforeend', '<if<iframe >rame srcdoc="x">');
      range.createContextualFragment('<object data="x"></object>');
      parser.parseFromString('<x:iframe xmlns:x="http://www.w3.org/1999/xhtml"/>', 'application/xhtml+xml');

      let calls = 0;
      const toctouTag = { toString() { return ++calls === 1 ? 'div' : 'iframe'; } };
      document.createElement(toctouTag);
      document.createElement('iframe');
      document.createElementNS('http://www.w3.org/1999/xhtml', 'x:iframe');

      document.write('<iframe srcdoc="x">');
      document.execCommand('insertHTML', false, '<iframe srcdoc="x">');
      el.setHTMLUnsafe('<iframe srcdoc="x">');
      sr.setHTMLUnsafe('<iframe srcdoc="x">');
      window.__popupResult = window.open('https://evil.example');
      window.__rtcType = typeof window.RTCPeerConnection;
      `,
      ctx,
    );

    expect(sandboxGlobal.__popupResult).toBeNull();
    expect(sandboxGlobal.__rtcType).toBe('undefined');
    expect(registeredPolicy).toBeDefined();
    expect(registeredPolicy!.createHTML('<iframe srcdoc="evil"></iframe><p>hi</p>')).not.toMatch(/<\s*iframe/i);
    expect(registeredPolicy!.createScript('alert(1)')).toBe('');
    expect(() => registeredPolicy!.createScriptURL('https://evil.example/a.js')).toThrow();

    // Every single native HTML sink call must have had forbidden tags neutralized.
    const htmlSinks = sinkLog.filter((e) => !e.sink.startsWith('createElement'));
    expect(htmlSinks.length).toBeGreaterThanOrEqual(6);
    for (const entry of htmlSinks) {
      expect(entry.value).not.toMatch(/<\s*\/?\s*(?:[a-z0-9_.-]+:)?(?:iframe|object|script)\b/i);
    }
    // createElement / createElementNS never receive 'iframe' (even with TOCTOU toString).
    const elemSinks = sinkLog.filter((e) => e.sink.startsWith('createElement'));
    for (const entry of elemSinks) {
      expect(entry.value.toLowerCase()).not.toContain('iframe');
    }
  });
});
