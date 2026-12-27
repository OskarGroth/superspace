// What the message fields share: attaching files (paste, drop or pick) and suggestions
// for slash commands and skills ("/" at the start) and files ("@").

import { createEffect, createSignal, For, onCleanup, Show } from 'solid-js';
import type { Attachment, CommandOption } from '../../shared/types.ts';
import { lookupMentionHandle, matchMentionQuery } from '../../shared/mentions.ts';

export interface PendingFile extends Attachment {
  id: string;
  size: number;
  /** An object URL for image thumbnails. */
  preview?: string;
}

function read(file: File): Promise<PendingFile> {
  return new Promise((resolve, reject) => {
    const reader = new FileReader();
    reader.onerror = () => reject(reader.error);
    reader.onload = () => {
      const url = String(reader.result);
      resolve({
        id: crypto.randomUUID(),
        name: file.name || 'pasted image',
        type: file.type,
        size: file.size,
        data: url.slice(url.indexOf(',') + 1),
        preview: file.type.startsWith('image/') ? URL.createObjectURL(file) : undefined,
      });
    };
    reader.readAsDataURL(file);
  });
}

// The host's limits (server/attachments.ts), checked here too so a file that would be
// refused is never read or queued.
const MAX_FILES = 10;
const IMAGE = /^image\/(png|jpeg|gif|webp)$/;
function refusal(file: File): string | undefined {
  if (IMAGE.test(file.type)) return file.size > 5 * 1024 * 1024 ? `${file.name} is larger than 5 MB` : undefined;
  if (file.type === 'application/pdf') return file.size > 20 * 1024 * 1024 ? `${file.name} is larger than 20 MB` : undefined;
  if (file.type.startsWith('image/')) return `${file.name}: only PNG, JPEG, GIF and WebP images`;
  if (/^(audio|video)\/|zip|octet-stream|msword|officedocument/.test(file.type)) return `${file.name}: only images, PDFs and text files`;
  return file.size > 512 * 1024 ? `${file.name} is larger than 512 KB` : undefined;
}

interface Suggestion {
  id: string;
  kind: 'command' | 'mention' | 'file';
  label: string;
  detail?: string;
  /** Replaces the typed token. */
  insert: string;
}

function splitFileDisplay(path: string): { name: string; dir?: string } {
  const slash = path.lastIndexOf('/');
  if (slash < 0) return { name: path };
  return { name: path.slice(slash + 1), dir: path.slice(0, slash) };
}

function commandScore(c: CommandOption, q: string): number {
  if (!q) return 0;
  const name = c.name.toLowerCase();
  if (name.startsWith(q)) return 0;
  if (name.includes(q)) return 1;
  const desc = (c.description ?? '').toLowerCase();
  if (desc.includes(q)) return 2;
  // Subsequence fuzzy match on command name
  let qi = 0;
  for (let i = 0; i < name.length && qi < q.length; i++) {
    if (name[i] === q[qi]) qi++;
  }
  return qi === q.length ? 3 : -1;
}

/** The token being typed at the caret: a command at the very start (including `/ss <subcmd>`), or an @-path anywhere. */
function tokenAt(text: string, caret: number): { kind: 'command' | 'file'; query: string; start: number } | undefined {
  const before = text.slice(0, caret);
  const command = /^\/(ss(?:\s+[^\s]*)?|[^\s]*)$/.exec(before);
  if (command) return { kind: 'command', query: command[1], start: 0 };
  const file = /(^|\s)@([^\s@]*)$/.exec(before);
  if (file) return { kind: 'file', query: file[2], start: caret - file[2].length - 1 };
  return undefined;
}

export function messageInput(opts: {
  commands: () => CommandOption[];
  files: (query: string) => Promise<string[]>;
  mentions?: () => boolean;
}) {
  const [files, setFiles] = createSignal<PendingFile[]>([]);
  const [error, setError] = createSignal<string>();
  const [suggestions, setSuggestions] = createSignal<Suggestion[]>([]);
  const [active, setActive] = createSignal(0);
  let token: ReturnType<typeof tokenAt>;
  let lookup = 0;

  const add = async (list: Iterable<File>) => {
    const problems: string[] = [];
    const ok: File[] = [];
    for (const file of list) {
      const why = refusal(file);
      if (why) problems.push(why);
      else if (files().length + ok.length >= MAX_FILES) problems.push(`At most ${MAX_FILES} files per message`);
      else ok.push(file);
    }
    setError(problems.length ? [...new Set(problems)].join('; ') : undefined);
    try {
      const read_ = await Promise.all(ok.map(read));
      setFiles((f) => [...f, ...read_]);
    } catch (err) {
      setError(`Couldn’t read the file: ${(err as Error).message}`);
    }
  };
  const remove = (id: string) =>
    setFiles((f) => {
      const gone = f.find((x) => x.id === id);
      if (gone?.preview) URL.revokeObjectURL(gone.preview);
      return f.filter((x) => x.id !== id);
    });
  const clear = () => {
    for (const f of files()) if (f.preview) URL.revokeObjectURL(f.preview);
    setFiles([]);
    setError(undefined);
  };
  onCleanup(() => {
    for (const f of files()) if (f.preview) URL.revokeObjectURL(f.preview);
  });
  const close = () => {
    lookup++;
    setSuggestions([]);
  };
  /** The attachments to send. */
  const attachments = (): Attachment[] => files().map(({ name, type, data }) => ({ name, type, data }));
  /** Restores previously read attachments (e.g. carried over from a rate-limited session draft). */
  const restore = (list: Attachment[]) => {
    if (!list.length) return;
    const restored: PendingFile[] = list.slice(0, MAX_FILES).map((a) => {
      let preview: string | undefined;
      let size = Math.floor((a.data.length * 3) / 4);
      if (a.type.startsWith('image/') && typeof atob === 'function') {
        try {
          const bin = atob(a.data);
          const bytes = new Uint8Array(bin.length);
          for (let i = 0; i < bin.length; i++) bytes[i] = bin.charCodeAt(i);
          size = bytes.byteLength;
          preview = URL.createObjectURL(new Blob([bytes], { type: a.type }));
        } catch {
          // Leave without thumbnail preview if base64 decoding fails.
        }
      }
      return { id: crypto.randomUUID(), name: a.name, type: a.type, data: a.data, size, preview };
    });
    setFiles((prev) => [...prev, ...restored].slice(0, MAX_FILES));
  };

  /** Updates suggestions for the token at the caret. */
  const update = (el: HTMLTextAreaElement) => {
    const caret = el.selectionStart ?? el.value.length;
    const before = el.value.slice(0, caret);
    const mentionMatch = opts.mentions?.() ? matchMentionQuery(before) : null;
    token = tokenAt(el.value, caret);
    const mine = ++lookup;
    if (!token && !mentionMatch) return setSuggestions([]);
    if (token?.kind === 'command') {
      const q = token.query.toLowerCase();
      const list = opts
        .commands()
        .map((c) => ({ c, score: commandScore(c, q) }))
        .filter((x) => x.score >= 0)
        .sort((a, b) => a.score - b.score || a.c.name.localeCompare(b.c.name))
        .slice(0, 14)
        .map(({ c }) => ({
          id: `cmd:${c.name}`,
          kind: 'command' as const,
          label: `/${c.name}`,
          detail: c.argumentHint ? `${c.argumentHint}${c.description ? ` · ${c.description}` : ''}` : c.description,
          insert: `/${c.name} `,
        }));
      setSuggestions(list);
      setActive(0);
      return;
    }

    const mentionItems: Suggestion[] = mentionMatch
      ? mentionMatch.candidates.map((spec) => ({
          id: `mention:${spec.alias}`,
          kind: 'mention' as const,
          label: spec.handle.slice(1),
          detail: spec.description,
          insert: `${spec.handle} `,
        }))
      : [];

    // Synchronously replace suggestions with current-mode items (clears stale command/model rows while files fetch).
    const prevActiveId = suggestions()[active()]?.id;
    setSuggestions(mentionItems);
    const preservedIdx = prevActiveId ? mentionItems.findIndex((s) => s.id === prevActiveId) : -1;
    setActive(preservedIdx >= 0 ? preservedIdx : 0);

    const fileQuery = token?.kind === 'file' ? token.query : undefined;
    if (fileQuery === undefined) return;

    void opts.files(fileQuery).then(
      (paths) => {
        if (mine !== lookup) return;
        const fileLimit = mentionItems.length > 0 ? Math.max(4, 14 - mentionItems.length) : 14;
        // Claude Code reads a quoted path for names with spaces; prefix root filenames colliding with
        // model handles as `@./<file>` so picking a file is never misparsed as an inline @Model mention.
        const fileItems: Suggestion[] = paths.slice(0, fileLimit).map((p) => {
          const { name, dir } = splitFileDisplay(p);
          const safePath = !dir && lookupMentionHandle(p) ? `./${p}` : p;
          return {
            id: `file:${p}`,
            kind: 'file' as const,
            label: name,
            detail: dir,
            insert: /\s/.test(safePath) ? `@"${safePath}" ` : `@${safePath} `,
          };
        });
        const merged = [...mentionItems, ...fileItems];
        // Preserve the user's keyboard selection by stable item id across async file results.
        const currentSelectedId = suggestions()[active()]?.id;
        const nextIdx = currentSelectedId ? merged.findIndex((s) => s.id === currentSelectedId) : -1;
        setSuggestions(merged);
        setActive(nextIdx >= 0 ? nextIdx : 0);
      },
      () => mine === lookup && setSuggestions(mentionItems),
    );
  };

  const pick = (el: HTMLTextAreaElement, s: Suggestion) => {
    // Where the token is now: the caret may have moved since the list was made.
    const caret = el.selectionStart ?? el.value.length;
    let start: number | undefined;
    if (s.kind === 'mention') {
      const m = matchMentionQuery(el.value.slice(0, caret));
      // Reject stale model picks if caret is no longer at a valid leading @mention slot.
      if (!m) return close();
      start = m.startIndex;
    } else {
      token = tokenAt(el.value, caret);
      if (!token || token.kind !== s.kind) return close();
      start = token.start;
    }
    el.value = el.value.slice(0, start) + s.insert + el.value.slice(caret);
    const at = start + s.insert.length;
    el.setSelectionRange(at, at);
    el.focus();
    el.dispatchEvent(new Event('input', { bubbles: true }));
    setSuggestions([]);
  };

  /** Handles keys while suggestions show; true when the key was used. */
  const key = (e: KeyboardEvent, el: HTMLTextAreaElement): boolean => {
    const list = suggestions();
    if (!list.length || e.isComposing) return false;
    if (e.key === 'ArrowDown' || e.key === 'ArrowUp') {
      setActive((i) => (i + (e.key === 'ArrowDown' ? 1 : list.length - 1)) % list.length);
    } else if ((e.key === 'Enter' || e.key === 'Tab') && !e.shiftKey) {
      pick(el, list[active()]);
    } else if (e.key === 'Escape') {
      close();
    } else return false;
    e.preventDefault();
    return true;
  };

  /** Paste and drop handlers for the field; text paste is left alone. */
  const paste = (e: ClipboardEvent) => {
    const list = [...(e.clipboardData?.files ?? [])];
    if (!list.length) return;
    e.preventDefault();
    void add(list);
  };
  const drop = (e: DragEvent) => {
    const list = [...(e.dataTransfer?.files ?? [])];
    if (!list.length) return;
    e.preventDefault();
    void add(list);
  };

  return { files, attachments, restore, add, remove, clear, error, suggestions, active, setActive, update, pick, close, key, paste, drop };
}

export type MessageInput = ReturnType<typeof messageInput>;

const kb = (n: number) => (n < 1024 * 1024 ? `${Math.max(1, Math.round(n / 1024))} KB` : `${(n / 1024 / 1024).toFixed(1)} MB`);

/** Attached files, each with a remove button. */
export function AttachedFiles(props: { input: MessageInput }) {
  return (
    <Show when={props.input.files().length > 0 || props.input.error()}>
      <div class="attachments">
        <For each={props.input.files()} keyed={(f) => f.id}>
          {(f) => (
            <div class="attachment" title={`${f().name} · ${kb(f().size)}`}>
              <Show when={f().preview} fallback={<span class="attachment-name">{f().name}</span>}>
                <img src={f().preview} alt={f().name} />
              </Show>
              <button class="attachment-remove" aria-label={`Remove ${f().name}`} onClick={() => props.input.remove(f().id)}>
                ×
              </button>
            </div>
          )}
        </For>
        <Show when={props.input.error()}>
          <span class="card-error">{props.input.error()}</span>
        </Show>
      </div>
    </Show>
  );
}

/** Suggestions for the token being typed; picking one completes it. */
export function Suggestions(props: { input: MessageInput; field: () => HTMLTextAreaElement | undefined }) {
  let listEl: HTMLDivElement | undefined;
  createEffect(
    () => [props.input.active(), props.input.suggestions().length] as const,
    ([idx, len]) => {
      if (!listEl || len === 0) return;
      const items = listEl.querySelectorAll<HTMLButtonElement>('button.suggestion');
      items[idx]?.scrollIntoView({ block: 'nearest' });
    },
  );
  return (
    <Show when={props.input.suggestions().length > 0}>
      <div class="suggestions" role="listbox" ref={(el) => (listEl = el)}>
        <div class="suggestions-head" aria-hidden="true">
          <span>
            {props.input.suggestions().some((s) => s.kind === 'mention')
              ? props.input.suggestions().some((s) => s.kind === 'file')
                ? 'Models & Files'
                : 'Models'
              : props.input.suggestions()[0]?.kind === 'file'
                ? 'Files'
                : 'Commands & Skills'}
          </span>
          <span class="suggestions-kbd">↑↓ · Tab / Enter</span>
        </div>
        <div class="suggestions-list">
          <For each={props.input.suggestions()}>
            {(s, i) => (
              <button
                type="button"
                class={['suggestion', { on: i() === props.input.active() }]}
                role="option"
                aria-selected={i() === props.input.active() ? 'true' : 'false'}
                // Keep focus in the field.
                onMouseDown={(e) => e.preventDefault()}
                onMouseEnter={() => props.input.setActive(i())}
                onClick={() => {
                  const el = props.field();
                  if (el) props.input.pick(el, s);
                }}
              >
                <span class={['suggestion-glyph', `is-${s.kind}`]} aria-hidden="true">
                  {s.kind === 'command' ? '/' : '@'}
                </span>
                <span class="suggestion-label">{s.kind === 'command' ? s.label.slice(1) : s.label}</span>
                <Show when={s.detail}>
                  <span class="suggestion-detail">{s.detail}</span>
                </Show>
              </button>
            )}
          </For>
        </div>
      </div>
    </Show>
  );
}

/** A button that opens the file picker. */
export function AttachButton(props: { input: MessageInput; disabled?: boolean }) {
  let picker: HTMLInputElement | undefined;
  return (
    <>
      <button class="btn attach" title="Attach images, PDFs or text files" aria-label="Attach files" disabled={props.disabled} onClick={() => picker?.click()}>
        +
      </button>
      <input
        ref={(el) => (picker = el)}
        type="file"
        multiple
        hidden
        onChange={(e) => {
          const list = [...(e.currentTarget.files ?? [])];
          e.currentTarget.value = '';
          if (list.length) void props.input.add(list);
        }}
      />
    </>
  );
}
