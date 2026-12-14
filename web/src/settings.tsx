// Mode, model and effort pickers, shared by the new-session form and the composer.

import { For, Show } from 'solid-js';
import { Popover } from './Popover.tsx';
import { EFFORTS, PRIMARY_PERMISSION_MODES, type Effort, type ModelOption, type PermissionMode, type PrimaryPermissionMode, type StartOptions } from '../../shared/types.ts';
import { getDefaultPermissionModeVersion, hydrateDefaultPermissionMode } from './state/permissionPrefs.ts';

/** Human-facing names for Superspace's permission modes. */
export const MODE_LABEL: Record<PermissionMode, string> = {
  default: 'Ask',
  acceptEdits: 'Accept edits',
  plan: 'Plan',
  auto: 'Auto',
  super: 'Super',
};

export const MODE_HINT: Record<PermissionMode, string> = {
  super: 'Full access without prompts (host secrets stay protected)',
  auto: 'Agent decides what needs asking inside the workspace',
  default: 'Asks before edits and untrusted commands',
  plan: 'Explores and proposes a plan without changing anything',
  acceptEdits: 'Edits files without asking; asks before other commands',
};

const EFFORT_LABEL: Record<Effort, string> = { low: 'Low', medium: 'Medium', high: 'High', xhigh: 'Extra high', max: 'Max' };

let options: Promise<StartOptions> | undefined;
let optionsGen = 0;
/** Drops the cached `/api/options` response (e.g. after updating host settings). */
export function invalidateStartOptions(): void {
  optionsGen++;
  options = undefined;
}
/** Folders, models, and host defaults, fetched once per page (a new session refreshes them). */
export function startOptions(fresh = false): Promise<StartOptions> {
  if (fresh || !options) {
    const gen = ++optionsGen;
    const modeVer = getDefaultPermissionModeVersion();
    options = fetch('/api/options')
      .then((r) => (r.ok ? (r.json() as Promise<StartOptions>) : Promise.reject(new Error('Could not load options'))))
      .then((data) => {
        if (gen === optionsGen && data.defaultPermissionMode) {
          hydrateDefaultPermissionMode(data.defaultPermissionMode, modeVer);
        }
        return data;
      });
  }
  options.catch(() => (options = undefined));
  return options;
}

/** A change that can be refused: the picker goes back to what is in effect. */
type OnChange<T> = (value: T) => void | Promise<boolean>;
function changed<T>(e: Event & { currentTarget: HTMLSelectElement }, onChange: OnChange<T>, value: T, current: () => string): void {
  const el = e.currentTarget;
  void Promise.resolve(onChange(value)).then((ok) => {
    if (ok === false) el.value = current();
  });
}

export function ModeSelect(props: { value: string; disabled?: boolean; onChange: OnChange<PermissionMode> }) {
  const isPrimary = () => PRIMARY_PERMISSION_MODES.includes(props.value as PrimaryPermissionMode);
  return (
    <select class="setting" title="Permission mode" disabled={props.disabled} onChange={(e) => changed(e, props.onChange, e.currentTarget.value as PermissionMode, () => props.value)}>
      <For each={PRIMARY_PERMISSION_MODES}>{(m) => <option value={m} title={MODE_HINT[m]} selected={m === props.value}>{MODE_LABEL[m]}</option>}</For>
      {/* Legacy acceptEdits or an unfamiliar mode reported by a backend is preserved cleanly until changed. */}
      <Show when={!isPrimary()}>
        <option value={props.value} selected>{MODE_LABEL[props.value as PermissionMode] ?? props.value}</option>
      </Show>
    </select>
  );
}

export function ModelSelect(props: { value: string; models: ModelOption[]; title?: string; disabled?: boolean; onChange: OnChange<string> }) {
  const known = () => props.models.some((m) => m.value === props.value);
  return (
    <select class="setting" title={props.title ?? 'Model'} disabled={props.disabled} onChange={(e) => changed(e, props.onChange, e.currentTarget.value, () => props.value)}>
      <For each={props.models}>{(m) => <option value={m.value} title={m.description} selected={m.value === props.value}>{m.label}</option>}</For>
      {!known() && <option value={props.value} selected>{props.value}</option>}
    </select>
  );
}

export function EffortSelect(props: { value: string; disabled?: boolean; onChange: OnChange<string> }) {
  return (
    <select class="setting" title="Effort" disabled={props.disabled} onChange={(e) => changed(e, props.onChange, e.currentTarget.value, () => props.value)}>
      <option value="" selected={!props.value}>
        Default effort
      </option>
      <For each={EFFORTS}>{(e) => <option value={e} selected={e === props.value}>{EFFORT_LABEL[e]} effort</option>}</For>
    </select>
  );
}

/** Mode, model and effort behind one quiet control that shows what is in effect. */
export function Settings(props: {
  mode: string;
  model: string;
  effort: string;
  models: ModelOption[];
  modelTitle?: string;
  disabled?: boolean;
  error?: string;
  onMode: OnChange<PermissionMode>;
  onModel: OnChange<string>;
  onEffort: OnChange<string>;
}) {
  const isSuper = () => props.mode === 'super';
  const summary = () =>
    [
      MODE_LABEL[props.mode as PermissionMode] ?? props.mode,
      props.model === 'default' ? 'Default model' : (props.models.find((m) => m.value === props.model)?.label ?? props.model),
      props.effort ? `${EFFORT_LABEL[props.effort as Effort] ?? props.effort} effort` : '',
    ]
      .filter(Boolean)
      .join(' · ');
  return (
    <Popover
      class={isSuper() ? 'settings is-super' : 'settings'}
      up
      title={isSuper() ? 'Super mode active · full access without prompts (⌘⇧M to cycle)' : 'Mode, model and effort (⌘⇧M to cycle mode)'}
      label={
        <span class="settings-summary">
          <Show when={isSuper()}>
            <span class="settings-super-dot" aria-hidden="true" />
          </Show>
          <span>{summary()}</span>
        </span>
      }
    >
      <div class="setting-mode-block">
        <div class="setting-mode-head">
          <span>Mode</span>
          <span class="setting-mode-kbd muted">⌘⇧M</span>
        </div>
        <div class="setting-mode-pills" role="group" aria-label="Permission mode">
          <For each={PRIMARY_PERMISSION_MODES}>
            {(m) => (
              <button
                type="button"
                class={['setting-mode-pill', { active: props.mode === m, 'is-super': m === 'super' }]}
                disabled={props.disabled}
                aria-pressed={props.mode === m ? 'true' : 'false'}
                title={MODE_HINT[m]}
                onClick={() => void props.onMode(m)}
              >
                <Show when={m === 'super'}>
                  <span class="settings-super-dot" aria-hidden="true" />
                </Show>
                <span>{MODE_LABEL[m]}</span>
              </button>
            )}
          </For>
        </div>
        <Show when={MODE_HINT[props.mode as PermissionMode]}>
          {(hint) => <div class="setting-mode-hint">{hint()}</div>}
        </Show>
      </div>
      <label class="setting-row">
        <span>Model</span>
        <ModelSelect value={props.model} models={props.models} title={props.modelTitle} disabled={props.disabled} onChange={props.onModel} />
      </label>
      <label class="setting-row">
        <span>Effort</span>
        <EffortSelect value={props.effort} disabled={props.disabled} onChange={props.onEffort} />
      </label>
      <Show when={props.error}>
        <div class="card-error">{props.error}</div>
      </Show>
    </Popover>
  );
}
