// Apricot ("needs you") is only for something Oskar must decide: a prompt, a question,
// a plan, or an error. A session that has simply finished its turn stays quiet.

import { describe, expect, it } from 'vitest';
import type { SessionSummary } from '../shared/types.ts';
import { initialState, reduce } from '../server/streamState.ts';
import { groupSessions } from '../web/src/groups.ts';

describe('needs you', () => {
  it('keeps a driven session’s error until it starts again or a turn goes through', () => {
    const s = initialState();
    reduce(s, { t: 1, dir: 'in', msg: { type: 'control_request', request_id: 'superspace-init', request: { subtype: 'initialize' } } });
    reduce(s, { t: 2, dir: 'exit', code: null, signal: 'spawn-error' });
    expect(s.error).toBe('Could not start claude');
    reduce(s, { t: 3, dir: 'in', msg: { type: 'control_request', request_id: 'superspace-init', request: { subtype: 'initialize' } } });
    expect(s.error).toBeUndefined();
    reduce(s, { t: 4, dir: 'out', msg: { type: 'control_response', response: { request_id: 'superspace-init', subtype: 'error', error: 'nope' } } });
    expect(s.error).toMatch(/refused to start/);
    reduce(s, { t: 5, dir: 'out', msg: { type: 'result', subtype: 'success' } });
    expect(s.error).toBeUndefined();
  });
});

const s = (id: string, path: string): SessionSummary => ({
  id,
  title: id,
  project: { key: path, name: path.split('/').at(-1)!, path },
  cwd: path,
  lastActivity: 0,
  size: 0,
  status: 'idle',
});

describe('sidebar groups', () => {
  it('groups by full path and tells same-named folders apart', () => {
    const groups = groupSessions([s('1', '/Users/demo/acme-app'), s('2', '/tmp/workspace/acme-app'), s('3', '/Users/demo/acme-app'), s('4', '/x/notes')], '');
    expect(groups.map((g) => [g.name, g.sessions.length])).toEqual([
      ['acme-app · demo', 2],
      ['acme-app · workspace', 1],
      ['notes', 1],
    ]);
    // Same parent name too: more of the path.
    expect(groupSessions([s('1', '/a/x/app'), s('2', '/b/x/app')], '').map((g) => g.name)).toEqual(['app · a/x', 'app · b/x']);
  });

  it('keeps names steady while filtering, and filters on them', () => {
    const list = [s('1', '/Users/demo/acme-app'), s('2', '/tmp/workspace/acme-app')];
    expect(groupSessions(list, 'demo').map((g) => g.name)).toEqual(['acme-app · demo']);
    expect(groupSessions(list, '2').map((g) => [g.name, g.sessions.map((x) => x.id)])).toEqual([['acme-app · workspace', ['2']]]);
  });
});
