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

  it('redacts split Codex tokens, ACP env secrets, and never leaks Claude child prose or resurrects completed turns', () => {
    // 1. Codex split JSON access_token is redacted in outputTail
    const codex = initialState();
    reduceCodex(codex, {
      t: 100,
      dir: 'out',
      msg: { method: 'item/started', params: { item: { id: 'c1', type: 'commandExecution', command: 'curl' } } },
    });
    reduceCodex(codex, {
      t: 110,
      dir: 'out',
      msg: { method: 'item/commandExecution/outputDelta', params: { itemId: 'c1', delta: '{"access_token": "tok_sec' } },
    });
    reduceCodex(codex, {
      t: 120,
      dir: 'out',
      msg: { method: 'item/commandExecution/outputDelta', params: { itemId: 'c1', delta: 'ret_value_12345"}\n' } },
    });
    expect(publicState(codex).activeTools?.[0].outputTail).not.toContain('tok_secret_value_12345');
    expect(publicState(codex).activeTools?.[0].outputTail).toContain('[redacted]');

    // 2. ACP nested content[].content.text + rawOutput.combinedOutput are captured and redacted
    const acp = initialState();
    reduceAcp(acp, {
      t: 200,
      dir: 'out',
      msg: { method: 'session/update', params: { update: { sessionUpdate: 'tool_call', toolCallId: 'a1', name: 'run_command', status: 'in_progress' } } },
    });
    reduceAcp(acp, {
      t: 210,
      dir: 'out',
      msg: {
        method: 'session/update',
        params: {
          update: {
            sessionUpdate: 'tool_call_update',
            toolCallId: 'a1',
            status: 'in_progress',
            content: [{ content: { type: 'text', text: 'API_TOKEN=supersecret123\nCompiling...' } }],
            rawOutput: { combinedOutput: 'Build ok' },
          },
        },
      },
    });
    const acpTail = publicState(acp).activeTools?.[0].outputTail ?? '';
    expect(acpTail).not.toContain('supersecret123');
    expect(acpTail).toContain('[redacted]');
    expect(acpTail).toContain('Build ok');

    // 3. Claude child-only assistant prose does not leak; late tool_progress after result never resurrects working
    const claude = initialState();
    reduce(claude, {
      t: 300,
      dir: 'out',
      msg: { type: 'stream_event', event: { type: 'content_block_start', content_block: { type: 'tool_use', id: 'p1', name: 'Agent', input: {} } } },
    });
    reduce(claude, {
      t: 310,
      dir: 'out',
      msg: { type: 'assistant', parent_tool_use_id: 'p1', message: { content: [{ type: 'text', text: 'Internal child prose with secret' }] } },
    });
    expect(publicState(claude).activeTools?.[0].outputTail).toBeUndefined();

    reduce(claude, { t: 320, dir: 'out', msg: { type: 'result', subtype: 'success', is_error: false } });
    expect(publicState(claude).phase).toBe('idle');

    reduce(claude, { t: 330, dir: 'out', msg: { type: 'tool_progress', tool_use_id: 'p1', output: 'late progress' } });
    expect(publicState(claude).phase).toBe('idle');
    expect(publicState(claude).activeTools).toBeUndefined();
  });
});
