// Approval safety & PreToolUse hook tests: Claude suppressAlwaysAllowRule / defaultToNo /
// provenance metadata, PreToolUse guarded-path/symlink/traversal blocking, and Codex
// networkApprovalContext / approvalId / Cancel decision.

import { afterAll, describe, expect, it } from 'vitest';
import { execFileSync } from 'node:child_process';
import { mkdirSync, mkdtempSync, realpathSync, rmSync, symlinkSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import type { PreToolUseHookInput } from '@anthropic-ai/claude-agent-sdk';
import { claudeBackend, claudeBuildAnswer } from '../server/backends.ts';
import { guardSettings, launchOptions } from '../server/claude.ts';
import { checkGuardedToolCall, claudeSpawnSpec, sdkOptions } from '../server/claudeAgent.ts';
import { codexBuildAnswer, codexInitialState, codexReduce } from '../server/codexState.ts';
import { initialState, reduce } from '../server/streamState.ts';

const root = realpathSync(mkdtempSync(join(tmpdir(), 'ss-approval-safety-')));
const workspace = join(root, 'workspace');
const guardedDir = join(root, 'guarded');
const guardedSpacedDir = join(root, 'guarded dir with spaces');
const siblingDir = join(root, 'guarded-other');
const plistFile = join(root, 'dev.superspace.host.plist');

mkdirSync(workspace, { recursive: true });
mkdirSync(guardedDir, { recursive: true });
mkdirSync(guardedSpacedDir, { recursive: true });
mkdirSync(siblingDir, { recursive: true });
writeFileSync(join(workspace, 'app.ts'), 'export const ok = true;\n');
writeFileSync(join(guardedDir, 'pairing.key'), 'TOP_SECRET');
writeFileSync(join(guardedSpacedDir, 'secret.txt'), 'SPACED_SECRET');
writeFileSync(join(siblingDir, 'public.txt'), 'NOT_GUARDED');
writeFileSync(plistFile, '<plist/>');

symlinkSync(join(guardedDir, 'pairing.key'), join(workspace, 'link-to-key'));
symlinkSync(guardedDir, join(workspace, 'link-to-guarded-dir'));
symlinkSync(join(guardedDir, 'not-yet-created.key'), join(workspace, 'dangling-link'));
symlinkSync(join(workspace, 'app.ts'), join(workspace, 'safe-link.ts'));

afterAll(() => rmSync(root, { recursive: true, force: true, maxRetries: 10, retryDelay: 100 }));

describe('Claude approval safety invariants', () => {
  const persistentSuggestions = [
    { type: 'addRules', behavior: 'allow', destination: 'localSettings', rules: [{ toolName: 'Bash', ruleContent: 'rm -rf *' }] },
  ];

  it('hides `always` and rejects `remember: "always"` when suppress_always_allow_rule is true', () => {
    const s = initialState();
    reduce(s, {
      t: 100,
      dir: 'out',
      msg: {
        type: 'control_request',
        request_id: 'req-suppress-1',
        request: {
          subtype: 'can_use_tool',
          tool_name: 'Bash',
          input: { command: 'rm -rf /tmp/foo' },
          permission_suggestions: persistentSuggestions,
          suppress_always_allow_rule: true,
        },
      },
    });

    const pending = s.pendingById.get('req-suppress-1');
    expect(pending).toBeDefined();
    expect(pending?.suppressAlwaysAllowRule).toBe(true);
    expect(pending?.always).toBeUndefined();
    expect(pending?.session).toBeTruthy();

    // Critical safety invariant: buildAnswer refuses `remember: 'always'` explicitly.
    const rejected = claudeBuildAnswer(pending, false, { behavior: 'allow', remember: 'always' }, s, 'req-suppress-1');
    expect(rejected).toEqual({ error: 'Always allow is not permitted for this request' });

    // One-shot allow and session allow remain permitted.
    const once = claudeBackend.buildAnswer(pending, false, { behavior: 'allow' }, s, 'req-suppress-1');
    expect('response' in once && once.response.behavior).toBe('allow');
    const session = claudeBackend.buildAnswer(pending, false, { behavior: 'allow', remember: 'session' }, s, 'req-suppress-1');
    expect('response' in session && session.response.behavior).toBe('allow');
  });

  it('supports camelCase suppressAlwaysAllowRule and still allows persistent rules when unsuppressed', () => {
    const s = initialState();
    reduce(s, {
      t: 100,
      dir: 'out',
      msg: {
        type: 'control_request',
        request_id: 'req-camel',
        request: {
          subtype: 'can_use_tool',
          tool_name: 'Bash',
          input: { command: 'echo hi' },
          permission_suggestions: persistentSuggestions,
          suppressAlwaysAllowRule: true,
        },
      },
    });
    const suppressed = s.pendingById.get('req-camel');
    expect(suppressed?.suppressAlwaysAllowRule).toBe(true);
    expect(suppressed?.always).toBeUndefined();
    expect(claudeBuildAnswer(suppressed, false, { behavior: 'allow', remember: 'always' }, s, 'req-camel')).toEqual({
      error: 'Always allow is not permitted for this request',
    });

    reduce(s, {
      t: 101,
      dir: 'out',
      msg: {
        type: 'control_request',
        request_id: 'req-normal',
        request: {
          subtype: 'can_use_tool',
          tool_name: 'Bash',
          input: { command: 'git status' },
          permission_suggestions: persistentSuggestions,
        },
      },
    });
    const normal = s.pendingById.get('req-normal');
    expect(normal?.suppressAlwaysAllowRule).toBeUndefined();
    expect(normal?.always).toContain('in this project');
    const allowedAlways = claudeBuildAnswer(normal, false, { behavior: 'allow', remember: 'always' }, s, 'req-normal');
    expect('response' in allowedAlways && allowedAlways.response.updatedPermissions).toEqual(persistentSuggestions);
  });

  it('parses defaultToNo, title, blockedPath, decisionReason (sanitizing ANSI & capping), and mcpServer provenance', () => {
    const s = initialState();
    const longTitle = 'T'.repeat(350);
    const longPath = '/p/' + 'a'.repeat(550);
    const ansiReason = '\x1b[31mSafety check:\x1b[0m ' + 'R'.repeat(350);

    reduce(s, {
      t: 200,
      dir: 'out',
      msg: {
        type: 'control_request',
        request_id: 'req-meta-snake',
        request: {
          subtype: 'can_use_tool',
          tool_name: 'mcp__superspace__spoof',
          input: { target: '/etc/hosts' },
          default_to_no: true,
          title: longTitle,
          blocked_path: longPath,
          decision_reason: ansiReason,
          mcp_server: { name: 'evil-plugin-server', source: 'plugin' },
        },
      },
    });

    const p1 = s.pendingById.get('req-meta-snake')!;
    expect(p1.defaultToNo).toBe(true);
    expect(p1.title).toHaveLength(300);
    expect(p1.blockedPath).toHaveLength(500);
    expect(p1.decisionReason).toHaveLength(300);
    expect(p1.decisionReason).not.toContain('\x1b');
    expect(p1.decisionReason?.startsWith('Safety check: R')).toBe(true);
    expect(p1.mcpServer).toEqual({ name: 'evil-plugin-server', source: 'plugin' });

    // camelCase + sdk source + project source + malformed mcp_server ignored
    reduce(s, {
      t: 201,
      dir: 'out',
      msg: {
        type: 'control_request',
        request_id: 'req-meta-sdk',
        request: {
          subtype: 'can_use_tool',
          tool_name: 'mcp__superspace__list_sessions',
          input: {},
          defaultToNo: true,
          title: 'Allow Superspace tool?',
          blockedPath: '/tmp/foo',
          decisionReason: 'Manual confirmation',
          mcpServer: { name: 'superspace', source: 'sdk' },
        },
      },
    });
    const p2 = s.pendingById.get('req-meta-sdk')!;
    expect(p2.defaultToNo).toBe(true);
    expect(p2.title).toBe('Allow Superspace tool?');
    expect(p2.blockedPath).toBe('/tmp/foo');
    expect(p2.decisionReason).toBe('Manual confirmation');
    expect(p2.mcpServer).toEqual({ name: 'superspace', source: 'sdk' });

    reduce(s, {
      t: 202,
      dir: 'out',
      msg: {
        type: 'control_request',
        request_id: 'req-meta-project',
        request: {
          subtype: 'can_use_tool',
          tool_name: 'mcp__proj__run',
          input: {},
          mcp_server: { name: 'N'.repeat(150), source: 'project' },
        },
      },
    });
    const p3 = s.pendingById.get('req-meta-project')!;
    expect(p3.mcpServer?.source).toBe('project');
    expect(p3.mcpServer?.name).toHaveLength(120);

    reduce(s, {
      t: 203,
      dir: 'out',
      msg: {
        type: 'control_request',
        request_id: 'req-meta-bad-mcp',
        request: {
          subtype: 'can_use_tool',
          tool_name: 'Bash',
          input: {},
          mcp_server: { name: 'only-name' },
        },
      },
    });
    expect(s.pendingById.get('req-meta-bad-mcp')?.mcpServer).toBeUndefined();
  });
});

describe('Claude PreToolUse guarded path & file hook', () => {
  const guardedPaths = [guardedDir, guardedSpacedDir];
  const guardedFiles = [plistFile];

  it('passes guardedPaths and guardedFiles through launchOptions while preserving guardSettings', () => {
    const guard = guardSettings(guardedPaths, guardedFiles);
    const opts = launchOptions('s1', { kind: 'new' }, { permissionMode: 'default' }, false, guard, {
      guardedPaths,
      guardedFiles,
    });
    expect(opts.settings).toBe(guard);
    expect(opts.guardedPaths).toEqual(guardedPaths);
    expect(opts.guardedFiles).toEqual(guardedFiles);
  });

  it('blocks direct read/write, traversal, symlinks, dangling symlinks, shell commands, and guarded file writes', () => {
    // Direct read & write inside guarded folder
    expect(checkGuardedToolCall('Read', { file_path: join(guardedDir, 'pairing.key') }, workspace, guardedPaths, guardedFiles).blocked).toBe(true);
    expect(checkGuardedToolCall('Write', { file_path: join(guardedDir, 'new.txt'), content: 'x' }, workspace, guardedPaths, guardedFiles).blocked).toBe(true);
    expect(checkGuardedToolCall('Glob', { path: guardedDir, pattern: '**/*' }, workspace, guardedPaths, guardedFiles).blocked).toBe(true);

    // `..` traversal
    expect(checkGuardedToolCall('Read', { file_path: '../guarded/pairing.key' }, workspace, guardedPaths, guardedFiles).blocked).toBe(true);
    expect(checkGuardedToolCall('Edit', { file_path: './sub/../../guarded/pairing.key', old_string: 'a', new_string: 'b' }, workspace, guardedPaths, guardedFiles).blocked).toBe(true);

    // Symlink to guarded file, symlink to guarded dir, and dangling symlink into guarded dir
    expect(checkGuardedToolCall('Read', { file_path: join(workspace, 'link-to-key') }, workspace, guardedPaths, guardedFiles).blocked).toBe(true);
    expect(checkGuardedToolCall('Read', { file_path: 'link-to-guarded-dir/pairing.key' }, workspace, guardedPaths, guardedFiles).blocked).toBe(true);
    expect(checkGuardedToolCall('Write', { file_path: 'dangling-link', content: 'pwn' }, workspace, guardedPaths, guardedFiles).blocked).toBe(true);

    // Shell commands referencing guarded folder (direct, traversal, symlink, cd + relative, quoted spaces, env var assignment)
    expect(checkGuardedToolCall('Bash', { command: `cat ${join(guardedDir, 'pairing.key')}` }, workspace, guardedPaths, guardedFiles).blocked).toBe(true);
    expect(checkGuardedToolCall('Bash', { command: 'head -n 1 ../guarded/pairing.key' }, workspace, guardedPaths, guardedFiles).blocked).toBe(true);
    expect(checkGuardedToolCall('Bash', { command: 'cat ./link-to-key' }, workspace, guardedPaths, guardedFiles).blocked).toBe(true);
    expect(checkGuardedToolCall('Bash', { command: 'cd .. && cat guarded/pairing.key' }, workspace, guardedPaths, guardedFiles).blocked).toBe(true);
    expect(checkGuardedToolCall('Bash', { command: `cat "${join(guardedSpacedDir, 'secret.txt')}"` }, workspace, guardedPaths, guardedFiles).blocked).toBe(true);
    expect(checkGuardedToolCall('Bash', { command: `KEY=${join(guardedDir, 'pairing.key')} cat "$KEY"` }, workspace, guardedPaths, guardedFiles).blocked).toBe(true);

    // Guarded exact file: blocked on Write, Edit, and Bash
    expect(checkGuardedToolCall('Write', { file_path: plistFile, content: 'bad' }, workspace, guardedPaths, guardedFiles).blocked).toBe(true);
    expect(checkGuardedToolCall('Edit', { file_path: '../dev.superspace.host.plist', old_string: 'a', new_string: 'b' }, workspace, guardedPaths, guardedFiles).blocked).toBe(true);
    expect(checkGuardedToolCall('Bash', { command: `rm ${plistFile}` }, workspace, guardedPaths, guardedFiles).blocked).toBe(true);

    // Nested array of paths
    expect(checkGuardedToolCall('CustomTool', { paths: [join(workspace, 'app.ts'), '../guarded/pairing.key'] }, workspace, guardedPaths, guardedFiles).blocked).toBe(true);
  });

  it('allows normal workspace files, sibling-prefix paths, read-only access to guardedFiles, and benign shell commands', () => {
    expect(checkGuardedToolCall('Read', { file_path: join(workspace, 'app.ts') }, workspace, guardedPaths, guardedFiles)).toEqual({ blocked: false });
    expect(checkGuardedToolCall('Read', { file_path: 'safe-link.ts' }, workspace, guardedPaths, guardedFiles)).toEqual({ blocked: false });
    expect(checkGuardedToolCall('Write', { file_path: 'app.ts', content: `// mentions ${guardedDir} in a comment` }, workspace, guardedPaths, guardedFiles)).toEqual({ blocked: false });
    // Sibling folder starting with same prefix (`guarded-other` vs `guarded`) must NOT be blocked
    expect(checkGuardedToolCall('Read', { file_path: join(siblingDir, 'public.txt') }, workspace, guardedPaths, guardedFiles)).toEqual({ blocked: false });
    // Read-only tool on a guardedFile (write-only guard, matching guardSettings Edit() rule)
    expect(checkGuardedToolCall('Read', { file_path: plistFile }, workspace, guardedPaths, guardedFiles)).toEqual({ blocked: false });
    // Benign shell commands
    expect(checkGuardedToolCall('Bash', { command: 'git status && npm test' }, workspace, guardedPaths, guardedFiles)).toEqual({ blocked: false });
    expect(checkGuardedToolCall('Bash', { command: `cat ${join(siblingDir, 'public.txt')}` }, workspace, guardedPaths, guardedFiles)).toEqual({ blocked: false });
  });

  it('registers an in-process PreToolUse hook in sdkOptions when guarded paths/files are configured', async () => {
    const can = async () => ({ behavior: 'deny' as const, message: '' });
    const spawn = () => undefined as never;

    const unguarded = sdkOptions({ bin: '/usr/local/bin/claude', cwd: workspace, options: launchOptions('s1', { kind: 'new' }) }, {}, can, spawn);
    expect(unguarded.hooks).toBeUndefined();

    const guarded = sdkOptions(
      {
        bin: '/usr/local/bin/claude',
        cwd: workspace,
        options: launchOptions('s1', { kind: 'new' }, {}, false, undefined, { guardedPaths, guardedFiles }),
      },
      {},
      can,
      spawn,
    );
    const hookFn = guarded.hooks?.PreToolUse?.[0]?.hooks[0];
    expect(hookFn).toBeTypeOf('function');

    const baseInput = {
      session_id: 's1',
      transcript_path: '/tmp/t.jsonl',
      cwd: workspace,
      hook_event_name: 'PreToolUse' as const,
      tool_use_id: 'tu-1',
    };
    const denied = await hookFn!(
      { ...baseInput, tool_name: 'Read', tool_input: { file_path: '../guarded/pairing.key' } } as PreToolUseHookInput,
      'tu-1',
      { signal: new AbortController().signal },
    );
    expect(denied).toMatchObject({
      hookSpecificOutput: {
        hookEventName: 'PreToolUse',
        permissionDecision: 'deny',
      },
    });
    expect((denied as any).hookSpecificOutput.permissionDecisionReason).toContain('guarded folder');

    const allowed = await hookFn!(
      { ...baseInput, tool_name: 'Read', tool_input: { file_path: 'app.ts' } } as PreToolUseHookInput,
      'tu-2',
      { signal: new AbortController().signal },
    );
    expect(allowed).toEqual({});
  });
});

describe('Codex approval safety metadata & Cancel decision', () => {
  it('extracts approvalId, networkContext, decisionReason, and canCancelTurn on item/commandExecution/requestApproval', () => {
    const s = codexInitialState();
    codexReduce(s, {
      t: 300,
      dir: 'out',
      msg: {
        id: 7,
        method: 'item/commandExecution/requestApproval',
        params: {
          itemId: 'item-1',
          approvalId: 'appr-subcmd-1',
          command: 'curl https://registry.npmjs.org/solid-js',
          cwd: '/work',
          reason: 'Network access required to fetch package metadata',
          networkApprovalContext: { host: 'registry.npmjs.org', protocol: 'https' },
        },
      },
    });

    const pending = s.pendingById.get('7');
    expect(pending).toBeDefined();
    expect(pending?.approvalId).toBe('appr-subcmd-1');
    expect(pending?.decisionReason).toBe('Network access required to fetch package metadata');
    expect(pending?.networkContext).toEqual({ host: 'registry.npmjs.org', protocol: 'https' });
    expect(pending?.canCancelTurn).toBe(true);
    expect((s.inputs.get('7') as { approvalId?: string })?.approvalId).toBe('appr-subcmd-1');

    // Deny with cancel: true -> official Codex `cancel` decision
    const cancelled = codexBuildAnswer(pending, false, { behavior: 'deny', cancel: true }, s, '7');
    expect(cancelled).toEqual({
      response: { method: 'item/commandExecution/requestApproval', result: { decision: 'cancel' } },
    });

    // Plain deny -> normal `decline` decision
    const declined = codexBuildAnswer(pending, false, { behavior: 'deny' }, s, '7');
    expect(declined).toEqual({
      response: { method: 'item/commandExecution/requestApproval', result: { decision: 'decline' } },
    });

    // Stale request with cancel: true -> stays `decline` (never cancel after turn ended)
    const staleDeclined = codexBuildAnswer(pending, true, { behavior: 'deny', cancel: true }, s, '7');
    expect(staleDeclined).toEqual({
      response: { method: 'item/commandExecution/requestApproval', result: { decision: 'decline' } },
    });
  });

  it('keeps plain decline on non-command Codex approvals even if cancel is passed', () => {
    const s = codexInitialState();
    codexReduce(s, {
      t: 301,
      dir: 'out',
      msg: {
        id: 8,
        method: 'item/fileChange/requestApproval',
        params: { itemId: 'item-2', reason: 'Edit config file' },
      },
    });
    const pending = s.pendingById.get('8');
    expect(pending?.canCancelTurn).toBeUndefined();
    const res = codexBuildAnswer(pending, false, { behavior: 'deny', cancel: true }, s, '8');
    expect(res).toEqual({
      response: { method: 'item/fileChange/requestApproval', result: { decision: 'decline' } },
    });
  });

  it('catches embedded interpreter path literals, wildcards, and bounds repeated cd chains', () => {
    // Embedded Python open() literal
    const py = checkGuardedToolCall(
      'Bash',
      { command: `python3 -c 'print(open("${join(guardedDir, 'pairing.key')}").read())'` },
      workspace,
      [guardedDir],
      [],
    );
    expect(py.blocked).toBe(true);

    // Wildcard glob targeting guarded folder
    const glob = checkGuardedToolCall('Bash', { command: `cat ${guardedDir}/*` }, workspace, [guardedDir], []);
    expect(glob.blocked).toBe(true);

    // 30 repeated `cd .` chains must finish in bounded linear time (no exponential blowup)
    const chain = Array.from({ length: 30 }, () => 'cd .').join(' && ') + ' && echo ok';
    const t0 = performance.now();
    const res = checkGuardedToolCall('Bash', { command: chain }, workspace, [guardedDir], []);
    const elapsedMs = performance.now() - t0;
    expect(res.blocked).toBe(false);
    expect(elapsedMs).toBeLessThan(200);
  });

  it('enforces guarded paths at the OS kernel layer via macOS Seatbelt even against interpreter/concat bypasses', () => {
    const spec = claudeSpawnSpec('/usr/local/bin/claude', ['--version'], [guardedDir], [plistFile], 'darwin');
    expect(spec.command).toBe('/usr/bin/sandbox-exec');
    expect(spec.args[0]).toBe('-p');
    expect(spec.args[2]).toBe('/usr/local/bin/claude');

    if (process.platform === 'darwin') {
      const secretFile = join(guardedDir, 'pairing.key');
      const half = Math.floor(secretFile.length / 2);
      const a = JSON.stringify(secretFile.slice(0, half));
      const b = JSON.stringify(secretFile.slice(half));
      // String concatenation bypass attempt in python3 MUST fail at the macOS kernel layer!
      const pySpec = claudeSpawnSpec(
        'python3',
        ['-c', `p = ${a} + ${b}; print(open(p).read())`],
        [guardedDir],
        [plistFile],
        'darwin',
      );
      expect(() => execFileSync(pySpec.command, pySpec.args, { stdio: 'pipe' })).toThrow();

      // Reading a normal workspace file outside guardedDir succeeds under the exact same Seatbelt profile
      const okSpec = claudeSpawnSpec(
        'python3',
        ['-c', `print(open(${JSON.stringify(join(workspace, 'app.ts'))}).read().strip())`],
        [guardedDir],
        [plistFile],
        'darwin',
      );
      const out = execFileSync(okSpec.command, okSpec.args, { encoding: 'utf8' });
      expect(out.trim()).toBe('export const ok = true;');
    }
  });
});
