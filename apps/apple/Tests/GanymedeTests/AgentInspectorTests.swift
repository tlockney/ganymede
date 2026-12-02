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
            id: "a1", toolName: "kernel_execute", summary: "1+1", arguments: [:]
        )
        let shellApproval = AgentPendingApproval(
            id: "a2", toolName: "shell_run", summary: "ls", arguments: [:]
        )
        let writeApproval = AgentPendingApproval(
            id: "a3", toolName: "file_write", summary: "notes.txt (5 chars)", arguments: [:]
        )
        XCTAssertEqual(kernelApproval.title, "Run code in kernel?")
        XCTAssertEqual(shellApproval.title, "Run shell command?")
        XCTAssertEqual(writeApproval.title, "Write workspace file?")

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
