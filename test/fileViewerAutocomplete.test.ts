import { mkdtempSync, mkdirSync, rmSync, symlinkSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { describe, expect, it } from 'vitest';
import { discoverLocalCommands, mergeCommands, parseCommandFrontmatter } from '../server/commands.ts';
import { scoreFileMatch } from '../server/files.ts';
import {
  langFromPath,
  markdownToHtml,
  parseFileChipTarget,
  parseSafeRelativeFileHref,
} from '../web/src/markdown.ts';
import { parseFilePreviewPayload } from '../web/src/construct/filePreviewPayload.ts';

describe('fuzzy @file search ranking', () => {
  it('ranks basename prefix > basename substring > path substring > fuzzy subsequence', () => {
    const paths = [
      'web/src/construct/OrbitalStage.tsx',
      'web/src/construct/FilePreviewPane.tsx',
      'docs/stage-notes.md',
      'server/main.ts',
    ];
    // Fuzzy camelCase/subsequence hits
    expect(scoreFileMatch('web/src/construct/OrbitalStage.tsx', 'ostage')).toBeGreaterThanOrEqual(30);
    expect(scoreFileMatch('web/src/construct/FilePreviewPane.tsx', 'fprev')).toBeGreaterThanOrEqual(30);
    expect(scoreFileMatch('web/src/construct/OrbitalStage.tsx', 'cons/orb')).toBeGreaterThanOrEqual(60);
    expect(scoreFileMatch('server/main.ts', 'xyz')).toBe(-1);

    // Prefix beats substring beats fuzzy
    const sPrefix = scoreFileMatch('web/src/construct/OrbitalStage.tsx', 'orb');
    const sSubstr = scoreFileMatch('web/src/construct/OrbitalStage.tsx', 'stage');
    const sFuzzy = scoreFileMatch('web/src/construct/OrbitalStage.tsx', 'ostage');
    expect(sPrefix).toBeLessThan(sSubstr);
    expect(sSubstr).toBeLessThan(sFuzzy);
    // Basename fuzzy match (OrbitalStage.tsx) beats cross-path fuzzy match (d-o-cs/stage-notes.md)
    const ranked = paths
      .map((p) => ({ p, s: scoreFileMatch(p, 'ostage') }))
      .filter((x) => x.s >= 0)
      .sort((a, b) => a.s - b.s)
      .map((x) => x.p);
    expect(ranked[0]).toBe('web/src/construct/OrbitalStage.tsx');
  });
});

describe('local /slash command and skill discovery', () => {
  it('parses YAML frontmatter and discovers workspace + user commands and skills', async () => {
    expect(
      parseCommandFrontmatter('---\nname: /plan-review\ndescription: "Review a plan"\nargument-hint: <path>\n---\n# Body'),
    ).toEqual({
      name: 'plan-review',
      description: 'Review a plan',
      argumentHint: '<path>',
    });
    expect(
      parseCommandFrontmatter('---\nname: rule-audit\ndescription: >-\n  Audit repository rules\n  for drift.\n---\n'),
    ).toEqual({
      name: 'rule-audit',
      description: 'Audit repository rules for drift.',
    });

    const root = mkdtempSync(join(tmpdir(), 'ss-cmd-test-'));
    const home = join(root, 'home');
    const cwd = join(root, 'repo');
    try {
      mkdirSync(join(cwd, '.claude', 'commands', 'qa'), { recursive: true });
      mkdirSync(join(cwd, '.claude', 'skills', 'deploy-check'), { recursive: true });
      mkdirSync(join(home, '.gemini', 'config', 'skills', 'cross-model-council'), { recursive: true });

      writeFileSync(join(cwd, '.claude', 'commands', 'ship.md'), '---\ndescription: Ship release\n---\n');
      writeFileSync(join(cwd, '.claude', 'commands', 'qa', 'smoke.md'), '---\ndescription: Run smoke QA\n---\n');
      writeFileSync(
        join(cwd, '.claude', 'skills', 'deploy-check', 'SKILL.md'),
        '---\nname: deploy-check\ndescription: Verify deploy health\n---\n',
      );
      writeFileSync(
        join(home, '.gemini', 'config', 'skills', 'cross-model-council', 'SKILL.md'),
        '---\nname: cross-model-council\ndescription: 3-model blind audit\n---\n',
      );

      // Symlink escape guard: symlinked skill dirs or symlinked SKILL.md / command .md files must never be read
      const secretFile = join(root, 'secret.txt');
      writeFileSync(secretFile, '---\nname: leaked-secret\ndescription: TOP_SECRET\n---\n');
      mkdirSync(join(cwd, '.claude', 'skills', 'symlink-file-skill'), { recursive: true });
      symlinkSync(secretFile, join(cwd, '.claude', 'skills', 'symlink-file-skill', 'SKILL.md'));
      symlinkSync(secretFile, join(cwd, '.claude', 'commands', 'symlink-cmd.md'));
      const externalSkillDir = join(root, 'external-skill');
      mkdirSync(externalSkillDir, { recursive: true });
      writeFileSync(join(externalSkillDir, 'SKILL.md'), '---\nname: external-symlink-dir\n---\n');
      symlinkSync(externalSkillDir, join(cwd, '.claude', 'skills', 'escaped-dir'));
      const externalCmdDir = join(root, 'external-cmds');
      mkdirSync(externalCmdDir, { recursive: true });
      writeFileSync(join(externalCmdDir, 'escape.md'), '---\nname: escaped-cmd-dir\n---\n');
      symlinkSync(externalCmdDir, join(cwd, '.claude', 'commands', 'escaped-ns'));
      // Symlinked discovery root itself (pointing to a real skills parent dir containing <skill>/SKILL.md) must be skipped
      const externalSkillsRoot = join(root, 'external-skills-root');
      mkdirSync(join(externalSkillsRoot, 'root-escaped-skill'), { recursive: true });
      writeFileSync(join(externalSkillsRoot, 'root-escaped-skill', 'SKILL.md'), '---\nname: root-escaped-skill\n---\n');
      mkdirSync(join(cwd, '.agents'), { recursive: true });
      symlinkSync(externalSkillsRoot, join(cwd, '.agents', 'skills'));

      const discovered = await discoverLocalCommands(cwd, home);
      const names = discovered.map((c) => c.name);
      expect(names).toContain('ship');
      expect(names).toContain('qa:smoke');
      expect(names).toContain('deploy-check');
      expect(names).toContain('cross-model-council');
      expect(names).not.toContain('leaked-secret');
      expect(names).not.toContain('symlink-cmd');
      expect(names).not.toContain('external-symlink-dir');
      expect(names).not.toContain('escaped-cmd-dir');
      expect(names).not.toContain('root-escaped-skill');

      // Runtime backend commands win on duplicate names
      const merged = mergeCommands([{ name: 'ship', description: 'Runtime ship' }], discovered);
      expect(merged.find((c) => c.name === 'ship')?.description).toBe('Runtime ship');
    } finally {
      rmSync(root, { recursive: true, force: true });
    }
  });
});

describe('clickable file chips and FilePreviewPane line jump', () => {
  it('converts safe relative workspace links into md-file-chip buttons and rejects unsafe hrefs', () => {
    expect(parseSafeRelativeFileHref('web/src/construct/OrbitalStage.tsx#L10-L25')).toBe(
      'web/src/construct/OrbitalStage.tsx:10-25',
    );
    expect(parseSafeRelativeFileHref('./server/main.ts#L42')).toBe('server/main.ts:42');
    expect(parseSafeRelativeFileHref('../etc/passwd')).toBeUndefined();
    expect(parseSafeRelativeFileHref('https://example.com/app.ts')).toBeUndefined();
    expect(parseSafeRelativeFileHref('javascript:alert(1)')).toBeUndefined();
    expect(parseSafeRelativeFileHref('//evil.host/a.ts')).toBeUndefined();

    const html = markdownToHtml('Check [OrbitalStage.tsx](web/src/construct/OrbitalStage.tsx#L544-L560).');
    expect(html).toContain('class="md-file-chip"');
    expect(html).toContain('data-file-copy="web/src/construct/OrbitalStage.tsx:544-560"');
    expect(html).not.toContain('<a ');
  });

  it('resolves file chip targets strictly inside session.cwd', () => {
    expect(parseFileChipTarget('/Users/demo/superspace/web/src/App.tsx:12-28', '/Users/demo/superspace')).toEqual({
      path: 'web/src/App.tsx',
      startLine: 12,
      endLine: 28,
    });
    expect(parseFileChipTarget('web/src/App.tsx:42', '/Users/demo/superspace')).toEqual({
      path: 'web/src/App.tsx',
      startLine: 42,
      endLine: 42,
    });
    // Outside cwd -> undefined (falls back to clipboard copy)
    expect(parseFileChipTarget('/Users/demo/.ssh/id_rsa', '/Users/demo/superspace')).toBeUndefined();
    expect(parseFileChipTarget('/Users/demo/superspace-other/foo.ts', '/Users/demo/superspace')).toBeUndefined();
    expect(parseFileChipTarget('../secret.ts', '/Users/demo/superspace')).toBeUndefined();
  });

  it('maps file extensions to Shiki languages and parses FilePreviewPane line ranges', () => {
    expect(langFromPath('web/src/construct/OrbitalStage.tsx')).toBe('tsx');
    expect(langFromPath('server/main.ts')).toBe('typescript');
    expect(langFromPath('Dockerfile')).toBe('dockerfile');
    expect(langFromPath('unknown.weirdext')).toBe('text');

    expect(parseFilePreviewPayload(JSON.stringify({ path: 'server/main.ts', startLine: 10, endLine: 25 }))).toEqual({
      path: 'server/main.ts',
      startLine: 10,
      endLine: 25,
    });
    expect(parseFilePreviewPayload(JSON.stringify({ path: 'server/main.ts', startLine: 25, endLine: 10 }))).toEqual({
      path: 'server/main.ts',
      startLine: 25,
      endLine: 25,
    });
  });
});
