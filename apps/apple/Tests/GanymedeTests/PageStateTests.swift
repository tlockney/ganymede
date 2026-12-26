import XCTest

/// What the page tells the app's toolbar and menus (#205).
final class PageStateTests: XCTestCase {
    func testReadsTheState() {
        let body: [String: Any] = [
            "path": "moons/Io.ipynb",
            "dirty": NSNumber(value: true),
            "status": "busy",
            "kernel": "cdp",
            "kernelDisplayName": "TypeScript",
            "kernelVersionLine": "cdp-kernel 0.14.0 · node 24.11.0",
            "kernelMissing": false,
            "locked": true,
            "trusted": true,
            "hostGrants": true,
            "publish": true,
            "runParams": true,
            "accessWanted": ["notebooks.run"],
            "cellType": "markdown",
            "journal": true,
            "isJournal": true,
            "liveMarkdown": true,
            "kernels": [["name": "cdp", "displayName": "TypeScript", "device": true]],
            "backend": ["label": "Ganymede", "detail": "local server"],
        ]
        let state = PageState(body: body)
        XCTAssertEqual(state?.path, "moons/Io.ipynb")
        XCTAssertEqual(state?.kernelVersionLine, "cdp-kernel 0.14.0 · node 24.11.0")
        XCTAssertEqual(state?.locked, true)
        XCTAssertEqual(state?.hostGrants, true)
        XCTAssertEqual(state?.publish, true)
        XCTAssertEqual(state?.runParams, true)
        XCTAssertEqual(state?.accessWanted, ["notebooks.run"])
        XCTAssertEqual(state?.dirty, true)
        XCTAssertEqual(state?.isBusy, true)
        XCTAssertEqual(state?.hasKernel, true)
        XCTAssertEqual(state?.cellType, "markdown")
        XCTAssertEqual(state?.journal, true)
        XCTAssertEqual(state?.isJournal, true)
        XCTAssertEqual(state?.showsJournalPicker, true)
        XCTAssertEqual(state?.journalToggleTitle, "Open as Notebook")
        XCTAssertEqual(state?.journalToggleSymbol, "square.grid.2x2")
        XCTAssertEqual(state?.liveMarkdown, true)
        XCTAssertEqual(state?.liveMarkdownToggleTitle, "Hide Live Markdown Preview")
        XCTAssertEqual(state?.hasNotebook, true)
        XCTAssertEqual(state?.editsCells, false, "the journal hides the cells")
        XCTAssertEqual(state?.kernels, [PageState.Kernel(name: "cdp", displayName: "TypeScript", device: true)])
        XCTAssertEqual(state?.backend?.detail, "local server")
        XCTAssertEqual(state?.sessions, [])
    }

    func testJournalToggleAndEditsCellsDefaultsAndStates() {
        var state = PageState()
        XCTAssertNil(state.journal)
        XCTAssertNil(state.isJournal)
        XCTAssertFalse(state.showsJournalPicker, "no notebook open")
        XCTAssertEqual(state.journalToggleTitle, "View as Journal")
        XCTAssertEqual(state.journalToggleSymbol, "text.page")
        XCTAssertFalse(state.editsCells, "no notebook open")

        state.path = "moons/Io.ipynb"
        XCTAssertTrue(state.editsCells, "absent journal means notebook cells show")
        XCTAssertFalse(state.showsJournalPicker, "basic notebook hides the toolbar switch")

        state.isJournal = false
        state.journal = false
        XCTAssertFalse(state.showsJournalPicker, "basic notebook in Notebook view hides the switch")
        XCTAssertEqual(state.journalToggleTitle, "View as Journal")
        XCTAssertEqual(state.journalToggleSymbol, "text.page")
        XCTAssertTrue(state.editsCells)

        state.journal = true
        XCTAssertTrue(state.showsJournalPicker, "basic notebook opened in Journal view shows the switch")
        XCTAssertEqual(state.journalToggleTitle, "Open as Notebook")
        XCTAssertEqual(state.journalToggleSymbol, "square.grid.2x2")
        XCTAssertFalse(state.editsCells)

        state.isJournal = true
        state.journal = false
        XCTAssertTrue(state.showsJournalPicker, "journal notebook keeps the switch in Notebook view")

        state.journal = false
        state.path = "moons/Io.csv"
        XCTAssertFalse(state.editsCells, "a data file has no cells to edit")
        XCTAssertFalse(state.showsJournalPicker, "a data file has no journal switch")
    }

    func testReadsWhetherACellIsEdited() {
        let body: [String: Any] = ["path": "Io.ipynb", "dirty": false, "kernelMissing": false, "trusted": true,
                                   "kernels": [Any](), "editingCell": true]
        XCTAssertEqual(PageState(body: body)?.editingCell, true)
        var older = body
        older["editingCell"] = nil
        XCTAssertEqual(PageState(body: older)?.path, "Io.ipynb", "decoded")
        XCTAssertNil(PageState(body: older)?.editingCell)
    }

    func testReadsTheNotebookTitle() {
        let body: [String: Any] = [
            "path": "moons/Io.ipynb", "title": "Io moons", "dirty": false,
            "kernelMissing": false, "trusted": true, "kernels": [Any](), "backend": NSNull(),
        ]
        XCTAssertEqual(PageState(body: body)?.title, "Io moons")
        // Absent from a page older than #867, and from a notebook without one.
        var older = body
        older["title"] = nil
        XCTAssertEqual(PageState(body: older)?.path, "moons/Io.ipynb", "decoded")
        XCTAssertNil(PageState(body: older)?.title)
        var none = body
        none["title"] = NSNull()
        XCTAssertEqual(PageState(body: none)?.path, "moons/Io.ipynb", "decoded")
        XCTAssertNil(PageState(body: none)?.title)
    }

    func testReadsTheNotebooksLanguage() {
        let body: [String: Any] = [
            "path": "moons/Io.ipynb", "kernelLanguage": "typescript", "dirty": false,
            "kernelMissing": false, "trusted": true, "kernels": [Any](), "backend": NSNull(),
        ]
        XCTAssertEqual(PageState(body: body)?.kernelLanguage, "typescript")
        // Absent from a page older than #867, and from one that names none.
        var older = body
        older["kernelLanguage"] = nil
        XCTAssertEqual(PageState(body: older)?.path, "moons/Io.ipynb", "decoded")
        XCTAssertNil(PageState(body: older)?.kernelLanguage)
        var none = body
        none["kernelLanguage"] = NSNull()
        XCTAssertEqual(PageState(body: none)?.path, "moons/Io.ipynb", "decoded")
        XCTAssertNil(PageState(body: none)?.kernelLanguage)
    }

    func testReadsTheRunningSessions() {
        let body: [String: Any] = [
            "path": "moons/Io.ipynb", "dirty": false, "status": "idle", "kernel": "cdp",
            "kernelDisplayName": "TypeScript", "kernelMissing": false, "trusted": true,
            "cellType": "code", "kernels": [Any](), "backend": NSNull(),
            "running": [
                ["id": "s1", "path": "moons/Io.ipynb", "kernel": "TypeScript", "state": "busy", "kernelId": "k1"],
                ["id": "s2", "path": "Europa.ipynb", "kernel": NSNull(), "state": NSNull()],
            ],
        ]
        let state = PageState(body: body)
        XCTAssertEqual(state?.sessions.map(\.id), ["s1", "s2"])
        XCTAssertEqual(state?.sessions.first?.state, "busy")
        XCTAssertEqual(state?.sessions.last?.title, "Europa")
        XCTAssertNil(state?.sessions.last?.kernel)
        XCTAssertEqual(state?.isRunning("Europa.ipynb"), true)
        XCTAssertEqual(state?.isRunning("Callisto.ipynb"), false)
        XCTAssertEqual(state?.otherSessions.map(\.id), ["s2"])
        XCTAssertEqual(state?.kernelID, "k1", "the open notebook's")
        XCTAssertNil(state?.sessions.last?.kernelID, "absent from an older page")
    }

    func testMarksKernelsThatOfferDevice() {
        let marked = PageState.Kernel(name: "cdp-browser", displayName: "TypeScript (in app)", device: true)
        XCTAssertEqual(marked.pickerName, "TypeScript (in app) ◆")
        XCTAssertEqual(marked.pickerLabel, "TypeScript (in app), offers the device API")
        // A page older than #648 sends no `device`, and false is the same.
        for device in [nil, false] as [Bool?] {
            let plain = PageState.Kernel(name: "python3", displayName: "Python 3", device: device)
            XCTAssertEqual(plain.pickerName, "Python 3")
            XCTAssertEqual(plain.pickerLabel, "Python 3")
            XCTAssertNil(PageState.Kernel.label(forPickerName: plain.pickerName))
        }
        XCTAssertEqual(PageState.Kernel.label(forPickerName: marked.pickerName), marked.pickerLabel)
    }

    func testReadsAKernelWithNoDeviceField() {
        let body: [String: Any] = [
            "path": "Io.ipynb", "dirty": false, "status": "idle", "kernel": "py",
            "kernelDisplayName": "Python", "kernelMissing": false, "trusted": true,
            "cellType": "code", "backend": NSNull(), "running": [Any](),
            "kernels": [["name": "py", "displayName": "Python"]],
        ]
        let state = PageState(body: body)
        XCTAssertEqual(state?.kernels, [PageState.Kernel(name: "py", displayName: "Python")])
        XCTAssertEqual(state?.kernels.first?.device, nil)
    }

    func testNamesWhereAKernelRuns() {
        let body: [String: Any] = [
            "path": "Io.ipynb", "dirty": false, "status": "idle", "kernel": "py",
            "kernelDisplayName": "Python", "kernelMissing": false, "trusted": true,
            "cellType": "code", "backend": NSNull(), "running": [Any](),
            "kernels": [
                ["name": "py", "displayName": "Python", "gateway": "workmbp"],
                ["name": "cdp", "displayName": "TypeScript", "device": true, "gateway": "workmbp"],
                ["name": "js", "displayName": "JavaScript"],
            ],
            "kernelsRemote": ["name": "workmbp", "reachable": true],
        ]
        let state = PageState(body: body)
        XCTAssertEqual(state?.kernels.map(\.pickerName),
                       ["Python · workmbp", "TypeScript · workmbp ◆", "JavaScript"])
        XCTAssertEqual(state?.kernels.map(\.pickerLabel),
                       ["Python · workmbp", "TypeScript · workmbp, offers the device API", "JavaScript"])
        XCTAssertEqual(state?.kernelsRemote, PageState.Remote(name: "workmbp", reachable: true, error: nil))
        XCTAssertNil(state?.notAnswering(), "it answers")
    }

    func testSaysWhenTheRemoteIsntAnswering() {
        let body: [String: Any] = [
            "path": "Io.ipynb", "dirty": false, "status": "none", "kernelMissing": true,
            "trusted": true, "cellType": "code", "backend": NSNull(), "running": [Any](),
            "kernels": [Any](),
            "kernelsRemote": ["name": "workmbp", "reachable": false, "error": "gateway: error sending request"],
        ]
        let state = PageState(body: body)
        XCTAssertEqual(state?.notAnswering(), "workmbp isn’t answering: gateway: error sending request")
        XCTAssertEqual(state?.notAnswering(machine: "m5air"),
                       "m5air runs kernels on workmbp, which isn’t answering")
        XCTAssertEqual(state?.notAnswering(machine: ""), "workmbp isn’t answering: gateway: error sending request")
    }

    func testNoRemoteLineWithoutARemoteOrAnError() throws {
        let local: [String: Any] = [
            "path": "Io.ipynb", "dirty": false, "kernelMissing": false,
            "trusted": true, "kernels": [Any](),
        ]
        let here = try XCTUnwrap(PageState(body: local))
        XCTAssertNil(here.notAnswering(), "a page whose kernels run here, or older than #832")
        for remote in [
            ["name": "workmbp", "reachable": false],
            ["name": "workmbp", "reachable": false, "error": ""],
        ] as [[String: Any]] {
            var body = local
            body["kernelsRemote"] = remote
            let state = try XCTUnwrap(PageState(body: body), "\(remote)")
            XCTAssertNil(state.notAnswering(), "\(remote)")
        }
    }

    func testReadsTheKernelsMemory() {
        let body: [String: Any] = [
            "path": "Io.ipynb", "dirty": false, "status": "idle", "kernel": "cdp",
            "kernelDisplayName": "TypeScript", "kernelMissing": false, "trusted": true,
            "cellType": "code", "kernels": [Any](), "backend": NSNull(),
            "running": [
                ["id": "s1", "path": "Io.ipynb", "kernel": "TypeScript", "state": "idle",
                 "kernelId": "k1", "memory": 61_865_984],
                ["id": "s2", "path": "Europa.ipynb", "kernel": "TypeScript", "state": "idle",
                 "kernelId": "k2", "memory": NSNull()],
                // A page from before #241 sends none.
                ["id": "s3", "path": "Callisto.ipynb", "kernel": NSNull(), "state": NSNull()],
            ],
        ]
        let sessions = PageState(body: body)?.sessions ?? []
        XCTAssertEqual(sessions.map(\.memory), [61_865_984, nil, nil])
        XCTAssertNotNil(sessions[0].memoryLabel)
        XCTAssertTrue(sessions[0].memoryLabel?.contains("MB") ?? false, sessions[0].memoryLabel ?? "")
        XCTAssertNil(sessions[1].memoryLabel)
    }

    func testTellsThePageToWatchMemoryOnlyAtTheEdges() {
        var watch = MemoryWatch()
        XCTAssertNil(watch.onReload, "nobody watches")
        XCTAssertEqual(watch.change(watching: true), "on", "the Running list shows")
        XCTAssertNil(watch.change(watching: true), "the popover too: already on")
        XCTAssertEqual(watch.onReload, "on")
        XCTAssertNil(watch.change(watching: false), "the popover closes: the list still shows")
        XCTAssertEqual(watch.change(watching: false), "off")
        XCTAssertNil(watch.change(watching: false), "an extra stop changes nothing")
        XCTAssertEqual(watch.watchers, 0)
        XCTAssertEqual(watch.change(watching: true), "on")
    }

    func testReadsTheOutline() {
        var body: [String: Any] = [
            "path": "Io.ipynb", "dirty": false, "status": "idle", "kernel": "cdp",
            "kernelDisplayName": "TypeScript", "kernelMissing": false, "trusted": true,
            "cellType": "code", "kernels": [Any](), "backend": NSNull(),
            "outline": [
                ["level": 1, "text": "Io", "cell": 0],
                ["level": 2, "text": "Volcanoes & plumes", "cell": 3],
            ],
        ]
        let state = PageState(body: body)
        XCTAssertEqual(state?.headings, [
            PageState.Heading(level: 1, text: "Io", cell: 0),
            PageState.Heading(level: 2, text: "Volcanoes & plumes", cell: 3),
        ])
        // A page from before #212 sends none.
        body["outline"] = nil
        XCTAssertEqual(PageState(body: body)?.headings, [])
    }

    func testReadsTheFindResults() {
        var body: [String: Any] = [
            "path": "Io.ipynb", "dirty": false, "status": "idle", "kernel": "cdp",
            "kernelDisplayName": "TypeScript", "kernelMissing": false, "trusted": true,
            "cellType": "code", "kernels": [Any](), "backend": NSNull(),
            "notebookFind": [
                "query": "plume",
                "matches": [
                    ["cell": 0, "heading": NSNull(), "snippet": "plume = 1"],
                    ["cell": 3, "heading": "Volcanoes", "snippet": "A plume rises."],
                ],
                "more": 2,
            ],
        ]
        let find = PageState(body: body)?.notebookFind
        XCTAssertEqual(find?.query, "plume")
        XCTAssertEqual(find?.matches, [
            PageState.NotebookFind.Match(cell: 0, heading: nil, snippet: "plume = 1"),
            PageState.NotebookFind.Match(cell: 3, heading: "Volcanoes", snippet: "A plume rises."),
        ])
        XCTAssertEqual(find?.more, 2)
        XCTAssertEqual(find?.matches.map(\.id), [0, 3], "a match's cell is its id")

        // A page from before #879 sends none.
        body["notebookFind"] = nil
        XCTAssertNil(PageState(body: body)?.notebookFind)
        // And an empty field posts null.
        body["notebookFind"] = NSNull()
        XCTAssertNil(PageState(body: body)?.notebookFind)
    }

    func testReadsTheVariables() throws {
        var body: [String: Any] = [
            "path": "Io.ipynb", "dirty": false, "status": "idle", "kernel": "cdp",
            "kernelDisplayName": "TypeScript", "kernelMissing": false, "trusted": true,
            "cellType": "code", "kernels": [Any](), "backend": NSNull(),
            "variables": [
                "state": "ready", "message": NSNull(),
                "rows": [
                    ["name": "a", "type": "object", "value": "{…}", "path": ["a"], "depth": 0,
                     "expandable": true, "expanded": true],
                    ["name": "x", "type": "number", "value": "1", "path": ["a", "x"], "depth": 1,
                     "expandable": false, "expanded": false],
                ],
            ],
        ]
        let variables = try XCTUnwrap(PageState(body: body)?.variables)
        XCTAssertEqual(variables.state, "ready")
        XCTAssertNil(variables.message)
        XCTAssertEqual(variables.rows.map(\.name), ["a", "x"])
        XCTAssertEqual(variables.rows[1].depth, 1)
        XCTAssertNotEqual(variables.rows[0].id, variables.rows[1].id)
        // The `toggle-variable` argument is the row's path as JSON.
        let path = PageState.variablePath(variables.rows[1])
        XCTAssertEqual(try JSONSerialization.jsonObject(with: Data(path.utf8)) as? [String], ["a", "x"])
        // Null while the inspector doesn't show them, and absent from an
        // older page.
        body["variables"] = NSNull()
        XCTAssertNotNil(PageState(body: body))
        XCTAssertNil(PageState(body: body)?.variables)
        body["variables"] = nil
        XCTAssertNil(PageState(body: body)?.variables)
    }

    func testReadsTheExpandAllState() throws {
        var body: [String: Any] = [
            "path": "Io.ipynb", "dirty": false, "status": "idle", "kernel": "cdp",
            "kernelDisplayName": "TypeScript", "kernelMissing": false, "trusted": true,
            "cellType": "code", "kernels": [Any](), "backend": NSNull(),
            "variables": [
                "state": "ready", "message": NSNull(), "rows": [Any](),
                "canExpandAll": true, "canCollapseAll": false,
            ],
        ]
        let present = try XCTUnwrap(PageState(body: body)?.variables)
        XCTAssertEqual(present.canExpandAll, true)
        XCTAssertEqual(present.canCollapseAll, false)

        // An older page has neither; the inspector then leaves both buttons disabled.
        body["variables"] = ["state": "ready", "message": NSNull(), "rows": [Any]()]
        let absent = try XCTUnwrap(PageState(body: body)?.variables)
        XCTAssertNil(absent.canExpandAll)
        XCTAssertNil(absent.canCollapseAll)
    }

    func testReadsPagedAndFocusedVariables() throws {
        let body: [String: Any] = [
            "path": "Io.ipynb", "dirty": false, "status": "idle", "kernel": "cdp",
            "kernelDisplayName": "TypeScript", "kernelMissing": false, "trusted": true,
            "cellType": "code", "kernels": [Any](), "backend": NSNull(),
            "variables": [
                "state": "ready",
                "message": NSNull(),
                "focusPath": ["flights"],
                "focusLoading": false,
                "focusPager": [
                    "path": ["flights"], "start": 50, "count": 50, "total": 120, "pageSize": 50,
                ],
                "capabilities": [
                    "paging": true, "filter": true, "sort": true, "pureEvaluate": true,
                ],
                "rows": [
                    [
                        "name": "\"JFK\"", "type": "number", "value": "12",
                        "path": ["flights", "\"JFK\""], "depth": 0,
                        "expandable": false, "expanded": false,
                        "tone": "number", "entryKind": "map-entry",
                        "evaluateName": "flights.get(\"JFK\")",
                    ],
                    [
                        "name": "pager", "type": "object", "value": "{…}",
                        "path": ["flights"], "depth": 0,
                        "expandable": true, "expanded": true,
                        "badge": "Map(120)", "displayValue": "", "tone": "container",
                    ],
                    [
                        "rowKind": "pager", "name": "", "type": "", "value": "",
                        "path": ["flights"], "depth": 1,
                        "expandable": false, "expanded": false,
                        "loading": true,
                        "pager": [
                            "path": ["flights"], "start": 50, "count": 50, "total": 120,
                            "pageSize": 50, "truncated": true,
                        ],
                    ],
                ],
            ],
        ]
        let variables = try XCTUnwrap(PageState(body: body)?.variables)
        XCTAssertEqual(variables.focusPath, ["flights"])
        XCTAssertEqual(variables.focusLoading, false)
        XCTAssertEqual(
            variables.capabilities,
            PageState.Variables.Capabilities(paging: true, filter: true, sort: true, pureEvaluate: true)
        )
        let focusPager = try XCTUnwrap(variables.focusPager)
        XCTAssertEqual(focusPager.totalPages, 3)
        XCTAssertEqual(focusPager.currentPage, 1)
        XCTAssertTrue(focusPager.hasPrev)
        XCTAssertTrue(focusPager.hasNext)
        XCTAssertEqual(focusPager.rangeLabel, "51–100 of 120")

        XCTAssertEqual(variables.rows[0].entryKind, "map-entry")
        XCTAssertEqual(variables.rows[0].evaluateName, "flights.get(\"JFK\")")
        XCTAssertEqual(variables.rows[1].badge, "Map(120)")
        XCTAssertEqual(variables.rows[1].shownValue, "")
        XCTAssertTrue(variables.rows[2].isPager)
        XCTAssertEqual(variables.rows[2].loading, true)
        XCTAssertEqual(variables.rows[2].pager?.rangeLabel, "51–100 of 120+")
        // Pager row id never collides with the variable row that shares its path.
        XCTAssertNotEqual(variables.rows[1].id, variables.rows[2].id)

        // Encoders for focus-variable and page-variable.
        XCTAssertEqual(PageState.variablePath(["flights", "a"]), #"["flights","a"]"#)
        XCTAssertEqual(PageState.variablePath([]), "[]")
        let req = PageState.variablePageRequest(path: ["flights"], start: 50, count: 25)
        let parsed = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(req.utf8)) as? [String: Any])
        XCTAssertEqual(parsed["path"] as? [String], ["flights"])
        XCTAssertEqual(parsed["start"] as? Int, 50)
        XCTAssertEqual(parsed["count"] as? Int, 25)

        // Guard zero-total and zero-count pages against backwards ranges.
        XCTAssertEqual(
            PageState.Variables.Pager(path: ["a"], start: 0, count: 0, total: 0, pageSize: 50).rangeLabel,
            "0 items"
        )
        XCTAssertEqual(
            PageState.Variables.Pager(path: ["a"], start: 50, count: 0, total: 120, pageSize: 50).rangeLabel,
            "0 of 120"
        )
        XCTAssertEqual(
            PageState.Variables.Pager(path: ["a"], start: 50, count: 0, total: 120, pageSize: 50, truncated: true).rangeLabel,
            "0 of 120+"
        )
        // Filtered rangeLabel summaries with unfilteredTotal (#1087).
        XCTAssertEqual(
            PageState.Variables.Pager(path: ["a"], start: 0, count: 12, total: 12, pageSize: 50, unfilteredTotal: 5000).rangeLabel,
            "1–12 of 12 (5,000 total)"
        )
        XCTAssertEqual(
            PageState.Variables.Pager(path: ["a"], start: 0, count: 0, total: 0, pageSize: 50, unfilteredTotal: 5000).rangeLabel,
            "0 of 5,000 matched"
        )
    }

    func testReadsVariablesQueryEvalAndPinnedState() throws {
        let body: [String: Any] = [
            "path": "Io.ipynb", "dirty": false, "status": "idle", "kernel": "cdp",
            "kernelDisplayName": "TypeScript", "kernelMissing": false, "trusted": true,
            "cellType": "code", "kernels": [Any](), "backend": NSNull(),
            "variables": [
                "state": "ready",
                "message": NSNull(),
                "rows": [
                    [
                        "name": "flights", "type": "Map", "value": "Map(5000)",
                        "path": ["flights"], "depth": 0, "expandable": true, "expanded": false,
                    ],
                ],
                "query": [
                    "rootFilter": "fl",
                    "rootSort": "size",
                    "hideFunctions": true,
                    "collectionFilter": "SEA",
                    "collectionSortBy": "key",
                    "collectionSortDir": "desc",
                    "hiddenFunctionCount": 2,
                    "collectionClientFallback": true,
                ],
                "evalResult": [
                    "kind": "error",
                    "expression": "arr.sort()",
                    "message": "Blocked: .sort() mutates the array in place.",
                    "hint": "Try non-mutating .toSorted(…) instead.",
                    "sideEffect": true,
                ],
                "pinned": [
                    [
                        "id": "1",
                        "expression": "flights.size",
                        "rows": [
                            [
                                "name": "flights.size", "type": "number", "value": "5000",
                                "path": ["\u{1}pin:1"], "depth": 0,
                                "expandable": false, "expanded": false, "tone": "number",
                            ],
                        ],
                    ],
                ],
            ],
        ]
        let variables = try XCTUnwrap(PageState(body: body)?.variables)
        XCTAssertEqual(variables.query?.rootFilter, "fl")
        XCTAssertEqual(variables.query?.rootSort, "size")
        XCTAssertEqual(variables.query?.hideFunctions, true)
        XCTAssertEqual(variables.query?.collectionFilter, "SEA")
        XCTAssertEqual(variables.query?.collectionSortBy, "key")
        XCTAssertEqual(variables.query?.collectionSortDir, "desc")
        XCTAssertEqual(variables.query?.hiddenFunctionCount, 2)
        XCTAssertEqual(variables.query?.collectionClientFallback, true)

        XCTAssertEqual(variables.evalResult?.kind, "error")
        XCTAssertEqual(variables.evalResult?.sideEffect, true)
        XCTAssertEqual(variables.evalResult?.hint, "Try non-mutating .toSorted(…) instead.")

        let pin = try XCTUnwrap(variables.pinned?.first)
        XCTAssertEqual(pin.id, "1")
        XCTAssertEqual(pin.expression, "flights.size")
        let pinRow = try XCTUnwrap(pin.rows?.first)
        XCTAssertEqual(pinRow.value, "5000")
        XCTAssertNotEqual(pinRow.id, variables.rows[0].id)

        let queryArg = PageState.variableQueryRequest(
            rootFilter: "moon",
            rootSort: "type",
            hideFunctions: false,
            collectionFilter: "SEA",
            collectionSortBy: "value",
            collectionSortDir: "desc"
        )
        let parsed = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(queryArg.utf8)) as? [String: Any])
        XCTAssertEqual(parsed["rootFilter"] as? String, "moon")
        XCTAssertEqual(parsed["rootSort"] as? String, "type")
        XCTAssertEqual(parsed["hideFunctions"] as? Bool, false)
        XCTAssertEqual(parsed["collectionFilter"] as? String, "SEA")
        XCTAssertEqual(parsed["collectionSortBy"] as? String, "value")
        XCTAssertEqual(parsed["collectionSortDir"] as? String, "desc")
    }

    func testReadsTheConsoleAndRecentConsoles() throws {
        var body: [String: Any] = [
            "path": NSNull(), "dirty": false, "status": NSNull(), "kernel": NSNull(),
            "kernelDisplayName": NSNull(), "kernelMissing": false, "trusted": true,
            "cellType": NSNull(), "kernels": [Any](), "backend": NSNull(), "running": [Any](),
        ]
        // A page older than #735 posts neither: nothing to rename.
        XCTAssertNil(PageState(body: body)?.console)
        XCTAssertNil(PageState(body: body)?.consoles)
        XCTAssertEqual(PageState(body: body)?.canRename, false)

        body["console"] = ["id": "0f8fad5b-d9cb-469f-a165-70867728950e", "name": "Orbits"]
        body["consoles"] = [
            ["id": "a", "name": "Orbits", "folder": "moons"],
            ["id": "b", "name": "Console 2", "folder": ""],
        ]
        let state = PageState(body: body)
        XCTAssertEqual(state?.console?.name, "Orbits")
        // File > Rename… names the console though no notebook is open.
        XCTAssertEqual(state?.hasNotebook, false)
        XCTAssertEqual(state?.canRename, true)
        XCTAssertEqual(state?.consoles?.map(\.menuTitle), ["Orbits · moons", "Console 2 · /"])
        XCTAssertEqual(state?.consoles?.map(\.id), ["a", "b"])

        body["console"] = NSNull()
        XCTAssertNil(PageState(body: body)?.console)
        body["path"] = "Io.ipynb"
        XCTAssertEqual(PageState(body: body)?.canRename, true)
    }

    func testReadsTheSearchAndRecents() throws {
        let body: [String: Any] = [
            "path": NSNull(), "dirty": false, "status": NSNull(), "kernel": NSNull(),
            "kernelDisplayName": NSNull(), "kernelMissing": false, "trusted": true,
            "cellType": NSNull(), "kernels": [Any](), "backend": NSNull(), "running": [Any](),
            "recents": ["moons/Io.ipynb", "Europa.ipynb"],
            "search": [
                "query": "io",
                "matches": [
                    ["path": "moons/Io.ipynb", "name": "Io.ipynb", "type": "notebook", "snippet": NSNull()],
                    ["path": "Callisto.ipynb", "name": "Callisto.ipynb", "type": "notebook", "snippet": "io = 1"],
                    ["path": "io", "name": "io", "type": "directory", "snippet": NSNull()],
                ],
                "searching": false, "truncated": true, "error": NSNull(),
            ],
        ]
        let state = PageState(body: body)
        XCTAssertEqual(state?.recents, ["moons/Io.ipynb", "Europa.ipynb"])
        let matches = state?.search?.matches ?? []
        XCTAssertEqual(matches.map(\.title), ["Io", "Callisto", "io"])
        XCTAssertEqual(matches.map(\.folder), ["moons", "", ""])
        XCTAssertEqual(matches[1].snippet, "io = 1")
        XCTAssertTrue(matches[2].isDirectory)
        XCTAssertEqual(state?.search?.truncated, true)
        // Without opensFiles (another server), only notebooks open.
        let search = try XCTUnwrap(state?.search)
        XCTAssertEqual(matches.map { search.opens($0) }, [true, true, false])
        var own = search
        own.opensFiles = true
        let file = PageState.Search.Match(path: "notes.md", name: "notes.md", type: "file", snippet: nil)
        XCTAssertTrue(own.opens(file))
        XCTAssertFalse(search.opens(file))
        XCTAssertFalse(own.opens(matches[2]))
        // A CSV, TSV, JSON or Parquet file opens in the page on any server (#671).
        let data = PageState.Search.Match(path: "moons/Io.CSV", name: "Io.CSV", type: "file", snippet: nil)
        XCTAssertTrue(data.isData)
        XCTAssertTrue(data.opensInPage)
        XCTAssertTrue(search.opens(data))
        XCTAssertFalse(file.isData)
        XCTAssertFalse(file.opensInPage)
        XCTAssertFalse(matches[0].isData)
        XCTAssertTrue(matches[0].opensInPage)
        let folder = PageState.Search.Match(path: "a.csv", name: "a.csv", type: "directory", snippet: nil)
        XCTAssertFalse(folder.isData)
    }

    func testBuildsTheFileMovedArgument() throws {
        let moved = try JSONSerialization.jsonObject(
            with: Data(PageState.fileMoved(
                from: "Io.ipynb", to: "moons/Io.ipynb", at: Date(timeIntervalSince1970: 1.5)).utf8)) as? [String: Any]
        XCTAssertEqual(moved?["from"] as? String, "Io.ipynb")
        XCTAssertEqual(moved?["to"] as? String, "moons/Io.ipynb")
        XCTAssertEqual(moved?["at"] as? Int, 1500, "in ms, as the page's Date.now()")
        let deleted = try JSONSerialization.jsonObject(
            with: Data(PageState.fileMoved(from: "moons", to: nil).utf8)) as? [String: Any]
        XCTAssertTrue(deleted?["to"] is NSNull)
    }

    func testBuildsTheSearchRequest() throws {
        let request = PageState.searchRequest("io \"x\"", in: "moons", contents: true)
        let value = try JSONSerialization.jsonObject(with: Data(request.utf8)) as? [String: Any]
        XCTAssertEqual(value?["query"] as? String, "io \"x\"")
        XCTAssertEqual(value?["dir"] as? String, "moons")
        XCTAssertEqual(value?["contents"] as? Bool, true)
    }

    func testNoNotebookOpen() {
        let body: [String: Any] = [
            "path": NSNull(), "dirty": false, "status": NSNull(), "kernel": NSNull(),
            "kernelDisplayName": NSNull(), "kernelMissing": false, "trusted": true,
            "cellType": NSNull(), "kernels": [Any](), "backend": NSNull(),
        ]
        let state = PageState(body: body)
        XCTAssertNotNil(state)
        XCTAssertEqual(state?.hasNotebook, false)
        XCTAssertEqual(state?.hasKernel, false)
        // A page older than #240 sends neither.
        XCTAssertNil(state?.search)
        XCTAssertNil(state?.recents)
    }

    func testIgnoresOtherMessages() {
        XCTAssertNil(PageState(body: "idle"))
        XCTAssertNil(PageState(body: ["kernels": "none"]))
    }

    func testCommandScriptsQuoteTheirArguments() {
        XCTAssertEqual(
            PageCommand.script("run-all"),
            #"window.ganymede ? window.ganymede.command(...["run-all"]) : false"#
        )
        XCTAssertEqual(
            PageCommand.script("open", arg: #"a "b"\c.ipynb"#),
            #"window.ganymede ? window.ganymede.command(...["open","a \"b\"\\c.ipynb"]) : false"#
        )
    }

    func testStatusLabelsNameTheKernelState() {
        XCTAssertEqual(PageState.statusLabel("busy"), "Running")
        XCTAssertEqual(PageState.statusLabel("autorestarting"), "Restarting")
        XCTAssertEqual(PageState.statusLabel("none"), "Starts when you run a cell")
        XCTAssertEqual(PageState.statusLabel(nil), "Starts when you run a cell")
    }

    /// A page older than #812 doesn't send `locked`.
    func testLockedIsAbsentFromAnOlderPage() {
        let body: [String: Any] = [
            "path": "Io.ipynb", "dirty": false, "status": "idle", "kernel": "cdp",
            "kernelDisplayName": "TypeScript", "kernelMissing": false, "trusted": true,
            "cellType": "code", "kernels": [Any](), "backend": NSNull(),
        ]
        XCTAssertNil(PageState(body: body)?.locked)
    }

    /// A notebook owned by another Ganymede server on this machine (#839)
    /// disables cell editing, running, and renaming.
    func testReadOnlyDisablesEditingAndRenaming() {
        var body: [String: Any] = [
            "path": "Io.ipynb", "dirty": false, "status": "idle", "kernel": "cdp",
            "kernelDisplayName": "TypeScript", "kernelMissing": false, "trusted": true,
            "cellType": "code", "kernels": [Any](), "backend": NSNull(),
        ]
        // Absent from an older page: editable as before.
        XCTAssertNil(PageState(body: body)?.readOnly)
        XCTAssertEqual(PageState(body: body)?.editsCells, true)
        XCTAssertEqual(PageState(body: body)?.canRename, true)

        body["readOnly"] = true
        let ro = PageState(body: body)
        XCTAssertEqual(ro?.readOnly, true)
        XCTAssertEqual(ro?.editsCells, false)
        XCTAssertEqual(ro?.canRename, false)
        let header = ro.flatMap { HeaderStatus.make(state: $0, savedOn: "This Mac", runsOn: "This Mac") }
        XCTAssertEqual(header?.save, "Read-only")
        XCTAssertEqual(header?.short, "Read-only · Runs on This Mac")
    }

    /// A page sets `path` as it starts opening a notebook, and says when
    /// the notebook has opened (#1211): only then is a command held for the
    /// notebook, such as the reference's Insert, settled.
    func testANotebookHasOpenedOnceThePageSaysSo() {
        var body: [String: Any] = [
            "path": "Io.ipynb", "dirty": false, "status": "idle", "kernel": "cdp",
            "kernelDisplayName": "TypeScript", "kernelMissing": false, "trusted": true,
            "cellType": "code", "kernels": [Any](), "backend": NSNull(),
        ]
        // Absent from an older page: it never says it opened.
        XCTAssertNil(PageState(body: body)?.notebookOpen)
        XCTAssertEqual(PageState(body: body)?.notebookHasOpened, false)

        body["notebookOpen"] = false
        XCTAssertEqual(PageState(body: body)?.hasNotebook, true, "the path is set")
        XCTAssertEqual(PageState(body: body)?.notebookHasOpened, false, "still opening")

        body["notebookOpen"] = true
        XCTAssertEqual(PageState(body: body)?.notebookHasOpened, true)
        XCTAssertEqual(PageState(body: body)?.editsCells, true)

        // Opened in the journal: opened, but taking no edits.
        body["journal"] = true
        XCTAssertEqual(PageState(body: body)?.notebookHasOpened, true)
        XCTAssertEqual(PageState(body: body)?.editsCells, false)
    }

    /// A data file open in the page has no kernel or cells: the notebook
    /// menus disable (#671).
    func testADataFileIsNotANotebook() {
        var state = PageState()
        state.path = "Io.ipynb"
        XCTAssertTrue(state.hasNotebook)
        XCTAssertFalse(state.showsData)
        for path in ["moons/Io.csv", "a.TSV", "a.json", "dir/a.parquet"] {
            state.path = path
            XCTAssertFalse(state.hasNotebook, path)
            XCTAssertTrue(state.showsData, path)
        }
        state.path = "notes.md"
        XCTAssertTrue(state.hasNotebook)
        state.path = nil
        XCTAssertFalse(state.hasNotebook)
        XCTAssertFalse(state.showsData)
    }

    func testReadsCellProgressAndHeadingRanStatus() throws {
        var body: [String: Any] = [
            "path": "Fremont.ipynb", "dirty": false, "status": "idle", "kernel": "cdp",
            "kernelDisplayName": "TypeScript", "kernelMissing": false, "trusted": true,
            "cellType": "code", "activeCell": 3, "cellCount": 14, "ranCellCount": 12,
            "kernels": [Any](), "backend": NSNull(),
            "outline": [
                ["level": 2, "text": "What does the counter cover?", "cell": 1, "ran": true],
                ["level": 2, "text": "Riders per day, by year", "cell": 3, "ran": true],
                ["level": 2, "text": "Hour of day", "cell": 8, "ran": false],
                ["level": 2, "text": "Notes", "cell": 12],
            ],
        ]
        let state = try XCTUnwrap(PageState(body: body))
        XCTAssertEqual(state.activeCell, 3)
        XCTAssertEqual(state.cellCount, 14)
        XCTAssertEqual(state.ranCellCount, 12)
        XCTAssertEqual(state.headings.map(\.ran), [true, true, false, nil])
        XCTAssertEqual(state.currentHeadingIndex, 1)
        XCTAssertEqual(state.currentHeading?.text, "Riders per day, by year")
        XCTAssertEqual(state.sectionStatus(at: 0), .ran)
        XCTAssertEqual(state.sectionStatus(at: 1), .current)
        XCTAssertEqual(state.sectionStatus(at: 2), .notRun)
        XCTAssertEqual(state.sectionStatus(at: 3), .notRun)
        XCTAssertEqual(state.sectionStatus(at: -1), .notRun)
        XCTAssertEqual(state.sectionStatus(at: 99), .notRun)
        XCTAssertEqual(PageState.SectionStatus.ran.accessibilityLabel, "Section ran")
        XCTAssertEqual(PageState.SectionStatus.current.accessibilityLabel, "Current section")
        XCTAssertEqual(PageState.SectionStatus.notRun.accessibilityLabel, "Section not run")
        XCTAssertEqual(state.cellStepperLabel, "4 / 14")
        XCTAssertEqual(state.previousCellIndex, 2)
        XCTAssertEqual(state.nextCellIndex, 4)
        XCTAssertEqual(state.outlineSummary, "14 cells · 12 ran · kernel idle")

        // Backward-compatible with older pages that omit the new fields.
        body["activeCell"] = nil
        body["cellCount"] = nil
        body["ranCellCount"] = nil
        body["outline"] = [["level": 1, "text": "Intro", "cell": 0]]
        let older = try XCTUnwrap(PageState(body: body))
        XCTAssertNil(older.activeCell)
        XCTAssertNil(older.cellCount)
        XCTAssertNil(older.ranCellCount)
        XCTAssertNil(older.headings.first?.ran)
        XCTAssertNil(older.currentHeadingIndex)
        XCTAssertNil(older.currentHeading)
        XCTAssertNil(older.cellStepperLabel)
        XCTAssertNil(older.previousCellIndex)
        XCTAssertNil(older.nextCellIndex)
        XCTAssertNil(older.outlineSummary)
    }

    func testCurrentHeadingAndStepperBounds() {
        var state = PageState()
        state.outline = [
            PageState.Heading(level: 2, text: "First", cell: 2, ran: true),
            PageState.Heading(level: 2, text: "Second", cell: 5, ran: false),
        ]
        state.cellCount = 8

        // Active cell before the first heading.
        state.activeCell = 0
        XCTAssertNil(state.currentHeadingIndex)
        XCTAssertNil(state.currentHeading)
        XCTAssertEqual(state.sectionStatus(at: 0), .ran)
        XCTAssertEqual(state.sectionStatus(at: 1), .notRun)
        XCTAssertEqual(state.cellStepperLabel, "1 / 8")
        XCTAssertNil(state.previousCellIndex)
        XCTAssertEqual(state.nextCellIndex, 1)

        // Active cell inside the first section, past its heading cell.
        state.activeCell = 4
        XCTAssertEqual(state.currentHeadingIndex, 0)
        XCTAssertEqual(state.currentHeading?.text, "First")
        XCTAssertEqual(state.sectionStatus(at: 0), .current)

        // Active cell at the very last cell.
        state.activeCell = 7
        XCTAssertEqual(state.currentHeadingIndex, 1)
        XCTAssertEqual(state.cellStepperLabel, "8 / 8")
        XCTAssertEqual(state.previousCellIndex, 6)
        XCTAssertNil(state.nextCellIndex)

        // Out-of-bounds activeCell or zero cellCount returns nil.
        state.activeCell = 8
        XCTAssertNil(state.cellStepperLabel)
        XCTAssertNil(state.previousCellIndex)
        XCTAssertNil(state.nextCellIndex)

        state.cellCount = 0
        state.activeCell = 0
        XCTAssertNil(state.cellStepperLabel)
        XCTAssertNil(state.previousCellIndex)
        XCTAssertNil(state.nextCellIndex)
        XCTAssertNil(state.outlineSummary)
    }

    func testOutlineSummaryFormatsCountsAndKernelState() {
        var state = PageState()
        state.cellCount = 1
        state.ranCellCount = 0
        state.status = "busy"
        XCTAssertEqual(state.outlineSummary, "1 cell · 0 ran · kernel running")

        state.cellCount = 5
        state.ranCellCount = 3
        state.status = "none"
        XCTAssertEqual(state.outlineSummary, "5 cells · 3 ran · no kernel")

        state.status = nil
        XCTAssertEqual(state.outlineSummary, "5 cells · 3 ran")

        state.ranCellCount = nil
        state.status = "dead"
        XCTAssertEqual(state.outlineSummary, "5 cells · kernel stopped")
    }

    func testDecodesOptionalSaveAttention() {
        var body: [String: Any] = [
            "path": "Io.ipynb", "dirty": false, "status": "idle", "kernel": "cdp",
            "kernelDisplayName": "TypeScript", "kernelMissing": false, "trusted": true,
            "cellType": "code", "kernels": [Any](), "backend": NSNull(),
        ]
        XCTAssertNil(PageState(body: body)?.saveAttention)

        body["saveAttention"] = true
        XCTAssertEqual(PageState(body: body)?.saveAttention, true)
    }

    func testDecodesOptionalDocumentSaveStates() throws {
        var body: [String: Any] = [
            "path": "Io.ipynb", "dirty": false, "status": "idle", "kernel": "cdp",
            "kernelDisplayName": "TypeScript", "kernelMissing": false, "trusted": true,
            "cellType": "code", "kernels": [Any](), "backend": NSNull(),
        ]
        // Backward-compatible with pages older than #1004 that omit the fields.
        let omitted = try XCTUnwrap(PageState(body: body))
        XCTAssertNil(omitted.saving)
        XCTAssertNil(omitted.offlineEdits)
        XCTAssertNil(omitted.serverStopped)
        XCTAssertNil(omitted.saveUnconfirmed)

        // Explicit nulls also decode cleanly as nil.
        body["saving"] = NSNull()
        body["offlineEdits"] = NSNull()
        body["saveUnconfirmed"] = NSNull()
        let nulls = try XCTUnwrap(PageState(body: body))
        XCTAssertNil(nulls.saving)
        XCTAssertNil(nulls.offlineEdits)
        XCTAssertNil(nulls.saveUnconfirmed)

        // Explicit booleans decode to their exact values.
        body["saving"] = false
        body["offlineEdits"] = false
        body["saveUnconfirmed"] = false
        let allFalse = try XCTUnwrap(PageState(body: body))
        XCTAssertEqual(allFalse.saving, false)
        XCTAssertEqual(allFalse.offlineEdits, false)
        XCTAssertEqual(allFalse.saveUnconfirmed, false)

        body["saving"] = true
        body["offlineEdits"] = true
        body["serverStopped"] = true
        body["saveUnconfirmed"] = true
        let allTrue = try XCTUnwrap(PageState(body: body))
        XCTAssertEqual(allTrue.saving, true)
        XCTAssertEqual(allTrue.offlineEdits, true)
        XCTAssertEqual(allTrue.serverStopped, true)
        XCTAssertEqual(allTrue.saveUnconfirmed, true)
    }

    func testCanSaveIncludesDirtyAndUnconfirmedSaveAndRespectsReadOnly() {
        var state = PageState()
        XCTAssertFalse(state.canSave, "no notebook open")

        state.path = "data/moons.csv"
        state.dirty = true
        XCTAssertFalse(state.canSave, "data file is not a notebook")

        state.path = "Io.ipynb"
        state.dirty = false
        XCTAssertFalse(state.canSave, "clean notebook")

        state.dirty = true
        XCTAssertTrue(state.canSave, "dirty notebook")

        state.dirty = false
        state.saveUnconfirmed = true
        XCTAssertTrue(state.canSave, "unconfirmed save stays retryable even when dirty is false")

        state.saving = true
        XCTAssertTrue(state.canSave, "explicit Save remains enabled to queue behind in-flight save")

        state.readOnly = true
        XCTAssertFalse(state.canSave, "read-only notebook cannot save")

        state.dirty = true
        XCTAssertFalse(state.canSave, "read-only overrides dirty too")
    }

    func testLiveMarkdownToggleTitle() throws {
        var state = PageState()
        XCTAssertNil(state.liveMarkdown)
        XCTAssertEqual(state.liveMarkdownToggleTitle, "Show Live Markdown Preview")

        state.liveMarkdown = false
        XCTAssertEqual(state.liveMarkdownToggleTitle, "Show Live Markdown Preview")

        state.liveMarkdown = true
        XCTAssertEqual(state.liveMarkdownToggleTitle, "Hide Live Markdown Preview")

        let older = try XCTUnwrap(PageState(body: [
            "path": "Io.ipynb",
            "dirty": false,
            "kernelMissing": false,
            "trusted": true,
            "kernels": [Any](),
            "backend": NSNull(),
        ]))
        XCTAssertNil(older.liveMarkdown)
        XCTAssertEqual(older.liveMarkdownToggleTitle, "Show Live Markdown Preview")
    }

    /// Verifies that every Apple toolbar/header `JournalViewPicker` call site
    /// (`NativeChrome`, `IPadToolbar`, `IPadChrome`, `PhoneHeader`) gates on
    /// `page.state.showsJournalPicker` rather than `page.state.hasNotebook`,
    /// while menu toggles remain available for all notebooks (#1083).
    func testJournalViewPickerCallSitesGateOnShowsJournalPicker() throws {
        let sourcesDir = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent() // GanymedeTests
            .deletingLastPathComponent() // Tests
            .deletingLastPathComponent() // apple
            .appendingPathComponent("Sources/Ganymede", isDirectory: true)

        func read(_ relativePath: String) throws -> String {
            try String(
                contentsOf: sourcesDir.appendingPathComponent(relativePath),
                encoding: .utf8
            )
        }

        for file in [
            "NativeChrome.swift",
            "Touch/IPadToolbar.swift",
            "IPadChrome.swift",
            "Touch/PhoneHeader.swift",
        ] {
            let source = try read(file)
            let pickerRange = try XCTUnwrap(
                source.range(of: "JournalViewPicker(page: page)"),
                "\(file) must still host JournalViewPicker"
            )
            // Look at the immediately preceding guard lines around the picker.
            let prefixStart = source.index(
                pickerRange.lowerBound,
                offsetBy: -240,
                limitedBy: source.startIndex
            ) ?? source.startIndex
            let guardWindow = String(source[prefixStart..<pickerRange.lowerBound])
            XCTAssertTrue(
                guardWindow.contains("if page.state.showsJournalPicker"),
                "\(file) must gate JournalViewPicker on page.state.showsJournalPicker"
            )
        }

        // View menu and More menu toggles stay available for basic notebooks.
        let macSource = try read("NativeChrome.swift")
        XCTAssertTrue(macSource.contains("page.run(\"toggle-journal\")"))
        XCTAssertTrue(macSource.contains("page?.run(\"toggle-journal\")"))
        let ipadToolbarSource = try read("Touch/IPadToolbar.swift")
        XCTAssertTrue(ipadToolbarSource.contains("page.run(\"toggle-journal\")"))
        let ipadChromeSource = try read("IPadChrome.swift")
        XCTAssertTrue(ipadChromeSource.contains("page.run(\"toggle-journal\")"))
        // The iPad View menu item is never disabled and falls back to the key
        // window's page when the focused one is nil (#1348).
        let journalButton = try XCTUnwrap(
            ipadChromeSource.range(of: "private struct IPadJournalButton"),
            "IPadChrome.swift must still define IPadJournalButton"
        )
        let journalBody = String(ipadChromeSource[journalButton.lowerBound...].prefix(700))
        XCTAssertTrue(journalBody.contains("KeyScene.page(focused: page)"))
        XCTAssertTrue(journalBody.contains("page.run(\"toggle-journal\")"))

        // iPhone header strip still renders the kernel chip for basic notebooks.
        let phoneHeaderSource = try read("Touch/PhoneHeader.swift")
        XCTAssertTrue(phoneHeaderSource.contains("if page.state.hasNotebook"))
        XCTAssertTrue(phoneHeaderSource.contains("PhoneKernelChip("))
    }
}
