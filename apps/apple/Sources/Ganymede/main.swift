import Foundation
import SwiftUI

#if os(macOS)
// Headless `--service-control <action>` entry path (#1090, #1092): runs before
// AppKit or SwiftUI initializes so the nested `GanymedeMenuBar.app` helper can
// query or toggle `Ganymede.app`'s bundled `SMAppService` LaunchAgents with
// zero Dock bounce and zero GUI window.
if let parsed = ServiceControlCLI.parse(arguments: CommandLine.arguments) {
    let result = ServiceControlCLI.execute(parsed, readConfig: {
        let settings = SharedConfig.readOnlySettings(defaults: .standard)
        return ServiceControlConfigSummary(
            mcpMode: settings.mcpMode,
            tailnetShare: UserDefaults.standard.bool(forKey: AppTailnet.shareKey)
        )
    })
    let output = ServiceControlCLI.encode(result.response)
    try? FileHandle.standardOutput.write(contentsOf: output)
    fflush(stdout)
    exit(result.exitCode)
}
#endif

#if os(macOS)
// Before AppKit starts, which reads it to decide whether to keep the windows
// (#1224). Not under UI tests, which share the app's defaults with an
// installed app and pass the flag as a launch argument instead.
if !UITestHarness.isActive {
    ReopenWindows.keepWindows(in: .standard)
}
#endif

GanymedeApp.main()
