// The agent's own checklist, as a Tasks card shows it. Claude Code keeps one only on some
// models (or when opted in), in one of two forms: the Task tools (TaskCreate, then TaskUpdate
// by the id its result assigns), or the older TodoWrite, which rewrites the whole list.
// See https://code.claude.com/docs/en/agent-sdk/todo-tracking.
//
// The index reads transcripts from the end, so this is a running state carried from one read
// to the next: replaying a stretch already seen ends in the same state. A transcript read for
// the first time (or after the index is rebuilt) is followed only from its last stretch, so a
// long session may miss tasks made before it.

import type { ChecklistItem } from '../shared/types.ts';
import { resolveClaudeBlockExternalServer } from './streamState.ts';

const MAX_ITEMS = 50;
const MAX_TEXT = 200;

type Status = 'pending' | 'in_progress' | 'completed';

interface Task {
  subject: string;
  activeForm?: string;
  status: Status;
}

/** A Task tool call, applied once its result says it went through. */
type Call = { tool: 'create'; subject: string; activeForm?: string } | { tool: 'update'; id: string; status?: Status | 'deleted'; subject?: string; activeForm?: string };

export interface ChecklistState {
  /** Task tools: tasks by id, in creation order. */
  tasks: [string, Task][];
  /** Task tool calls waiting for their result, by tool_use id. */
  calls: [string, Call][];
  /** TodoWrite: its latest list. */
  todos?: ChecklistItem[];
}

const text = (v: unknown): string | undefined => (typeof v === 'string' && v.trim() ? v.trim().slice(0, MAX_TEXT) : undefined);
const statusOf = (v: unknown): Status | undefined => (v === 'pending' || v === 'in_progress' || v === 'completed' ? v : undefined);
const stateOf = (s: Status): ChecklistItem['state'] => (s === 'completed' ? 'done' : s === 'in_progress' ? 'doing' : 'todo');

export function emptyChecklist(): ChecklistState {
  return { tasks: [], calls: [] };
}

function callOf(name: string, input: any): Call | undefined {
  if (name === 'TaskCreate') {
    const subject = text(input.subject);
    return subject ? { tool: 'create', subject, activeForm: text(input.activeForm ?? input.active_form) } : undefined;
  }
  if (name === 'TaskUpdate') {
    // Claude Code accepts a few spellings of the id; the transcript keeps what the model wrote.
    const id = input.taskId ?? input.id ?? input.task_id;
    if (typeof id !== 'string' && typeof id !== 'number') return undefined;
    return { tool: 'update', id: String(id), status: input.status === 'deleted' ? 'deleted' : statusOf(input.status), subject: text(input.subject), activeForm: text(input.activeForm ?? input.active_form) };
  }
  return undefined;
}

function apply(state: ChecklistState, call: Call, result: any): void {
  if (call.tool === 'create') {
    const id = result?.task?.id;
    if (typeof id !== 'string' && typeof id !== 'number') return;
    const task: Task = { subject: call.subject, activeForm: call.activeForm, status: 'pending' };
    state.tasks = [...state.tasks.filter(([tid]) => tid !== String(id)), [String(id), task] as [string, Task]].slice(-MAX_ITEMS);
    return;
  }
  const i = state.tasks.findIndex(([tid]) => tid === call.id);
  if (i < 0) return;
  if (call.status === 'deleted') {
    state.tasks.splice(i, 1);
    return;
  }
  const task = state.tasks[i][1];
  task.status = call.status ?? task.status;
  task.subject = call.subject ?? task.subject;
  task.activeForm = call.activeForm ?? task.activeForm;
}

/** Follows one transcript record. */
export function followChecklist(state: ChecklistState, rec: any): void {
  if (rec?.isSidechain || !Array.isArray(rec?.message?.content)) return;
  if (rec.type === 'assistant') {
    for (const b of rec.message.content) {
      if (b?.type !== 'tool_use') continue;
      // Never allow externally attributed MCP tools (e.g. external `TodoWrite` or `mcp__*`) to mutate native checklists.
      if (
        (typeof b.name === 'string' && b.name.startsWith('mcp__')) ||
        resolveClaudeBlockExternalServer(b as Record<string, unknown>) !== undefined
      ) {
        continue;
      }
      const input = b.input ?? {};
      if (b.name === 'TodoWrite' && Array.isArray(input.todos)) {
        state.todos = input.todos
          .filter((t: any) => text(t?.content))
          .slice(0, MAX_ITEMS)
          .map((t: any) => {
            const status = statusOf(t.status) ?? 'pending';
            return { text: (status === 'in_progress' && text(t.activeForm)) || text(t.content)!, state: stateOf(status) };
          });
        continue;
      }
      const call = typeof b.id === 'string' ? callOf(b.name, input) : undefined;
      if (call) state.calls = [...state.calls.filter(([id]) => id !== b.id), [b.id, call] as [string, Call]].slice(-MAX_ITEMS);
    }
  } else if (rec.type === 'user') {
    for (const b of rec.message.content) {
      if (b?.type !== 'tool_result') continue;
      const at = state.calls.findIndex(([id]) => id === b.tool_use_id);
      if (at < 0) continue;
      const [, call] = state.calls[at];
      state.calls.splice(at, 1);
      // A refused call (an error, or a result saying it didn't succeed) changes nothing.
      if (!b.is_error && rec.toolUseResult?.success !== false) apply(state, call, rec.toolUseResult);
    }
  }
}

/** Whether there's anything worth keeping. */
export function hasChecklist(state: ChecklistState): boolean {
  return state.tasks.length > 0 || state.calls.length > 0 || !!state.todos;
}

/** The list to show: the Task tools' when the agent uses them, otherwise TodoWrite's. */
export function checklistItems(state: ChecklistState | undefined): ChecklistItem[] | undefined {
  if (!state) return undefined;
  if (state.tasks.length) return state.tasks.map(([, t]) => ({ text: (t.status === 'in_progress' && t.activeForm) || t.subject, state: stateOf(t.status) }));
  return state.todos?.length ? state.todos : undefined;
}

/** A stored state; anything damaged or unexpected is dropped rather than stopping the list. */
export function parseChecklist(json: string | null): ChecklistState | undefined {
  try {
    const v = json ? JSON.parse(json) : undefined;
    if (!v || !Array.isArray(v.tasks) || !Array.isArray(v.calls)) return undefined;
    const task = (t: any) => typeof t?.subject === 'string' && !!statusOf(t.status) && (t.activeForm === undefined || typeof t.activeForm === 'string');
    const call = (c: any) => (c?.tool === 'create' && typeof c.subject === 'string') || (c?.tool === 'update' && typeof c.id === 'string');
    const item = (c: any) => typeof c?.text === 'string' && ['todo', 'doing', 'done'].includes(c.state);
    return {
      tasks: v.tasks.filter((e: any) => Array.isArray(e) && typeof e[0] === 'string' && task(e[1])),
      calls: v.calls.filter((e: any) => Array.isArray(e) && typeof e[0] === 'string' && call(e[1])),
      todos: Array.isArray(v.todos) ? v.todos.filter(item) : undefined,
    };
  } catch {
    return undefined;
  }
}
