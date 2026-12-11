import { describe, expect, it } from 'vitest';
import { sanitizeTextForSpeech } from '../server/tts.ts';

describe('sanitizeTextForSpeech', () => {
  it('strips markdown syntax, fenced code blocks, tables, URLs, and long file paths while keeping calm prose', () => {
    const raw = `
## Done — Fixed the Audio Bridge

I updated [AppWindow.swift](file:///Users/oskar/superspace/apps/macos/Sources/SuperspaceMetal/AppWindow.swift) and verified everything on your MBP.

| Check | Result |
| --- | --- |
| Tests | 36/36 |

\`\`\`swift
func hiddenCode() { print("never read aloud") }
\`\`\`

See https://example.com/docs for more details and inspect \`/Users/oskar/superspace/server/tts.ts\`.
`;
    const spoken = sanitizeTextForSpeech(raw, { summaryMode: true, maxSentences: 3 });
    expect(spoken).not.toContain('```');
    expect(spoken).not.toContain('hiddenCode');
    expect(spoken).not.toContain('https://');
    expect(spoken).not.toContain('/Users/oskar');
    expect(spoken).not.toContain('| Check');
    expect(spoken).not.toContain('##');
    expect(spoken).toContain('AppWindow.swift');
    expect(spoken).toContain('verified everything on your MBP');
  });

  it('returns a calm fallback cue when the reply consists only of code or tables', () => {
    const raw = '```ts\nconst x = 42;\n```';
    expect(sanitizeTextForSpeech(raw)).toBe('Done — the details are on screen.');
  });

  it('caps automatic spoken replies cleanly to maxSentences and preserves decimal numbers', () => {
    const raw =
      'Build passed in 0.8s. Signal is live in your space. All 36 tests are green. Fourth sentence should be trimmed. Fifth sentence also trimmed.';
    const spoken = sanitizeTextForSpeech(raw, { summaryMode: true, maxSentences: 3 });
    expect(spoken).toBe('Build passed in 0.8s. Signal is live in your space. All 36 tests are green.');
  });
});
