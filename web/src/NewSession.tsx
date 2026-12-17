import { createMemo, createSignal, For, onSettled, Show } from 'solid-js';
import { BACKENDS, type BackendId, type BackendOption, type CommandOption, type Effort, type ModelOption, type PermissionMode, type ProfileOption, type StartOptions } from '../../shared/types.ts';
import { MAIN_PROFILE, profileLabel } from './format.ts';
import { fromStore } from './adapter.ts';
import { AttachButton, AttachedFiles, messageInput, Suggestions } from './input.tsx';
import { post, requestIds } from './api.ts';
import { Settings, startOptions } from './settings.tsx';
import { defaultPermissionModeStore } from './state/permissionPrefs.ts';
import { formatResetIn, quota as quotaStore, quotaClock, quotaFor, quotaProviderName } from './state/quota.ts';
import { rankCarryTargets } from './state/carryTargets.ts';

/** The last choices, so a new session starts the way the previous one did (this browser only). */
interface Remembered {
  cwd?: string;
  backend?: BackendId;
  permissionMode?: PermissionMode;
  model?: string;
  effort?: Effort | '';
  worktree?: boolean;
  profile?: string;
  codexProfile?: string;
}
const KEY = 'superspace.newSession';
function remembered(): Remembered {
  try {
    return JSON.parse(localStorage.getItem(KEY) ?? '{}') ?? {};
  } catch {
    return {};
  }
}
/** The profile the last new session (or import) ran under, in this browser. */
export const rememberedProfile = () => remembered().profile;
function remember(r: Remembered): void {
  try {
    localStorage.setItem(KEY, JSON.stringify(r));
  } catch {
    // Not remembered; nothing else depends on it.
  }
}

/** Starts a new session in a folder Oskar already uses. */
export function NewSession(props: { onStarted: (id: string) => void }) {
  const last = remembered();
  const [folders, setFolders] = createSignal<StartOptions['folders']>();
  const [backends, setBackends] = createSignal<BackendOption[]>([]);
  const [backend, setBackend] = createSignal<BackendId>(last.backend && BACKENDS.includes(last.backend) ? last.backend : 'claude');
  const [fallbackModels, setFallbackModels] = createSignal<ModelOption[]>([]);
  const [cwd, setCwd] = createSignal('');
  const [mode, setModeRaw] = createSignal<PermissionMode>(last.permissionMode ?? defaultPermissionModeStore.get());
  const [modeTouched, setModeTouched] = createSignal(!!last.permissionMode);
  const setMode = (next: PermissionMode) => {
    setModeTouched(true);
    setModeRaw(next);
  };
  const [model, setModel] = createSignal(last.model ?? 'default');
  const [effort, setEffort] = createSignal<Effort | ''>(last.effort ?? '');
  const [worktree, setWorktree] = createSignal(last.worktree ?? false);
  const [profiles, setProfiles] = createSignal<ProfileOption[]>([]);
  const [codexProfiles, setCodexProfiles] = createSignal<ProfileOption[]>([]);
  const [profile, setProfile] = createSignal(last.profile ?? MAIN_PROFILE);
  const [codexProfile, setCodexProfile] = createSignal(last.codexProfile ?? MAIN_PROFILE);
  // The message field is uncontrolled; this tracks only whether it has text.
  const [hasPrompt, setHasPrompt] = createSignal(false);
  const [busy, setBusy] = createSignal(false);
  const [error, setError] = createSignal<string>();
  let field: HTMLTextAreaElement | undefined;
  const [commands, setCommands] = createSignal<CommandOption[]>([]);
  const input = messageInput({
    commands,
    files: (q) => (cwd() ? fetch(`/api/files?cwd=${encodeURIComponent(cwd())}&q=${encodeURIComponent(q)}`).then((r) => (r.ok ? r.json() : [])) : Promise.resolve([])),
  });
  // Commands and skills as the last session in this folder reported them.
  const loadCommands = (): Promise<void> => {
    const folder = cwd();
    return fetch(`/api/options?cwd=${encodeURIComponent(folder)}`)
      .then((r) => (r.ok ? r.json() : { commands: [] }))
      // A reply for a folder no longer chosen is dropped.
      .then((o: StartOptions) => void (folder === cwd() && setCommands(o.commands)), () => {});
  };

  onSettled(() => {
    let disposed = false;
    field?.focus();
    startOptions(true).then(
      (o) => {
        if (disposed) return;
        setFolders(o.folders);
        setFallbackModels(o.models);
        setBackends(o.backends ?? []);
        setProfiles(o.profiles);
        setCodexProfiles(o.codexProfiles ?? []);
        // Never silently swap a deleted remembered profile to main — keep it flagged unavailable until changed.
        setCwd((c) => c || (o.folders.some((f) => f.path === last.cwd) ? last.cwd! : (o.folders[0]?.path ?? '')));
        if (!modeTouched() && o.defaultPermissionMode) setModeRaw(o.defaultPermissionMode);
      },
      () => {
        if (!disposed) setFolders([]);
      },
    );
    return () => {
      disposed = true;
    };
  });

  const hostQuota = fromStore(quotaStore);
  const now = fromStore(quotaClock);
  const activeBackend = createMemo(() => backends().find((b) => b.id === backend()));
  const models = createMemo(() => activeBackend()?.models ?? fallbackModels());
  const chooseBackend = (next: BackendId) => {
    if (next === backend()) return;
    setBackend(next);
    setModel('default');
    setError(undefined);
  };

  const git = () => folders()?.find((f) => f.path === cwd())?.git ?? false;
  const isProfiledBackend = () => backend() === 'claude' || backend() === 'codex';
  const activeProfiles = () => (backend() === 'codex' ? codexProfiles() : profiles());
  const activeProfileName = () => (backend() === 'codex' ? codexProfile() : profile());
  const setActiveProfileName = (next: string) => {
    if (backend() === 'codex') setCodexProfile(next);
    else setProfile(next);
  };
  const chosen = () => activeProfiles().find((p) => p.name === activeProfileName());
  const rememberedProfileMissing = createMemo(
    () => isProfiledBackend() && activeProfiles().length > 0 && !chosen(),
  );
  const backendReady = () => (isProfiledBackend() ? Boolean(chosen()?.ready) : activeBackend()?.ready !== false);
  const ready = () => !!cwd() && (hasPrompt() || input.files().length > 0) && backendReady();

  const selectedQuota = createMemo(() =>
    quotaFor(hostQuota().snapshot, backend(), isProfiledBackend() ? activeProfileName() : undefined, now()),
  );

  const betterAlternative = createMemo(() => {
    const q = selectedQuota();
    if (!q || (q.status !== 'limited' && (q.status !== 'warning' || q.stale))) return undefined;
    const ranked = rankCarryTargets({
      backends: backends(),
      profiles: profiles(),
      codexProfiles: codexProfiles(),
      snapshot: hostQuota().snapshot,
      excludeBackend: backend(),
      excludeProfile: isProfiledBackend() ? activeProfileName() : undefined,
      now: now(),
    });
    return ranked.find((t) => t.ready && (t.tier === 0 || t.tier === 1));
  });

  const selectedQuotaHint = createMemo(() => {
    const q = selectedQuota();
    if (!q || (q.status !== 'limited' && (q.status !== 'warning' || q.stale))) return undefined;
    const name = quotaProviderName(backend(), isProfiledBackend() ? activeProfileName() : undefined);
    const reset = formatResetIn(q.resetsAt, now());
    if (q.status === 'limited') {
      return reset ? `${name} limited · ${reset}` : `${name} usage limit reached`;
    }
    return q.remainingPercent !== undefined
      ? `${name} running low (${q.remainingPercent}% left)`
      : `${name} running low`;
  });
  const idFor = requestIds();
  const start = async () => {
    setBusy(true);
    setError(undefined);
    const choice = {
      backend: backend(),
      permissionMode: mode(),
      model: model(),
      effort: effort() || undefined,
      worktree: worktree() && git(),
      ...(isProfiledBackend() ? { profile: activeProfileName() } : {}),
    };
    try {
      const body = { cwd: cwd(), prompt: field?.value ?? '', attachments: input.attachments(), ...choice };
      const { id } = await post<{ id: string }>('/api/sessions', { ...body, clientId: idFor(body) });
      input.clear();
      remember({
        cwd: cwd(),
        backend: backend(),
        permissionMode: mode(),
        model: model(),
        effort: effort(),
        worktree: worktree(),
        profile: profile(),
        codexProfile: codexProfile(),
      });
      props.onStarted(id);
    } catch (err) {
      setError((err as Error).message);
      setBusy(false);
    }
  };

  return (
    <div class="new-session">
      <a class="back" href="#" aria-label="All sessions">
        ‹
      </a>
      <h1>New session</h1>
      <Show when={backends().length > 1}>
        <div class="backend-switch" role="radiogroup" aria-label="Agent">
          <For each={backends()}>
            {(b) => (
              <button
                type="button"
                role="radio"
                aria-checked={backend() === b.id ? 'true' : 'false'}
                class={['backend-tab', { on: backend() === b.id }]}
                onClick={() => chooseBackend(b.id)}
              >
                {b.label}
              </button>
            )}
          </For>
        </div>
      </Show>
      <div class="new-session-card">
        <select
          class="folder"
          aria-label="Folder"
          onChange={(e) => {
            setCwd(e.currentTarget.value);
            setCommands([]);
          }}
          disabled={!folders()?.length}
        >
          <For each={folders()}>
            {(f) => (
              <option value={f.path} selected={f.path === cwd()}>
                {f.path}
              </option>
            )}
          </For>
        </select>
        <div class="message-field" onDragOver={(e) => e.preventDefault()} onDrop={input.drop}>
          <Suggestions input={input} field={() => field} />
          <textarea
            ref={(el) => (field = el)}
            rows={4}
            aria-label="Message"
            title="/ for commands, @ for files"
            placeholder={backend() === 'codex' ? 'What should Codex do?' : backend() === 'antigravity' ? 'What should Antigravity do?' : 'What should Claude do?'}
            onInput={(e) => {
              const el = e.currentTarget;
              setHasPrompt(!!el.value.trim());
              input.update(el);
              if (backend() === 'claude' && el.value.startsWith('/') && !commands().length) void loadCommands().then(() => input.update(el));
            }}
            onPaste={input.paste}
            // Late, so a tap on a suggestion (which may blur the field first on a phone) still lands.
            onBlur={() => setTimeout(input.close, 200)}
            onKeyDown={(e) => {
              if (input.key(e, e.currentTarget)) return;
              if (e.key === 'Enter' && (e.metaKey || e.ctrlKey) && ready()) void start();
            }}
          />
          <AttachedFiles input={input} />
        </div>
        <div class="new-session-row">
          <AttachButton input={input} />
          <Settings mode={mode()} model={model()} effort={effort()} models={models()} onMode={setMode} onModel={setModel} onEffort={(e) => void setEffort(e as Effort | '')} />
          <button class="btn primary" disabled={busy() || !ready()} onClick={() => void start()}>
            {busy() ? 'Starting…' : 'Start'}
          </button>
        </div>
      </div>
      <Show when={selectedQuotaHint()}>
        {(hint) => (
          <div class="new-session-quota-hint" role="status">
            <span class="new-session-quota-text">{hint()}</span>
            <Show when={betterAlternative()}>
              {(alt) => (
                <button
                  type="button"
                  class="btn small"
                  onClick={() => {
                    setBackend(alt().backend);
                    setModel('default');
                    if (alt().backend === 'claude') setProfile(alt().profileName);
                    else if (alt().backend === 'codex') setCodexProfile(alt().profileName);
                    setError(undefined);
                  }}
                >
                  Use {alt().label}
                  <Show when={alt().headroomText}>
                    {(h) => <> ({h()})</>}
                  </Show>
                </button>
              )}
            </Show>
          </div>
        )}
      </Show>
      <Show when={rememberedProfileMissing()}>
        <div class="new-session-quota-hint" role="status">
          <span class="new-session-quota-text">
            Previously selected profile “{profileLabel(activeProfileName())}” is no longer available. Choose another profile below.
          </span>
          <button
            type="button"
            class="btn small"
            onClick={() => setActiveProfileName(activeProfiles().find((p) => p.ready)?.name ?? MAIN_PROFILE)}
          >
            Use {profileLabel(activeProfiles().find((p) => p.ready)?.name ?? MAIN_PROFILE)}
          </button>
        </div>
      </Show>
      <Show when={!isProfiledBackend() && activeBackend() && !activeBackend()!.ready}>
        <div class="profile-login">
          <span class="muted">{activeBackend()!.reason ?? `${activeBackend()!.label} isn’t signed in.`} On the Mac, run</span>
          <code>{activeBackend()!.login ?? (backend() === 'antigravity' ? 'agy' : 'codex login')}</code>
        </div>
      </Show>
      <label class="check">
        <input type="checkbox" checked={worktree() && git()} disabled={!git()} onChange={(e) => setWorktree(e.currentTarget.checked)} />
        <span>
          Work in a new git worktree
          <span class="muted"> {git() ? 'so it doesn’t touch the folder’s checkout' : '(not a git repository)'}</span>
        </span>
      </label>
      <Show when={backend() === 'claude'}>
        <Profiles backend="claude" profiles={profiles()} chosen={profile()} onChoose={setProfile} onChanged={setProfiles} />
        <div class="hint muted">Folders you already use with Claude Code. Their hooks and MCP servers run in Superspace sessions too.</div>
        <a class="link import-link" href="#/import">
          Import a conversation
        </a>
      </Show>
      <Show when={backend() === 'codex'}>
        <Profiles backend="codex" profiles={codexProfiles()} chosen={codexProfile()} onChoose={setCodexProfile} onChanged={setCodexProfiles} />
      </Show>
      <Show when={error()}>
        <div class="card-error">{error()}</div>
      </Show>
    </div>
  );
}

/**
 * Which of Oskar's Claude or Codex profiles the session runs under, shown once there's more than
 * one, and adding one. A profile is logged in through the provider's own official CLI flow:
 * Superspace shows the command, or opens it in Terminal when this page is on the Mac itself.
 */
export function Profiles(props: { backend?: 'claude' | 'codex'; profiles: ProfileOption[]; chosen: string; onChoose: (name: string) => void; onChanged: (profiles: ProfileOption[]) => void; canAdd?: boolean }) {
  const [adding, setAdding] = createSignal(false);
  const [error, setError] = createSignal<string>();
  const [local, setLocal] = createSignal(false);
  onSettled(() => {
    fetch('/api/whoami').then((r) => (r.ok ? r.json() : {})).then((w: { via?: string }) => setLocal(w.via === 'local'), () => {});
  });
  const targetBackend = () => props.backend ?? 'claude';
  const backendName = () => (targetBackend() === 'codex' ? 'Codex' : 'Claude');
  const chosen = () => props.profiles.find((p) => p.name === props.chosen);
  const refresh = () =>
    startOptions(true).then(
      (o) => props.onChanged(targetBackend() === 'codex' ? (o.codexProfiles ?? []) : o.profiles),
      () => {},
    );
  const add = async (name: string) => {
    setError(undefined);
    try {
      const { profiles } = await post<{ profiles: ProfileOption[] }>('/api/profiles', { name, backend: targetBackend() });
      props.onChanged(profiles);
      props.onChoose(name);
      setAdding(false);
    } catch (err) {
      setError((err as Error).message);
    }
  };
  return (
    <div class="profiles">
      <Show when={props.profiles.length > 1}>
        <label class="check">
          <span>Profile</span>
          <select class="profile-select" aria-label="Profile" onChange={(e) => props.onChoose(e.currentTarget.value)}>
            <For each={props.profiles}>
              {(p) => (
                <option value={p.name} selected={p.name === props.chosen}>
                  {profileLabel(p.name)}
                  {p.ready ? '' : ' (not logged in)'}
                </option>
              )}
            </For>
          </select>
        </label>
      </Show>
      <Show when={chosen() && !chosen()!.ready && chosen()}>
        {(p) => (
          <div class="profile-login">
            <span class="muted">{profileLabel(p().name)} isn’t logged in. On the Mac, run</span>
            <code>{p().login}</code>
            <span class="profile-actions">
              <Show when={local()}>
                <button
                  class="btn small"
                  onClick={() =>
                    void post(`/api/profiles/${encodeURIComponent(p().name)}/login`, { backend: targetBackend() }).catch(
                      (err: Error) => setError(err.message),
                    )
                  }
                >
                  Open in Terminal
                </button>
              </Show>
              <button class="btn small" onClick={() => void refresh()}>
                Check again
              </button>
            </span>
          </div>
        )}
      </Show>
      <Show
        when={adding()}
        fallback={
          <Show when={props.canAdd !== false}>
            <button class="link muted" onClick={() => setAdding(true)}>
              Add a {backendName()} profile
            </button>
          </Show>
        }
      >
        <form
          class="profile-add"
          onSubmit={(e) => {
            e.preventDefault();
            const name = new FormData(e.currentTarget).get('name');
            void add(String(name ?? '').trim());
          }}
        >
          <input name="name" class="filter" placeholder="Name, like work" autocomplete="off" pattern="[a-z0-9][a-z0-9\-]{0,30}" required />
          <button class="btn small" type="submit">
            Add
          </button>
          <button class="link muted" type="button" onClick={() => setAdding(false)}>
            Cancel
          </button>
        </form>
      </Show>
      <Show when={error()}>
        <div class="card-error">{error()}</div>
      </Show>
    </div>
  );
}
