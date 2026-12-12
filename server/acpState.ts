// Live state reducer for Antigravity ACP sessions, rebuilding StreamState purely from stream.jsonl.
// Keeps native ACP JSON-RPC messages intact on disk while exposing the exact same StreamState
// contract to Driver, Messaging, and the Solid 2 UI.

import type { Answer, ChecklistItem, CommandOption, ModelOption, PendingRequest, Question } from '../shared/types.ts';
import type { AnswerPayload } from './backends.ts';
import { acpInputsCompatible, AcpToolTracker, classifyAcpPermission, extractAcpRawInput, fromAcpMode } from './acp.ts';
import type { LogLine } from './runner.ts';
import { byOskar, capInputWithFlag, cleanLiveLine, clearLiveTurn, endActiveTool, finalizePending, initialState, markStreamingText, markThinking, markWorking, NOT_READ, setActiveToolOutput, startActiveTool, summarizeToolInput, TOOL_CALL, TOOL_DONE, type StreamState } from './streamState.ts';

const MAX_REPLY = 30_000;

export const ACP_INIT_ID = 'acp-init';
export const ACP_SESSION_META = 'acp_session';
export const ACP_MODELS_META = 'acp_models';
export const ACP_CONTROL_RES = 'acp_control_response';

interface AcpPermissionOption {
  optionId: string;
  name?: string;
  kind?: string;
}

function trackerOf(s: StreamState): AcpToolTracker {
  if (!s.acpTracker) s.acpTracker = new AcpToolTracker(Boolean(s.review));
  else s.acpTracker.review = Boolean(s.review);
  return s.acpTracker;
}

function extractAcpLiveToolOutput(u: any): string {
  const parts: string[] = [];
  if (typeof u?.content === 'string' && u.content) {
    parts.push(u.content);
  } else if (Array.isArray(u?.content)) {
    for (const c of u.content) {
      if (typeof c?.text === 'string' && c.text) parts.push(c.text);
      else if (c?.content?.type === 'text' && typeof c.content.text === 'string' && c.content.text) parts.push(c.content.text);
      else if (typeof c?.diff === 'string' && c.diff) parts.push(c.diff);
    }
  }
  if (typeof u?.rawOutput === 'string' && u.rawOutput) {
    parts.push(u.rawOutput);
  } else if (u?.rawOutput && typeof u.rawOutput === 'object') {
    const ro = u.rawOutput as Record<string, unknown>;
    const text = ro.combinedOutput ?? ro.combined_output ?? ro.output ?? ro.stdout ?? ro.stderr ?? ro.text ?? ro.error;
    if (typeof text === 'string' && text) parts.push(text);
  }
  return parts.join('\n').trim();
}

function active(s: StreamState, t?: number): void {
  if (t !== undefined) markWorking(s, t);
  else if (s.phase !== 'exited') s.phase = 'working';
}

function finish(s: StreamState): void {
  finalizePending(s);
}

function textOfContent(content: unknown): string {
  if (typeof content === 'string') return content;
  if (!Array.isArray(content)) return '';
  return content
    .filter((b: any) => b?.type === 'text' && typeof b.text === 'string' && !b.text.startsWith('Attached file '))
    .map((b: any) => b.text)
    .join('\n');
}

const MAX_OPTION_ID_LEN = 512;

function parseOptions(raw: unknown): AcpPermissionOption[] {
  if (!Array.isArray(raw)) return [];
  const seen = new Set<string>();
  const seenTrimmed = new Set<string>();
  const out: AcpPermissionOption[] = [];
  for (const o of raw) {
    if (!o || typeof o !== 'object') return [];
    const rawId = typeof (o as any).optionId === 'string' ? (o as any).optionId : '';
    const trimmed = rawId.trim();
    // Reject malformed, oversized (>512 chars, well under answer transport cap), or duplicate option IDs.
    if (!trimmed || rawId.length > MAX_OPTION_ID_LEN || seen.has(rawId) || seenTrimmed.has(trimmed)) return [];
    seen.add(rawId);
    seenTrimmed.add(trimmed);
    out.push({
      optionId: rawId,
      name: typeof (o as any).name === 'string' ? (o as any).name : undefined,
      kind: typeof (o as any).kind === 'string' ? (o as any).kind : undefined,
    });
  }
  return out;
}

function isInteractionQuestion(params: any): boolean {
  return classifyAcpPermission(params).kind === 'question';
}

function modelsFromConfigOptions(configOptions: unknown): { models?: ModelOption[]; currentModel?: string; currentMode?: string } {
  if (!Array.isArray(configOptions)) return {};
  let models: ModelOption[] | undefined;
  let currentModel: string | undefined;
  let currentMode: string | undefined;
  for (const opt of configOptions) {
    if (!opt || typeof opt !== 'object') continue;
    if (opt.id === 'model' || opt.category === 'model') {
      if (typeof opt.currentValue === 'string' && opt.currentValue) currentModel = opt.currentValue;
      if (Array.isArray(opt.options)) {
        const flat = opt.options.flatMap((entry: any) => (Array.isArray(entry?.options) ? entry.options : [entry]));
        const mapped: ModelOption[] = flat
          .filter((e: any) => typeof e?.value === 'string' && e.value)
          .map((e: any) => ({
            value: e.value,
            label: typeof e.name === 'string' && e.name ? e.name : e.value,
            ...(typeof e.description === 'string' ? { description: e.description } : {}),
          }));
        if (mapped.length) models = mapped;
      }
    } else if (opt.id === 'mode' || opt.category === 'mode') {
      const m = fromAcpMode(opt.currentValue);
      if (m) currentMode = m;
    }
  }
  return { models, currentModel, currentMode };
}

function checklistFromSteps(rawInput: unknown): ChecklistItem[] | undefined {
  if (!rawInput || typeof rawInput !== 'object') return undefined;
  const steps = (rawInput as { steps?: unknown }).steps;
  if (!Array.isArray(steps)) return undefined;
  const items: ChecklistItem[] = steps
    .filter((st: any) => typeof st?.title === 'string' && st.title.trim())
    .map((st: any) => ({
      text: st.title.trim(),
      state: st.status === 'done' || st.status === 'completed' ? 'done' : st.status === 'in_progress' || st.status === 'doing' ? 'doing' : 'todo',
    }));
  return items.length ? items : undefined;
}

/**
 * Serializes an Antigravity ACP log line while omitting bulky base64 image payloads so runner
 * logs stay compact and never leak tokens.
 */
const NORMALIZED_SECRET_KEY = /(?:token|secret|password|passwd|authorization|cookie|apikey|accesskey|privatekey|authkey|bearer|credential)/i;

function isSecretKeyName(key: string): boolean {
  const norm = key.replace(/[-_.\s]/g, '').toLowerCase();
  if (norm === 'issecret') return false;
  return norm === 'auth' || NORMALIZED_SECRET_KEY.test(norm);
}

function looksMalformedJson(tr: string): boolean {
  if (tr.startsWith('{')) return true;
  if (tr.startsWith('[')) {
    return tr.includes('{') || /"\s*:/.test(tr);
  }
  return false;
}

/**
 * Redacts structured secrets inside JSON or NDJSON text strings (including nested JSON-encoded
 * strings up to bounded depth), failing closed on truncated or malformed JSON objects/arrays so
 * credentials never leak in logs or transcripts.
 */
const MAX_JSON_STRING_DEPTH = 4;

export function isStandaloneValidJson(s: string): boolean {
  const tr = s.trim();
  if (!tr) return false;
  try {
    JSON.parse(tr);
    return true;
  } catch {
    return false;
  }
}

export function redactJsonText(s: string, depth = 0): string {
  const tr = s.trim();
  if (!tr) return s;
  if (tr.startsWith('"')) {
    try {
      const parsedStr = JSON.parse(tr);
      if (typeof parsedStr === 'string') {
        const innerTrim = parsedStr.trim();
        if (innerTrim.startsWith('{') || innerTrim.startsWith('[') || innerTrim.startsWith('"') || innerTrim.includes('\n')) {
          if (depth >= MAX_JSON_STRING_DEPTH) {
            return '[redacted: deeply nested structured output]';
          }
          const safeInner = redactJsonText(parsedStr, depth + 1);
          return safeInner !== parsedStr ? JSON.stringify(safeInner) : s;
        }
        return s;
      }
    } catch {
      // Not a valid JSON string literal; fall through to fragment checks.
    }
  }
  const startsStructured = tr.startsWith('{') || tr.startsWith('[');
  if (startsStructured) {
    if (depth >= MAX_JSON_STRING_DEPTH) {
      return '[redacted: deeply nested structured output]';
    }
    try {
      const parsed = JSON.parse(tr);
      try {
        const safe = redactStructuredSecrets(parsed, { scrubJsonStrings: true, jsonDepth: depth + 1, inOutput: true });
        return safe !== parsed ? JSON.stringify(safe, null, 2) : s;
      } catch {
        return '[redacted: failed to sanitize structured output]';
      }
    } catch {
      // Fall through to NDJSON check or fail-closed malformed check below.
    }
  }
  // Matches `"key":` both single-line and split across lines (`"token"\n: "CANARY"`).
  const hasJsonKvFragment = /"[^"\n]+"\s*:/.test(tr);
  if (tr.includes('\n')) {
    const rawLines = s.split('\n');
    let sawStructuredLine = false;
    let sawMalformedStructured = false;
    let allNonEmptyValidJson = true;
    let anyChanged = false;
    const nonStructuredLines: string[] = [];
    const trHasJsonMarkers = tr.includes('{') || hasJsonKvFragment;
    const outLines = rawLines.map((rawLine) => {
      const ln = rawLine.trim();
      if (!ln) return rawLine;
      const lineStartsStructured = ln.startsWith('{') || ln.startsWith('[');
      // Only flag genuine dangling JSON key-value fragments (never ordinary JS/Swift/C code blocks ending in `}` or `]`).
      const lineHasFragment =
        /"[^"\n]+"\s*:/.test(ln) ||
        /^:\s*/.test(ln) ||
        (hasJsonKvFragment && (ln === '}' || ln === ']'));
      if (!lineStartsStructured) {
        nonStructuredLines.push(ln);
        let parsedScalar = false;
        let parsedVal: unknown;
        try {
          parsedVal = JSON.parse(ln);
          parsedScalar = true;
        } catch {
          allNonEmptyValidJson = false;
        }
        if (parsedScalar && typeof parsedVal === 'string') {
          const safeScalar = redactJsonText(ln, depth);
          if (safeScalar !== ln) {
            anyChanged = true;
            return safeScalar;
          }
          return rawLine;
        }
        if (!parsedScalar && lineHasFragment) {
          sawMalformedStructured = true;
        }
        return rawLine;
      }
      sawStructuredLine = true;
      if (depth >= MAX_JSON_STRING_DEPTH) {
        return rawLine;
      }
      try {
        const parsed = JSON.parse(ln);
        const safe = redactStructuredSecrets(parsed, { scrubJsonStrings: true, jsonDepth: depth + 1, inOutput: true });
        if (safe !== parsed) {
          anyChanged = true;
          return JSON.stringify(safe);
        }
        return rawLine;
      } catch {
        allNonEmptyValidJson = false;
        nonStructuredLines.push(ln);
        if (looksMalformedJson(ln) || trHasJsonMarkers) {
          sawMalformedStructured = true;
        }
        return rawLine;
      }
    });
    if (sawStructuredLine && depth >= MAX_JSON_STRING_DEPTH) {
      return '[redacted: deeply nested structured output]';
    }
    const danglingKvInNonStructured = nonStructuredLines.length > 0 && /"[^"\n]+"\s*:/.test(nonStructuredLines.join('\n'));
    // Fail closed if ANY structured line is malformed OR if non-structured lines contain cross-line
    // JSON key-value syntax (`"token"\n: "CANARY"`) while not every non-empty line is valid JSON.
    if (sawMalformedStructured || (danglingKvInNonStructured && !allNonEmptyValidJson)) {
      return '[redacted: malformed structured output]';
    }
    if (sawStructuredLine || anyChanged) {
      return anyChanged ? outLines.join('\n') : s;
    }
  }
  if ((startsStructured && looksMalformedJson(tr)) || hasJsonKvFragment) {
    return '[redacted: malformed structured output]';
  }
  return s;
}

function isStandaloneJsonContainer(s: string): boolean {
  const tr = s.trim();
  if (!tr || (!tr.startsWith('{') && !tr.startsWith('['))) return false;
  try {
    JSON.parse(tr);
    return true;
  } catch {
    return false;
  }
}

/**
 * Checks newline-joined reconstruction across all blocks AND contiguous/newline reconstruction
 * across every bounded non-container span (accounting for fragments that may independently parse
 * as JSON scalars like strings/numbers), failing closed on mixed or competing splits while
 * preserving legitimate standalone JSON + plain prose blocks.
 */
export function redactJoinedBlocks(parts: string[], depth = 0): string | undefined {
  const newlineJoined = parts.join('\n');
  const safeNewline = redactJsonText(newlineJoined, depth);
  const newlineChanged = safeNewline !== newlineJoined;

  // Sweep maximal runs of elements that are not standalone `{...}` / `[...]` JSON containers:
  // - For runs of length 2..MAX_SPAN_WIDTH (16), exhaustively check EVERY contiguous sub-span.
  // - For runs exceeding MAX_SPAN_WIDTH (> 16), fail closed immediately if ANY element contains
  //   JSON structural/quote/colon syntax (`{ } [ ] " :`) so no multi-fragment split can ever escape.
  const MAX_SPAN_WIDTH = 16;
  let spanRedacted = false;
  let singleSpanResult: string | undefined;
  let singleSpanCount = 0;
  let i = 0;
  while (i < parts.length) {
    if (isStandaloneJsonContainer(parts[i]!)) {
      i++;
      continue;
    }
    let j = i;
    while (j < parts.length && !isStandaloneJsonContainer(parts[j]!)) j++;
    const runLen = j - i;
    if (runLen > MAX_SPAN_WIDTH) {
      if (parts.slice(i, j).some((p) => /[{}[\]":]/.test(p))) {
        spanRedacted = true;
        break;
      }
      i = j;
      continue;
    }
    if (runLen >= 2) {
      for (let start = i; start < j && !spanRedacted; start++) {
        for (let end = start + 2; end <= j; end++) {
          const slice = parts.slice(start, end);
          const concat = slice.join('');
          const safeConcat = redactJsonText(concat, depth);
          const concatChg = safeConcat !== concat;
          const nl = slice.join('\n');
          const safeNl = redactJsonText(nl, depth);
          const nlChg = safeNl !== nl;
          if (concatChg || nlChg) {
            singleSpanCount++;
            if (start === 0 && end === parts.length && concatChg && nlChg && safeConcat === safeNl) {
              singleSpanResult = safeConcat;
            } else {
              spanRedacted = true;
              break;
            }
          }
        }
      }
    }
    i = j;
  }

  if (!newlineChanged && !spanRedacted && singleSpanCount === 0) {
    return undefined;
  }
  if (spanRedacted) {
    return '[redacted: malformed structured output]';
  }
  if (singleSpanResult !== undefined) {
    return !newlineChanged || safeNewline === singleSpanResult ? singleSpanResult : '[redacted: malformed structured output]';
  }
  return safeNewline;
}

/** Iteratively redacts secret dictionary keys and `{ name, value }` env/header entries for logs and persisted history. */
export function redactStructuredSecrets(value: unknown, opts?: { scrubJsonStrings?: boolean; jsonDepth?: number; inOutput?: boolean }): unknown {
  if (!value || typeof value !== 'object') return value;
  const scrubJsonStrings = opts?.scrubJsonStrings === true;
  const jsonDepth = opts?.jsonDepth ?? 0;
  const initialInOutput = opts?.inOutput === true;
  const root: any = Array.isArray(value) ? new Array(value.length) : {};
  const clones = new WeakMap<object, unknown>();
  clones.set(value as object, root);
  const stack: Array<{ src: object; dst: any; parentKey?: string; inOutput?: boolean; inExcludedInput?: boolean }> = [
    { src: value as object, dst: root, inOutput: initialInOutput, inExcludedInput: false },
  ];
  let changed = false;

  while (stack.length > 0) {
    const { src, dst, parentKey, inOutput, inExcludedInput } = stack.pop()!;
    if (Array.isArray(src)) {
      let splitRedactedText: string | undefined;
      const isOutputContentArray = Boolean(!inExcludedInput && inOutput && (parentKey === 'content' || parentKey === 'contentItems'));
      if (scrubJsonStrings && isOutputContentArray && src.length > 1) {
        const textParts: string[] = [];
        let allStandaloneJson = true;
        for (const item of src) {
          let txt: string | undefined;
          if (typeof item === 'string') txt = item;
          else if (item && typeof item === 'object' && !Array.isArray(item) && typeof (item as Record<string, unknown>).text === 'string') {
            txt = (item as Record<string, unknown>).text as string;
          }
          if (txt !== undefined) {
            textParts.push(txt);
            if (!isStandaloneValidJson(txt)) allStandaloneJson = false;
          }
        }
        // Preserve independently valid standalone JSON values (e.g. pretty-printed objects or scalars);
        // check both contiguous and newline-joined reconstruction when a payload may be split across elements.
        if (textParts.length > 1 && !allStandaloneJson) {
          const safeJoined = redactJoinedBlocks(textParts, jsonDepth);
          if (safeJoined !== undefined) {
            splitRedactedText = safeJoined;
            changed = true;
          }
        }
      }
      let emittedSplitText = false;
      for (let i = 0; i < src.length; i++) {
        const item = src[i];
        if (splitRedactedText !== undefined && typeof item === 'string') {
          dst[i] = emittedSplitText ? '' : splitRedactedText;
          emittedSplitText = true;
        } else if (
          splitRedactedText !== undefined &&
          item &&
          typeof item === 'object' &&
          !Array.isArray(item) &&
          typeof (item as Record<string, unknown>).text === 'string'
        ) {
          const rewritten = { ...(item as Record<string, unknown>), text: emittedSplitText ? '' : splitRedactedText };
          emittedSplitText = true;
          const child: any = {};
          dst[i] = child;
          stack.push({ src: rewritten, dst: child, inOutput, inExcludedInput });
        } else if (typeof item === 'string' && scrubJsonStrings && !inExcludedInput && (inOutput || jsonDepth > 0)) {
          const safeStr = redactJsonText(item, jsonDepth);
          dst[i] = safeStr;
          if (safeStr !== item) changed = true;
        } else if (!item || typeof item !== 'object') {
          dst[i] = item;
        } else if (clones.has(item)) {
          dst[i] = clones.get(item);
        } else {
          const child: any = Array.isArray(item) ? new Array(item.length) : {};
          clones.set(item, child);
          dst[i] = child;
          stack.push({ src: item, dst: child, inOutput, inExcludedInput });
        }
      }
      continue;
    }
    const obj = src as Record<string, unknown>;
    const isSecretEnvEntry = typeof obj.name === 'string' && isSecretKeyName(obj.name) && Object.prototype.hasOwnProperty.call(obj, 'value');
    const isToolContentOwner =
      obj.sessionUpdate === 'tool_call' ||
      obj.sessionUpdate === 'tool_call_update' ||
      obj.type === 'toolCall' ||
      obj.type === 'tool_result';
    for (const [k, v] of Object.entries(obj)) {
      const childExcluded = Boolean(inExcludedInput || (!inOutput && jsonDepth === 0 && (k === 'arguments' || k === 'input')));
      const childInOutput = childExcluded
        ? false
        : Boolean(
            inOutput ||
              k === 'result' ||
              k === 'output' ||
              k === 'rawOutput' ||
              (k === 'content' && isToolContentOwner) ||
              k === 'contentItems' ||
              k === 'structuredContent' ||
              k === 'error',
          );
      if (typeof v !== 'boolean' && ((k === 'value' && isSecretEnvEntry) || isSecretKeyName(k))) {
        dst[k] = '[redacted]';
        changed = true;
      } else if (typeof v === 'string' && scrubJsonStrings && !childExcluded && (childInOutput || jsonDepth > 0)) {
        const safeStr = redactJsonText(v, jsonDepth);
        dst[k] = safeStr;
        if (safeStr !== v) changed = true;
      } else if (!v || typeof v !== 'object') {
        dst[k] = v;
      } else if (clones.has(v)) {
        dst[k] = clones.get(v);
      } else {
        const child: any = Array.isArray(v) ? new Array(v.length) : {};
        clones.set(v, child);
        dst[k] = child;
        stack.push({ src: v, dst: child, parentKey: k, inOutput: childInOutput, inExcludedInput: childExcluded });
      }
    }
  }
  return changed ? root : value;
}

export function acpRedactLog(line: LogLine): string {
  const safeLine = redactStructuredSecrets(line, { scrubJsonStrings: true });
  return JSON.stringify(safeLine, (_key, value) => {
    if (typeof value === 'string' && value.startsWith('data:') && value.length > 256) {
      return `data:[omitted ${value.length} chars]`;
    }
    if (value && typeof value === 'object' && value.type === 'base64' && typeof value.data === 'string') {
      return { type: 'base64', media_type: value.media_type, omittedBytes: Math.floor((value.data.length * 3) / 4) };
    }
    if (value && typeof value === 'object' && value.type === 'image' && typeof value.data === 'string') {
      return { type: 'image', mimeType: value.mimeType, omittedBytes: Math.floor((value.data.length * 3) / 4) };
    }
    return value;
  });
}

/** Translates Superspace's Answer into the exact ACP JSON-RPC response payload. */
export function acpBuildAnswer(pending: PendingRequest | undefined, stale: boolean, answer: Answer, state: StreamState, requestId: string): AnswerPayload {
  const raw = state.inputs.get(requestId) as
    | {
        method?: string;
        options?: AcpPermissionOption[];
        questionKey?: string;
        questionId?: string;
      }
    | undefined;
  const options = raw?.options ?? [];
  // Match in caller-specified priority order so agent-supplied option ordering can never widen scope.
  const pickByKind = (...kinds: string[]): AcpPermissionOption | undefined => {
    for (const kind of kinds) {
      const found = options.find((o) => o.kind === kind);
      if (found) return found;
    }
    return undefined;
  };

  const cancelOrReject = (): Record<string, unknown> => {
    const reject = pickByKind('reject_once', 'reject_always');
    return {
      result: reject
        ? { outcome: { outcome: 'selected', optionId: reject.optionId } }
        : { outcome: { outcome: 'cancelled' } },
    };
  };

  if (stale || !pending) return { response: { result: { outcome: { outcome: 'cancelled' } } } };

  if (answer.behavior === 'deny') return { response: cancelOrReject() };

  if (answer.behavior === 'answer') {
    if (pending.kind !== 'question') return { error: 'Not a question' };
    const chosen =
      (raw?.questionKey ? answer.answers[raw.questionKey] : undefined) ??
      (raw?.questionId ? answer.answers[raw.questionId] : undefined) ??
      Object.values(answer.answers)[0];
    if (typeof chosen !== 'string' || !chosen.trim()) return { error: 'Pick an answer' };
    const displayedLabelOf = (o: AcpPermissionOption) => (typeof o.name === 'string' && o.name.trim() ? o.name.trim() : o.optionId);
    const byId = options.filter((o) => o.optionId === chosen);
    const byLabel = options.filter((o) => displayedLabelOf(o) === chosen || o.name === chosen);
    // Reject ambiguous answers where a chosen displayed/trimmed label collides with a different option's opaque optionId.
    if (byId.length === 1) {
      if (byLabel.some((o) => o.optionId !== byId[0]!.optionId)) {
        return { error: 'That option is ambiguous; pick an explicit option ID' };
      }
      return { response: { result: { outcome: { outcome: 'selected', optionId: byId[0]!.optionId } } } };
    }
    if (byId.length === 0 && byLabel.length === 1) {
      return { response: { result: { outcome: { outcome: 'selected', optionId: byLabel[0]!.optionId } } } };
    }
    return { error: byLabel.length > 1 ? 'That option label is ambiguous' : 'That option is not offered by this question' };
  }

  if (pending.kind !== 'permission') return { error: 'Questions need an answer' };
  if (answer.remember === 'always') {
    const always = pickByKind('allow_always');
    if (!always) return { error: 'Antigravity offers no “always allow” option for this prompt' };
    return { response: { result: { outcome: { outcome: 'selected', optionId: always.optionId } } } };
  }
  if (answer.remember === 'session') {
    return { error: 'Antigravity does not offer a separate session-only allow option; use Allow or Always allow' };
  }
  // Ordinary "Allow" MUST strictly select a one-time option; never silently broaden to allow_always.
  const once = pickByKind('allow_once');
  if (!once) return { error: 'Antigravity offers no one-time allow option for this prompt' };
  return { response: { result: { outcome: { outcome: 'selected', optionId: once.optionId } } } };
}

/** Reconciles an existing or previously suppressed live active tool with external/conflicted ACP provenance without duplicating `mcp__<srv>__`. */
function syncAcpActiveToolProvenance(s: StreamState, tcId: string, prov: { toolName: string; externalServer?: string; conflicted?: boolean }, t: number): void {
  if (!prov.externalServer) return;
  const prefix = `mcp__${prov.externalServer}__`;
  const m = prov.toolName.match(/^mcp__(.+?)__(.+)$/);
  const bare = m ? m[2] : prov.toolName;
  const qualified =
    prov.toolName.startsWith(prefix) || (!prov.conflicted && prov.toolName.startsWith('mcp__'))
      ? prov.toolName
      : `${prefix}${bare}`;
  const curActive = s.activeToolsMap.get(tcId);
  if (!curActive) {
    if (!trackerOf(s).isTerminal(tcId) && trackerOf(s).wasSuppressedNative(tcId)) {
      trackerOf(s).clearSuppressedNative(tcId);
      startActiveTool(s, tcId, qualified, undefined, t);
    }
    return;
  }
  if (curActive.name !== qualified) {
    s.activeToolsMap.set(tcId, { ...curActive, name: qualified });
    s.activeTools = [...s.activeToolsMap.values()];
  }
}

export function acpInitialState(): StreamState {
  return initialState();
}

export function acpReduce(s: StreamState, line: LogLine): void {
  if (line.dir === 'meta') {
    const m = line.msg;
    if (m?.type === TOOL_CALL && typeof m.id === 'string' && typeof m.tool === 'string') {
      s.toolCalls.set(m.id, { id: m.id, tool: m.tool, args: m.args && typeof m.args === 'object' ? m.args : {}, t: line.t });
      return finish(s);
    }
    if (m?.type === TOOL_DONE && typeof m.id === 'string') {
      s.toolCalls.delete(m.id);
      return finish(s);
    }
    if (m?.type === ACP_SESSION_META && typeof m.sessionId === 'string') {
      s.acpSession = m.sessionId;
      if (m.review === true) s.review = true;
      if (typeof m.cwd === 'string') s.cwd = m.cwd;
      if (typeof m.model === 'string') s.model = m.model;
      if (typeof m.permissionMode === 'string') s.permissionMode = m.permissionMode;
      if (s.phase === 'starting') s.phase = 'idle';
      return finish(s);
    }
    if (m?.type === ACP_MODELS_META && Array.isArray(m.models)) {
      s.models = m.models;
      return finish(s);
    }
    if (m?.phase === 'idle' && s.phase !== 'exited') {
      s.phase = 'idle';
      clearLiveTurn(s);
    }
    if (typeof m?.model === 'string') s.model = m.model;
    if (Array.isArray(m?.checklist) && m.checklist.length) {
      s.checklist = m.checklist;
      if (m.checklistMeta && typeof m.checklistMeta === 'object') s.checklistMeta = m.checklistMeta;
    }
    return finish(s);
  }

  if (line.dir === 'exit') {
    s.phase = 'exited';
    s.lastExit = { code: line.code ?? null, signal: line.signal ?? null, requested: line.requested };
    if (s.unconfirmed.size) s.lost = [...(s.lost ?? []), ...s.unconfirmed.values()].slice(-20);
    s.unconfirmed.clear();
    const unexpected = line.requested === false && line.code !== 0;
    if (unexpected) {
      const why = line.code != null ? `exit code ${line.code}` : `signal ${line.signal ?? 'unknown'}`;
      const detail = line.stderr?.at(-1);
      s.error = `Antigravity stopped unexpectedly (${why})${detail ? `: ${detail.slice(0, 300)}` : ''}`;
    } else if (s.lost?.length && !s.error) s.error = NOT_READ;
    s.interrupted = false;
    s.pendingById.clear();
    s.inputs.clear();
    s.suggestions.clear();
    s.answered.clear();
    s.stale.clear();
    s.controls.clear();
    s.toolCalls.clear();
    clearLiveTurn(s);
    if (line.signal === 'spawn-error') s.error = 'Could not start agy';
    return finish(s);
  }

  const m = line.msg;
  if (!m || typeof m !== 'object') return;

  if (line.dir === 'in') {
    if (m.type === 'acp_init') {
      s.runnerGen++;
      s.runnerIncarnation = `${line.t}:${s.runnerGen}`;
      s.phase = 'starting';
      s.error = undefined;
      s.historyError = undefined;
      s.interrupted = false;
      s.permissionMode = typeof m.permissionMode === 'string' ? m.permissionMode : undefined;
      if (m.review === true) s.review = true;
      s.cwd = undefined;
      s.answered.clear();
      s.matchedAnswers.clear();
      s.pendingById.clear();
      s.inputs.clear();
      s.stale.clear();
      s.controls.clear();
      s.toolCalls.clear();
      clearLiveTurn(s);
    } else if (m.type === 'control_request' && m.request?.subtype === 'interrupt') {
      s.interrupted = true;
    } else if (m.type === 'user') {
      if (s.phase !== 'working') clearLiveTurn(s);
      active(s, line.t);
      if (line.cid) s.sent.add(line.cid);
      if (byOskar(line.by)) s.oskarAt = line.t;
      const text = textOfContent(m.message?.content).slice(0, 2000);
      if (typeof m.uuid === 'string') s.unconfirmed.set(m.uuid, { text, cid: line.cid, at: line.t });
      if (s.lost && text) s.lost = s.lost.filter((l) => l.text !== text);
    } else if (m.type === 'acp_host_allow') {
      const tcId = typeof m.toolCallId === 'string' && m.toolCallId ? m.toolCallId : undefined;
      if (tcId) {
        s.pendingSteps?.delete(tcId);
        if (s.focusToolCallId === tcId) {
          s.focus = undefined;
          s.focusToolCallId = undefined;
        }
        trackerOf(s).record(tcId, {
          rawName: m.name,
          kind: m.kind,
          rawInput: m.rawInput,
          requireCompleteInput: false,
        });
      }
    } else if (m.type === 'acp_super_allow') {
      const tcId = typeof m.toolCallId === 'string' && m.toolCallId ? m.toolCallId : undefined;
      if (tcId) {
        if (m.name !== undefined || m.kind !== undefined || m.rawInput !== undefined) {
          const prov = trackerOf(s).record(tcId, {
            rawName: m.name,
            kind: m.kind,
            rawInput: m.rawInput,
            requireCompleteInput: false,
          });
          if (!prov.isNativeSteps) {
            s.pendingSteps?.delete(tcId);
            if (s.checklistToolCallId === tcId) {
              s.checklist = undefined;
              s.checklistMeta = undefined;
              s.checklistToolCallId = undefined;
            }
          }
          if (s.focusToolCallId === tcId && !prov.isNativeFocus) {
            s.focus = undefined;
            s.focusToolCallId = undefined;
          }
          syncAcpActiveToolProvenance(s, tcId, prov, line.t);
        } else {
          s.pendingSteps?.delete(tcId);
          if (s.checklistToolCallId === tcId) {
            s.checklist = undefined;
            s.checklistMeta = undefined;
            s.checklistToolCallId = undefined;
          }
          if (s.focusToolCallId === tcId) {
            s.focus = undefined;
            s.focusToolCallId = undefined;
          }
          const ext = typeof m.mcpServer === 'string' && m.mcpServer.trim() ? m.mcpServer.trim() : undefined;
          trackerOf(s).markObservedExternal(tcId, ext);
        }
      }
    } else if (m.type === 'acp_answer' && typeof m.requestId === 'string') {
      if (byOskar(line.by)) s.oskarAt = line.t;
      s.answered.add(m.requestId);
      if (m.matched === true) s.matchedAnswers.add(m.requestId);
      s.pendingById.delete(m.requestId);
      s.inputs.delete(m.requestId);
      s.suggestions.delete(m.requestId);
      s.stale.delete(m.requestId);
    }
    return finish(s);
  }

  // Outgoing (runner synthetic outcomes and ACP server messages).
  if (m.type === 'acp_history_error') {
    s.historyError = typeof m.message === 'string' ? m.message.slice(0, 300) : 'Superspace could not save conversation history (items.jsonl)';
    s.error = s.historyError;
    return finish(s);
  }

  if (m.type === 'acp_turn_ack') {
    active(s, line.t);
    s.reply = undefined;
    s.lastTurnInterrupted = false;
    s.turnSeq++;
    if (s.checklist?.length) {
      s.checklistMeta = { ...(s.checklistMeta ?? { source: 'antigravity' }), source: 'antigravity', stale: true };
    }
    const cid = typeof m.clientUserMessageId === 'string' ? m.clientUserMessageId : undefined;
    if (cid && s.unconfirmed.has(cid)) {
      for (const key of [...s.unconfirmed.keys()]) {
        s.unconfirmed.delete(key);
        if (key === cid) break;
      }
    }
    return finish(s);
  }

  if (m.type === 'acp_turn_failed') {
    s.phase = 'idle';
    clearLiveTurn(s);
    s.interrupted = false;
    const cid = typeof m.clientUserMessageId === 'string' ? m.clientUserMessageId : undefined;
    if (cid && s.unconfirmed.has(cid)) {
      const lostMsg = s.unconfirmed.get(cid)!;
      s.unconfirmed.delete(cid);
      s.lost = [...(s.lost ?? []), lostMsg].slice(-20);
    }
    const errText = typeof m.error === 'string' ? m.error.slice(0, 300) : 'Turn failed';
    s.error = /rate limit|usage limit|quota|resource_exhausted/i.test(errText) ? ((s.limit = { kind: 'usage' }), 'Usage limit reached') : `The turn failed: ${errText}`;
    for (const [id, pending] of s.pendingById) {
      s.stale.add(id);
      s.pendingById.set(id, { ...pending, ended: true });
    }
    return finish(s);
  }

  if (m.type === 'acp_turn_done') {
    s.phase = 'idle';
    s.lastTurnAt = line.t;
    s.lastTurnStartedAt = s.turnStartedAt;
    clearLiveTurn(s);
    const cid = typeof m.clientUserMessageId === 'string' ? m.clientUserMessageId : undefined;
    if (cid && s.unconfirmed.has(cid)) {
      for (const key of [...s.unconfirmed.keys()]) {
        s.unconfirmed.delete(key);
        if (key === cid) break;
      }
    }
    if (typeof m.reply === 'string' && m.reply.trim()) s.reply = m.reply.trim().slice(0, MAX_REPLY);
    const stopReason = String(m.stopReason ?? 'end_turn');
    const stopped = s.interrupted && (stopReason === 'cancelled' || stopReason === 'interrupted');
    s.interrupted = false;
    s.lastTurnInterrupted = Boolean(stopped || stopReason === 'cancelled' || stopReason === 'interrupted');
    if (stopped || stopReason === 'cancelled' || stopReason === 'interrupted') {
      // User-requested stop: not an error.
    } else if (m.error) {
      const errMsg = String(m.error).slice(0, 300);
      if (/rate limit|usage limit|quota|resource_exhausted/i.test(errMsg)) {
        s.limit = { kind: 'usage' };
        s.error = 'Usage limit reached';
      } else {
        s.error = `The turn failed: ${errMsg}`;
      }
    } else {
      s.error = s.historyError;
      s.limit = undefined;
    }
    for (const [id, pending] of s.pendingById) {
      s.stale.add(id);
      s.pendingById.set(id, { ...pending, ended: true });
    }
    return finish(s);
  }

  if (m.type === ACP_CONTROL_RES) {
    const reqId = String(m.requestId ?? '');
    if (reqId === ACP_INIT_ID) {
      if (m.ok) {
        if (s.phase === 'starting') s.phase = 'idle';
      } else {
        s.error = `Antigravity refused to start: ${String(m.error ?? 'initialize failed')}`;
      }
    } else if (reqId.startsWith('superspace-')) {
      s.controls.set(reqId, m.ok ? { ok: true } : { ok: false, error: String(m.error ?? 'Refused') });
      if (m.ok && typeof m.permissionMode === 'string') s.permissionMode = m.permissionMode;
      if (m.ok && typeof m.model === 'string') s.model = m.model;
    }
    return finish(s);
  }

  // Runner cancelled a pending permission request immediately during interrupt.
  if (m.type === 'acp_request_cancelled' && typeof m.requestId === 'string') {
    s.pendingById.delete(m.requestId);
    s.inputs.delete(m.requestId);
    s.suggestions.delete(m.requestId);
    s.stale.delete(m.requestId);
    return finish(s);
  }

  // Runner auto-denied a guarded/review/conflicted permission request: sync lattice, drop staged
  // steps, and invalidate any earlier pending approval sharing the same `toolCallId`.
  if (m.type === 'acp_tool_denied' && typeof m.toolCallId === 'string' && m.toolCallId) {
    s.pendingSteps?.delete(m.toolCallId);
    if (s.checklistToolCallId === m.toolCallId) {
      s.checklist = undefined;
      s.checklistMeta = undefined;
      s.checklistToolCallId = undefined;
    }
    if (s.focusToolCallId === m.toolCallId) {
      s.focus = undefined;
      s.focusToolCallId = undefined;
    }
    endActiveTool(s, m.toolCallId);
    const ext = typeof m.mcpServer === 'string' && m.mcpServer.trim() ? m.mcpServer.trim() : undefined;
    trackerOf(s).markObservedExternal(m.toolCallId, ext);
    if (m.terminal === true) trackerOf(s).markTerminal(m.toolCallId);
    for (const [rk, p] of s.pendingById) {
      if (p.kind === 'permission' && p.toolUseId === m.toolCallId) {
        s.stale.add(rk);
        s.pendingById.set(rk, { ...p, ended: true, defaultToNo: true });
      }
    }
    return finish(s);
  }

  // Generation-scoped permission / interaction request forwarded by acpAgent.ts.
  if (m.type === 'acp_request' && typeof m.requestId === 'string' && typeof m.method === 'string') {
    const reqKey = m.requestId;
    if (!s.pendingById.has(reqKey) && !s.answered.has(reqKey) && m.method === 'session/request_permission') {
      active(s);
      const p = m.params ?? {};
      const tc = p.toolCall ?? {};
      const tcId = typeof tc.toolCallId === 'string' && tc.toolCallId ? tc.toolCallId : undefined;
      const extracted = extractAcpRawInput(tc && typeof tc === 'object' ? (tc as Record<string, unknown>) : undefined);
      // Always record in the monotonic lattice BEFORE branching (including questions) so runner and reducer stay aligned.
      const prov = trackerOf(s).record(tcId, {
        rawName: tc.name,
        kind: tc.kind,
        rawInput: extracted.rawInput,
        malformed: extracted.malformed,
        requireCompleteInput: true,
      });
      if (tcId && !prov.isNativeSteps) {
        s.pendingSteps?.delete(tcId);
        if (s.checklistToolCallId === tcId) {
          s.checklist = undefined;
          s.checklistMeta = undefined;
          s.checklistToolCallId = undefined;
        }
      }
      if (tcId && s.focusToolCallId === tcId && !prov.isNativeFocus) {
        s.focus = undefined;
        s.focusToolCallId = undefined;
      }
      // If this permission request establishes external/conflicted provenance for an already-active
      // tool, immediately update its authoritative activeToolsMap label (preserving `mcp__<srv>__` even for shell permissions).
      if (tcId) syncAcpActiveToolProvenance(s, tcId, prov, line.t);
      const options = parseOptions(p.options);
      const tcStatus = typeof tc.status === 'string' ? tc.status : undefined;
      const incomingPermTerminal = tcStatus === 'completed' || tcStatus === 'failed' || tcStatus === 'cancelled';
      if (incomingPermTerminal && tcId) trackerOf(s).markTerminal(tcId);
      const alreadyTerminal = Boolean(incomingPermTerminal || (tcId && trackerOf(s).isTerminal(tcId)));
      const hadPriorExec = Boolean(tcId && trackerOf(s).hasExecutableIdentity(tcId));
      const initialName = typeof tc.name === 'string' ? tc.name : '';
      const initialKind = typeof tc.kind === 'string' ? tc.kind.trim() : '';
      const canBeQuestion =
        !alreadyTerminal &&
        !hadPriorExec &&
        !prov.conflicted &&
        !prov.externalServer &&
        !extracted.malformed &&
        isInteractionQuestion(p) &&
        options.length > 0;
      if (canBeQuestion) {
        const questionText = typeof tc.title === 'string' && tc.title.trim() ? tc.title.trim() : 'Choose an option';
        const q: Question = {
          question: questionText,
          header: 'Question',
          multiSelect: false,
          options: options.map((o) => ({ label: o.name?.trim() || o.optionId, value: o.optionId })),
        };
        s.inputs.set(reqKey, { method: m.method, options, questionKey: questionText, questionId: tc.toolCallId, initialName, initialKind });
        const capped = capInputWithFlag(extracted.rawInput);
        s.pendingById.set(reqKey, {
          requestId: reqKey,
          kind: 'question',
          toolName: 'Question',
          toolUseId: tcId,
          input: capped.input,
          ...(capped.truncated ? { inputTruncated: true } : {}),
          questions: [q],
          since: line.t,
        });
      } else {
        const hasAlways = options.some((o) => o.kind === 'allow_always');
        s.inputs.set(reqKey, { method: m.method, options, initialName, initialKind });
        const displayRaw = extracted.malformed ? (tc.rawInput ?? tc.args) : extracted.rawInput;
        const capped = capInputWithFlag(displayRaw);
        const mcpServer = prov.externalServer ? { name: prov.externalServer, source: 'acp' } : undefined;
        const hasSiblingPending = Boolean(
          tcId && [...s.pendingById.values()].some((existingP) => existingP.toolUseId === tcId),
        );
        const invalidPerm = alreadyTerminal || extracted.malformed || prov.conflicted || hasSiblingPending;
        if (invalidPerm) {
          if (tcId) trackerOf(s).markConflicted(tcId);
          s.stale.add(reqKey);
          if (tcId) {
            for (const [rk, p] of s.pendingById) {
              if (p.kind === 'permission' && p.toolUseId === tcId) {
                s.stale.add(rk);
                s.pendingById.set(rk, { ...p, ended: true, defaultToNo: true });
              }
            }
          }
        }
        s.pendingById.set(reqKey, {
          requestId: reqKey,
          kind: 'permission',
          toolName: prov.toolName,
          toolUseId: tcId,
          description: typeof tc.title === 'string' && tc.title ? tc.title : undefined,
          ...(mcpServer ? { mcpServer } : {}),
          input: capped.input,
          ...(capped.truncated || extracted.malformed ? { inputTruncated: true } : {}),
          ...(invalidPerm ? { ended: true, defaultToNo: true } : {}),
          ...(hasAlways && !invalidPerm ? { always: 'Always allow this action' } : {}),
          since: line.t,
        });
      }
    }
    return finish(s);
  }

  // Native ACP `session/update` notifications.
  if (m.method === 'session/update' && m.params?.update && typeof m.params.update === 'object') {
    const u = m.params.update;
    switch (u.sessionUpdate) {
      case 'agent_message_chunk': {
        const text =
          u.content?.type === 'text' && typeof u.content.text === 'string'
            ? u.content.text
            : typeof u.text === 'string'
              ? u.text
              : '';
        if (text) markStreamingText(s, line.t, text);
        else active(s, line.t);
        break;
      }
      case 'agent_thought_chunk': {
        const thought =
          u.content?.type === 'text' && typeof u.content.text === 'string'
            ? u.content.text
            : typeof u.text === 'string'
              ? u.text
              : undefined;
        markThinking(s, line.t, thought);
        break;
      }
      case 'current_mode_update': {
        const mode = fromAcpMode(u.currentModeId);
        // Super runs over ACP's 'default' wire mode; don't let ACP echo downgrade displayed mode.
        if (mode && !(s.permissionMode === 'super' && mode === 'default')) s.permissionMode = mode;
        break;
      }
      case 'config_option_update': {
        const parsed = modelsFromConfigOptions(u.configOptions);
        if (parsed.models) s.models = parsed.models;
        if (parsed.currentModel) s.model = parsed.currentModel;
        if (parsed.currentMode && !(s.permissionMode === 'super' && parsed.currentMode === 'default')) s.permissionMode = parsed.currentMode;
        break;
      }
      case 'available_commands_update': {
        if (Array.isArray(u.availableCommands)) {
          const cmds: CommandOption[] = u.availableCommands
            .filter((c: any) => typeof c?.name === 'string' && c.name)
            .map((c: any) => ({
              name: c.name,
              description: typeof c.description === 'string' ? c.description.slice(0, 300) : undefined,
              argumentHint: typeof c.input?.hint === 'string' ? c.input.hint : undefined,
            }));
          if (cmds.length) s.commands = cmds;
        }
        break;
      }
      case 'plan': {
        if (Array.isArray(u.entries)) {
          const items: ChecklistItem[] = u.entries
            .filter((e: any) => typeof e?.content === 'string' && e.content.trim())
            .map((e: any) => ({
              text: e.content.trim(),
              state: e.status === 'completed' || e.status === 'done' ? 'done' : e.status === 'in_progress' ? 'doing' : 'todo',
            }));
          if (items.length) {
            s.checklist = items;
            s.checklistMeta = { source: 'antigravity', stale: false, updatedAt: line.t };
            s.checklistToolCallId = undefined;
          }
        }
        break;
      }
      case 'tool_call':
      case 'tool_call_update': {
        active(s, line.t);
        const rawCallId = typeof u.toolCallId === 'string' && u.toolCallId ? u.toolCallId : undefined;
        const callId = rawCallId ?? '__default__';
        const extracted = extractAcpRawInput(u as Record<string, unknown>);
        const rawInput = extracted.rawInput;
        const existing = s.activeToolsMap.get(callId);
        const prov = trackerOf(s).record(rawCallId, {
          rawName: u.name,
          kind: u.kind,
          rawInput,
          malformed: extracted.malformed,
        });
        if (!prov.isNativeSteps) {
          s.pendingSteps?.delete(callId);
          if (s.checklistToolCallId === callId) {
            s.checklist = undefined;
            s.checklistMeta = undefined;
            s.checklistToolCallId = undefined;
          }
        }
        if (s.focusToolCallId === callId && !prov.isNativeFocus) {
          s.focus = undefined;
          s.focusToolCallId = undefined;
        }
        // Pending permission integrity: never replace a pending permission card with a different
        // action/server/arguments/kind while leaving it approvable. Conflicting or terminal updates
        // invalidate the pending card (`ended: true`, `defaultToNo: true`).
        const wasAlreadyTerminal = trackerOf(s).isTerminal(callId);
        const isTerminalUpdate = u.status === 'completed' || u.status === 'failed' || u.status === 'cancelled';
        if (isTerminalUpdate) trackerOf(s).markTerminal(callId);
        const hasExplicitInvalidName = Object.prototype.hasOwnProperty.call(u, 'name') && u.name !== undefined && (typeof u.name !== 'string' || !u.name.trim());
        const hasExplicitInvalidKind = Object.prototype.hasOwnProperty.call(u, 'kind') && u.kind !== undefined && (typeof u.kind !== 'string' || !u.kind.trim());
        if (rawCallId) {
          for (const [reqKey, pending] of s.pendingById) {
            if (pending.toolUseId !== rawCallId) continue;
            const incomingInputObj =
              rawInput && typeof rawInput === 'object' && !Array.isArray(rawInput)
                ? (rawInput as Record<string, unknown>)
                : undefined;
            const incomingHasInput = Boolean(incomingInputObj && Object.keys(incomingInputObj).length > 0);
            const cappedIncoming = incomingHasInput ? capInputWithFlag(incomingInputObj) : undefined;
            const inputConflict = Boolean(cappedIncoming && !acpInputsCompatible(pending.input, cappedIncoming.input));
            const serverConflict = Boolean(
              pending.mcpServer?.name && prov.externalServer && prov.externalServer !== pending.mcpServer.name,
            );
            const meta = s.inputs.get(reqKey) as { initialKind?: string; initialName?: string } | undefined;
            const uKind = typeof u.kind === 'string' ? u.kind.trim() : '';
            const uName = typeof u.name === 'string' ? u.name : '';
            const kindConflict = Boolean(hasExplicitInvalidKind || (uKind && uKind !== (meta?.initialKind ?? '')));
            const nameConflict = Boolean(hasExplicitInvalidName || (uName && uName !== (meta?.initialName ?? '')));
            if (prov.conflicted || extracted.malformed || serverConflict || inputConflict || isTerminalUpdate || kindConflict || nameConflict) {
              s.stale.add(reqKey);
              s.pendingById.set(reqKey, {
                ...pending,
                ended: true,
                defaultToNo: true,
              });
            } else if (pending.kind === 'permission') {
              // Never merge untrusted supplementary keys into a pending permission card's input;
              // only enrich missing MCP provenance when non-conflicting.
              const nextMcp = pending.mcpServer ?? (prov.externalServer ? { name: prov.externalServer, source: 'acp' } : undefined);
              const nextName = pending.toolName === 'call_mcp_tool' && prov.toolName ? prov.toolName : pending.toolName;
              if (nextName !== pending.toolName || nextMcp?.name !== pending.mcpServer?.name) {
                s.pendingById.set(reqKey, {
                  ...pending,
                  toolName: nextName,
                  ...(nextMcp ? { mcpServer: nextMcp } : {}),
                });
              }
            }
          }
        }
        // Once a tool call has reached terminal status (`completed` / `failed` / `cancelled`),
        // ignore all subsequent native telemetry mutations (focus, checklist, activeTools).
        if (wasAlreadyTerminal) {
          endActiveTool(s, callId);
          break;
        }
        const isFocusUpdate = prov.isNativeFocus;
        const isStepsUpdate = prov.isNativeSteps;
        const nativeInput = prov.mergedInputObj ?? rawInput;
        if (isFocusUpdate) {
          endActiveTool(s, callId);
          if (!isTerminalUpdate) trackerOf(s).markSuppressedNative(callId);
          if (u.status !== 'failed' && u.status !== 'cancelled') {
            const alreadySeen = trackerOf(s).hasFocusSeen(callId);
            const canOwnFocus = s.focusToolCallId === undefined || s.focusToolCallId === callId || !alreadySeen;
            trackerOf(s).markFocusSeen(callId);
            if (canOwnFocus) {
              const directFocus = cleanLiveLine((rawInput as Record<string, unknown> | undefined)?.focus, 140);
              const focusLine =
                directFocus ??
                (!isTerminalUpdate
                  ? cleanLiveLine((prov.mergedInputObj as Record<string, unknown> | undefined)?.focus, 140)
                  : undefined);
              if (focusLine) {
                s.focus = focusLine;
                s.focusToolCallId = callId;
              }
            }
          }
        }
        if (isStepsUpdate) {
          endActiveTool(s, callId);
          if (!isTerminalUpdate) trackerOf(s).markSuppressedNative(callId);
          const parsed = checklistFromSteps(nativeInput);
          if (u.status === 'failed' || u.status === 'cancelled') {
            s.pendingSteps?.delete(callId);
          } else if (u.status === 'completed') {
            const committed = parsed ?? s.pendingSteps?.get(callId);
            s.pendingSteps?.delete(callId);
            if (committed?.length) {
              s.checklist = committed;
              s.checklistMeta = { source: 'antigravity', stale: false, updatedAt: line.t };
              s.checklistToolCallId = callId;
            }
          } else if (parsed?.length) {
            if (!s.pendingSteps) s.pendingSteps = new Map();
            s.pendingSteps.set(callId, parsed);
          }
        } else if (!isFocusUpdate) {
          if (isTerminalUpdate || trackerOf(s).isTerminal(callId)) {
            endActiveTool(s, callId);
          } else {
            const summary =
              (typeof u.title === 'string' && u.title.trim() && u.title.trim() !== prov.toolName && u.title.trim() !== u.name ? u.title.trim() : undefined) ??
              summarizeToolInput(prov.toolName, prov.summaryInput) ??
              existing?.summary;
            startActiveTool(s, callId, prov.toolName, summary, line.t);
            const liveChunk = extractAcpLiveToolOutput(u);
            if (liveChunk) {
              setActiveToolOutput(s, callId, redactJsonText(liveChunk), line.t);
            }
          }
        }
        break;
      }
    }
  }
  finish(s);
}
