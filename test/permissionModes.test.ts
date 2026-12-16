import { execFileSync } from 'node:child_process';
import { existsSync, mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { describe, expect, it } from 'vitest';
import {
  PERMISSION_MODES,
  PLAN_APPROVAL_MODES,
  PRIMARY_PERMISSION_MODES,
  permissionModeRank,
} from '../shared/types.ts';
import { claudeLaunchClass, claudePermissionMode, fromClaudePermissionMode } from '../server/claude.ts';
import { sdkOptions } from '../server/claudeAgent.ts';
import { claudeBuildAnswer } from '../server/backends.ts';
import { codexApprovalPolicy, codexGuardConfigArgs, codexLaunchClass } from '../server/codex.ts';
import { EventEmitter } from 'node:events';
import { PassThrough } from 'node:stream';
import { acpLaunchClass, acpMode, acpSeatbeltProfile, classifyAcpPermission } from '../server/acp.ts';
import { runAcp } from '../server/acpAgent.ts';
import { acpInitialState, acpReduce } from '../server/acpState.ts';
import { initialState, reduce, safeSuggestions } from '../server/streamState.ts';
import { needsRunnerReplacement } from '../server/driver.ts';
import { authoritativePermissionMode } from '../server/handoff.ts';
import { nextPrimaryPermissionMode } from '../web/src/state/permissionPrefs.ts';

describe('Permission modes (Super default & security invariants)', () => {
  it('defines primary 4-mode ladder, excludes super/plan from plan approvals, and fails closed on rank lookup', () => {
    expect(PERMISSION_MODES).toEqual(['default', 'acceptEdits', 'plan', 'auto', 'super']);
    expect(PRIMARY_PERMISSION_MODES).toEqual(['super', 'auto', 'default', 'plan']);
    expect(PLAN_APPROVAL_MODES).toEqual(['default', 'acceptEdits', 'auto']);
    expect(permissionModeRank('plan')).toBeLessThan(permissionModeRank('default'));
    expect(permissionModeRank('default')).toBeLessThan(permissionModeRank('acceptEdits'));
    expect(permissionModeRank('acceptEdits')).toBeLessThan(permissionModeRank('auto'));
    expect(permissionModeRank('auto')).toBeLessThan(permissionModeRank('super'));
    expect(() => permissionModeRank('bypassPermissions')).toThrow(RangeError);
    expect(() => permissionModeRank('unknown')).toThrow(RangeError);
  });

  it('maps Claude super over acceptEdits + runner canUseTool (never bypassPermissions or allowDangerouslySkipPermissions)', () => {
    expect(claudePermissionMode('super')).toBe('acceptEdits');
    expect(fromClaudePermissionMode('bypassPermissions')).toBe('super');
    expect(fromClaudePermissionMode('dontAsk')).toBeUndefined();
    expect(claudeLaunchClass('super')).toBe('standard');
    expect(claudeLaunchClass('auto')).toBe('standard');

    const can = (async () => ({ behavior: 'deny', message: 'no' })) as any;
    const spawn = (() => ({})) as any;
    const base = { protocol: 2, bin: '/usr/local/bin/claude', cwd: '/w', env: {} };

    const superOpts = sdkOptions({ ...base, options: { permissionMode: 'super' } }, {}, can, spawn);
    expect(superOpts.permissionMode).toBe('acceptEdits');
    expect(superOpts.allowDangerouslySkipPermissions).toBeUndefined();

    for (const mode of ['default', 'acceptEdits', 'plan', 'auto'] as const) {
      const opts = sdkOptions({ ...base, options: { permissionMode: mode } }, {}, can, spawn);
      expect(opts.permissionMode).toBe(mode);
      expect(opts.allowDangerouslySkipPermissions).toBeUndefined();
    }

    // Read-only review sessions stay locked to plan and NEVER receive allowDangerouslySkipPermissions.
    const reviewOpts = sdkOptions({ ...base, options: { permissionMode: 'super', review: true } }, {}, can, spawn);
    expect(reviewOpts.permissionMode).toBe('plan');
    expect(reviewOpts.allowDangerouslySkipPermissions).toBeUndefined();

    // streamState preserves 'super' when Claude echoes its wire 'acceptEdits' mode.
    const st = initialState();
    reduce(st, { t: 1, dir: 'in', msg: { type: 'control_request', request_id: 'superspace-init', request: { subtype: 'initialize', permissionMode: 'super' } } });
    reduce(st, { t: 2, dir: 'out', msg: { type: 'control_response', response: { subtype: 'success', request_id: 'superspace-init', response: { current_permission_mode: 'acceptEdits' } } } });
    reduce(st, { t: 3, dir: 'out', msg: { type: 'system', subtype: 'status', permissionMode: 'acceptEdits' } });
    expect(st.permissionMode).toBe('super');
    // Live control_response updates permissionMode immediately.
    reduce(st, { t: 4, dir: 'out', msg: { type: 'control_response', response: { subtype: 'success', request_id: 'superspace-1', response: { permissionMode: 'default' } } } });
    expect(st.permissionMode).toBe('default');
  });

  it('never allows plan approvals or permission suggestions to escalate into super or bypassPermissions', () => {
    const s = initialState();
    s.inputs.set('req-plan', { plan: 'step 1' });
    const pending = {
      requestId: 'req-plan',
      kind: 'plan' as const,
      toolName: 'ExitPlanMode',
      input: {},
      since: 1,
    };
    const res = claudeBuildAnswer(pending, false, { behavior: 'allow', mode: 'super' }, s, 'req-plan');
    expect('error' in res).toBe(false);
    if (!('error' in res)) {
      expect((res.response as any).updatedPermissions).toEqual([{ type: 'setMode', mode: 'default', destination: 'session' }]);
    }

    expect(
      safeSuggestions([
        { type: 'setMode', mode: 'super', destination: 'session' },
        { type: 'setMode', mode: 'bypassPermissions', destination: 'session' },
      ]),
    ).toEqual([]);

    // streamState normalizes Claude's bypassPermissions wire string to Superspace's 'super'.
    reduce(s, { t: 1, dir: 'out', msg: { type: 'system', subtype: 'init', permissionMode: 'bypassPermissions' } });
    expect(s.permissionMode).toBe('super');
  });

  it('configures Codex Super profile with :root=write, network enabled, and guarded exclusions while keeping Ask/Auto distinct', () => {
    expect(codexApprovalPolicy('super')).toBe('never');
    expect(codexApprovalPolicy('auto')).toBe('on-request');
    expect(codexApprovalPolicy('acceptEdits')).toBe('on-request');
    expect(codexApprovalPolicy('default')).toBe('untrusted');
    expect(codexApprovalPolicy('plan')).toBe('untrusted');

    expect(codexLaunchClass('plan')).toBe('plan');
    expect(codexLaunchClass('default')).toBe('standard');
    expect(codexLaunchClass('auto')).toBe('standard');
    expect(codexLaunchClass('super')).toBe('super');

    const superArgs = codexGuardConfigArgs('super', ['/state'], ['/plist']);
    expect(superArgs).toContain('default_permissions="superspace_super"');
    expect(superArgs.some((a) => a.includes('":root":"write"') || a.includes('":root"="write"'))).toBe(true);
    expect(superArgs.some((a) => a.includes('"/state"="none"'))).toBe(true);
    expect(superArgs.some((a) => a.includes('"/plist"="read"'))).toBe(true);
    expect(superArgs).toContain('permissions.superspace_super.network.enabled=true');
    // All 3 Superspace profile aliases are defined with the active mode's Seatbelt bounds so
    // resuming a thread after mode switches never fails with "undefined profile".
    expect(superArgs.some((a) => a.startsWith('permissions.superspace.filesystem='))).toBe(true);
    expect(superArgs.some((a) => a.startsWith('permissions.superspace_ro.filesystem='))).toBe(true);

    const planArgs = codexGuardConfigArgs('plan', ['/state'], ['/plist']);
    expect(planArgs).toContain('default_permissions="superspace_ro"');
    expect(planArgs.some((a) => a.includes('network.enabled=true'))).toBe(false);
    // In plan mode, even the `superspace_super` alias stays strictly read-only (`:root="read"`).
    expect(planArgs.some((a) => a.startsWith('permissions.superspace_super.filesystem=') && a.includes('":root"="read"'))).toBe(true);
    expect(planArgs.some((a) => a.includes('":root"="write"'))).toBe(false);
  });

  it('classifies ACP permissions strictly: only unambiguous allow_once executable calls auto-approve, never questions or allow_always', () => {
    expect(acpMode('super')).toBe('default');
    expect(acpLaunchClass('super')).toBe('super');
    expect(acpLaunchClass('auto')).toBe('standard');

    expect(
      classifyAcpPermission({
        toolCall: { toolCallId: 'tc-1', name: 'run_command', kind: 'execute' },
        options: [
          { optionId: 'opt-once', kind: 'allow_once', name: 'Allow once' },
          { optionId: 'opt-deny', kind: 'reject_once', name: 'Deny' },
        ],
      }),
    ).toEqual({ kind: 'executable_permission', allowOnceOptionId: 'opt-once' });

    // Questions / interactions are never executable_permission.
    expect(
      classifyAcpPermission({
        toolCall: { toolCallId: 'interaction_42', title: 'Pick one' },
        options: [{ optionId: 'opt-1', kind: 'allow_once', name: 'Yes' }],
      }),
    ).toEqual({ kind: 'question' });

    // Missing allow_once (only allow_always) stays unknown -> never auto-approved.
    expect(
      classifyAcpPermission({
        toolCall: { toolCallId: 'tc-2', name: 'bash' },
        options: [{ optionId: 'opt-always', kind: 'allow_always', name: 'Always' }],
      }),
    ).toEqual({ kind: 'unknown' });

    // Title-only request (no toolCallId/name/kind), malformed options, or duplicate optionIds stay unknown.
    expect(
      classifyAcpPermission({
        toolCall: { title: 'Run something' },
        options: [{ optionId: 'opt-1', kind: 'allow_once' }],
      }),
    ).toEqual({ kind: 'unknown' });
    expect(
      classifyAcpPermission({
        toolCall: { toolCallId: 'tc-3', name: 'bash' },
        options: [{ optionId: 'opt-1', kind: 'allow_once' }, { bogus: true }],
      }),
    ).toEqual({ kind: 'unknown' });
    expect(
      classifyAcpPermission({
        toolCall: { toolCallId: 'tc-4', name: 'bash' },
        options: [
          { optionId: 'dup', kind: 'allow_once' },
          { optionId: 'dup', kind: 'allow_always' },
        ],
      }),
    ).toEqual({ kind: 'unknown' });
    expect(
      classifyAcpPermission({
        toolCall: { toolCallId: 'tc-5', name: 'bash' },
        options: [
          { optionId: 'once', kind: 'allow_once' },
          { optionId: 'weird', kind: 'not_a_permission_kind' },
        ],
      }),
    ).toEqual({ kind: 'unknown' });

    // ACP current_mode_update('default') does not clobber 'super' state.
    const st = acpInitialState();
    acpReduce(st, { t: 1, dir: 'in', by: 'runner', msg: { type: 'acp_init', permissionMode: 'super' } });
    acpReduce(st, { t: 2, dir: 'out', msg: { method: 'session/update', params: { update: { sessionUpdate: 'current_mode_update', currentModeId: 'default' } } } });
    expect(st.permissionMode).toBe('super');
  });

  it('switches Claude live with zero runner replacement and tracks Codex/ACP Seatbelt launch classes cleanly', () => {
    // Claude never needs runner replacement across any of the 5 modes.
    expect(needsRunnerReplacement('claude', 'default', 'super')).toBe(false);
    expect(needsRunnerReplacement('claude', 'super', 'auto')).toBe(false);
    expect(needsRunnerReplacement('claude', 'super', 'plan')).toBe(false);
    expect(needsRunnerReplacement('claude', 'default', 'auto')).toBe(false);

    // Codex & ACP still track launch-time Seatbelt/sandbox classes for seamless idle swap.
    expect(needsRunnerReplacement('codex', 'default', 'super')).toBe(true);
    expect(needsRunnerReplacement('codex', 'default', 'plan')).toBe(true);
    expect(needsRunnerReplacement('codex', 'super', 'plan')).toBe(true);
    expect(needsRunnerReplacement('codex', 'default', 'auto')).toBe(false);

    expect(needsRunnerReplacement('antigravity', 'default', 'super')).toBe(true);
    expect(needsRunnerReplacement('antigravity', 'super', 'plan')).toBe(true);
    expect(needsRunnerReplacement('antigravity', 'default', 'plan')).toBe(false);

    // Host authorization ceiling never silently escalates on handoff.
    expect(
      authoritativePermissionMode(
        { phase: 'idle', pending: [], permissionMode: 'super', settings: { permissionMode: 'default' } },
        { permissionMode: 'default' },
      ),
    ).toBe('default');
  });

  it('cycles primary permission modes cleanly for ⌘⇧M and enforces UI/CSS guardrails', () => {
    expect(nextPrimaryPermissionMode('super')).toBe('auto');
    expect(nextPrimaryPermissionMode('auto')).toBe('default');
    expect(nextPrimaryPermissionMode('default')).toBe('plan');
    expect(nextPrimaryPermissionMode('plan')).toBe('super');
    expect(nextPrimaryPermissionMode('acceptEdits')).toBe('super');

    const modalSrc = readFileSync(join(process.cwd(), 'web/src/construct/SettingsModal.tsx'), 'utf8');
    expect(modalSrc).toContain('Default Permission Mode');
    expect(modalSrc.match(/id="settings-default-mode-label"/g)?.length).toBe(1);
    expect(modalSrc).toContain('⌘⇧M');

    const liveCss = readFileSync(join(process.cwd(), 'web/src/styles/live.css'), 'utf8');
    expect(liveCss).toContain('.settings.is-super');
    expect(liveCss).toContain('.settings-super-dot');
  });

  it.skipIf(process.platform !== 'darwin' || !existsSync('/usr/bin/sandbox-exec'))(
    'enforces macOS Seatbelt guarded paths, guarded files, AND ancestor-rename denial for Claude/ACP',
    () => {
      const root = mkdtempSync(join(tmpdir(), 'ss-sb-test-'));
      try {
        const parentDir = join(root, 'parent');
        const secretDir = join(parentDir, 'secrets');
        const siblingDir = join(root, 'sibling');
        const plistFile = join(parentDir, 'agent.plist');
        mkdirSync(secretDir, { recursive: true });
        mkdirSync(siblingDir, { recursive: true });
        writeFileSync(join(secretDir, 'key.txt'), 'TOP_SECRET');
        writeFileSync(plistFile, 'KEEP_ME');

        const profile = acpSeatbeltProfile([secretDir], [plistFile]);
        expect(profile).toBeTruthy();
        expect(profile).toContain('file-write-unlink');

        const out = execFileSync(
          '/usr/bin/sandbox-exec',
          [
            '-p',
            profile!,
            '/bin/sh',
            '-c',
            [
              `echo ok > '${siblingDir}/ok.txt' && echo SIBLING_WRITE_OK`,
              `(cat '${secretDir}/key.txt' 2>/dev/null || echo SECRET_READ_DENIED)`,
              `(echo bad > '${secretDir}/x.txt' 2>/dev/null || echo SECRET_WRITE_DENIED)`,
              `(cat '${plistFile}' >/dev/null && echo PLIST_READ_OK)`,
              `(echo bad > '${plistFile}' 2>/dev/null || echo PLIST_WRITE_DENIED)`,
              `(mv '${parentDir}' '${root}/moved' 2>/dev/null || echo ANCESTOR_RENAME_DENIED)`,
            ].join(' && '),
          ],
          { encoding: 'utf8' },
        );

        expect(out).toContain('SIBLING_WRITE_OK');
        expect(out).toContain('SECRET_READ_DENIED');
        expect(out).toContain('SECRET_WRITE_DENIED');
        expect(out).toContain('PLIST_READ_OK');
        expect(out).toContain('PLIST_WRITE_DENIED');
        expect(out).toContain('ANCESTOR_RENAME_DENIED');
        expect(readFileSync(plistFile, 'utf8')).toBe('KEEP_ME');
      } finally {
        rmSync(root, { recursive: true, force: true });
      }
    },
  );

  it.skipIf(process.platform !== 'darwin')(
    'enforces Codex Super Seatbelt (:root=write) while blocking guardedPaths read/write and guardedFiles write/unlink/rename',
    () => {
      let hasCodex = false;
      try {
        execFileSync('codex', ['--version'], { stdio: 'ignore' });
        hasCodex = true;
      } catch {
        hasCodex = false;
      }
      if (!hasCodex) return;

      const root = mkdtempSync(join(tmpdir(), 'ss-codex-sb-'));
      try {
        const secretDir = join(root, 'secrets');
        const workDir = join(root, 'work');
        const guardFile = join(root, 'launch.plist');
        mkdirSync(secretDir, { recursive: true });
        mkdirSync(workDir, { recursive: true });
        writeFileSync(join(secretDir, 'token.txt'), 'SECRET_TOKEN');
        writeFileSync(guardFile, 'ORIGINAL_PLIST');

        const cfgArgs = codexGuardConfigArgs('super', [secretDir], [guardFile]);
        const out = execFileSync(
          'codex',
          [
            'sandbox',
            '-P',
            'superspace_super',
            ...cfgArgs,
            '--',
            '/bin/sh',
            '-c',
            [
              `echo ok > '${workDir}/a.txt' && echo WORK_WRITE_OK`,
              `(cat '${secretDir}/token.txt' 2>/dev/null || echo SECRET_READ_DENIED)`,
              `(echo x > '${secretDir}/w.txt' 2>/dev/null || echo SECRET_WRITE_DENIED)`,
              `(cat '${guardFile}' >/dev/null && echo GUARD_FILE_READ_OK)`,
              `(echo x > '${guardFile}' 2>/dev/null || echo GUARD_FILE_OVERWRITE_DENIED)`,
              `(rm '${guardFile}' 2>/dev/null || echo GUARD_FILE_UNLINK_DENIED)`,
              `(mv '${guardFile}' '${root}/renamed.plist' 2>/dev/null || echo GUARD_FILE_RENAME_DENIED)`,
            ].join(' && '),
          ],
          { encoding: 'utf8' },
        );

        expect(out).toContain('WORK_WRITE_OK');
        expect(out).toContain('SECRET_READ_DENIED');
        expect(out).toContain('SECRET_WRITE_DENIED');
        expect(out).toContain('GUARD_FILE_READ_OK');
        expect(out).toContain('GUARD_FILE_OVERWRITE_DENIED');
        expect(out).toContain('GUARD_FILE_UNLINK_DENIED');
        expect(out).toContain('GUARD_FILE_RENAME_DENIED');
        expect(readFileSync(guardFile, 'utf8')).toBe('ORIGINAL_PLIST');
      } finally {
        rmSync(root, { recursive: true, force: true });
      }
    },
  );

  it('always passes --sandbox to agy acp even in Super mode and never passes --dangerously-skip-permissions', async () => {
    const dir = mkdtempSync(join(tmpdir(), 'ss-acp-super-sb-'));
    try {
      const spawned: Array<{ bin: string; args: string[] }> = [];
      const stdin = new PassThrough();
      const stdout = new PassThrough();
      const stderr = new PassThrough();
      const fakeChild = Object.assign(new EventEmitter(), {
        stdin,
        stdout,
        stderr,
        pid: 999999,
        kill: () => {
          setImmediate(() => {
            stdout.end();
            stderr.end();
            fakeChild.emit('exit', 0, null);
            fakeChild.emit('close', 0, null);
          });
          return true;
        },
      });
      stdin.on('finish', () => {
        setImmediate(() => {
          stdout.end();
          stderr.end();
          fakeChild.emit('exit', 0, null);
          fakeChild.emit('close', 0, null);
        });
      });

      const run = await runAcp(
        {
          backend: 'antigravity',
          bin: '/usr/local/bin/agy',
          cwd: dir,
          options: {
            permissionMode: 'super',
            guardedPaths: [],
            guardedFiles: [],
          },
        },
        {},
        {
          dir,
          log: () => {},
          spawn: (bin, args) => {
            spawned.push({ bin, args });
            return fakeChild as any;
          },
        },
      );
      run.end();
      await run.drained;

      expect(spawned).toHaveLength(1);
      expect(spawned[0]!.args).toContain('--sandbox');
      expect(spawned[0]!.args).toContain('--stdio');
      expect(spawned[0]!.args).toContain('--disable-telemetry');
      expect(spawned[0]!.args).not.toContain('--dangerously-skip-permissions');
    } finally {
      rmSync(dir, { recursive: true, force: true });
    }
  });
});
