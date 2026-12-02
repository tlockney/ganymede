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
}
