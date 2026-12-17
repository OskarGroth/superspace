// Calm multi-profile account management for Claude (`CLAUDE_CONFIG_DIR`) and Codex
// (`CODEX_HOME` + `CODEX_SQLITE_HOME`) in SettingsModal (Antigravity stays single-profile).
// Never touches credentials; delegates login strictly to each provider's official CLI flow.

import { createSignal, For, onSettled, Show } from 'solid-js';
import type { ProfileOption } from '../../../shared/types.ts';
import { MAIN_PROFILE } from '../../../shared/profiles.ts';
import { fromStore } from '../adapter.ts';
import { post } from '../api.ts';
import { profileLabel } from '../format.ts';
import { startOptions } from '../settings.tsx';
import { formatResetIn, primaryQuotaPace, quota, quotaClock, quotaFor } from '../state/quota.ts';

type MultiProfileBackend = 'claude' | 'codex';

interface BackendAccountsGroupProps {
  backend: MultiProfileBackend;
  title: string;
  headingId: string;
  cliHint: string;
  profiles: ProfileOption[];
  loading: boolean;
  local: boolean;
  onUpdated: (profiles: ProfileOption[]) => void;
  onRefresh: () => void;
}

function BackendAccountsGroup(props: BackendAccountsGroupProps) {
  const hostQuota = fromStore(quota);
  const now = fromStore(quotaClock);
  const [adding, setAdding] = createSignal(false);
  const [newName, setNewName] = createSignal('');
  const [busy, setBusy] = createSignal(false);
  const [copiedName, setCopiedName] = createSignal<string | undefined>(undefined);
  const [error, setError] = createSignal<string | undefined>(undefined);

  let disposed = false;
  onSettled(() => () => {
    disposed = true;
  });

  const handleAdd = async (e: Event) => {
    e.preventDefault();
    const name = newName().trim().toLowerCase();
    if (!name || busy()) return;
    setBusy(true);
    setError(undefined);
    try {
      const res = await post<{ profiles: ProfileOption[] }>('/api/profiles', {
        name,
        backend: props.backend,
      });
      if (disposed) return;
      props.onUpdated(res.profiles);
      void startOptions(true);
      setNewName('');
      setAdding(false);
    } catch (err) {
      if (!disposed) setError((err as Error).message);
    } finally {
      if (!disposed) setBusy(false);
    }
  };

  const handleOpenLogin = async (name: string) => {
    setError(undefined);
    try {
      await post(`/api/profiles/${encodeURIComponent(name)}/login`, { backend: props.backend });
    } catch (err) {
      if (!disposed) setError((err as Error).message);
    }
  };

  const handleCopy = (name: string, cmd: string) => {
    void navigator.clipboard?.writeText(cmd).then(
      () => {
        if (disposed) return;
        setCopiedName(name);
        setTimeout(() => {
          if (!disposed && copiedName() === name) setCopiedName(undefined);
        }, 2000);
      },
      () => {},
    );
  };

  return (
    <section class="settings-section" aria-labelledby={props.headingId}>
      <div class="settings-section-head">
        <span id={props.headingId} class="settings-section-title">
          {props.title}
        </span>
        <Show
          when={!adding()}
          fallback={
            <button
              type="button"
              class="quota-refresh"
              onClick={() => {
                setAdding(false);
                setError(undefined);
              }}
            >
              Cancel
            </button>
          }
        >
          <button
            type="button"
            class="quota-refresh"
            onClick={() => {
              setAdding(true);
              setError(undefined);
            }}
          >
            + Add profile
          </button>
        </Show>
      </div>

      <Show when={adding()}>
        <form class="accounts-add-row" onSubmit={(e) => void handleAdd(e)}>
          <input
            type="text"
            class="accounts-add-input"
            placeholder="Profile name (e.g. work)"
            pattern="[a-z0-9][a-z0-9-]*"
            maxlength={31}
            value={newName()}
            disabled={busy()}
            onInput={(e) => setNewName(e.currentTarget.value)}
          />
          <button type="submit" class="btn small primary" disabled={busy() || !newName().trim()}>
            {busy() ? 'Creating…' : 'Create'}
          </button>
        </form>
      </Show>

      <Show when={error()}>
        {(msg) => <div class="card-error">{msg()}</div>}
      </Show>

      <div class="accounts-list">
        <Show
          when={!props.loading || props.profiles.length > 0}
          fallback={<div class="muted small">Checking {props.title.toLowerCase()}…</div>}
        >
          <For each={props.profiles} keyed={(p) => p.name}>
            {(p) => {
              const q = () => quotaFor(hostQuota().snapshot, props.backend, p().name, now());
              const pace = () => primaryQuotaPace(q());
              const reset = () => formatResetIn(q()?.resetsAt, now());
              const headroom = () => {
                const cur = q();
                if (!p().ready) return '';
                if (!cur || cur.status === 'unknown') return '—';
                if (cur.status === 'limited') return reset() ? `Limited · ${reset()}` : 'Limited';
                if (cur.remainingPercent !== undefined) return `${cur.remainingPercent}% left`;
                return cur.status === 'warning' ? 'Low' : '—';
              };
              const isWarn = () => {
                const cur = q();
                return Boolean(cur && (cur.status === 'limited' || (cur.status === 'warning' && !cur.stale)));
              };
              return (
                <div class="accounts-row">
                  <div class="accounts-row-main">
                    <div class="accounts-ident">
                      <span class={['wb-conn-dot', { off: !p().ready }]} aria-hidden="true" />
                      <span class="accounts-name">
                        {p().name === MAIN_PROFILE ? 'Default' : profileLabel(p().name)}
                      </span>
                      <span class="accounts-status">{p().ready ? 'Signed in' : 'Not signed in'}</span>
                    </div>
                    <Show when={headroom()}>
                      {(text) => (
                        <span class={['accounts-headroom', { warn: isWarn() }]} title={pace()?.paceLabel}>
                          {text()}
                        </span>
                      )}
                    </Show>
                  </div>

                  <Show when={p().ready && pace()?.paceLabel}>
                    {(label) => <div class="quota-pace-caption">{label()}</div>}
                  </Show>

                  <Show when={!p().ready && p().login}>
                    <div class="accounts-login">
                      <span>{props.cliHint}</span>
                      <code>{p().login}</code>
                      <div class="accounts-login-actions">
                        <Show when={props.local}>
                          <button
                            type="button"
                            class="btn small"
                            onClick={() => void handleOpenLogin(p().name)}
                          >
                            Open login on Mac
                          </button>
                        </Show>
                        <button
                          type="button"
                          class="btn small"
                          onClick={() => handleCopy(p().name, p().login!)}
                        >
                          {copiedName() === p().name ? 'Copied' : 'Copy command'}
                        </button>
                        <button
                          type="button"
                          class="btn small"
                          onClick={() => props.onRefresh()}
                        >
                          Check again
                        </button>
                      </div>
                    </div>
                  </Show>
                </div>
              );
            }}
          </For>
        </Show>
      </div>
    </section>
  );
}

export function AccountsSection() {
  const [claudeProfiles, setClaudeProfiles] = createSignal<ProfileOption[]>([]);
  const [codexProfiles, setCodexProfiles] = createSignal<ProfileOption[]>([]);
  const [loading, setLoading] = createSignal(true);
  const [local, setLocal] = createSignal(false);

  let disposed = false;
  let reqGen = 0;

  const loadProfiles = async (fresh = false) => {
    const gen = ++reqGen;
    setLoading(true);
    try {
      const o = await startOptions(fresh);
      if (disposed || gen !== reqGen) return;
      setClaudeProfiles(o.profiles ?? []);
      setCodexProfiles(o.codexProfiles ?? []);
    } catch {
      // Keep last known profiles.
    } finally {
      if (!disposed && gen === reqGen) setLoading(false);
    }
  };

  onSettled(() => {
    void loadProfiles(true);
    void fetch('/api/whoami')
      .then((r) => (r.ok ? r.json() : {}))
      .then((w: { via?: string }) => {
        if (!disposed) setLocal(w.via === 'local');
      })
      .catch(() => {});
    return () => {
      disposed = true;
      reqGen++;
    };
  });

  return (
    <>
      <BackendAccountsGroup
        backend="claude"
        title="Claude Accounts"
        headingId="settings-accounts-claude"
        cliHint="Sign in through Anthropic’s CLI on your Mac:"
        profiles={claudeProfiles()}
        loading={loading()}
        local={local()}
        onUpdated={setClaudeProfiles}
        onRefresh={() => void loadProfiles(true)}
      />
      <BackendAccountsGroup
        backend="codex"
        title="Codex Accounts"
        headingId="settings-accounts-codex"
        cliHint="Sign in through OpenAI’s Codex CLI on your Mac:"
        profiles={codexProfiles()}
        loading={loading()}
        local={local()}
        onUpdated={setCodexProfiles}
        onRefresh={() => void loadProfiles(true)}
      />
    </>
  );
}
