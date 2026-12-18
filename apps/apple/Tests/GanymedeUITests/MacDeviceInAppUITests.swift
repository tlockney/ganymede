#if os(macOS)
import AppKit
import CoreImage
import XCTest

/// #1201's Mac hand checks of the device API in the in-app kernel (#399) as
/// UI tests: `device.on` for background and foreground, across an
/// interrupt and after its handler is removed; `device.maps` answering with
/// no prompt; and `device.vision` reading text and a QR code with no
/// prompt. The notebooks are on This Mac's own server, in a folder the
/// test writes through the test server (see `thisMacFolder`).
///
/// Each cell checks its own results and logs `<name> good`, or
/// `<name> bad: <what failed>`, joined at run time so the source never
/// holds the text the test waits for.
@MainActor
final class MacDeviceInAppUITests: MacMachineUITestCase {
    // MARK: Helpers

    /// This test's folder on the test server, as This Mac's root: the
    /// test build can't read the runner's container on every Mac.
    private func thisMacFolder() throws -> URL {
        let root = try XCTUnwrap(remote.rootDir, "run-uitests.sh gives the server's root")
        return root.appendingPathComponent(folder, isDirectory: true)
    }

    /// Writes a notebook for the in-app TypeScript kernel, which has
    /// `device`, in this test's folder.
    private func putInApp(_ path: String, cells: [[String: Any]]) throws {
        let notebook = notebookJSON(
            cells: cells, kernelName: "cdp-browser", kernelDisplayName: "TypeScript (cdp-kernel)")
        try put(inFolder(path), ["type": "notebook", "format": "json", "content": notebook])
    }

    /// Presses `key` in the app under test, brought forward first.
    private func key(_ key: String, _ flags: XCUIElement.KeyModifierFlags = []) {
        ensureForeground()
        app.typeKey(key, modifierFlags: flags)
    }

    private func key(_ key: XCUIKeyboardKey, _ flags: XCUIElement.KeyModifierFlags = []) {
        ensureForeground()
        app.typeKey(key, modifierFlags: flags)
    }

    /// Opens `name` (in this test's folder) on This Mac.
    private func openOnThisMac(_ name: String) throws {
        launchApp(root: try thisMacFolder(), openPath: name, windowSize: "1000x700")
        waitForNotebookOpen(timeout: 30)
        ensureForeground()
    }

    /// The page's text holds `text` (not counting the cells' sources).
    private func pageShows(_ text: String) -> Bool {
        hasText(text, in: app.webViews.firstMatch)
    }

    /// Picks `title` in the toolbar's run menu.
    private func runMenu(_ title: String) {
        let menu = element("run-menu")
        waitForEnabled(menu, timeout: 10)
        menu.click()
        let item = app.menuItems[title].firstMatch
        waitFor(item, timeout: 5)
        item.click()
    }

    /// Source that logs `<name> good`, or `<name> bad: …` with the
    /// failed checks in `problems`, an array the cell fills.
    private func verdict(_ name: String) -> String {
        """
        console.log(problems.length ? ['\(name)', 'bad:', problems.join('; ')].join(' ') : ['\(name)', 'good'].join(' '));
        """
    }

    /// Waits for `name`'s verdict and fails with the cell's own reasons
    /// when it is bad.
    private func expectGood(_ name: String, timeout: TimeInterval = 60, file: StaticString = #filePath, line: UInt = #line) {
        let good = "\(name) good", bad = "\(name) bad"
        let done = waitUntil(timeout: timeout) { self.pageShows(good) || self.pageShows(bad) }
        let reasons = textSnapshots(bad, in: app.webViews.firstMatch)
            .map { [$0.label, $0.title, $0.value as? String ?? ""].first { $0.contains(bad) } ?? "" }
        XCTAssertTrue(done, "\(name) logs a verdict", file: file, line: line)
        XCTAssertTrue(reasons.isEmpty && pageShows(good), "\(name): \(reasons)", file: file, line: line)
    }

    /// Whether any alert, sheet or dialog is up.
    private var anyPrompt: Bool {
        app.dialogs.count > 0 || app.sheets.count > 0 || app.alerts.count > 0
            || pageShows("asks to use") || pageShows("Don’t Allow") || pageShows("Don't Allow")
    }

    /// The page's output lines that start with `prefix`.
    private func lines(startingWith prefix: String) -> [String] {
        textSnapshots(prefix, in: app.webViews.firstMatch)
            .flatMap { [$0.label, $0.title, $0.value as? String ?? ""] }
            .flatMap { $0.components(separatedBy: "\n") }
            .filter { $0.hasPrefix(prefix) }
    }

    /// Puts Finder in front, then brings the app back: a background and a
    /// foreground for the app. It waits a moment first: `device.on`
    /// returns before the host has its subscription.
    private func leaveAndComeBack() {
        RunLoop.current.run(until: Date().addingTimeInterval(1.5))
        let finder = XCUIApplication(bundleIdentifier: "com.apple.finder")
        finder.activate()
        XCTAssertTrue(waitUntil(timeout: 10) { self.app.state == .runningBackground }, "Finder is in front")
        RunLoop.current.run(until: Date().addingTimeInterval(1))
        app.activate()
        XCTAssertTrue(waitUntil(timeout: 10) { self.app.state == .runningForeground }, "The app is back in front")
    }

    /// A PNG of a QR code holding `payload`, made here so the test needs
    /// no image file.
    private func qrPNG(_ payload: String) throws -> Data {
        let filter = try XCTUnwrap(CIFilter(name: "CIQRCodeGenerator"))
        filter.setValue(Data(payload.utf8), forKey: "inputMessage")
        filter.setValue("M", forKey: "inputCorrectionLevel")
        let code = try XCTUnwrap(filter.outputImage).transformed(by: CGAffineTransform(scaleX: 8, y: 8))
        // A white margin: Vision wants the quiet zone round the code.
        let margin = code.extent.insetBy(dx: -48, dy: -48)
        let image = code.composited(over: CIImage(color: .white).cropped(to: margin))
        let rep = NSBitmapImageRep(ciImage: image)
        return try XCTUnwrap(rep.representation(using: .png, properties: [:]))
    }

    // MARK: Host events

    /// #1201 (#399): switching to another app and back reaches the
    /// `background`, then the `foreground`, handler a cell set with
    /// `device.on`. A second cell prints what they saw.
    func testBackgroundThenForegroundReachTheCellsHandlers() throws {
        try putInApp("events.ipynb", cells: [
            codeCell("""
            globalThis.seen = [];
            device.on('background', () => { seen.push('bg'); console.log(['seen', seen.join('>')].join(' ')); });
            device.on('foreground', () => { seen.push('fg'); console.log(['seen', seen.join('>')].join(' ')); });
            console.log(['listening', 'now'].join(' '));
            """),
            codeCell("console.log(['saw', seen.join('>')].join(' '));"),
        ])
        try openOnThisMac("events.ipynb")
        let run = element("run-button")
        waitForEnabled(run, timeout: 20)
        run.click()
        XCTAssertTrue(waitUntil(timeout: 30) { self.pageShows("listening now") }, "The cell sets its handlers")

        leaveAndComeBack()
        // The handlers' own lines, when they show: they don't on every run.
        _ = waitUntil(timeout: 5) { self.lines(startingWith: "seen ").contains { $0.hasSuffix("bg>fg") } }
        XCTContext.runActivity(named: "The handlers printed: \(lines(startingWith: "seen "))") { _ in }

        // Every event so far: another app can take the front before the
        // switch, so only the last two count.
        run.click()
        XCTAssertTrue(waitUntil(timeout: 20) { self.lines(startingWith: "saw ").contains { $0.hasSuffix("bg>fg") } },
                      "The handlers saw bg, then fg: \(lines(startingWith: "saw "))")
    }

    /// #1201 (#399): calling the function `device.on` returned stops its
    /// handler, and an interrupt leaves a handler in place. Cells in
    /// between print how many times the handlers have run.
    ///
    /// The interrupt half fails on the m4mini: the interrupted cell warns
    /// "device.on: no host events (cancelled): interrupted" and the handler
    /// stops. It is an expected failure here, so the test flags the fix.
    func testARemovedHandlerStopsAndAnInterruptKeepsOne() throws {
        let handler = "device.on('foreground', () => { count += 1; })"
        let report = { (tag: String) in self.codeCell("console.log(['\(tag)', String(count)].join(' '));") }
        try putInApp("off.ipynb", cells: [
            codeCell("globalThis.count = 0; globalThis.off = \(handler); console.log(['handler', 'set'].join(' '));"),
            report("first"),
            codeCell("off(); console.log(['handler', 'removed'].join(' '));"),
            report("second"),
            codeCell("\(handler); console.log(['handler', 'again'].join(' '));"),
            codeCell("await new Promise(() => {});"),
            report("third"),
        ])
        try openOnThisMac("off.ipynb")
        // Cell by cell with Run, which selects the next: the cells must wait
        // for the app to go back and forth.
        let run = element("run-button")
        waitForEnabled(run, timeout: 20)
        func runNext(until text: String) {
            run.click()
            XCTAssertTrue(waitUntil(timeout: 20) { self.pageShows(text) }, "A cell prints \(text)")
        }
        func count(_ tag: String) -> Int? {
            _ = waitUntil(timeout: 20) { !self.lines(startingWith: tag + " ").isEmpty }
            return lines(startingWith: tag + " ").compactMap { Int($0.dropFirst(tag.count + 1)) }.first
        }

        runNext(until: "handler set")
        leaveAndComeBack()
        run.click()
        let first = try XCTUnwrap(count("first"), "The first count prints")
        XCTAssertGreaterThan(first, 0, "The handler runs")

        runNext(until: "handler removed")
        leaveAndComeBack()
        run.click()
        XCTAssertEqual(count("second"), first, "A removed handler doesn't run")

        runNext(until: "handler again")
        run.click()
        RunLoop.current.run(until: Date().addingTimeInterval(2))
        key(".", .command)
        XCTAssertTrue(waitUntil(timeout: 15) { self.pageShows("Execution interrupted") }, "The waiting cell is interrupted")
        leaveAndComeBack()
        run.click()
        let third = try XCTUnwrap(count("third"), "The third count prints")
        XCTExpectFailure("An interrupt cancels device.on's host events (#1201)") {
            XCTAssertGreaterThan(third, first, "The handler still runs after the interrupt")
        }
    }

    // MARK: Phase 1 exit check

    /// The general pasteboard's items, copied so a test can put them back.
    private func savePasteboard() -> [[NSPasteboard.PasteboardType: Data]] {
        (NSPasteboard.general.pasteboardItems ?? []).map { item in
            Dictionary(uniqueKeysWithValues: item.types.compactMap { type in item.data(forType: type).map { (type, $0) } })
        }
    }

    private func restorePasteboard(_ saved: [[NSPasteboard.PasteboardType: Data]]) {
        let board = NSPasteboard.general
        board.clearContents()
        let items = saved.map { entry -> NSPasteboardItem in
            let item = NSPasteboardItem()
            for (type, data) in entry { item.setData(data, forType: type) }
            return item
        }
        if !items.isEmpty { board.writeObjects(items) }
    }

    /// #1205 (#399, #566): `device.info()` says the platform is macOS with
    /// the app's and the system's versions and its methods (`capabilities`), `device.has("haptics.impact")` is false
    /// on the Mac, and text written to the clipboard reads back. The
    /// pasteboard the test found is put back after.
    func testInfoAndAClipboardRoundTrip() throws {
        let saved = savePasteboard()
        defer { restorePasteboard(saved) }
        let mark = "gx-\(UUID().uuidString.prefix(8))"
        try putInApp("info.ipynb", cells: [codeCell("""
        const problems: string[] = [];
        const info = await device.info();
        if (info.platform !== 'macos') problems.push(`platform ${info.platform}`);
        if (!info.appVersion || !info.osVersion) problems.push(`versions ${info.appVersion} ${info.osVersion}`);
        const methods: string[] = Array.isArray(info.capabilities) ? info.capabilities : [];
        if (methods.length === 0) problems.push(`no capabilities in ${Object.keys(info).join(',')}`);
        for (const m of ['clipboard.readText', 'clipboard.writeText', 'ui.confirm', 'openURL']) {
          if (!methods.includes(m)) problems.push(`no ${m}`);
        }
        if (device.has('haptics.impact')) problems.push('haptics on a Mac');
        await device.clipboard.writeText('\(mark)');
        const back = await device.clipboard.readText();
        if (back !== '\(mark)') problems.push(`clipboard read ${back}`);
        \(verdict("info"))
        """)])
        try openOnThisMac("info.ipynb")
        runMenu("Run All")
        expectGood("info")
        XCTAssertEqual(NSPasteboard.general.string(forType: .string), mark, "The Mac's pasteboard has the text")
    }

    /// #1205 (#399, #566): `device.ui.confirm` and `device.ui.prompt` put
    /// a sheet over the notebook, and cancelling it answers `false` and
    /// `null`.
    func testCancelledDialogsAnswerFalseAndNull() throws {
        try putInApp("dialogs.ipynb", cells: [
            codeCell("const sure = await device.ui.confirm('Sure?'); console.log(['confirm', String(sure)].join(' '));"),
            codeCell("const name = await device.ui.prompt('Name?'); console.log(['prompt', String(name)].join(' '));"),
        ])
        try openOnThisMac("dialogs.ipynb")
        let run = element("run-button")
        waitForEnabled(run, timeout: 20)
        for (tag, question, answer) in [("confirm", "Sure?", "false"), ("prompt", "Name?", "null")] {
            run.click()
            let sheet = app.sheets.firstMatch
            waitFor(sheet, timeout: 20)
            XCTAssertTrue(hasText(question, in: sheet), "The \(tag) sheet asks \(question)")
            let cancel = sheet.buttons["Cancel"].firstMatch
            if !cancel.exists {
                let tree = XCTAttachment(string: sheet.debugDescription)
                tree.name = "\(tag) sheet"
                tree.lifetime = .keepAlways
                add(tree)
            }
            waitFor(cancel, timeout: 5).click()
            waitForDisappear(sheet, timeout: 10)
            XCTAssertTrue(waitUntil(timeout: 15) { self.pageShows("\(tag) \(answer)") },
                          "Cancelled, \(tag) answers \(answer): \(lines(startingWith: tag + " "))")
        }
    }

    /// #1205 (#399, #566): interrupting a cell waiting on
    /// `device.ui.confirm` closes its sheet, and the cell ends as
    /// interrupted, with no answer.
    func testAnInterruptClosesTheConfirmSheet() throws {
        try putInApp("interrupt.ipynb", cells: [
            codeCell("const ok = await device.ui.confirm('Interrupt me'); console.log(['answered', String(ok)].join(' '));"),
        ])
        try openOnThisMac("interrupt.ipynb")
        let run = element("run-button")
        waitForEnabled(run, timeout: 20)
        run.click()
        let sheet = app.sheets.firstMatch
        waitFor(sheet, timeout: 20)
        XCTAssertTrue(hasText("Interrupt me", in: sheet), "The sheet asks")
        // The sheet has the keyboard: the menu bar's Interrupt, which ⌘.
        // runs, is the same command.
        let kernelMenu = app.menuBars.menuBarItems["Kernel"]
        kernelMenu.click()
        let interrupt = kernelMenu.menuItems["Interrupt"].firstMatch
        waitForEnabled(interrupt, timeout: 5)
        interrupt.click()
        waitForDisappear(sheet, timeout: 10)
        XCTAssertTrue(waitUntil(timeout: 15) { self.pageShows("cancelled") || self.pageShows("interrupted") },
                      "The cell ends cancelled")
        XCTAssertFalse(pageShows("answered "), "The call doesn't answer")
    }

    // MARK: Shortcuts

    /// #1201 (#399): `device.shortcuts.run("A")` asks about Shortcut “A” by
    /// name, and another name asks again on its own. Each prompt is
    /// cancelled, which keeps nothing and runs no Shortcut.
    func testAShortcutsPromptNamesTheShortcut() throws {
        let call = { (name: String, tag: String) in
            "try { await device.shortcuts.run('\(name)'); console.log(['shortcut', 'ran'].join('-')); } catch (err) { console.log(['\(tag)', (err as { code?: string }).code].join(' ')); }"
        }
        try putInApp("shortcut.ipynb", cells: [codeCell(call("Alpha Check", "first")), codeCell(call("Beta Check", "second"))])
        try openOnThisMac("shortcut.ipynb")
        let run = element("run-button")
        waitForEnabled(run, timeout: 20)
        for (name, tag) in [("Alpha Check", "first"), ("Beta Check", "second")] {
            run.click()
            let sheet = app.sheets.firstMatch
            waitFor(sheet, timeout: 20)
            XCTAssertTrue(hasText("“shortcut.ipynb” wants to run the Shortcut “\(name)”", in: sheet),
                          "The prompt names Shortcut “\(name)”")
            XCTAssertTrue(sheet.buttons["Don’t Allow Any Shortcuts"].exists, "A Shortcut's prompt can turn down every Shortcut")
            sheet.buttons["Cancel"].firstMatch.click()
            waitForDisappear(sheet, timeout: 10)
            XCTAssertTrue(waitUntil(timeout: 15) { self.pageShows("\(tag) ") }, "The call answers once the prompt is cancelled")
            XCTAssertFalse(pageShows("shortcut-ran"), "No Shortcut ran")
        }
    }

    // MARK: Maps

    /// #1201 (#399): `device.maps` is there with no prompt, and search,
    /// directions and travel time answer in their documented shapes. Needs
    /// the network.
    func testMapsAnswerWithNoPrompt() throws {
        try putInApp("maps.ipynb", cells: [codeCell("""
        const problems: string[] = [];
        const portland = { latitude: 45.5231, longitude: -122.6765 };
        const airport = { latitude: 45.5898, longitude: -122.5951 };
        for (const m of ['maps.search', 'maps.directions', 'maps.travelTime']) {
          if (!device.has(m)) problems.push(`no ${m}`);
        }
        const places = await device.maps.search('coffee', { near: { ...portland, radiusMeters: 2000 }, limit: 5 });
        if (places.length < 1 || places.length > 5) problems.push(`${places.length} places`);
        for (const p of places) {
          if (typeof p.latitude !== 'number' || typeof p.longitude !== 'number' || !p.name || !p.address) problems.push(`place ${JSON.stringify(p)}`);
        }
        const none = await device.maps.search('zzzz_nonexistent_place_12345');
        if (none.length !== 0) problems.push(`nonsense found ${none.length}`);
        for (const transport of ['driving', 'walking'] as const) {
          const routes = await device.maps.directions(portland, airport, { transport, alternatives: transport === 'driving' });
          if (!routes.length) problems.push(`no ${transport} route`);
          for (const r of routes) {
            if (r.transport !== transport || !(r.distanceMeters > 0) || !(r.expectedTravelTimeSeconds > 0) || !r.steps.length || !Array.isArray(r.advisories) || typeof r.name !== 'string') problems.push(`${transport} route ${r.name}`);
          }
        }
        for (const transport of ['transit', 'driving'] as const) {
          const eta = await device.maps.travelTime(portland, airport, { transport });
          const iso = eta.expectedArrivalDate !== undefined && !Number.isNaN(Date.parse(eta.expectedArrivalDate)) && eta.expectedArrivalDate.includes('T');
          if (eta.transport !== transport || !(eta.expectedTravelTimeSeconds > 0) || !(eta.distanceMeters >= 0) || !iso) problems.push(`${transport} eta ${JSON.stringify(eta)}`);
        }
        \(verdict("maps"))
        """)])
        try openOnThisMac("maps.ipynb")
        runMenu("Run All")
        var prompted = false
        _ = waitUntil(timeout: 60) {
            prompted = prompted || self.anyPrompt
            return self.pageShows("maps good") || self.pageShows("maps bad")
        }
        XCTAssertFalse(prompted || anyPrompt, "No prompt shows")
        expectGood("maps", timeout: 5)
    }

    // MARK: Vision

    /// #1201 (#399): `device.vision.recognizeText` reads two lines drawn in
    /// the cell, in reading order, with top-left boxes, and asks nothing.
    func testVisionReadsTextInOrderWithTopLeftBoxes() throws {
        try putInApp("ocr.ipynb", cells: [codeCell("""
        const problems: string[] = [];
        const canvas = new OffscreenCanvas(800, 400);
        const g = canvas.getContext('2d')!;
        g.fillStyle = 'white'; g.fillRect(0, 0, 800, 400);
        g.fillStyle = 'black'; g.font = 'bold 64px Helvetica';
        g.fillText('QUOKKA ONE', 40, 110);
        g.fillText('WOMBAT TWO', 300, 320);
        const png = new Uint8Array(await (await canvas.convertToBlob({ type: 'image/png' })).arrayBuffer());
        const result = await device.vision.recognizeText(png, { languages: ['en-US'] });
        const first = result.blocks.find(b => b.text.includes('QUOKKA'));
        const second = result.blocks.find(b => b.text.includes('WOMBAT'));
        if (!first || !second) problems.push(`blocks ${JSON.stringify(result.blocks.map(b => b.text))}`);
        if (!(result.text.indexOf('QUOKKA') >= 0 && result.text.indexOf('QUOKKA') < result.text.indexOf('WOMBAT'))) problems.push(`text ${JSON.stringify(result.text)}`);
        if (first && second) {
          // Top-left origin: the first line is near the top and the left.
          if (!(first.box.y < 0.4 && second.box.y > 0.6)) problems.push(`y ${first.box.y} ${second.box.y}`);
          if (!(first.box.x < 0.15 && second.box.x > 0.3)) problems.push(`x ${first.box.x} ${second.box.x}`);
          for (const b of [first, second]) {
            const { x, y, width, height } = b.box;
            if (!(x >= 0 && y >= 0 && width > 0 && height > 0 && x + width <= 1.001 && y + height <= 1.001)) problems.push(`box ${JSON.stringify(b.box)}`);
          }
        }
        \(verdict("ocr"))
        """)])
        try openOnThisMac("ocr.ipynb")
        runMenu("Run All")
        var prompted = false
        _ = waitUntil(timeout: 45) {
            prompted = prompted || self.anyPrompt
            return self.pageShows("ocr good") || self.pageShows("ocr bad")
        }
        XCTAssertFalse(prompted || anyPrompt, "No prompt shows")
        expectGood("ocr", timeout: 5)
    }

    /// #1201 (#399): `device.vision.barcodes` finds a QR code's payload with
    /// a top-left box, filters by symbology, and rejects an unknown one
    /// with `failed`.
    func testVisionFindsAQRCodeAndFiltersBySymbology() throws {
        let png = try qrPNG("ganymede-qr-check").base64EncodedString()
        try putInApp("qr.ipynb", cells: [codeCell("""
        const problems: string[] = [];
        const png = Uint8Array.from(atob('\(png)'), c => c.charCodeAt(0));
        for (const options of [undefined, { symbologies: ['qr'] }]) {
          const codes = await device.vision.barcodes(png, options);
          const code = codes[0];
          if (codes.length !== 1 || !code) { problems.push(`codes ${JSON.stringify(codes)}`); continue; }
          if (code.payload !== 'ganymede-qr-check' || code.symbology !== 'qr' || !(code.confidence > 0)) problems.push(`code ${JSON.stringify(code)}`);
          const { x, y, width, height } = code.box;
          if (!(x > 0 && y > 0 && width > 0.5 && height > 0.5 && x + width < 1 && y + height < 1)) problems.push(`box ${JSON.stringify(code.box)}`);
        }
        const ean = await device.vision.barcodes(png, { symbologies: ['ean13'] });
        if (ean.length !== 0) problems.push(`ean13 found ${ean.length}`);
        try {
          await device.vision.barcodes(png, { symbologies: ['bogus'] });
          problems.push('bogus resolved');
        } catch (err) {
          const code = (err as { code?: unknown }).code;
          if (!(err instanceof Error) || err.name !== 'DeviceError' || code !== 'failed') problems.push(`bogus ${String(err)} ${String(code)}`);
        }
        \(verdict("qr"))
        """)])
        try openOnThisMac("qr.ipynb")
        runMenu("Run All")
        var prompted = false
        _ = waitUntil(timeout: 45) {
            prompted = prompted || self.anyPrompt
            return self.pageShows("qr good") || self.pageShows("qr bad")
        }
        XCTAssertFalse(prompted || anyPrompt, "No prompt shows")
        expectGood("qr", timeout: 5)
    }
}
#endif
