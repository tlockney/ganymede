import XCTest

/// The status line under a notebook's title (#812), worded as the browser's
/// (`src/lib/header-status.test.ts`).
final class HeaderStatusTests: XCTestCase {
    private func status(
        savedOn: String = "This Mac", runsOn: String? = "This Mac", dirty: Bool = false,
        locked: Bool = false, readOnly: Bool = false, kernel: String? = "TypeScript",
        language: String? = nil, missing: Bool = false, state: String? = "idle",
        saveAttention: Bool = false, saving: Bool = false, offlineEdits: Bool = false,
        saveUnconfirmed: Bool = false
    ) -> HeaderStatus {
        HeaderStatus(
            savedOn: savedOn, runsOn: runsOn, dirty: dirty, locked: locked,
            readOnly: readOnly, kernel: kernel, language: language, kernelMissing: missing,
            status: state, saveAttention: saveAttention, saving: saving,
            offlineEdits: offlineEdits, saveUnconfirmed: saveUnconfirmed)
    }

    func testNamesWhereItIsSavedAndRuns() {
        XCTAssertEqual(status().full, "Saved on This Mac · Runs on This Mac · TypeScript")
        XCTAssertEqual(
            status(savedOn: "This iPad", runsOn: "Studio Mac").full,
            "Saved on This iPad · Runs on Studio Mac · TypeScript")
        XCTAssertEqual(
            status(savedOn: "Studio Mac", runsOn: "Studio Mac").full,
            "Saved on Studio Mac · Runs on Studio Mac · TypeScript")
    }

    func testSaysEditedInPlaceOfTheSavePart() {
        XCTAssertEqual(
            status(runsOn: "Studio Mac", dirty: true, kernel: "Python 3", state: "busy").full,
            "Edited · Runs on Studio Mac · Python 3 · Running")
    }

    func testSaysLockedAndEditedToo() {
        XCTAssertEqual(
            status(locked: true).full, "Locked: changed on disk · Runs on This Mac · TypeScript")
        XCTAssertEqual(
            status(dirty: true, locked: true).full,
            "Edited · Locked: changed on disk · Runs on This Mac · TypeScript")
    }

    /// The save part beside the Mac toolbar's chip (#867): only what "Saved
    /// on …" doesn't say, and nothing while the file is saved.
    func testTheChipShowsTheSavePartOnlyWhenThereIsSomethingToSay() {
        XCTAssertNil(status().saveNote)
        XCTAssertEqual(status(dirty: true).saveNote, "Edited")
        XCTAssertEqual(status(locked: true).saveNote, "Locked: changed on disk")
        XCTAssertEqual(
            status(dirty: true, locked: true).saveNote, "Edited · Locked: changed on disk")
        // What the popover, subtitle and status bar say still has it all.
        XCTAssertEqual(status().save, "Saved on This Mac")
        XCTAssertEqual(status(savedOn: "m4mini").save, "Saved on m4mini")
        XCTAssertEqual(status(dirty: true).save, "Edited")
        XCTAssertEqual(status(locked: true).save, "Locked: changed on disk")
        XCTAssertEqual(status(dirty: true, locked: true).save, "Edited · Locked: changed on disk")
    }

    func testTheShortFormKeepsTheSaveStateAndWhereItRuns() {
        XCTAssertEqual(status(runsOn: "Studio Mac", state: "busy").short, "Saved · Runs on Studio Mac")
        XCTAssertEqual(status(dirty: true).short, "Edited · Runs on This Mac")
        XCTAssertEqual(status(locked: true).short, "Locked · Runs on This Mac")
        XCTAssertEqual(status(dirty: true, locked: true).short, "Edited · Locked · Runs on This Mac")
        XCTAssertEqual(status(runsOn: nil).short, "Saved")
    }

    func testAMissingKernelAsksToChooseAndLeavesOutWhereItRuns() {
        let missing = status(kernel: "julia", missing: true)
        XCTAssertEqual(missing.full, "Saved on This Mac · julia (not installed) · Choose kernel")
        XCTAssertEqual(missing.short, "Saved")
        XCTAssertTrue(missing.needsAttention)
        XCTAssertEqual(
            status(kernel: nil, missing: true).kernelText, "Kernel (not installed) · Choose kernel")
        XCTAssertEqual(
            status(kernel: "julia", missing: true, state: "dead").full,
            "Saved on This Mac · julia (not installed) · Choose kernel · Stopped")
    }

    func testNoKernelAndUnknownPlace() {
        XCTAssertEqual(status(runsOn: nil, kernel: nil).full, "Saved on This Mac · No kernel")
        XCTAssertFalse(status().needsAttention)
        XCTAssertTrue(status(locked: true).needsAttention)
    }

    func testTheStateShowsOnlyWhileTheKernelIsDoingSomething() {
        XCTAssertNil(status(state: "idle").stateText)
        XCTAssertNil(status(state: "none").stateText)
        XCTAssertNil(status(state: nil).stateText)
        XCTAssertEqual(status(state: "idle").full, "Saved on This Mac · Runs on This Mac · TypeScript")
        let words = [
            "busy": "Running", "starting": "Starting", "restarting": "Restarting",
            "autorestarting": "Restarting", "connecting": "Connecting", "dead": "Stopped",
            "unknown": "Unknown", "terminating": "Stopping", "odd": "odd",
        ]
        for (state, word) in words {
            XCTAssertEqual(status(state: state).stateText, word, state)
            XCTAssertTrue(status(state: state).full.hasSuffix(" · TypeScript · \(word)"), state)
        }
    }

    /// The chip beside the Mac's title (#867): the kernel, where it runs and
    /// what it is doing, in that order.
    func testTheChipsWords() {
        XCTAssertEqual(status().chipText, "TypeScript · This Mac · Idle")
        XCTAssertEqual(
            status(runsOn: "Studio Mac", state: "busy").chipText, "TypeScript · Studio Mac · Running")
        XCTAssertEqual(status(runsOn: nil).chipText, "TypeScript · Idle")
        XCTAssertEqual(status(state: nil).chipText, "TypeScript · This Mac · Idle")
        XCTAssertEqual(status(state: "none").chipText, "TypeScript · This Mac · Idle")
        XCTAssertEqual(status(kernel: nil).chipText, "No kernel · This Mac · Idle")
        // The missing kernel asks for one instead of saying what it does.
        let missing = status(kernel: "julia", missing: true)
        XCTAssertEqual(missing.chipText, "julia not installed · Choose Kernel")
        XCTAssertEqual(missing.chipState, nil)
        XCTAssertEqual(status(kernel: nil, missing: true).chipText, "Kernel not installed · Choose Kernel")
    }

    /// The chip calls the notebook by its language, not the kernel's
    /// display name (#867): "Python" for the "Python 3" kernel, and a
    /// language the app doesn't know with its first letter capitalized.
    func testTheChipNamesTheNotebooksLanguage() {
        XCTAssertEqual(
            status(kernel: "Python 3", language: "python").chipText, "Python · This Mac · Idle")
        XCTAssertEqual(
            status(kernel: "TypeScript (in app)", language: "typescript").chipText,
            "TypeScript · This Mac · Idle")
        XCTAssertEqual(status(kernel: "Python 3", language: "julia").chipText, "Julia · This Mac · Idle")
        XCTAssertEqual(
            status(kernel: "Python 3", language: "wolfram").chipText, "Wolfram · This Mac · Idle")
        XCTAssertEqual(status(kernel: nil, language: "r").chipText, "R · This Mac · Idle")
        // No language: the kernel's display name, as before.
        XCTAssertEqual(status(kernel: "Python 3").chipText, "Python 3 · This Mac · Idle")
        XCTAssertEqual(status(kernel: "Python 3", language: " ").chipText, "Python 3 · This Mac · Idle")
        // The known names, as each language writes itself.
        let known = [
            "typescript": "TypeScript", "javascript": "JavaScript", "python": "Python",
            "sql": "SQL", "r": "R", "julia": "Julia", "rust": "Rust", "go": "Go", "bash": "Bash",
        ]
        for (language, name) in known {
            XCTAssertEqual(HeaderStatus.languageName(language), name, language)
        }
        XCTAssertNil(HeaderStatus.languageName(nil))
        XCTAssertNil(HeaderStatus.languageName(""))
        // A missing kernel asks for one whatever language the file names.
        XCTAssertEqual(
            status(kernel: "julia", language: "julia", missing: true).chipText,
            "julia not installed · Choose Kernel")
    }

    /// The chip's mark: a dot while the kernel waits, a spinner while it
    /// works, a grey dot when it has stopped, a triangle when it is missing.
    func testTheChipsMark() {
        XCTAssertEqual(status().chipKind, .idle)
        XCTAssertEqual(status().dotLabel, "Kernel idle")
        XCTAssertEqual(status(state: nil).chipKind, .idle)
        XCTAssertEqual(status(state: "none").dotLabel, "Kernel idle")
        for state in ["busy", "restarting", "autorestarting", "connecting"] {
            XCTAssertEqual(status(state: state).chipKind, .working, state)
            XCTAssertEqual(status(state: state).dotLabel, "Kernel busy", state)
        }
        XCTAssertEqual(status(state: "terminating").chipKind, .working)
        XCTAssertEqual(status(state: "terminating").dotLabel, "Kernel stopping")
        XCTAssertEqual(status(state: "starting").chipKind, .working)
        XCTAssertEqual(status(state: "starting").dotLabel, "Kernel starting")
        for state in ["dead", "unknown", "odd"] {
            XCTAssertEqual(status(state: state).chipKind, .stopped, state)
            XCTAssertEqual(status(state: state).dotLabel, "Kernel stopped", state)
        }
        XCTAssertEqual(status(kernel: "julia", missing: true).chipKind, .missing)
        XCTAssertEqual(status(kernel: "julia", missing: true).dotLabel, "Kernel not installed")
    }

    func testPlacesForThisDeviceAndAMachine() {
        let device = HeaderStatus.places(
            machineName: nil, isMachine: false, deviceName: "This iPad", kernelLocation: nil)
        XCTAssertEqual(device.savedOn, "This iPad")
        XCTAssertEqual(device.runsOn, "This iPad")
        let remote = HeaderStatus.places(
            machineName: nil, isMachine: false, deviceName: "This Mac", kernelLocation: "Studio Mac")
        XCTAssertEqual(remote.savedOn, "This Mac")
        XCTAssertEqual(remote.runsOn, "Studio Mac")
        // A machine's window ignores this device's kernel location.
        let machine = HeaderStatus.places(
            machineName: "mini", isMachine: true, deviceName: "This Mac", kernelLocation: "Studio Mac")
        XCTAssertEqual(machine.savedOn, "mini")
        XCTAssertEqual(machine.runsOn, "mini")
        let unnamed = HeaderStatus.places(
            machineName: nil, isMachine: true, deviceName: "This Mac", kernelLocation: nil)
        XCTAssertEqual(unnamed.savedOn, "Machine")
        XCTAssertEqual(
            HeaderStatus.places(machineName: "", isMachine: true, deviceName: "x", kernelLocation: nil).runsOn,
            "Machine")
    }

    func testMakeReadsThePageState() {
        var state = PageState()
        XCTAssertNil(HeaderStatus.make(state: state, savedOn: "This Mac", runsOn: "This Mac"))
        state.path = "Io.ipynb"
        state.dirty = true
        state.status = "busy"
        state.kernelDisplayName = "TypeScript"
        state.kernelLanguage = "typescript"
        let header = HeaderStatus.make(state: state, savedOn: "This Mac", runsOn: "Studio Mac")
        XCTAssertEqual(header?.full, "Edited · Runs on Studio Mac · TypeScript · Running")
        XCTAssertEqual(header?.chipLead, "TypeScript · Studio Mac")
        XCTAssertEqual(header?.language, "typescript")
        // A page older than #867 sends no language: the chip says the
        // kernel's display name.
        state.kernelLanguage = nil
        XCTAssertEqual(
            HeaderStatus.make(state: state, savedOn: "This Mac", runsOn: nil)?.chipLead,
            "TypeScript")
        // A page older than #812 sends no `locked`.
        XCTAssertEqual(header?.locked, false)
        state.locked = true
        XCTAssertEqual(
            HeaderStatus.make(state: state, savedOn: "This Mac", runsOn: nil)?.full,
            "Edited · Locked: changed on disk · TypeScript · Running")
        state.locked = false
        state.dirty = false
        state.saveAttention = true
        let attention = HeaderStatus.make(state: state, savedOn: "This Mac", runsOn: "This Mac")
        XCTAssertEqual(attention?.saveNote, "Save needs attention")
        XCTAssertEqual(attention?.save, "Save needs attention")
        XCTAssertEqual(attention?.short, "Needs attention · Runs on This Mac")
        XCTAssertEqual(attention?.needsAttention, true)
        state.dirty = true
        XCTAssertEqual(
            HeaderStatus.make(state: state, savedOn: "This Mac", runsOn: "This Mac")?.saveNote,
            "Edited · Save needs attention")
        XCTAssertEqual(
            HeaderStatus.make(state: state, savedOn: "This Mac", runsOn: "This Mac")?.short,
            "Edited · Attention · Runs on This Mac")
        state.saveAttention = nil
        state.locked = true
        state.kernelMissing = true
        state.kernelDisplayName = "Python 3"
        XCTAssertEqual(
            HeaderStatus.make(state: state, savedOn: "This Mac", runsOn: "This Mac")?.kernelText,
            "Python 3 (not installed) · Choose kernel")
    }

    func testADataFileHasNoStatusLine() {
        var state = PageState()
        for path in ["moons/Io.csv", "a.TSV", "a.json", "dir/a.parquet"] {
            state.path = path
            XCTAssertNil(HeaderStatus.make(state: state, savedOn: "This Mac", runsOn: "This Mac"), path)
        }
    }

    /// The kernel location counts for this device's windows, except for the
    /// in-app kernel, which runs in the app whatever the setting; a
    /// machine's window saves and runs on the machine (#812).
    func testWindowPlacesFollowTheKernelLocation() {
        let studio = Remote(name: "Studio Mac", serverURL: "http://studio:8888")
        let remote = KernelLocations(remotes: [studio], selected: studio.id)
        let here = KernelLocations(remotes: [studio], selected: nil)
        func places(_ place: Place, _ locations: KernelLocations, _ kernel: String?) -> String {
            let names = HeaderStatus.places(
                place: place, machineName: "mini", deviceName: "This iPad",
                locations: locations, kernel: kernel)
            return "\(names.savedOn) / \(names.runsOn)"
        }
        XCTAssertEqual(places(.thisDevice, here, "python3"), "This iPad / This iPad")
        XCTAssertEqual(places(.thisDevice, remote, "python3"), "This iPad / Studio Mac")
        XCTAssertEqual(places(.thisDevice, remote, nil), "This iPad / Studio Mac")
        XCTAssertEqual(places(.thisDevice, remote, AppKernels.inAppKernelName), "This iPad / This iPad")
        XCTAssertEqual(places(.thisDevice, remote, AppKernels.pyodideKernelName), "This iPad / This iPad")
        XCTAssertEqual(places(.machine("m1"), remote, "python3"), "mini / mini")
        XCTAssertEqual(AppKernels.inAppKernelName, "cdp-browser")
        XCTAssertEqual(AppKernels.pyodideKernelName, "python")
    }

    func testSaveAttentionTakesPrecedenceOverReadOnly() {
        var state = PageState()
        state.path = "Io.ipynb"
        state.readOnly = true
        state.saveAttention = true
        let status = HeaderStatus.make(state: state, savedOn: "This Mac", runsOn: "This Mac")
        XCTAssertEqual(status?.saveNote, "Save needs attention")
        XCTAssertEqual(status?.short, "Needs attention · Runs on This Mac")
        XCTAssertEqual(status?.needsAttention, true)
    }

    func testDocumentSaveStatesSavingOfflineEditsAndSaveUnconfirmed() {
        let saving = status(dirty: true, saving: true)
        XCTAssertEqual(saving.saveNote, "Saving")
        XCTAssertEqual(saving.save, "Saving")
        XCTAssertEqual(saving.full, "Saving · Runs on This Mac · TypeScript")
        XCTAssertEqual(saving.short, "Saving · Runs on This Mac")
        XCTAssertFalse(saving.saveNeedsAttention)
        XCTAssertFalse(saving.needsAttention)
        XCTAssertNil(saving.saveDetail)
        XCTAssertNil(saving.saveMenuAction)

        let offline = status(dirty: true, offlineEdits: true)
        XCTAssertEqual(offline.saveNote, "Offline edits")
        XCTAssertEqual(offline.save, "Offline edits")
        XCTAssertEqual(offline.full, "Offline edits · Runs on This Mac · TypeScript")
        XCTAssertEqual(offline.short, "Offline edits · Runs on This Mac")
        XCTAssertTrue(offline.saveNeedsAttention)
        XCTAssertTrue(offline.needsAttention)
        XCTAssertEqual(
            offline.saveDetail,
            "Changes are not yet synced to the server.")
        XCTAssertNil(offline.saveMenuAction)

        let unconfirmed = status(dirty: true, saveUnconfirmed: true)
        XCTAssertEqual(unconfirmed.saveNote, "Save unconfirmed")
        XCTAssertEqual(unconfirmed.save, "Save unconfirmed")
        XCTAssertEqual(unconfirmed.full, "Save unconfirmed · Runs on This Mac · TypeScript")
        XCTAssertEqual(unconfirmed.short, "Save unconfirmed · Runs on This Mac")
        XCTAssertTrue(unconfirmed.saveNeedsAttention)
        XCTAssertTrue(unconfirmed.needsAttention)
        XCTAssertEqual(
            unconfirmed.saveDetail,
            "The server did not confirm the last save.")
        XCTAssertEqual(unconfirmed.saveMenuAction, .retrySave(disabled: false))
        XCTAssertEqual(unconfirmed.saveMenuAction?.title, "Retry Save")
        XCTAssertEqual(unconfirmed.saveMenuAction?.command, "save")
        XCTAssertEqual(unconfirmed.saveMenuAction?.isDisabled, false)

        // Retrying an unconfirmed save shows calm Saving while keeping Retry Save disabled in the menu.
        let retrying = status(dirty: false, saving: true, saveUnconfirmed: true)
        XCTAssertEqual(retrying.saveNote, "Saving")
        XCTAssertEqual(retrying.short, "Saving · Runs on This Mac")
        XCTAssertFalse(retrying.saveNeedsAttention)
        XCTAssertFalse(retrying.needsAttention)
        XCTAssertEqual(
            retrying.saveDetail,
            "The server did not confirm the last save.")
        XCTAssertEqual(retrying.saveMenuAction, .retrySave(disabled: true))
        XCTAssertEqual(retrying.saveMenuAction?.isDisabled, true)

        // Unconfirmed save on a read-only file still disables Retry Save.
        let readOnlyUnconfirmed = status(readOnly: true, saveUnconfirmed: true)
        XCTAssertEqual(readOnlyUnconfirmed.saveMenuAction, .retrySave(disabled: true))
    }

    /// Mirrors `src/lib/header-status.test.ts` exact precedence:
    /// `locked > saveAttention > offlineEdits > saving > saveUnconfirmed > readOnly > dirty > Saved`.
    func testDocumentSaveStatePrecedenceMatchesWebHeaderStatus() {
        // 1. locked beats everything
        let allOn = status(
            dirty: true, locked: true, readOnly: true, saveAttention: true,
            saving: true, offlineEdits: true, saveUnconfirmed: true)
        XCTAssertEqual(allOn.saveNote, "Edited · Locked: changed on disk")
        XCTAssertEqual(allOn.full, "Edited · Locked: changed on disk · Runs on This Mac · TypeScript")
        XCTAssertEqual(allOn.short, "Edited · Locked · Runs on This Mac")
        XCTAssertTrue(allOn.saveNeedsAttention)
        XCTAssertTrue(allOn.needsAttention)
        XCTAssertEqual(
            allOn.saveDetail,
            "The file changed on disk since it was opened or last saved.")
        XCTAssertNil(allOn.saveMenuAction, "locked takes precedence over recovery and retry actions")

        // 2. saveAttention beats offlineEdits, saving, saveUnconfirmed, readOnly, dirty
        let attentionAll = status(
            dirty: true, readOnly: true, saveAttention: true,
            saving: true, offlineEdits: true, saveUnconfirmed: true)
        XCTAssertEqual(attentionAll.saveNote, "Edited · Save needs attention")
        XCTAssertEqual(attentionAll.full, "Edited · Save needs attention · Runs on This Mac · TypeScript")
        XCTAssertEqual(attentionAll.short, "Edited · Attention · Runs on This Mac")
        XCTAssertTrue(attentionAll.saveNeedsAttention)
        XCTAssertTrue(attentionAll.needsAttention)
        XCTAssertEqual(attentionAll.saveDetail, "A room save failed or a recovery copy needs review.")
        XCTAssertEqual(attentionAll.saveMenuAction, .reviewRecovery)
        XCTAssertEqual(attentionAll.saveMenuAction?.title, "Review Recovery Copies…")
        XCTAssertEqual(attentionAll.saveMenuAction?.command, "review-recovery")
        XCTAssertEqual(attentionAll.saveMenuAction?.isDisabled, false)

        let attentionClean = status(
            dirty: false, readOnly: true, saveAttention: true,
            saving: true, offlineEdits: true, saveUnconfirmed: true)
        XCTAssertEqual(attentionClean.short, "Needs attention · Runs on This Mac")

        // 3. offlineEdits beats saving, saveUnconfirmed, readOnly, dirty
        let offlineAll = status(
            dirty: true, readOnly: true, saving: true, offlineEdits: true, saveUnconfirmed: true)
        XCTAssertEqual(offlineAll.saveNote, "Offline edits")
        XCTAssertEqual(offlineAll.full, "Offline edits · Runs on This Mac · TypeScript")
        XCTAssertEqual(offlineAll.short, "Offline edits · Runs on This Mac")
        XCTAssertTrue(offlineAll.saveNeedsAttention, "offlineEdits stays emphasized even if saving is set")
        XCTAssertTrue(offlineAll.needsAttention)
        XCTAssertEqual(
            offlineAll.saveDetail,
            "Changes are not yet synced to the server.")
        XCTAssertNil(offlineAll.saveMenuAction)

        // 4. saving beats saveUnconfirmed, readOnly, dirty
        let savingAll = status(dirty: true, readOnly: true, saving: true, saveUnconfirmed: true)
        XCTAssertEqual(savingAll.saveNote, "Saving")
        XCTAssertEqual(savingAll.full, "Saving · Runs on This Mac · TypeScript")
        XCTAssertEqual(savingAll.short, "Saving · Runs on This Mac")
        XCTAssertFalse(savingAll.saveNeedsAttention, "retrying an unconfirmed save shows calm Saving")
        XCTAssertFalse(savingAll.needsAttention)

        // 5. saveUnconfirmed beats readOnly and dirty
        let unconfirmedAll = status(dirty: true, readOnly: true, saveUnconfirmed: true)
        XCTAssertEqual(unconfirmedAll.saveNote, "Save unconfirmed")
        XCTAssertEqual(unconfirmedAll.full, "Save unconfirmed · Runs on This Mac · TypeScript")
        XCTAssertEqual(unconfirmedAll.short, "Save unconfirmed · Runs on This Mac")
        XCTAssertTrue(unconfirmedAll.saveNeedsAttention)
        XCTAssertTrue(unconfirmedAll.needsAttention)

        // 6. readOnly beats dirty
        let readOnlyDirty = status(dirty: true, readOnly: true)
        XCTAssertEqual(readOnlyDirty.saveNote, "Read-only")
        XCTAssertEqual(readOnlyDirty.full, "Read-only · Runs on This Mac · TypeScript")
        XCTAssertEqual(readOnlyDirty.short, "Read-only · Runs on This Mac")
        XCTAssertFalse(readOnlyDirty.saveNeedsAttention)
        XCTAssertFalse(readOnlyDirty.needsAttention)

        // 7. dirty beats Saved
        let dirtyOnly = status(dirty: true)
        XCTAssertEqual(dirtyOnly.saveNote, "Edited")
        XCTAssertEqual(dirtyOnly.full, "Edited · Runs on This Mac · TypeScript")
        XCTAssertEqual(dirtyOnly.short, "Edited · Runs on This Mac")
        XCTAssertFalse(dirtyOnly.saveNeedsAttention)
        XCTAssertFalse(dirtyOnly.needsAttention)

        // 8. Saved
        let clean = status()
        XCTAssertNil(clean.saveNote)
        XCTAssertEqual(clean.save, "Saved on This Mac")
        XCTAssertEqual(clean.full, "Saved on This Mac · Runs on This Mac · TypeScript")
        XCTAssertEqual(clean.short, "Saved · Runs on This Mac")
        XCTAssertFalse(clean.saveNeedsAttention)
        XCTAssertFalse(clean.needsAttention)
    }

    func testSaveNeedsAttentionIsSeparateFromMissingKernel() {
        let missingEdited = status(dirty: true, kernel: "julia", missing: true)
        XCTAssertTrue(missingEdited.needsAttention)
        XCTAssertFalse(missingEdited.saveNeedsAttention)
        XCTAssertEqual(missingEdited.saveNote, "Edited")

        let missingRetrying = status(kernel: "julia", missing: true, saving: true, saveUnconfirmed: true)
        XCTAssertTrue(missingRetrying.needsAttention)
        XCTAssertFalse(missingRetrying.saveNeedsAttention)
        XCTAssertEqual(missingRetrying.saveNote, "Saving")

        let missingOffline = status(kernel: "julia", missing: true, offlineEdits: true)
        XCTAssertTrue(missingOffline.needsAttention)
        XCTAssertTrue(missingOffline.saveNeedsAttention)
    }

    func testMakeDefaultsOmittedDocumentSaveStatesAndMirrorsDecodedValues() throws {
        var body: [String: Any] = [
            "path": "Io.ipynb", "dirty": false, "status": "idle", "kernel": "cdp",
            "kernelDisplayName": "TypeScript", "kernelMissing": false, "trusted": true,
            "cellType": "code", "kernels": [Any](), "backend": NSNull(),
        ]
        let omittedState = try XCTUnwrap(PageState(body: body))
        let omittedHeader = try XCTUnwrap(
            HeaderStatus.make(state: omittedState, savedOn: "This Mac", runsOn: "This Mac"))
        XCTAssertFalse(omittedHeader.saving)
        XCTAssertFalse(omittedHeader.offlineEdits)
        XCTAssertFalse(omittedHeader.saveUnconfirmed)
        XCTAssertNil(omittedHeader.saveNote)
        XCTAssertEqual(omittedHeader.save, "Saved on This Mac")

        body["saving"] = true
        let savingHeader = try XCTUnwrap(
            HeaderStatus.make(
                state: try XCTUnwrap(PageState(body: body)),
                savedOn: "This Mac", runsOn: "This Mac"))
        XCTAssertTrue(savingHeader.saving)
        XCTAssertEqual(savingHeader.saveNote, "Saving")
        XCTAssertEqual(savingHeader.short, "Saving · Runs on This Mac")
        XCTAssertFalse(savingHeader.needsAttention)

        body["saving"] = false
        body["saveUnconfirmed"] = true
        let unconfirmedHeader = try XCTUnwrap(
            HeaderStatus.make(
                state: try XCTUnwrap(PageState(body: body)),
                savedOn: "This Mac", runsOn: "This Mac"))
        XCTAssertTrue(unconfirmedHeader.saveUnconfirmed)
        XCTAssertEqual(unconfirmedHeader.saveNote, "Save unconfirmed")
        XCTAssertEqual(unconfirmedHeader.short, "Save unconfirmed · Runs on This Mac")
        XCTAssertTrue(unconfirmedHeader.needsAttention)

        body["offlineEdits"] = true
        let offlineHeader = try XCTUnwrap(
            HeaderStatus.make(
                state: try XCTUnwrap(PageState(body: body)),
                savedOn: "This Mac", runsOn: "This Mac"))
        XCTAssertTrue(offlineHeader.offlineEdits)
        XCTAssertEqual(offlineHeader.saveNote, "Offline edits")
        XCTAssertEqual(offlineHeader.short, "Offline edits · Runs on This Mac")
        XCTAssertTrue(offlineHeader.needsAttention)
    }
}
