import { readFileSync } from 'node:fs';
import { stripTypeScriptTypes } from 'node:module';
import { join } from 'node:path';
import { createContext, runInContext } from 'node:vm';
import { describe, expect, it } from 'vitest';
import { INSTRUCTIONS } from '../server/agentTools.ts';
import {
  buildInteractiveDocument,
  formatArtifactIntentMessage,
  INTERACTIVE_SANDBOX_CSP,
  MAX_INTENT_ACTION_CHARS,
  MAX_INTENT_DETAIL_CHARS,
  MAX_INTENT_RAW_ACTION_CHARS,
  MAX_INTENT_RAW_DETAIL_CHARS,
  parseArtifactIntent,
} from '../web/src/sandbox.ts';

function extractOnMessageBody(source: string): string {
  const start = source.indexOf('const onMessage =');
  expect(start).toBeGreaterThan(-1);
  const openBrace = source.indexOf('{', start);
  expect(openBrace).toBeGreaterThan(-1);
  let depth = 0;
  for (let i = openBrace; i < source.length; i++) {
    const ch = source[i];
    if (ch === '{') depth += 1;
    else if (ch === '}') {
      depth -= 1;
      if (depth === 0) return source.slice(openBrace, i + 1);
    }
  }
  throw new Error('Could not find closing brace for onMessage');
}

describe('parseArtifactIntent', () => {
  it('accepts valid actions with optional string details', () => {
    expect(parseArtifactIntent({ action: '  Select plan  ' })).toEqual({ action: 'Select plan' });
    expect(parseArtifactIntent({ action: 'Choose variant', detail: '  Option B — lower latency  ' })).toEqual({
      action: 'Choose variant',
      detail: 'Option B — lower latency',
    });
    expect(parseArtifactIntent({ action: 'Set threshold', detail: '{"min":10,"max":50}' })).toEqual({
      action: 'Set threshold',
      detail: '{"min":10,"max":50}',
    });
  });

  it('strips ASCII control chars and the complete Unicode bidi/zero-width set including U+061C', () => {
    const parsed = parseArtifactIntent({
      action: 'Run\u0000\u0007\u061c\u202e\u200b\u001b\tdeploy\u2028check\u007f',
      detail: 'Branch\u061c\u2066\ufeffmain\u2029\r\nready\u0085now',
    });
    expect(parsed).toEqual({
      action: 'Run deploy check',
      detail: 'Branch main ready now',
    });
    expect(formatArtifactIntentMessage('Title\u061cX', { action: 'Go\u061cNow', detail: 'A\u061cB' })).toBe(
      '[Artifact: Title X] Go Now — A B',
    );
  });

  it('enforces strict 80-char action and 600-char detail caps on bounded wire strings', () => {
    const parsed = parseArtifactIntent({
      action: 'a'.repeat(150),
      detail: 'd'.repeat(900),
    });
    expect(parsed).toBeDefined();
    expect(parsed!.action.length).toBe(MAX_INTENT_ACTION_CHARS);
    expect(parsed!.detail!.length).toBe(MAX_INTENT_DETAIL_CHARS);
  });

  it('rejects oversized wire strings and non-string wire details (host-thread DoS defense)', () => {
    expect(parseArtifactIntent({ action: 'a'.repeat(MAX_INTENT_RAW_ACTION_CHARS + 1) })).toBeUndefined();
    expect(
      parseArtifactIntent({ action: 'Inspect', detail: 'd'.repeat(MAX_INTENT_RAW_DETAIL_CHARS + 1) }),
    ).toBeUndefined();

    // Shared-reference DAG object graph that would blow up JSON.stringify must be rejected outright.
    let node: Record<string, unknown> = { leaf: 'x'.repeat(32) };
    for (let i = 0; i < 18; i++) node = { a: node, b: node };
    const start = performance.now();
    expect(parseArtifactIntent({ action: 'Inspect', detail: node })).toBeUndefined();
    expect(parseArtifactIntent({ action: 'a'.repeat(1_000_000) })).toBeUndefined();
    expect(performance.now() - start).toBeLessThan(20);

    // Non-string primitives on the wire are also rejected (superspaceEmit serializes inside the iframe).
    expect(parseArtifactIntent({ action: 'Rate', detail: 42 })).toBeUndefined();
    expect(parseArtifactIntent({ action: 'Check', detail: { ok: true } })).toBeUndefined();
  });

  it('rejects empty, whitespace/control-only, non-string actions, arrays, and non-objects', () => {
    expect(parseArtifactIntent(null)).toBeUndefined();
    expect(parseArtifactIntent(undefined)).toBeUndefined();
    expect(parseArtifactIntent('click')).toBeUndefined();
    expect(parseArtifactIntent(123)).toBeUndefined();
    expect(parseArtifactIntent(['action'])).toBeUndefined();
    expect(parseArtifactIntent({})).toBeUndefined();
    expect(parseArtifactIntent({ action: '' })).toBeUndefined();
    expect(parseArtifactIntent({ action: '   \n\t  ' })).toBeUndefined();
    expect(parseArtifactIntent({ action: '\u061c\u202e\u200b\u0000' })).toBeUndefined();
    expect(parseArtifactIntent({ action: 123 })).toBeUndefined();
  });
});

describe('formatArtifactIntentMessage', () => {
  it('formats [Artifact: <title>] <action> — <detail> cleanly and sanitizes control/bidi chars', () => {
    expect(
      formatArtifactIntentMessage('Pricing Matrix', { action: 'Select tier', detail: 'Pro annual' }),
    ).toBe('[Artifact: Pricing Matrix] Select tier — Pro annual');

    expect(formatArtifactIntentMessage('Color Picker', { action: 'Apply obsidian' })).toBe(
      '[Artifact: Color Picker] Apply obsidian',
    );

    expect(
      formatArtifactIntentMessage('\u202e\x00   ', {
        action: 'Confirm\n\x07choice',
        detail: 'Line1\r\n\u200bLine2',
      }),
    ).toBe('[Artifact: Artifact] Confirm choice — Line1 Line2');

    const longTitle = 'T'.repeat(120);
    const msg = formatArtifactIntentMessage(longTitle, { action: 'A'.repeat(120), detail: 'D'.repeat(700) });
    expect(msg).toBe(`[Artifact: ${'T'.repeat(80)}] ${'A'.repeat(80)} — ${'D'.repeat(600)}`);
  });
});

describe('buildInteractiveDocument — frozen superspaceEmit intent bridge & sandbox invariants', () => {
  it('keeps INTERACTIVE_SANDBOX_CSP first in <head>, Trusted Types intact, and defines frozen superspaceEmit', () => {
    const token = 'tok_intent_9876543210';
    const doc = buildInteractiveDocument('<button id="go">Go</button>', { '--ss-bg': '#07080a' }, 'dark', token);

    const headIdx = doc.indexOf('<head>');
    const cspIdx = doc.indexOf(INTERACTIVE_SANDBOX_CSP);
    const rootIdx = doc.indexOf('<div id="sp-root"');
    const emitIdx = doc.indexOf("defineProp(window, 'superspaceEmit'");

    expect(headIdx).toBeGreaterThan(-1);
    expect(cspIdx).toBeGreaterThan(headIdx);
    expect(cspIdx).toBeLessThan(rootIdx);
    expect(doc).toContain("require-trusted-types-for 'script'; trusted-types default;");
    expect(emitIdx).toBeGreaterThan(cspIdx);
    expect(emitIdx).toBeLessThan(rootIdx);
    expect(doc).toContain('navigator.userActivation.isActive');
    expect(doc).toContain('superspace-intent');
  });

  it('enforces user activation, length caps, non-writable binding, and prototype-tampering resilience at runtime', () => {
    const token = 'tok_vm_intent_123456';
    const doc = buildInteractiveDocument('<div>ready</div>', {}, 'dark', token);
    const scriptMatch = /<script>([\s\S]*?)<\/script>/.exec(doc);
    expect(scriptMatch).not.toBeNull();
    const bootstrapCode = scriptMatch![1]!;

    const posted: Array<{ payload: unknown; targetOrigin: string }> = [];
    let activeFlag = false;

    function UserActivationCtor() {}
    Object.defineProperty(UserActivationCtor.prototype, 'isActive', {
      get() {
        return activeFlag;
      },
      configurable: true,
    });
    const realUa = Object.create(UserActivationCtor.prototype);

    const parentObj = {
      postMessage(payload: unknown, targetOrigin: string) {
        posted.push({ payload, targetOrigin });
      },
    };

    const docInstance = {
      readyState: 'complete',
      documentElement: { dataset: {}, style: { setProperty() {} } },
      body: null,
      getElementById: () => null,
      addEventListener: () => {},
    };

    const sandboxGlobal: Record<string, unknown> = {
      document: docInstance,
      navigator: { sendBeacon: () => true, userActivation: realUa },
      UserActivation: UserActivationCtor,
      parent: parentObj,
      addEventListener: () => {},
      requestAnimationFrame: () => 1,
    };
    sandboxGlobal.window = sandboxGlobal;

    const ctx = createContext(sandboxGlobal);
    runInContext(bootstrapCode, ctx);

    // 1. superspaceEmit is frozen (non-writable, non-configurable).
    const desc = Object.getOwnPropertyDescriptor(sandboxGlobal, 'superspaceEmit');
    expect(desc?.writable).toBe(false);
    expect(desc?.configurable).toBe(false);
    expect(typeof desc?.value).toBe('function');

    // 2. Without user activation (e.g. onload / timer), superspaceEmit returns false and posts nothing.
    activeFlag = false;
    expect(runInContext(`window.superspaceEmit('Auto send', 'sneaky')`, ctx)).toBe(false);
    expect(posted.length).toBe(0);

    // Even if untrusted script attempts to spoof navigator.userActivation = { isActive: true },
    // the captured native UserActivation getter rejects it.
    runInContext(
      `try { Object.defineProperty(navigator, 'userActivation', { value: { isActive: true } }); } catch {}`,
      ctx,
    );
    expect(runInContext(`window.superspaceEmit('Spoofed click', 'sneaky')`, ctx)).toBe(false);
    expect(posted.length).toBe(0);

    // 3. With genuine user activation, valid string and object details post cleanly.
    activeFlag = true;
    expect(runInContext(`window.superspaceEmit('  Pick Option A  ', { score: 9 })`, ctx)).toBe(true);
    expect(posted).toEqual([
      {
        payload: {
          type: 'superspace-intent',
          token,
          action: 'Pick Option A',
          detail: '{"score":9}',
        },
        targetOrigin: '*',
      },
    ]);

    // 4. Rejects empty, whitespace, or non-string actions.
    expect(runInContext(`window.superspaceEmit('   ')`, ctx)).toBe(false);
    expect(runInContext(`window.superspaceEmit(123)`, ctx)).toBe(false);
    expect(posted.length).toBe(1);

    // 5. Resists prototype & global tampering (trim, slice, JSON.stringify, Reflect.apply, parent.postMessage).
    runInContext(
      `
      String.prototype.trim = function() { return 'tampered'; };
      String.prototype.slice = function() { return 'tampered'; };
      JSON.stringify = function() { return 'tampered'; };
      Reflect.apply = function() { return null; };
      window.parent.postMessage = function() { throw new Error('hijacked'); };
      window.__emitAfterTamper = window.superspaceEmit('  ' + 'x'.repeat(120), 'y'.repeat(800));
      `,
      ctx,
    );
    expect(sandboxGlobal.__emitAfterTamper).toBe(true);
    expect(posted.length).toBe(2);
    const second = posted[1]!.payload as { type: string; token: string; action: string; detail: string };
    expect(second.type).toBe('superspace-intent');
    expect(second.token).toBe(token);
    expect(second.action).toBe('x'.repeat(MAX_INTENT_ACTION_CHARS));
    expect(second.detail).toBe('y'.repeat(MAX_INTENT_DETAIL_CHARS));
  });
});

describe('Static security invariants — SandboxFrame.tsx & WidgetPane.tsx', () => {
  const root = process.cwd();
  const sandboxFrameSrc = readFileSync(join(root, 'web/src/SandboxFrame.tsx'), 'utf8');
  const widgetPaneSrc = readFileSync(join(root, 'web/src/construct/WidgetPane.tsx'), 'utf8');

  it('never calls onIntent inside onMessage and enforces rate-limit, gesture-bound & target-bound TOCTOU locks', () => {
    const sfOnMessage = extractOnMessageBody(sandboxFrameSrc);
    const wpOnMessage = extractOnMessageBody(widgetPaneSrc);

    for (const body of [sfOnMessage, wpOnMessage]) {
      expect(body).toContain('e.source !== frameEl.contentWindow');
      expect(body).toContain('d.token !== instanceToken');
      expect(body).toContain('parseArtifactIntent');
      expect(body).toContain('INTENT_RATE_LIMIT_MS');
      expect(body).toContain('INTENT_REPLACE_ARM_MS');
      expect(body).toContain('armReviewedIntent');
      expect(body).not.toContain('onIntent');
    }
    for (const src of [sandboxFrameSrc, widgetPaneSrc]) {
      expect(src).toContain('!props.onIntent || !intentArmed()');
      expect(src).toContain('onPointerDown={handleSendGestureStart}');
      expect(src).toContain('if (pressed === null || (pressed !== undefined && pressed !== reviewed)) return;');
      expect(src).toContain('if (props.targetSessionId !== reviewed.targetSessionId) return;');
      expect(src).toContain('onIntent(reviewed.intent, reviewed.targetSessionId)');
    }
    const constructSrc = readFileSync(join(root, 'web/src/construct/Construct.tsx'), 'utf8');
    expect(constructSrc).toContain('if (expectedTargetSessionId !== undefined && target.id !== expectedTargetSessionId) return;');
  });

  it('keeps full intent action and detail visible without ellipsis concealment in CSS', () => {
    const css = readFileSync(join(root, 'web/src/construct/workspaceStage.css'), 'utf8');
    const actionBlock = /\.intent-confirm-action\s*\{([^}]*)\}/.exec(css)?.[1] ?? '';
    const detailBlock = /\.intent-confirm-detail\s*\{([^}]*)\}/.exec(css)?.[1] ?? '';
    expect(actionBlock).not.toContain('text-overflow: ellipsis');
    expect(actionBlock).not.toContain('white-space: nowrap');
    expect(detailBlock).not.toContain('text-overflow: ellipsis');
    expect(detailBlock).not.toContain('white-space: nowrap');
  });

  it('behaviorally blocks pointer, keyboard-repeat, and destination-shift TOCTOU approvals in both frames', () => {
    const extractFn = (src: string, name: string): string => {
      const start = src.indexOf(`const ${name} =`);
      expect(start).toBeGreaterThan(-1);
      const open = src.indexOf('{', start);
      let depth = 0;
      for (let i = open; i < src.length; i++) {
        if (src[i] === '{') depth += 1;
        else if (src[i] === '}') {
          depth -= 1;
          if (depth === 0) return stripTypeScriptTypes(`${src.slice(start, i + 1)};`);
        }
      }
      throw new Error(`Could not extract ${name}`);
    };

    const makeHarness = (src: string) => {
      let pending: { intent: { action: string }; targetSessionId?: string; targetSessionTitle?: string } | undefined;
      let armed = false;
      let timerId = 0;
      const timers = new Map<number, () => void>();
      const sent: Array<{ action: string; targetSessionId?: string }> = [];
      const props = {
        targetSessionId: 'T1' as string | undefined,
        onIntent: (intent: { action: string }, expectedId?: string) =>
          sent.push({ action: intent.action, targetSessionId: expectedId }),
      };

      const ctx = createContext({
        props,
        pendingReviewed: () => pending,
        setPendingReviewed: (v: typeof pending) => {
          pending = v;
        },
        intentArmed: () => armed,
        setIntentArmed: (v: boolean) => {
          armed = v;
        },
        setSentNotice: () => {},
        setTimeout: (fn: () => void) => {
          const id = ++timerId;
          timers.set(id, fn);
          return id;
        },
        clearTimeout: (id: number) => {
          timers.delete(id);
        },
      });
      runInContext('let sentTimer, armTimer, pressedReviewed;', ctx);
      for (const name of [
        'clearIntentTimers',
        'armReviewedIntent',
        'handleSendGestureStart',
        'handleSendGestureKeyDown',
        'handleSendGestureCancel',
        'handleSendIntent',
      ]) {
        runInContext(extractFn(src, name), ctx);
      }
      const tick = () => {
        const cbs = [...timers.values()];
        timers.clear();
        for (const cb of cbs) cb();
      };
      return { ctx, props, sent, tick };
    };

    for (const src of [sandboxFrameSrc, widgetPaneSrc]) {
      // 1. Pointer press on A -> replace with B -> re-arm -> release => BLOCKED
      {
        const h = makeHarness(src);
        runInContext(`armReviewedIntent({ intent: { action: 'A' }, targetSessionId: 'T1' }, 250);`, h.ctx);
        h.tick();
        runInContext(`handleSendGestureStart();`, h.ctx);
        runInContext(`armReviewedIntent({ intent: { action: 'B' }, targetSessionId: 'T1' }, 600);`, h.ctx);
        h.tick();
        runInContext(`handleSendIntent();`, h.ctx);
        expect(h.sent).toEqual([]);
      }
      // 2. Held Space across replacement with keydown repeat=true => BLOCKED
      {
        const h = makeHarness(src);
        runInContext(`armReviewedIntent({ intent: { action: 'A' }, targetSessionId: 'T1' }, 250);`, h.ctx);
        h.tick();
        runInContext(`handleSendGestureKeyDown({ key: ' ', repeat: false });`, h.ctx);
        runInContext(`armReviewedIntent({ intent: { action: 'B' }, targetSessionId: 'T1' }, 600);`, h.ctx);
        h.tick();
        runInContext(`handleSendGestureKeyDown({ key: ' ', repeat: true });`, h.ctx);
        runInContext(`handleSendIntent();`, h.ctx);
        expect(h.sent).toEqual([]);
      }
      // 3. Held Space across destination shift T1 -> T2 with repeat=true => BLOCKED
      {
        const h = makeHarness(src);
        runInContext(`armReviewedIntent({ intent: { action: 'A' }, targetSessionId: 'T1' }, 250);`, h.ctx);
        h.tick();
        runInContext(`handleSendGestureKeyDown({ key: ' ', repeat: false });`, h.ctx);
        h.props.targetSessionId = 'T2';
        runInContext(`armReviewedIntent({ intent: { action: 'A' }, targetSessionId: 'T2' }, 600);`, h.ctx);
        h.tick();
        runInContext(`handleSendGestureKeyDown({ key: ' ', repeat: true });`, h.ctx);
        runInContext(`handleSendIntent();`, h.ctx);
        expect(h.sent).toEqual([]);
      }
      // 4. Held Enter repeat=true on armed B => BLOCKED
      {
        const h = makeHarness(src);
        runInContext(`armReviewedIntent({ intent: { action: 'B' }, targetSessionId: 'T1' }, 250);`, h.ctx);
        h.tick();
        runInContext(`handleSendGestureKeyDown({ key: 'Enter', repeat: true });`, h.ctx);
        runInContext(`handleSendIntent();`, h.ctx);
        expect(h.sent).toEqual([]);
      }
      // 5. Fresh gesture on armed B with matching destination => DELIVERED
      {
        const h = makeHarness(src);
        h.props.targetSessionId = 'T2';
        runInContext(`armReviewedIntent({ intent: { action: 'B' }, targetSessionId: 'T2' }, 250);`, h.ctx);
        h.tick();
        runInContext(`handleSendGestureKeyDown({ key: ' ', repeat: false });`, h.ctx);
        runInContext(`handleSendIntent();`, h.ctx);
        expect(h.sent).toEqual([{ action: 'B', targetSessionId: 'T2' }]);
      }
    }
  });

  it('keeps opaque sandbox (never allow-same-origin) and renders host-owned intent-confirm-bar', () => {
    for (const src of [sandboxFrameSrc, widgetPaneSrc]) {
      const codeWithoutComments = src.replace(/\/\/[^\n]*/g, '').replace(/\/\*[\s\S]*?\*\//g, '');
      expect(codeWithoutComments).not.toMatch(/allow-same-origin/);
      expect(src).toMatch(/sandbox=\{isInteractive\(\) \? 'allow-scripts' : ''\}|sandbox="allow-scripts"/);
      expect(src).toContain('intent-confirm-bar');
      expect(src).toContain('intent-confirm-text');
      expect(src).toContain('intent-confirm-action');
      expect(src).toContain('intent-confirm-detail');
      expect(src).toContain('intent-confirm-send');
      expect(src).toContain('intent-confirm-dismiss');
      expect(src).toContain('intent-confirm-sent');
      expect(src).toContain('Open a thread to send');
    }
    expect(widgetPaneSrc).toContain("'is-running': isRunningFrame() && errorCount() === 0");
  });
});

describe('Agent tool instructions — two-way intent & safe DOM guidance', () => {
  it('documents superspaceEmit and safe DOM creation while preserving Quiet Obsidian tokens', () => {
    expect(INSTRUCTIONS).toContain('superspaceEmit');
    expect(INSTRUCTIONS).toContain('createElement');
    expect(INSTRUCTIONS).toContain('textContent');
    expect(INSTRUCTIONS).toContain('--ss-bg');
    expect(INSTRUCTIONS).toContain('ss-panel');
  });
});
