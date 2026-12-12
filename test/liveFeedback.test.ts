import { describe, expect, it } from 'vitest';
import { initialState, publicState, reduce } from '../server/streamState.ts';
import { codexReduce as reduceCodex } from '../server/codexState.ts';
import { acpReduce as reduceAcp } from '../server/acpState.ts';

describe('live active tool outputTail & subagent progress', () => {
  it('reassembles Codex item/commandExecution/outputDelta chunks losslessly and strips ANSI', () => {
    const s = initialState();
    reduceCodex(s, {
      t: 1000,
      dir: 'out',
      msg: { method: 'item/started', params: { item: { id: 'cmd-1', type: 'commandExecution', command: 'swift test' } } },
    });
    reduceCodex(s, {
      t: 1010,
      dir: 'out',
      msg: { method: 'item/commandExecution/outputDelta', params: { itemId: 'cmd-1', delta: '\u001b[32mBuilding \u001b[0m' } },
    });
    reduceCodex(s, {
      t: 1020,
      dir: 'out',
      msg: { method: 'item/commandExecution/outputDelta', params: { itemId: 'cmd-1', delta: 'SuperspaceCore\nPassed 48 tests\n' } },
    });

    const pub = publicState(s);
    expect(pub.activeTools).toHaveLength(1);
    expect(pub.activeTools?.[0].outputTail).toBe('Building SuperspaceCore\nPassed 48 tests');

    reduceCodex(s, {
      t: 1050,
      dir: 'out',
      msg: { method: 'item/completed', params: { item: { id: 'cmd-1', type: 'commandExecution' } } },
    });
    expect(publicState(s).activeTools).toBeUndefined();
  });

  it('surfaces Claude subagent tool steps on the parent active tool without polluting main partial text', () => {
    const s = initialState();
    reduce(s, {
      t: 2000,
      dir: 'out',
      msg: {
        type: 'stream_event',
        event: {
          type: 'content_block_start',
          content_block: { type: 'tool_use', id: 'agent-1', name: 'Agent', input: { description: 'Audit live feedback' } },
        },
      },
    });
    reduce(s, {
      t: 2010,
      dir: 'out',
      msg: {
        type: 'stream_event',
        parent_tool_use_id: 'agent-1',
        event: {
          type: 'content_block_start',
          content_block: { type: 'tool_use', id: 'sub-1', name: 'Read', input: { file_path: '/repo/server/streamState.ts' } },
        },
      },
    });

    const pub = publicState(s);
    expect(pub.partial).toBeUndefined();
    expect(pub.activeTools?.[0].id).toBe('agent-1');
    expect(pub.activeTools?.[0].outputTail).toContain('Subagent ·');
    expect(pub.activeTools?.[0].outputTail).toContain('streamState.ts');
  });

  it('captures bounded live output tails on non-terminal Antigravity ACP tool_call_update events', () => {
    const s = initialState();
    reduceAcp(s, {
      t: 3000,
      dir: 'out',
      msg: {
        method: 'session/update',
        params: {
          update: {
            sessionUpdate: 'tool_call',
            toolCallId: 'acp-1',
            name: 'run_command',
            title: 'Run vitest',
            status: 'in_progress',
          },
        },
      },
    });
    reduceAcp(s, {
      t: 3020,
      dir: 'out',
      msg: {
        method: 'session/update',
        params: {
          update: {
            sessionUpdate: 'tool_call_update',
            toolCallId: 'acp-1',
            status: 'in_progress',
            content: [{ type: 'text', text: 'line1\nline2\nline3\nline4\nline5\n' }],
          },
        },
      },
    });

    const pub = publicState(s);
    expect(pub.activeTools?.[0].outputTail).toBe('line2\nline3\nline4\nline5');

    reduceAcp(s, {
      t: 3050,
      dir: 'out',
      msg: {
        method: 'session/update',
        params: {
          update: {
            sessionUpdate: 'tool_call_update',
            toolCallId: 'acp-1',
            status: 'completed',
          },
        },
      },
    });
    expect(publicState(s).activeTools).toBeUndefined();
  });
});
