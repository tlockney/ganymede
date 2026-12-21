#if os(macOS)
import AppKit
import SwiftUI
import XCTest

/// The agent inspector's transcript lays out a streaming turn without AppKit
/// throwing "more Update Constraints in Window passes than there are views
/// in the window" (#1515).
@MainActor
final class AgentTranscriptLayoutTests: XCTestCase {
    func testStreamingTranscriptLaysOutThroughRepeatedPasses() {
        let page = PageModel()
        var state = PageState()
        state.path = "New.ipynb"
        page.update(state)
        XCTAssertTrue(page.state.hasNotebook)

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 340, height: 520),
            styleMask: [.titled, .closable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let host = NSHostingView(rootView: AgentInspectorView(page: page, agent: page.agent))
        window.contentView = host
        window.orderFront(nil)

        // An agent building a new notebook: a reply that grows a chunk at a
        // time (heading, list, table, fence), tool calls that land, and
        // proposed cell edits piling up, while the window changes width.
        let chunks = [
            "## Plan\n\n",
            "I'll create a notebook that loads the data and charts it.\n\n",
            "- Load the CSV\n- Clean the columns\n- Plot the totals\n\n",
            "| Cell | Kind | What |\n|---|---|---|\n",
            "| 0 | markdown | Title |\n| 1 | code | Load |\n| 2 | code | Plot |\n\n",
            "```ts\nconst rows = await load('data.csv');\nconsole.log(rows.length);\n```\n\n",
            "Done. Accept the edits to add the cells.",
        ]
        var text = ""
        var calls: [AgentToolCall] = []
        var edits: [AgentPendingEdit] = []
        for step in 0..<(chunks.count * 4) {
            let chunk = chunks[step % chunks.count]
            text += chunk
            if step % 3 == 0 {
                calls.append(AgentToolCall(
                    id: "call-\(step)",
                    name: "notebook_edit",
                    arguments: [
                        "op": .string("insert"),
                        "index": .number(Double(calls.count)),
                        "source": .string(String(repeating: "const x = \(step);\n", count: step % 5 + 1)),
                    ],
                    status: step % 2 == 0 ? "running" : "done",
                    output: step % 2 == 0 ? nil : "Proposed",
                    isError: false
                ))
                edits.append(AgentPendingEdit(
                    id: "edit-\(step)",
                    op: "insert",
                    index: edits.count,
                    cellId: nil,
                    cellType: step % 2 == 0 ? "code" : "markdown",
                    originalSource: nil,
                    proposedSource: String(repeating: "line \(step)\n", count: step % 7 + 1)
                ))
            }
            let messages = [
                AgentMessage(
                    id: "u1", role: "user", text: "Create a new notebook that charts data.csv",
                    streaming: false, toolCalls: nil, timestamp: 1
                ),
                AgentMessage(
                    id: "a1", role: "assistant", text: text,
                    streaming: true, toolCalls: calls, timestamp: 2
                ),
            ]
            page.updateAgent(AgentSnapshot(
                enabled: true,
                status: "running",
                messages: messages,
                pendingEdits: edits,
                kernelLanguage: "typescript",
                modelLabel: "Test"
            ))
            let width: CGFloat = step % 2 == 0 ? 340 : 300
            window.setContentSize(NSSize(width: width, height: 520))
            host.layoutSubtreeIfNeeded()
            RunLoop.current.run(until: Date().addingTimeInterval(0.02))
        }

        XCTAssertEqual(page.agent.snapshot?.pendingEdits.count, edits.count)
    }
}
#endif
