// Import a conversation: Oskar picks one Claude app or terminal conversation, and Superspace
// makes its own copy to continue here. One at a time, only on his pick; the original is never
// written, and one that may still be running can't be imported until it has stopped.

import { createSignal, For, onSettled, Show } from 'solid-js';
import type { ImportableConversation, ProfileOption } from '../../shared/types.ts';
import { ago, MAIN_PROFILE, plainTitle, profileLabel } from './format.ts';
import { post, requestIds } from './api.ts';
import { Profiles, rememberedProfile } from './NewSession.tsx';
import { select } from './state/route.ts';
import { startOptions } from './settings.tsx';

export function Import() {
  const [query, setQuery] = createSignal('');
  const [found, setFound] = createSignal<ImportableConversation[]>();
  const [profiles, setProfiles] = createSignal<ProfileOption[]>([]);
  const [profile, setProfile] = createSignal(rememberedProfile() ?? MAIN_PROFILE);
  const [importing, setImporting] = createSignal<string>();
  const [error, setError] = createSignal<string>();
  const idFor = requestIds();
  let asked = 0;
  let timer: ReturnType<typeof setTimeout> | undefined;

  // The latest search wins; an older answer arriving late is dropped.
  const search = (q: string) => {
    const mine = ++asked;
    fetch(`/api/conversations?q=${encodeURIComponent(q)}`)
      .then((r) => (r.ok ? r.json() : Promise.reject(new Error(`Request failed (${r.status})`))))
      .then(
        (list: ImportableConversation[]) => mine === asked && setFound(list),
        (err: Error) => {
          if (mine !== asked) return;
          setFound([]);
          setError(err.message);
        },
      );
  };

  onSettled(() => {
    search('');
    startOptions(true).then(
      (o) => {
        setProfiles(o.profiles);
        setProfile((p) => (o.profiles.some((x) => x.name === p) ? p : MAIN_PROFILE));
      },
      () => {},
    );
    return () => clearTimeout(timer);
  });

  const chosen = () => profiles().find((p) => p.name === profile());
  const several = () => profiles().length > 1;

  const pick = async (c: ImportableConversation) => {
    // Imported already: open the copy instead of making another.
    if (c.copy) return select(c.copy);
    setError(undefined);
    setImporting(c.id);
    try {
      const body = { id: c.id, from: c.profile ?? MAIN_PROFILE, profile: profile() };
      const { id } = await post<{ id: string }>('/api/import', { ...body, clientId: idFor(body) });
      select(id);
    } catch (err) {
      setError((err as Error).message);
      setImporting(undefined);
    }
  };

  return (
    <div class="new-session import">
      <a class="back" href="#/new" aria-label="New session">
        ‹
      </a>
      <h1>Import a conversation</h1>
      <div class="new-session-card import-card">
        <input
          class="import-search"
          type="search"
          placeholder="Search by title or folder"
          aria-label="Search conversations"
          autocomplete="off"
          ref={(el) => queueMicrotask(() => el.focus())}
          value={query()}
          onInput={(e) => {
            const q = e.currentTarget.value;
            setQuery(q);
            clearTimeout(timer);
            timer = setTimeout(() => search(q.trim()), 150);
          }}
        />
        <div class="import-list">
          <Show when={found()} fallback={<div class="muted pad">Loading…</div>}>
            <Show when={found()!.length > 0} fallback={<div class="muted pad">{query().trim() ? 'Nothing matches' : 'No conversations to import'}</div>}>
              <For each={found()} keyed={(c) => `${c.profile ?? ''}/${c.id}`}>
                {(c) => (
                  <button
                    class="import-row"
                    disabled={!c().copy && (!!c().running || !!importing() || chosen()?.ready === false)}
                    title={
                      c().copy
                        ? 'Open Superspace’s copy'
                        : c().running === 'live'
                          ? 'Still running in the Claude app, a terminal or the background. Import it once it has stopped.'
                          : c().running
                            ? 'Used in the last couple of minutes, or Superspace can’t read a session record, so it can’t tell whether it’s still running. Try again shortly.'
                            : c().cwd
                    }
                    onClick={() => void pick(c())}
                  >
                    <span class="import-title">{plainTitle(c().title)}</span>
                    <span class="import-meta muted">
                      {c().project || 'No folder'} · {ago(c().lastActivity)}
                      {several() ? ` · ${profileLabel(c().profile)}` : ''}
                      {importing() === c().id ? ' · Importing…' : c().copy ? ' · Imported' : c().running === 'live' ? ' · Still running' : c().running ? ' · May still be running' : ''}
                    </span>
                  </button>
                )}
              </For>
            </Show>
          </Show>
        </div>
      </div>
      <Show when={several()}>
        <Profiles profiles={profiles()} chosen={profile()} onChoose={setProfile} onChanged={setProfiles} canAdd={false} />
      </Show>
      <div class="hint muted">Superspace makes its own copy to continue here. The original stays exactly as it is.</div>
      <Show when={error()}>
        <div class="card-error">{error()}</div>
      </Show>
    </div>
  );
}
