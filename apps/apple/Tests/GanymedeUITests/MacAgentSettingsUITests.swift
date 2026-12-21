#if os(macOS)
import XCTest

/// #1203's Mac hand checks of Settings › Agent (#399) as UI tests: one
/// Model menu, with Custom… revealing and focusing a Model ID field; the
/// Approvals picker, its Pause after N auto-runs stepper and the
/// `shell_run` footer, kept across a relaunch; and the inspector's Agent tab
/// while the agent is off. The agent's key store is the UI test harness's
/// own, not the Keychain, and no test sends anything to a model.
@MainActor
final class MacAgentSettingsUITests: GanymedeUITestCase {
    // MARK: Helpers

    private static let settingsID = "com_apple_SwiftUI_Settings_window"

    private func openNotebook(keepState: Bool = false) throws {
        if !FileManager.default.fileExists(atPath: rootDir!.appendingPathComponent("alpha.ipynb").path) {
            try writeNotebook(relativePath: "alpha.ipynb", cells: [codeCell("1 + 1")])
        }
        launchApp(openPath: "alpha.ipynb", windowSize: "1000x700", keepState: keepState)
        waitForNotebookOpen(timeout: 30)
    }

    private func openAgentSettings() -> XCUIElement {
        app.typeKey(",", modifierFlags: .command)
        let window = app.windows.matching(identifier: Self.settingsID).firstMatch
        waitFor(window, timeout: 10)
        let tab = window.toolbars.buttons["Agent"].firstMatch
        waitFor(tab, timeout: 10)
        tab.click()
        return window
    }

    /// Settings › Agent's switch. The form's switches have no label of
    /// their own: the title is a text beside them, on the same row.
    private func agentSwitch(in window: XCUIElement) -> XCUIElement {
        // In the form: the window's title is "Agent" too.
        let text = window.scrollViews.staticTexts.matching(NSPredicate(format: "value == 'Agent' OR label == 'Agent'")).firstMatch
        guard text.waitForExistence(timeout: 20) else { return window.switches.matching(identifier: "no-such-switch").firstMatch }
        let row = text.frame.midY
        return window.switches.allElementsBoundByIndex.first { abs($0.frame.midY - row) < 12 }
            ?? window.switches.matching(identifier: "no-such-switch").firstMatch
    }

    private func isOn(_ toggle: XCUIElement) -> Bool {
        if let number = toggle.value as? NSNumber { return number.boolValue }
        return (toggle.value as? String) == "1"
    }

    /// Turns the agent on in Settings › Agent and waits for its form.
    private func turnAgentOn(in window: XCUIElement) {
        let toggle = agentSwitch(in: window)
        XCTAssertTrue(toggle.waitForExistence(timeout: 20), "Settings › Agent's switch")
        if !isOn(toggle) { toggle.click() }
        XCTAssertTrue(waitUntil(timeout: 10) { self.isOn(toggle) }, "The agent is on")
    }

    /// Picks `title` from the pop-up `picker`.
    private func pick(_ title: String, in picker: XCUIElement) {
        picker.click()
        let item = picker.menuItems[title].firstMatch
        waitFor(item, timeout: 5)
        item.click()
    }

    /// The form's pop-ups titled `title`: by their label, or, for one with
    /// no label of its own, by a text beside it on the same row.
    private func popUpsTitled(_ title: String, in window: XCUIElement) -> [XCUIElement] {
        let rows = window.scrollViews.staticTexts.matching(NSPredicate(format: "value == %@", title))
            .allElementsBoundByIndex.map(\.frame.midY)
        return window.popUpButtons.allElementsBoundByIndex.filter { popUp in
            popUp.label == title || rows.contains { abs(popUp.frame.midY - $0) < 12 }
        }
    }

    private func popUp(_ title: String, in window: XCUIElement) -> XCUIElement? {
        popUpsTitled(title, in: window).first
    }

    // MARK: Model

    /// #1203: with Anthropic, OpenAI or Google, Model is one menu, with no
    /// "Choose a Model" row. Custom… shows a focused Model ID field below
    /// it, and a listed model hides it again.
    func testTheModelIsOneMenuAndCustomShowsAFocusedModelID() throws {
        try openNotebook()
        let settings = openAgentSettings()
        turnAgentOn(in: settings)
        var found: XCUIElement?
        XCTAssertTrue(waitUntil(timeout: 15) { found = self.popUp("Provider", in: settings); return found != nil }, "Provider")
        let provider = try XCTUnwrap(found)

        for name in ["Anthropic", "OpenAI", "Google"] {
            pick(name, in: provider)
            XCTAssertTrue(waitUntil(timeout: 15) { self.popUpsTitled("Model", in: settings).count == 1 },
                          "\(name): one Model menu, not \(popUpsTitled("Model", in: settings).count)")
            XCTAssertFalse(settings.staticTexts.matching(NSPredicate(format: "value == 'Choose a Model' OR label == 'Choose a Model'")).firstMatch.exists, "\(name): no Choose a Model row")
        }

        let model = try XCTUnwrap(popUp("Model", in: settings), "The Model menu")
        // The text field on the row just below `menu`.
        func modelID(below menu: XCUIElement? = nil, in window: XCUIElement? = nil) -> XCUIElement? {
            let menu = menu ?? model
            return (window ?? settings).textFields.allElementsBoundByIndex.first {
                $0.frame.minY > menu.frame.maxY - 2 && $0.frame.minY < menu.frame.maxY + 40
            }
        }
        XCTAssertNil(modelID(), "No Model ID field with a listed model")
        pick("Custom…", in: model)
        XCTAssertTrue(waitUntil(timeout: 5) { modelID() != nil }, "Custom… shows Model ID below the menu")
        XCTAssertTrue(waitUntil(timeout: 5) { (modelID()?.value(forKey: "hasKeyboardFocus") as? Bool) == true },
                      "Model ID has the focus")

        model.click()
        let listed = model.menuItems.allElementsBoundByIndex.first { $0.title != "Custom…" && !$0.title.isEmpty && $0.isEnabled }
        let first = try XCTUnwrap(listed, "A listed model")
        first.click()
        XCTAssertTrue(waitUntil(timeout: 5) { modelID() == nil }, "A listed model hides Model ID")
        XCTAssertNotEqual(model.value as? String, "Custom…", "The menu leaves Custom…")

        // #1490: after a listed model (the writes are held), Custom… again
        // lifts the hold, so a custom ID typed now is kept.
        let custom = "my-custom-model-1490"
        pick("Custom…", in: model)
        XCTAssertTrue(waitUntil(timeout: 5) { modelID() != nil }, "Custom… shows Model ID again")
        XCTAssertTrue(waitUntil(timeout: 5) { (modelID()?.value(forKey: "hasKeyboardFocus") as? Bool) == true },
                      "Model ID has the focus again")
        let field = try XCTUnwrap(modelID())
        field.click()
        app.typeKey("a", modifierFlags: .command)
        app.typeText(custom)
        XCTAssertTrue(waitUntil(timeout: 5) { (modelID()?.value as? String) == custom },
                      "Model ID shows \(custom): \(modelID()?.value ?? "nil")")
        // The page saves the settings as they change.
        RunLoop.current.run(until: Date().addingTimeInterval(2))

        // Close Settings and open it again: the ID and Custom… are kept.
        app.typeKey("w", modifierFlags: .command)
        XCTAssertTrue(waitUntil(timeout: 10) { !settings.exists }, "Settings closes")
        let reopened = openAgentSettings()
        var foundModel: XCUIElement?
        XCTAssertTrue(waitUntil(timeout: 20) { foundModel = self.popUp("Model", in: reopened); return foundModel != nil },
                      "The Model menu again")
        let modelAgain = try XCTUnwrap(foundModel)
        XCTAssertTrue(waitUntil(timeout: 10) { (modelAgain.value as? String) == "Custom…" },
                      "The menu is on Custom…: \(modelAgain.value ?? "nil")")
        XCTAssertTrue(waitUntil(timeout: 10) { (modelID(below: modelAgain, in: reopened)?.value as? String) == custom },
                      "Model ID still shows \(custom)")
    }

    // MARK: Approvals

    /// #1203: Approvals offers Ask every time, Auto-run notebook and Full
    /// auto (guarded). The Pause after N auto-runs stepper is hidden in
    /// Ask and shown in the other two; the footer names the `shell_run`
    /// check. The choice is kept across a relaunch.
    func testApprovalsAndTheAutoRunLimitPersistAcrossARelaunch() throws {
        try openNotebook(keepState: true)
        var settings = openAgentSettings()
        turnAgentOn(in: settings)
        var found: XCUIElement?
        XCTAssertTrue(waitUntil(timeout: 15) { found = self.popUp("Approvals", in: settings); return found != nil }, "Approvals")
        let approvals = try XCTUnwrap(found)
        approvals.click()
        let titles = approvals.menuItems.allElementsBoundByIndex.map(\.title).filter { !$0.isEmpty }
        app.typeKey(.escape, modifierFlags: [])
        XCTAssertEqual(titles, ["Ask every time", "Auto-run notebook", "Full auto (guarded)"])

        let stepper = settings.steppers.firstMatch
        pick("Ask every time", in: approvals)
        XCTAssertTrue(waitUntil(timeout: 5) { !stepper.exists }, "No stepper in Ask")
        XCTAssertTrue(waitUntil(timeout: 5) {
            settings.staticTexts.containing(NSPredicate(format: "value CONTAINS 'shell_run'")).firstMatch.exists
        }, "The footer names the shell_run check")

        pick("Full auto (guarded)", in: approvals)
        XCTAssertTrue(stepper.waitForExistence(timeout: 5), "A stepper in Full auto")
        pick("Auto-run notebook", in: approvals)
        XCTAssertTrue(stepper.waitForExistence(timeout: 5), "A stepper in Auto-run notebook")
        let pause = settings.staticTexts.matching(NSPredicate(format: "value BEGINSWITH 'Pause after'")).firstMatch
        XCTAssertTrue(pause.waitForExistence(timeout: 5), "Pause after N auto-runs")
        let before = pause.value as? String ?? ""
        stepper.incrementArrows.firstMatch.click()
        XCTAssertTrue(waitUntil(timeout: 5) { (pause.value as? String ?? "") != before }, "The stepper changes N")
        let after = pause.value as? String ?? ""
        // The page saves the settings as they change.
        RunLoop.current.run(until: Date().addingTimeInterval(2))

        app.typeKey("q", modifierFlags: .command)
        XCTAssertTrue(app.wait(for: .notRunning, timeout: 20), "The app quits")
        try openNotebook(keepState: true)
        settings = openAgentSettings()
        var foundAgain: XCUIElement?
        XCTAssertTrue(waitUntil(timeout: 20) { foundAgain = self.popUp("Approvals", in: settings); return foundAgain != nil })
        let again = try XCTUnwrap(foundAgain)
        XCTAssertTrue(waitUntil(timeout: 10) { (again.value as? String) == "Auto-run notebook" },
                      "Approvals is still Auto-run notebook: \(again.value ?? "nil")")
        XCTAssertTrue(waitUntil(timeout: 10) {
            settings.staticTexts.matching(NSPredicate(format: "value == %@", after)).firstMatch.exists
        }, "Still \(after)")
    }

    // MARK: Agent off

    /// #1203: with the agent off, the inspector's Agent tab shows its empty
    /// state with Turn On in Settings….
    func testTheInspectorsAgentTabSaysTheAgentIsOff() throws {
        try openNotebook()
        app.typeKey("0", modifierFlags: [.command, .option])
        let inspector = element("inspector-panel")
        waitFor(inspector, timeout: 10)
        let agent = element("inspector-tab-picker").radioButtons["Agent"].firstMatch
        waitFor(agent, timeout: 10)
        agent.click()
        let turnOn = inspector.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Turn On in Settings'")).firstMatch
        XCTAssertTrue(turnOn.waitForExistence(timeout: 10), "Turn On in Settings…")
        turnOn.click()
        let settings = app.windows.matching(identifier: Self.settingsID).firstMatch
        XCTAssertTrue(settings.waitForExistence(timeout: 10), "It opens Settings")
        XCTAssertTrue(agentSwitch(in: settings).waitForExistence(timeout: 10), "on its Agent tab")
    }
}
#endif
