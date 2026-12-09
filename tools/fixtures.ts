// Builders for synthetic Claude Code transcript records. All content is made up;
// real session data never goes into fixtures.

import { randomUUID } from 'node:crypto';

export type Rec = Record<string, unknown>;

export class Conversation {
  readonly sessionId: string;
  readonly cwd: string;
  last: string | null = null;
  private clock: number;

  constructor(sessionId: string, cwd: string, start = Date.parse('2026-10-01T09:00:00Z')) {
    this.sessionId = sessionId;
    this.cwd = cwd;
    this.clock = start;
  }

  private base(type: string, parent: string | null = this.last): Rec & { uuid: string } {
    this.clock += 4000;
    return {
      type,
      uuid: randomUUID(),
      parentUuid: parent,
      isSidechain: false,
      sessionId: this.sessionId,
      cwd: this.cwd,
      timestamp: new Date(this.clock).toISOString(),
      version: '2.1.0',
    };
  }

  private push<T extends { uuid: string }>(rec: T, advance = true): T {
    if (advance) this.last = rec.uuid;
    return rec;
  }

  user(text: string, parent: string | null = this.last): Rec & { uuid: string } {
    return this.push({ ...this.base('user', parent), message: { role: 'user', content: text } });
  }

  assistantText(text: string): Rec & { uuid: string } {
    return this.push({ ...this.base('assistant'), message: { id: 'msg_' + randomUUID(), role: 'assistant', content: [{ type: 'text', text }] } });
  }

  thinking(text: string): Rec & { uuid: string } {
    return this.push({ ...this.base('assistant'), message: { id: 'msg_' + randomUUID(), role: 'assistant', content: [{ type: 'thinking', thinking: text, signature: 'x' }] } });
  }

  toolUse(name: string, input: Rec, id = 'toolu_' + randomUUID().slice(0, 8), parent: string | null = this.last): Rec & { uuid: string; toolUseId: string } {
    const rec = { ...this.base('assistant', parent), message: { id: 'msg_' + randomUUID(), role: 'assistant', content: [{ type: 'tool_use', id, name, input }] } };
    return { ...this.push(rec), toolUseId: id };
  }

  toolResult(toolUseId: string, content: string, opts: { parent?: string; isError?: boolean; toolUseResult?: Rec; advance?: boolean } = {}): Rec & { uuid: string } {
    const rec = {
      ...this.base('user', opts.parent ?? this.last),
      message: { role: 'user', content: [{ type: 'tool_result', tool_use_id: toolUseId, content, is_error: opts.isError ?? false }] },
      toolUseResult: opts.toolUseResult ?? { stdout: content },
    };
    return this.push(rec, opts.advance ?? true);
  }

  attachment(): Rec & { uuid: string } {
    return this.push({ ...this.base('attachment'), attachment: { type: 'todo_reminder' } });
  }

  internal(): Rec[] {
    return [
      { type: 'queue-operation', operation: 'enqueue', sessionId: this.sessionId, timestamp: new Date(this.clock).toISOString() },
      { type: 'file-history-snapshot', messageId: randomUUID(), snapshot: {}, isSnapshotUpdate: false },
    ];
  }

  title(title: string): Rec[] {
    return [
      { type: 'custom-title', customTitle: title, sessionId: this.sessionId },
      { type: 'agent-name', agentName: title, sessionId: this.sessionId },
    ];
  }
}

export function jsonl(records: Rec[]): string {
  return records.map((r) => JSON.stringify(r)).join('\n') + '\n';
}

/** Path slug Claude Code uses for a project folder. */
export function slugOf(cwd: string): string {
  return cwd.replace(/[^A-Za-z0-9]/g, '-');
}
