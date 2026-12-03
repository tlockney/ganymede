import XCTest

/// Splitting a tool call's arguments into the code it runs and the JSON of
/// everything else, for the tool cards and approval card (#1139).
final class AgentToolCodeTests: XCTestCase {
    func testKernelExecuteUsesTheNotebookLanguage() throws {
        let split = try XCTUnwrap(
            AgentToolCodeArguments.split(
                name: "kernel_execute",
                arguments: ["code": .string("const x = 1;"), "timeout": .number(30)],
                kernelLanguage: "typescript"
            )
        )
        XCTAssertEqual(split.key, "code")
        XCTAssertEqual(split.code, "const x = 1;")
        XCTAssertEqual(split.language, "typescript")
        XCTAssertEqual(split.rest, "{\n  \"timeout\" : 30\n}")
        XCTAssertFalse(split.rest.contains("\"code\""))
    }

    func testKernelExecuteWithoutALanguageStaysPlain() throws {
        let split = try XCTUnwrap(
            AgentToolCodeArguments.split(
                name: "kernel_execute",
                arguments: ["code": .string("x")],
                kernelLanguage: nil
            )
        )
        XCTAssertNil(split.language)
        XCTAssertEqual(split.rest, "")

        let empty = try XCTUnwrap(
            AgentToolCodeArguments.split(
                name: "kernel_execute",
                arguments: ["code": .string("x")],
                kernelLanguage: ""
            )
        )
        XCTAssertNil(empty.language)
    }

    func testEmptyCodeIsNotACodeBlockYet() {
        // A kernel_execute call whose arguments are still streaming.
        XCTAssertNil(
            AgentToolCodeArguments.split(
                name: "kernel_execute",
                arguments: ["code": .string("")],
                kernelLanguage: "python"
            )
        )
    }

    func testShellRunCommandsAreBash() throws {
        let split = try XCTUnwrap(
            AgentToolCodeArguments.split(
                name: "shell_run",
                arguments: [
                    "command": .string("npm test"),
                    "cwd": .string("src"),
                ],
                kernelLanguage: "python"
            )
        )
        XCTAssertEqual(split.key, "command")
        XCTAssertEqual(split.code, "npm test")
        XCTAssertEqual(split.language, "bash")
        XCTAssertEqual(split.rest, "{\n  \"cwd\" : \"src\"\n}")
    }

    func testOtherToolsAndMissingCodeHaveNoBlock() {
        XCTAssertNil(
            AgentToolCodeArguments.split(
                name: "notebook_read",
                arguments: ["path": .string("a.ipynb")],
                kernelLanguage: "python"
            )
        )
        XCTAssertNil(
            AgentToolCodeArguments.split(
                name: "kernel_execute",
                arguments: ["timeout": .number(5)],
                kernelLanguage: "python"
            )
        )
    }

    /// A card keeps the language its call ran in after the kernel changes;
    /// calls from before #1146 follow the current kernel (#1146).
    func testKernelExecuteCardUsesTheLanguageItRanIn() throws {
        let body: [String: Any] = [
            "enabled": true,
            "status": "idle",
            "modelLabel": "OpenAI · gpt-5.5",
            "sessionAllowed": false,
            "kernelLanguage": "typescript",
            "messages": [
                [
                    "id": "a1",
                    "role": "assistant",
                    "text": "",
                    "toolCalls": [
                        [
                            "id": "tc-then",
                            "name": "kernel_execute",
                            "arguments": ["code": "print(1)"],
                            "status": "done",
                            "language": "python",
                        ],
                        [
                            "id": "tc-old",
                            "name": "kernel_execute",
                            "arguments": ["code": "const y = 2"],
                            "status": "done",
                        ],
                        [
                            "id": "tc-empty",
                            "name": "kernel_execute",
                            "arguments": ["code": "const z = 3"],
                            "status": "done",
                            "language": "",
                        ],
                    ],
                ],
            ],
            "pendingEdits": [],
        ]
        let snapshot = try XCTUnwrap(AgentSnapshot(body: body))
        let calls = try XCTUnwrap(snapshot.messages.first?.toolCalls)
        XCTAssertEqual(calls.map(\.language), ["python", nil, ""])

        let then = try XCTUnwrap(AgentToolCodeArguments.split(call: calls[0], kernelLanguage: snapshot.kernelLanguage))
        XCTAssertEqual(then.language, "python")
        XCTAssertEqual(then.code, "print(1)")
        let old = try XCTUnwrap(AgentToolCodeArguments.split(call: calls[1], kernelLanguage: snapshot.kernelLanguage))
        XCTAssertEqual(old.language, "typescript")
        let empty = try XCTUnwrap(AgentToolCodeArguments.split(call: calls[2], kernelLanguage: snapshot.kernelLanguage))
        XCTAssertEqual(empty.language, "typescript")

        // shell_run stays Bash whatever a call records.
        let shell = AgentToolCall(
            id: "tc-sh",
            name: "shell_run",
            arguments: ["command": .string("ls")],
            status: "done",
            output: nil,
            isError: nil,
            language: "python"
        )
        XCTAssertEqual(AgentToolCodeArguments.split(call: shell, kernelLanguage: nil)?.language, "bash")
    }
}
