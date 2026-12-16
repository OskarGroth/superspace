import Foundation
import CoreGraphics

// MARK: - Guided Diff & Tactile Helpers

extension WorkspaceController {
    /// Returns `true` when `unwindWorkOrProofNavigation()` has an active Work detail,
    /// Land confirmation, or Flow-owned peeked proof to smoothly unwind.
    public var canUnwindWorkOrProofNavigation: Bool {
        guard state.companionSlots.contains(.flow) else { return false }
        if let peeked = state.flowPeekedSlotKind,
           peeked != .flow,
           state.companionSlots.contains(peeked) {
            return true
        }
        if state.workDetailFinishConfirmOpen {
            return true
        }
        if state.activeWorkDetailId != nil {
            return true
        }
        return false
    }

    /// Triggers instant 120Hz `Space` Proof Peek for `workId` (used by Stage 2 Force Touch
    /// on Work rows and keyboard parity). Returns `true` if a live proof was opened.
    @discardableResult
    public func peekProofForWorkItem(workId: String) -> Bool {
        let trimmed = workId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              let snap = state.effectiveFlowSnapshot,
              let item = state.findWorkItem(id: trimmed, in: snap) else {
            return false
        }
        state.selectedWorkId = item.id
        state.selectedFlowItemId = item.id
        guard let proof = Self.primaryProofRef(for: item) else {
            state.composerStatusNote = "No proof attached yet"
            state.composerStatusExpiry = state.elapsedTime + 2.2
            state.markDirty()
            return false
        }
        handle(action: .workSurfaceAction(.peekWorkProof(workId: item.id, proof: proof)))
        return true
    }

    /// Inserts `@<relativePath> ` into the active session composer WITHOUT wiping existing
    /// draft text, records undo, and focuses `.composer` so the user can steer the agent in 1 second.
    /// Strictly draft-only — NEVER auto-sends.
    @discardableResult
    public func mentionDiffFileInChat(path rawPath: String) -> Bool {
        var cleanPath = rawPath.trimmingCharacters(in: .whitespacesAndNewlines)
        while cleanPath.hasPrefix("./") {
            cleanPath.removeFirst(2)
        }
        guard !cleanPath.isEmpty else { return false }

        let mention = "@\(cleanPath) "
        let existing = state.composerEditor.text
        let nextText: String
        if existing.isEmpty {
            nextText = mention
        } else if existing.hasSuffix(" ") || existing.hasSuffix("\n") || existing.hasSuffix("\t") {
            nextText = existing + mention
        } else {
            nextText = existing + " " + mention
        }

        state.composerEditor.setText(nextText, selectEnd: true, recordUndo: true)
        setFocus(.composer)
        state.markDirty()
        return true
    }

    /// Collapses or expands a risk chapter in `DiffsView` (e.g. `highRisk`, `coreLogic`, `testsAndDocs`).
    public func toggleDiffChapter(_ chapterId: String) {
        guard !chapterId.isEmpty else { return }
        if state.collapsedDiffChapters.contains(chapterId) {
            state.collapsedDiffChapters.remove(chapterId)
        } else {
            state.collapsedDiffChapters.insert(chapterId)
        }
        if state.companionSlots.contains(.diffs) {
            setFocus(.diffs)
        }
        state.markDirty()
    }

    /// Toggles collapsing unchanged (` `) context lines inside diff hunks, clearing any active diff
    /// text selection spanning collapsed context and re-anchoring scroll cleanly to the active hunk.
    public func toggleDiffCollapseUnchanged() {
        state.diffCollapseUnchanged.toggle()
        if selection.activeSurface == "diff" {
            selection.clearSelection()
        }
        if let changes = state.resolvedSessionChanges() {
            let ordered = state.cachedDiffGuidance(for: changes).orderedFiles
            let selectedPath = state.selectedDiffFilePath ?? ordered.first?.path
            if let file = selectedPath.flatMap({ sel in ordered.first(where: { $0.path == sel }) }) ?? ordered.first {
                let targetY: Double
                if !file.hunks.isEmpty && state.activeDiffHunkIndex > 0 {
                    let clampedHunk = max(0, min(state.activeDiffHunkIndex, file.hunks.count - 1))
                    targetY = Double(DiffsView.hunkContentOffsetY(
                        in: file,
                        hunkIndex: clampedHunk,
                        collapseUnchanged: state.diffCollapseUnchanged
                    ))
                } else {
                    targetY = 0
                }
                state.diffScrollSpring.snap(to: targetY)
                state.diffScrollY = targetY
            } else {
                state.diffScrollSpring.snap(to: 0)
                state.diffScrollY = 0
            }
        }
        if state.companionSlots.contains(.diffs) {
            setFocus(.diffs)
        }
        state.markDirty()
    }
}
