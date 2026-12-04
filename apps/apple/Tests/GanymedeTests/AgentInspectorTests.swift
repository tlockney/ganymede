import XCTest

@MainActor
final class AgentInspectorTests: XCTestCase {
    func testDecodesFullSnapshotFromScriptMessageBody() {
        let body: [String: Any] = [
            "enabled": true,
            "status": "running",
            "modelLabel": "Anthropic · claude-sonnet-5-5",
            "sessionAllowed": true,
            "messages": [
                [
                    "id": "m1",
                    "role": "user",
                    "text": "Explain cell 0",
                    "timestamp": 1732867200000.0,
                ],
                [
                    "id": "m2",
                    "role": "assistant",
                    "text": "Inspecting now.",
                    "streaming": true,
                    "toolCalls": [
                        [
                            "id": "tc1",
                            "name": "notebook_read",
                            "arguments": ["include_outputs": true, "limit": 5],
                            "status": "done",
                            "output": "[0] code: x = 1",
                            "isError": false,
                        ],
                    ],
                ],
            ],
            "pendingApproval": [
                "id": "apr-1",
                "toolName": "shell_run",
                "summary": "ls -la",
                "arguments": ["command": "ls -la"],
            ],
            "pendingEdits": [
                [
                    "id": "edit-1",
                    "op": "replace",
                    "index": 0,
                    "cellId": "cell-0",
                    "cellType": "code",
                    "originalSource": "x = 1",
                    "proposedSource": "x = 2",
                ],
            ],
        ]

        let snapshot = AgentSnapshot(body: body)
        XCTAssertNotNil(snapshot)
        XCTAssertEqual(snapshot?.enabled, true)
        XCTAssertEqual(snapshot?.isRunning, true)
        XCTAssertEqual(snapshot?.sessionAllowed, true)
        XCTAssertEqual(snapshot?.modelLabel, "Anthropic · claude-sonnet-5-5")
        XCTAssertEqual(snapshot?.messages.count, 2)
        XCTAssertEqual(snapshot?.messages[1].toolCalls?.first?.displayName, "Read notebook")
        XCTAssertEqual(
            snapshot?.messages[1].toolCalls?.first?.arguments["include_outputs"],
            .bool(true)
        )
        XCTAssertEqual(snapshot?.pendingApproval?.id, "apr-1")
        XCTAssertEqual(snapshot?.pendingApproval?.toolName, "shell_run")
        XCTAssertEqual(snapshot?.pendingEdits.first?.title, "Edit code cell 0")
        XCTAssertEqual(snapshot?.pendingEdits.first?.previewSource, "x = 2")
    }

    func testRejectsMalformedSnapshotBody() {
        XCTAssertNil(AgentSnapshot(body: "not a dictionary"))
        XCTAssertNil(AgentSnapshot(body: ["enabled": "yes"]))
    }

    func testSerializesAgentCommands() {
        XCTAssertEqual(AgentCommand.open(true).id, "agent-open")
        XCTAssertEqual(AgentCommand.open(true).arg, "on")
        XCTAssertEqual(AgentCommand.open(false).arg, "off")

        XCTAssertEqual(AgentCommand.send("Hello").id, "agent-send")
        XCTAssertEqual(AgentCommand.send("Hello").arg, "Hello")

        XCTAssertEqual(AgentCommand.stop.id, "agent-stop")
        XCTAssertNil(AgentCommand.stop.arg)

        XCTAssertEqual(AgentCommand.reset.id, "agent-reset")
        XCTAssertNil(AgentCommand.reset.arg)

        let approve = AgentCommand.approve(id: "apr-1", decision: .allowSession)
        XCTAssertEqual(approve.id, "agent-approve")
        XCTAssertEqual(approve.arg, #"{"decision":"allow_session","id":"apr-1"}"#)

        let edit = AgentCommand.edit(id: "edit-2", decision: .accept)
        XCTAssertEqual(edit.id, "agent-edit")
        XCTAssertEqual(edit.arg, #"{"decision":"accept","id":"edit-2"}"#)

        let mode = AgentCommand.setMode(.notebook)
        XCTAssertEqual(mode.id, "agent-mode")
        XCTAssertEqual(mode.arg, "notebook")
    }

    func testPageModelStoresAndResetsAgentSnapshot() {
        let page = PageModel()
        XCTAssertNil(page.agent.snapshot)

        let snapshot = AgentSnapshot(enabled: true, status: "idle", modelLabel: "OpenAI · gpt-5.5")
        page.updateAgent(snapshot)
        XCTAssertEqual(page.agent.snapshot, snapshot)

        // A page reload clears the snapshot so the inspector asks for `agent-open on` again.
        page.committed(nil)
        XCTAssertNil(page.agent.snapshot)

        page.updateAgent(snapshot)
        XCTAssertEqual(page.agent.snapshot, snapshot)

        page.forgetPage()
        XCTAssertNil(page.agent.snapshot)

        // Ignored after forgetPage until a new page commits.
        page.updateAgent(snapshot)
        XCTAssertNil(page.agent.snapshot)
    }

    func testInspectorTabIncludesAgentWithTitleAndSymbol() {
        XCTAssertEqual(InspectorTab.allCases, [.variables, .agent])
        XCTAssertEqual(InspectorTab.agent.title, "Agent")
        XCTAssertEqual(InspectorTab.agent.systemImage, "sparkles")
    }

    func testPendingApprovalTitlesAndJumpIndexClamping() {
        let kernelApproval = AgentPendingApproval(
            id: "a1", toolName: "kernel_execute", summary: "1+1", arguments: [:], scope: .kernel
        )
        let runCellsApproval = AgentPendingApproval(
            id: "a1b", toolName: "notebook_run_cells", summary: "Cells 2, 6", arguments: [:], scope: .kernel
        )
        let shellApproval = AgentPendingApproval(
            id: "a2", toolName: "shell_run", summary: "ls", arguments: [:], scope: .shell
        )
        let writeApproval = AgentPendingApproval(
            id: "a3", toolName: "file_write", summary: "notes.txt (5 chars)", arguments: [:], scope: .fileWrite
        )
        let budgetApproval = AgentPendingApproval(
            id: "a4",
            toolName: "kernel_execute",
            summary: "1+1",
            arguments: [:],
            scope: .kernel,
            safetyValve: AgentSafetyValveNotice(
                reason: "budget_exceeded",
                message: "Safety valve: reached 8 auto-runs.",
                canContinueAuto: true
            )
        )
        let destructiveApproval = AgentPendingApproval(
            id: "a5",
            toolName: "shell_run",
            summary: "rm -rf build",
            arguments: [:],
            scope: .shell,
            safetyValve: AgentSafetyValveNotice(
                reason: "destructive_command",
                message: "Safety valve: command deletes files.",
                canContinueAuto: false
            )
        )
        XCTAssertEqual(kernelApproval.title, "Run code in kernel?")
        XCTAssertEqual(kernelApproval.sessionButtonTitle, "Allow kernel runs")
        XCTAssertEqual(runCellsApproval.title, "Run notebook cells?")
        XCTAssertEqual(shellApproval.title, "Run shell command?")
        XCTAssertEqual(shellApproval.sessionButtonTitle, "Allow shell (safe)")
        XCTAssertEqual(writeApproval.title, "Write workspace file?")
        XCTAssertEqual(writeApproval.sessionButtonTitle, "Allow file writes")
        XCTAssertEqual(budgetApproval.sessionButtonTitle, "Continue auto-run")
        XCTAssertNil(destructiveApproval.sessionButtonTitle)

        let runCellsCall = AgentToolCall(
            id: "tc-run",
            name: "notebook_run_cells",
            arguments: ["indices": .array([.number(2), .number(6)])],
            status: "done",
            output: nil,
            isError: false
        )
        XCTAssertEqual(runCellsCall.displayName, "Run notebook cells")
        XCTAssertEqual(runCellsCall.formattedArguments, "Cells: 2, 6")

        let runAllApproval = AgentPendingApproval(
            id: "a6",
            toolName: "notebook_run_all",
            summary: "All cells, after a kernel restart",
            arguments: [:],
            scope: .kernel
        )
        let publishApproval = AgentPendingApproval(
            id: "a7",
            toolName: "notebook_publish",
            summary: "Code: folded",
            arguments: [:],
            scope: .fileWrite
        )
        XCTAssertEqual(runAllApproval.title, "Restart and run all cells?")
        XCTAssertEqual(publishApproval.title, "Publish notebook as a page?")

        let runAllCall = AgentToolCall(
            id: "tc-run-all",
            name: "notebook_run_all",
            arguments: [:],
            status: "done",
            output: nil,
            isError: false
        )
        XCTAssertEqual(runAllCall.displayName, "Run all cells")
        XCTAssertEqual(runAllCall.formattedArguments, "All cells, after a kernel restart")

        for (name, label) in [
            ("code_check", "Check code"),
            ("code_inspect", "Inspect name"),
            ("code_complete", "Complete code"),
            ("code_definition", "Find definition"),
            ("data_query", "Query data"),
            ("reference_read", "Read reference"),
        ] {
            let call = AgentToolCall(
                id: name,
                name: name,
                arguments: [:],
                status: "done",
                output: nil,
                isError: false
            )
            XCTAssertEqual(call.displayName, label)
        }

        let publishCall = AgentToolCall(
            id: "tc-publish",
            name: "notebook_publish",
            arguments: ["code": .string("shown"), "byline": .string("3 December 2026")],
            status: "done",
            output: nil,
            isError: false
        )
        XCTAssertEqual(publishCall.displayName, "Publish notebook")
        XCTAssertEqual(publishCall.formattedArguments, "Code: shown\nByline: 3 December 2026")
        let foldedPublishCall = AgentToolCall(
            id: "tc-publish-folded",
            name: "notebook_publish",
            arguments: [:],
            status: "done",
            output: nil,
            isError: false
        )
        XCTAssertEqual(foldedPublishCall.formattedArguments, "Code: folded")

        let appendEdit = AgentPendingEdit(
            id: "e1",
            op: "insert",
            index: 3,
            cellId: nil,
            cellType: "code",
            originalSource: nil,
            proposedSource: "print(1)"
        )
        XCTAssertEqual(appendEdit.jumpIndex(cellCount: 3), 2)
        XCTAssertEqual(appendEdit.jumpIndex(cellCount: 5), 3)
        XCTAssertNil(appendEdit.jumpIndex(cellCount: 0))
        XCTAssertEqual(appendEdit.jumpIndex(cellCount: nil), 3)

        let foldEdit = AgentPendingEdit(
            id: "e2", op: "replace", index: 1, cellId: nil, cellType: "code",
            originalSource: "x = 1", proposedSource: "x = 1", collapse: true
        )
        XCTAssertEqual(foldEdit.title, "Fold code cell 1")
        let unfoldEdit = AgentPendingEdit(
            id: "e3", op: "replace", index: 2, cellId: nil, cellType: "code",
            originalSource: "y = 1", proposedSource: "y = 1", collapse: false
        )
        XCTAssertEqual(unfoldEdit.title, "Unfold code cell 2")
        let editAndFold = AgentPendingEdit(
            id: "e4", op: "replace", index: 3, cellId: nil, cellType: "code",
            originalSource: "z = 1", proposedSource: "z = 2", collapse: true
        )
        XCTAssertEqual(editAndFold.title, "Edit and fold code cell 3")
        XCTAssertEqual(appendEdit.title, "Insert code cell at 3")
        let decoded = try? JSONDecoder().decode(
            AgentPendingEdit.self,
            from: Data(#"{"id":"e5","op":"replace","index":0,"cellType":"code","originalSource":"a","proposedSource":"a","collapse":true}"#.utf8)
        )
        XCTAssertEqual(decoded?.title, "Fold code cell 0")
    }

    func testDecodesApprovalModeAndSafetyValveSnapshotFields() {
        let body: [String: Any] = [
            "enabled": true,
            "status": "running",
            "modelLabel": "Anthropic · claude-sonnet-5-5",
            "sessionAllowed": true,
            "approvalMode": "full",
            "sessionScopes": ["kernel", "shell"],
            "autoRunCount": 3,
            "maxAutoRuns": 10,
            "untrustedNotebook": true,
            "messages": [],
            "pendingApproval": [
                "id": "apr-valve",
                "toolName": "shell_run",
                "summary": "rm -rf tmp",
                "arguments": ["command": "rm -rf tmp"],
                "scope": "shell",
                "safetyValve": [
                    "reason": "destructive_command",
                    "message": "Safety valve: command deletes files.",
                    "canContinueAuto": false,
                ],
            ],
            "pendingEdits": [],
        ]
        let snapshot = AgentSnapshot(body: body)
        XCTAssertEqual(snapshot?.approvalMode, .full)
        XCTAssertEqual(snapshot?.sessionScopes, [.kernel, .shell])
        XCTAssertEqual(snapshot?.autoRunCount, 3)
        XCTAssertEqual(snapshot?.maxAutoRuns, 10)
        XCTAssertEqual(snapshot?.untrustedNotebook, true)
        XCTAssertEqual(snapshot?.pendingApproval?.scope, .shell)
        XCTAssertEqual(snapshot?.pendingApproval?.safetyValve?.reason, "destructive_command")
        XCTAssertEqual(snapshot?.pendingApproval?.safetyValve?.canContinueAuto, false)
        XCTAssertNil(snapshot?.pendingApproval?.sessionButtonTitle)
    }

    func testDecodesKernelLanguageWithAndWithoutIt() {
        let withKernel: [String: Any] = [
            "enabled": true,
            "status": "idle",
            "modelLabel": "OpenAI · gpt-5.5",
            "sessionAllowed": false,
            "kernelLanguage": "typescript",
            "messages": [],
            "pendingEdits": [],
        ]
        XCTAssertEqual(AgentSnapshot(body: withKernel)?.kernelLanguage, "typescript")

        var withoutKernel = withKernel
        withoutKernel.removeValue(forKey: "kernelLanguage")
        let decoded = AgentSnapshot(body: withoutKernel)
        XCTAssertNotNil(decoded)
        XCTAssertNil(decoded?.kernelLanguage)
    }

    func testMessageDisplayModes() {
        let userMessage = AgentMessage(
            id: "u1",
            role: "user",
            text: "  Keep **literal** `syntax`\nSecond line  \n",
            streaming: nil,
            toolCalls: nil,
            timestamp: nil
        )
        XCTAssertEqual(
            userMessage.display,
            .userPlainText("Keep **literal** `syntax`\nSecond line")
        )

        let assistantMessage = AgentMessage(
            id: "a1",
            role: "assistant",
            text: "Summary for **TypeScript**.\n\n",
            streaming: false,
            toolCalls: nil,
            timestamp: nil
        )
        XCTAssertEqual(assistantMessage.display, .assistantMarkdown("Summary for **TypeScript**.\n\n"))

        let whitespaceFinished = AgentMessage(
            id: "a2",
            role: "assistant",
            text: "  \n\t\n",
            streaming: false,
            toolCalls: nil,
            timestamp: nil
        )
        XCTAssertEqual(whitespaceFinished.display, .empty)

        let whitespaceStreaming = AgentMessage(
            id: "a3",
            role: "assistant",
            text: "  \n\n",
            streaming: true,
            toolCalls: nil,
            timestamp: nil
        )
        XCTAssertEqual(whitespaceStreaming.display, .thinking)

        let emptyStreaming = AgentMessage(
            id: "a4",
            role: "assistant",
            text: "",
            streaming: true,
            toolCalls: nil,
            timestamp: nil
        )
        XCTAssertEqual(emptyStreaming.display, .thinking)
    }
}
