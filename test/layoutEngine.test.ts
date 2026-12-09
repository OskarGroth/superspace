// Unit tests for Milestone 13A deterministic Master-Stack layout engine & pin-safe slot reducers.

import { describe, expect, it } from 'vitest';
import type { WorkspaceSlot } from '../shared/types.ts';
import {
  clampMasterRatio,
  computeStageCapacity,
  DEFAULT_MASTER_RATIO,
  dismissStageSlot,
  focusPrimarySlot,
  MAX_MASTER_RATIO,
  MAX_STAGE_SLOTS,
  MIN_MASTER_RATIO,
  MIN_STAGE_COL_WIDTH,
  MIN_STAGE_ROW_HEIGHT,
  pinSlotToStack,
  promoteSlotToPrimary,
  resolveModeForSlotCount,
  restoreParkedSlot,
  sameSlotTarget,
  solveStageSlots,
  toggleSlotPin,
  toggleStackSlot,
} from '../web/src/construct/layoutEngine.ts';

const chatA: WorkspaceSlot = { id: 'chat-a', kind: 'thread', sessionId: 'sess-a', title: 'Chat A' };
const chatB: WorkspaceSlot = { id: 'chat-b', kind: 'thread', sessionId: 'sess-b', title: 'Chat B' };
const missionSlot: WorkspaceSlot = { id: 'mission', kind: 'mission', title: 'Mission Board' };
const changesSlot: WorkspaceSlot = { id: 'changes', kind: 'changes', sessionId: 'sess-a', title: 'Changes' };
const terminalSlot: WorkspaceSlot = { id: 'terminal', kind: 'terminal', sessionId: 'sess-a', title: 'Terminal' };
const previewSlot: WorkspaceSlot = { id: 'preview', kind: 'preview', artifactId: 'prev-1', title: 'Preview' };
const widgetSlot: WorkspaceSlot = { id: 'widget', kind: 'widget', widgetId: 'w-1', title: 'Widget' };
const docSlot: WorkspaceSlot = { id: 'doc', kind: 'artifact', artifactId: 'doc-1', title: 'Spec Doc' };

describe('layoutEngine constants & clampMasterRatio', () => {
  it('exports exact layout constants', () => {
    expect(MIN_STAGE_COL_WIDTH).toBe(380);
    expect(MIN_STAGE_ROW_HEIGHT).toBe(250);
    expect(MAX_STAGE_SLOTS).toBe(4);
    expect(DEFAULT_MASTER_RATIO).toBe(0.56);
    expect(MIN_MASTER_RATIO).toBe(0.34);
    expect(MAX_MASTER_RATIO).toBe(0.72);
  });

  it('clamps master split ratio strictly into [0.34, 0.72] and falls back on non-finite values', () => {
    expect(clampMasterRatio(0.1)).toBe(0.34);
    expect(clampMasterRatio(0.34)).toBe(0.34);
    expect(clampMasterRatio(0.56)).toBe(0.56);
    expect(clampMasterRatio(0.65)).toBe(0.65);
    expect(clampMasterRatio(0.72)).toBe(0.72);
    expect(clampMasterRatio(0.95)).toBe(0.72);
    expect(clampMasterRatio(-5)).toBe(0.34);
    expect(clampMasterRatio(Number.NaN)).toBe(DEFAULT_MASTER_RATIO);
    expect(clampMasterRatio(Number.POSITIVE_INFINITY)).toBe(DEFAULT_MASTER_RATIO);
    expect(clampMasterRatio(Number.NEGATIVE_INFINITY)).toBe(DEFAULT_MASTER_RATIO);
  });
});

describe('computeStageCapacity', () => {
  it('enforces readable viewport capacity breakpoints', () => {
    expect(computeStageCapacity(640, 800)).toBe(1);
    expect(computeStageCapacity(819, 900)).toBe(1);
    expect(computeStageCapacity(820, 760)).toBe(2);
    expect(computeStageCapacity(980, 760)).toBe(2);
    expect(computeStageCapacity(1159, 900)).toBe(2);
    expect(computeStageCapacity(1440, 539)).toBe(2);
    expect(computeStageCapacity(1160, 540)).toBe(4);
    expect(computeStageCapacity(1440, 900)).toBe(4);
  });

  it('falls back safely to 1 on zero, negative, or non-finite dimensions', () => {
    expect(computeStageCapacity(0, 0)).toBe(1);
    expect(computeStageCapacity(-200, 900)).toBe(1);
    expect(computeStageCapacity(Number.NaN, 900)).toBe(1);
    expect(computeStageCapacity(1440, Number.POSITIVE_INFINITY)).toBe(1);
  });
});

describe('sameSlotTarget', () => {
  it('treats mission as a singleton regardless of id or artifactId', () => {
    expect(sameSlotTarget({ id: 'm1', kind: 'mission' }, { id: 'm2', kind: 'mission', artifactId: 'mission:default' })).toBe(
      true,
    );
  });

  it('matches threads by sessionId (including thread:<id> artifact shorthand) and distinguishes different threads', () => {
    expect(sameSlotTarget(chatA, { id: 'main', kind: 'thread', sessionId: 'sess-a' })).toBe(true);
    expect(sameSlotTarget(chatA, { id: 'main', kind: 'thread', artifactId: 'thread:sess-a' })).toBe(true);
    expect(sameSlotTarget(chatA, chatB)).toBe(false);
  });

  it('matches changes, terminal, artifact, preview, and widget by kind + target ref', () => {
    expect(sameSlotTarget(changesSlot, { id: 'diff-2', kind: 'changes', sessionId: 'sess-a' })).toBe(true);
    expect(sameSlotTarget(changesSlot, { id: 'diff-b', kind: 'changes', sessionId: 'sess-b' })).toBe(false);
    expect(sameSlotTarget(changesSlot, terminalSlot)).toBe(false);
    expect(sameSlotTarget(terminalSlot, { id: 'term-2', kind: 'terminal', sessionId: 'sess-a' })).toBe(true);
    expect(sameSlotTarget(docSlot, { id: 'doc-copy', kind: 'artifact', artifactId: 'doc-1' })).toBe(true);
    expect(sameSlotTarget(docSlot, { id: 'doc-2', kind: 'artifact', artifactId: 'doc-2' })).toBe(false);
    expect(sameSlotTarget(previewSlot, { id: 'p2', kind: 'preview', artifactId: 'prev-1' })).toBe(true);
    expect(sameSlotTarget(previewSlot, { id: 'p2', kind: 'preview', artifactId: 'prev-2' })).toBe(false);
    expect(sameSlotTarget(widgetSlot, { id: 'w2', kind: 'widget', widgetId: 'w-1' })).toBe(true);
    expect(sameSlotTarget(widgetSlot, { id: 'w2', kind: 'widget', widgetId: 'w-2' })).toBe(false);
  });
});

describe('resolveModeForSlotCount', () => {
  it('resolves clean WorkspaceMode for slot counts while preserving takeover for 1 slot', () => {
    expect(resolveModeForSlotCount(0)).toBe('focus');
    expect(resolveModeForSlotCount(0, 'takeover')).toBe('focus');
    expect(resolveModeForSlotCount(1)).toBe('focus');
    expect(resolveModeForSlotCount(1, 'split')).toBe('focus');
    expect(resolveModeForSlotCount(1, 'takeover')).toBe('takeover');
    expect(resolveModeForSlotCount(2, 'focus')).toBe('split');
    expect(resolveModeForSlotCount(2, 'grid')).toBe('split');
    expect(resolveModeForSlotCount(2, 'takeover')).toBe('split');
    expect(resolveModeForSlotCount(3, 'split')).toBe('grid');
    expect(resolveModeForSlotCount(4, 'grid')).toBe('grid');
  });
});

describe('Oskar reported Master-Stack scenario', () => {
  it('preserves pinned Mission Board when toggling Changes on and off', () => {
    // 1. Start with [Chat A]
    let slots: WorkspaceSlot[] = [chatA];
    let mode = resolveModeForSlotCount(slots.length, 'focus');
    expect(mode).toBe('focus');

    // 2. pinSlotToStack(Mission Board) -> [Chat A | Mission Board (pinned)]
    const pinnedMission = pinSlotToStack(slots, missionSlot, chatA, mode);
    slots = pinnedMission.slots;
    mode = pinnedMission.mode;
    expect(mode).toBe('split');
    expect(slots).toHaveLength(2);
    expect(slots[0].id).toBe('chat-a');
    expect(slots[1].kind).toBe('mission');
    expect(slots[1].pinned).toBe(true);

    const solvedSplit = solveStageSlots(slots, 1440, 900, mode);
    expect(solvedSplit.layout).toBe('split');
    expect(solvedSplit.visible.map((s) => s.id)).toEqual(['chat-a', 'mission']);
    expect(solvedSplit.parked).toEqual([]);

    // 3. toggleStackSlot(Changes) -> [Chat A | Mission Board (pinned) | Changes] (grid-3 at 1440x900)
    const withChanges = toggleStackSlot(slots, changesSlot, chatA, mode);
    slots = withChanges.slots;
    mode = withChanges.mode;
    expect(withChanges.added).toBe(true);
    expect(mode).toBe('grid');
    expect(slots.map((s) => s.id)).toEqual(['chat-a', 'mission', 'changes']);
    expect(slots[1].pinned).toBe(true);

    const solvedGrid3 = solveStageSlots(slots, 1440, 900, mode);
    expect(solvedGrid3.layout).toBe('grid-3');
    expect(solvedGrid3.visible.map((s) => s.id)).toEqual(['chat-a', 'mission', 'changes']);
    expect(solvedGrid3.parked).toEqual([]);

    // Re-pinning Mission Board leaves both Mission Board and Changes intact.
    const repin = pinSlotToStack(slots, missionSlot, chatA, mode);
    expect(repin.slots.map((s) => s.id)).toEqual(['chat-a', 'mission', 'changes']);
    expect(repin.slots[1].pinned).toBe(true);

    // 4. toggleStackSlot(Changes) again -> [Chat A | Mission Board (pinned)] (split)
    const withoutChanges = toggleStackSlot(slots, changesSlot, chatA, mode);
    slots = withoutChanges.slots;
    mode = withoutChanges.mode;
    expect(withoutChanges.added).toBe(false);
    expect(mode).toBe('split');
    expect(slots.map((s) => s.id)).toEqual(['chat-a', 'mission']);
    expect(slots[1].pinned).toBe(true);

    const solvedBackToSplit = solveStageSlots(slots, 1440, 900, mode);
    expect(solvedBackToSplit.layout).toBe('split');
    expect(solvedBackToSplit.visible.map((s) => s.id)).toEqual(['chat-a', 'mission']);
    expect(solvedBackToSplit.parked).toEqual([]);
  });
});

describe('focusPrimarySlot', () => {
  it('initializes [primarySlot] in focus mode when slots are empty', () => {
    const res = focusPrimarySlot([], chatA, 'grid');
    expect(res.mode).toBe('focus');
    expect(res.slots).toEqual([chatA]);
  });

  it('replaces ONLY slot 0 while keeping pinned Mission Board & Changes untouched', () => {
    const initial: WorkspaceSlot[] = [
      chatA,
      { ...missionSlot, pinned: true },
      changesSlot,
    ];
    const res = focusPrimarySlot(initial, chatB, 'grid');
    expect(res.mode).toBe('grid');
    expect(res.slots.map((s) => s.id)).toEqual(['chat-b', 'mission', 'changes']);
    expect(res.slots[1].pinned).toBe(true);
    // Input array was not mutated.
    expect(initial[0].id).toBe('chat-a');
  });

  it('cleanly swaps an already-open stack item into slot 0 without duplicating it and preserves pins', () => {
    const initial: WorkspaceSlot[] = [
      chatA,
      { ...missionSlot, pinned: true },
      { ...chatB, pinned: true },
    ];
    // Caller clicks Chat B in rail (even with a generic id='main')
    const res = focusPrimarySlot(
      initial,
      { id: 'main', kind: 'thread', sessionId: 'sess-b', title: 'Chat B' },
      'grid',
    );
    expect(res.mode).toBe('grid');
    expect(res.slots).toHaveLength(3);
    expect(res.slots[0].sessionId).toBe('sess-b');
    expect(res.slots[0].pinned).toBe(true);
    expect(res.slots[1].id).toBe('mission');
    expect(res.slots[1].pinned).toBe(true);
    expect(res.slots[2].sessionId).toBe('sess-a');
    // All slot ids remain unique.
    expect(new Set(res.slots.map((s) => s.id)).size).toBe(3);
  });

  it('preserves takeover mode when only 1 slot is present', () => {
    const res = focusPrimarySlot([chatA], chatB, 'takeover');
    expect(res.mode).toBe('takeover');
    expect(res.slots).toEqual([chatB]);
  });
});

describe('solveStageSlots viewport budgeting & priority', () => {
  const threeSlots: WorkspaceSlot[] = [
    chatA,
    { ...missionSlot, pinned: true },
    changesSlot,
  ];

  const fourSlots: WorkspaceSlot[] = [
    chatA,
    { ...missionSlot, pinned: true },
    changesSlot,
    terminalSlot,
  ];

  it('shows all 3-4 slots at 1440x900 with zero parked slots', () => {
    const s3 = solveStageSlots(threeSlots, 1440, 900, 'grid');
    expect(s3.capacity).toBe(4);
    expect(s3.layout).toBe('grid-3');
    expect(s3.visible.map((s) => s.id)).toEqual(['chat-a', 'mission', 'changes']);
    expect(s3.parked).toEqual([]);

    const s4 = solveStageSlots(fourSlots, 1440, 900, 'grid');
    expect(s4.capacity).toBe(4);
    expect(s4.layout).toBe('grid-4');
    expect(s4.visible.map((s) => s.id)).toEqual(['chat-a', 'mission', 'changes', 'terminal']);
    expect(s4.parked).toEqual([]);
  });

  it('at 980x760 keeps Master + pinned Mission Board visible and parks unpinned Changes', () => {
    const solved = solveStageSlots(threeSlots, 980, 760, 'split');
    expect(solved.capacity).toBe(2);
    expect(solved.layout).toBe('split');
    expect(solved.visible.map((s) => s.id)).toEqual(['chat-a', 'mission']);
    expect(solved.parked.map((s) => s.id)).toEqual(['changes']);

    // Maps 2 visible slots to grid-2 when mode === 'grid'.
    const solvedGrid = solveStageSlots(threeSlots, 980, 760, 'grid');
    expect(solvedGrid.layout).toBe('grid-2');
    expect(solvedGrid.visible.map((s) => s.id)).toEqual(['chat-a', 'mission']);
    expect(solvedGrid.parked.map((s) => s.id)).toEqual(['changes']);
  });

  it('at 640x800 shows only Master and parks the rest in original order', () => {
    const solved = solveStageSlots(threeSlots, 640, 800, 'grid');
    expect(solved.capacity).toBe(1);
    expect(solved.layout).toBe('focus');
    expect(solved.visible.map((s) => s.id)).toEqual(['chat-a']);
    expect(solved.parked.map((s) => s.id)).toEqual(['mission', 'changes']);
  });

  it('prefers tail unpinned slots when no pinned stack slots fill capacity, while preserving visual order', () => {
    const unpinnedStack: WorkspaceSlot[] = [chatA, missionSlot, changesSlot, terminalSlot];
    const solved = solveStageSlots(unpinnedStack, 980, 760, 'split');
    expect(solved.capacity).toBe(2);
    expect(solved.layout).toBe('split');
    expect(solved.visible.map((s) => s.id)).toEqual(['chat-a', 'terminal']);
    expect(solved.parked.map((s) => s.id)).toEqual(['mission', 'changes']);
  });

  it('handles takeover mode and empty slot arrays cleanly', () => {
    const takeover = solveStageSlots(threeSlots, 1440, 900, 'takeover');
    expect(takeover.layout).toBe('takeover');
    expect(takeover.capacity).toBe(1);
    expect(takeover.visible.map((s) => s.id)).toEqual(['chat-a']);
    expect(takeover.parked.map((s) => s.id)).toEqual(['mission', 'changes']);

    const empty = solveStageSlots([], 1440, 900, 'takeover');
    expect(empty.layout).toBe('focus');
    expect(empty.visible).toEqual([]);
    expect(empty.parked).toEqual([]);
    expect(empty.capacity).toBe(4);
  });
});

describe('restoreParkedSlot', () => {
  it('moves a parked slot to the tail so solveStageSlots makes it immediately visible', () => {
    const initial: WorkspaceSlot[] = [chatA, missionSlot, changesSlot, terminalSlot];
    // At 980x760 (cap 2), Terminal is visible and Mission/Changes are parked.
    const before = solveStageSlots(initial, 980, 760, 'split');
    expect(before.visible.map((s) => s.id)).toEqual(['chat-a', 'terminal']);
    expect(before.parked.map((s) => s.id)).toEqual(['mission', 'changes']);

    const restored = restoreParkedSlot(initial, 'changes');
    expect(restored.map((s) => s.id)).toEqual(['chat-a', 'mission', 'terminal', 'changes']);

    const after = solveStageSlots(restored, 980, 760, 'split');
    expect(after.visible.map((s) => s.id)).toEqual(['chat-a', 'changes']);
    expect(after.parked.map((s) => s.id)).toEqual(['mission', 'terminal']);
  });

  it('keeps slot 0 and pinned slots intact and ignores slot 0 or unknown ids', () => {
    const initial: WorkspaceSlot[] = [chatA, { ...missionSlot, pinned: true }, changesSlot, terminalSlot];
    expect(restoreParkedSlot(initial, 'chat-a').map((s) => s.id)).toEqual([
      'chat-a',
      'mission',
      'changes',
      'terminal',
    ]);
    expect(restoreParkedSlot(initial, 'missing').map((s) => s.id)).toEqual([
      'chat-a',
      'mission',
      'changes',
      'terminal',
    ]);

    const moved = restoreParkedSlot(initial, 'changes');
    expect(moved[0].id).toBe('chat-a');
    expect(moved[1].id).toBe('mission');
    expect(moved[1].pinned).toBe(true);
    expect(moved[moved.length - 1].id).toBe('changes');
  });
});

describe('MAX_STAGE_SLOTS eviction & pin protection', () => {
  it('evicts the oldest unpinned stack slot first and NEVER evicts slot 0 or pinned slots', () => {
    const full: WorkspaceSlot[] = [
      chatA,
      { ...missionSlot, pinned: true },
      changesSlot, // oldest unpinned stack slot (index 2)
      terminalSlot,
    ];
    const res = toggleStackSlot(full, previewSlot, chatA, 'grid');
    expect(res.added).toBe(true);
    expect(res.capped).toBeUndefined();
    expect(res.mode).toBe('grid');
    expect(res.slots).toHaveLength(MAX_STAGE_SLOTS);
    expect(res.slots.map((s) => s.id)).toEqual(['chat-a', 'mission', 'terminal', 'preview']);
    expect(res.slots[1].pinned).toBe(true);
  });

  it('returns capped: true and protects all pinned slots when all 3 stack slots are pinned', () => {
    const allPinned: WorkspaceSlot[] = [
      chatA,
      { ...missionSlot, pinned: true },
      { ...changesSlot, pinned: true },
      { ...terminalSlot, pinned: true },
    ];
    const toggled = toggleStackSlot(allPinned, previewSlot, chatA, 'grid');
    expect(toggled.added).toBe(false);
    expect(toggled.capped).toBe(true);
    expect(toggled.mode).toBe('grid');
    expect(toggled.slots.map((s) => s.id)).toEqual(['chat-a', 'mission', 'changes', 'terminal']);

    const pinned = pinSlotToStack(allPinned, widgetSlot, chatA, 'grid');
    expect(pinned.capped).toBe(true);
    expect(pinned.slots.map((s) => s.id)).toEqual(['chat-a', 'mission', 'changes', 'terminal']);
  });

  it('pinSlotToStack evicts oldest unpinned stack slot when at MAX_STAGE_SLOTS', () => {
    const full: WorkspaceSlot[] = [chatA, changesSlot, { ...missionSlot, pinned: true }, terminalSlot];
    const res = pinSlotToStack(full, previewSlot, chatA, 'grid');
    expect(res.capped).toBeUndefined();
    expect(res.slots.map((s) => s.id)).toEqual(['chat-a', 'mission', 'terminal', 'preview']);
    expect(res.slots[3].pinned).toBe(true);
  });

  it('toggleStackSlot initializes [primarySlot, targetSlot] when empty and is a no-op for slot 0', () => {
    const init = toggleStackSlot([], changesSlot, chatA, 'focus');
    expect(init.added).toBe(true);
    expect(init.mode).toBe('split');
    expect(init.slots.map((s) => s.id)).toEqual(['chat-a', 'changes']);

    const noop = toggleStackSlot(init.slots, chatA, chatA, init.mode);
    expect(noop.added).toBe(false);
    expect(noop.slots.map((s) => s.id)).toEqual(['chat-a', 'changes']);
  });
});

describe('promoteSlotToPrimary, toggleSlotPin, and dismissStageSlot', () => {
  it('promotes a stack slot to slot 0 and moves previous slot 0 into its stack spot', () => {
    const initial: WorkspaceSlot[] = [chatA, { ...missionSlot, pinned: true }, changesSlot];
    const promoted = promoteSlotToPrimary(initial, 'changes');
    expect(promoted.map((s) => s.id)).toEqual(['changes', 'mission', 'chat-a']);
    expect(promoted[1].pinned).toBe(true);

    // No-op when targeting slot 0 or an unknown id.
    expect(promoteSlotToPrimary(initial, 'chat-a').map((s) => s.id)).toEqual(['chat-a', 'mission', 'changes']);
    expect(promoteSlotToPrimary(initial, 'unknown').map((s) => s.id)).toEqual(['chat-a', 'mission', 'changes']);
  });

  it('toggles pinned on a specific slot by id without touching other slots', () => {
    const initial: WorkspaceSlot[] = [chatA, missionSlot, changesSlot];
    const pinned = toggleSlotPin(initial, 'mission');
    expect(pinned[1].pinned).toBe(true);
    expect(pinned[0].pinned).toBeUndefined();
    expect(pinned[2].pinned).toBeUndefined();

    const unpinned = toggleSlotPin(pinned, 'mission');
    expect(unpinned[1].pinned).toBe(false);

    // Original input remained untouched.
    expect(initial[1].pinned).toBeUndefined();
  });

  it('dismisses a slot by id and recomputes clean WorkspaceMode', () => {
    const three: WorkspaceSlot[] = [chatA, { ...missionSlot, pinned: true }, changesSlot];

    const downToTwo = dismissStageSlot(three, 'changes', 'grid');
    expect(downToTwo.mode).toBe('split');
    expect(downToTwo.slots.map((s) => s.id)).toEqual(['chat-a', 'mission']);

    const downToOne = dismissStageSlot(downToTwo.slots, 'mission', downToTwo.mode);
    expect(downToOne.mode).toBe('focus');
    expect(downToOne.slots.map((s) => s.id)).toEqual(['chat-a']);

    const downToZero = dismissStageSlot(downToOne.slots, 'chat-a', downToOne.mode);
    expect(downToZero.mode).toBe('focus');
    expect(downToZero.slots).toEqual([]);

    // Dismissing slot 0 cleanly promotes slot 1 to Master.
    const dismissPrimary = dismissStageSlot(three, 'chat-a', 'grid');
    expect(dismissPrimary.mode).toBe('split');
    expect(dismissPrimary.slots.map((s) => s.id)).toEqual(['mission', 'changes']);
  });
});
