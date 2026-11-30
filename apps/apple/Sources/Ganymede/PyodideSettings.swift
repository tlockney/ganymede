import Foundation
import SwiftUI
import WebKit

/// Settings for the in-app Pyodide Python kernel (#292, #294).
///
/// Controls whether `%pip` and `micropip` may download unbundled packages from
/// PyPI and the Pyodide package index. On by default: nothing is fetched at
/// kernel start or when importing bundled packages (`numpy`, `pandas`,
/// `matplotlib`, `ipywidgets`).
///
/// `AppKernels` passes this value on each `python` kernel start; notebook pages
/// also receive `window.ganymedePyodideInstallPackages` before load so the web
/// UI knows the Apple app owns the setting.
enum PyodideSettings {
    static let installPackagesKey = "pyodideInstallPackages"

    /// Exact toggle label shared with the web app and Pyodide error messages (#294).
    static let installPackagesLabel = "Install Python packages from the internet"

    static func allowPackageInstalls(defaults: UserDefaults = UITestHarness.defaults) -> Bool {
        guard defaults.object(forKey: installPackagesKey) != nil else { return true }
        return defaults.bool(forKey: installPackagesKey)
    }

    static func setAllowPackageInstalls(
        _ allowed: Bool,
        defaults: UserDefaults = UITestHarness.defaults
    ) {
        defaults.set(allowed, forKey: installPackagesKey)
        NotificationCenter.default.post(name: .pyodideSettingsChanged, object: nil)
    }

    static func pageScriptSource(allowPackageInstalls: Bool) -> String {
        "window.ganymedePyodideInstallPackages = \(allowPackageInstalls ? "true" : "false");"
    }

    static func updateScript(defaults: UserDefaults = UITestHarness.defaults) -> String {
        pageScriptSource(allowPackageInstalls: allowPackageInstalls(defaults: defaults))
    }

    @MainActor
    static func pageScript(defaults: UserDefaults = UITestHarness.defaults) -> WKUserScript {
        WKUserScript(
            source: pageScriptSource(allowPackageInstalls: allowPackageInstalls(defaults: defaults)),
            injectionTime: .atDocumentStart,
            forMainFrameOnly: true
        )
    }
}

extension Notification.Name {
    /// The in-app Pyodide package-install setting changed (`PyodideSettings`).
    static let pyodideSettingsChanged = Notification.Name("GanymedePyodideSettingsChanged")
}

/// Calls `changed` on the main actor when `PyodideSettings` changes, until released.
@MainActor
func observePyodideSettings(_ changed: @escaping @MainActor () -> Void) -> PyodideSettingsObserver {
    PyodideSettingsObserver(
        NotificationCenter.default.addObserver(
            forName: .pyodideSettingsChanged, object: nil, queue: .main
        ) { _ in
            Task { @MainActor in changed() }
        }
    )
}

/// Self-unregistering `.pyodideSettingsChanged` observer token.
final class PyodideSettingsObserver {
    private let token: NSObjectProtocol

    init(_ token: NSObjectProtocol) {
        self.token = token
    }

    deinit {
        NotificationCenter.default.removeObserver(token)
    }
}

/// Settings section for the in-app Pyodide Python kernel, shown in
/// Settings › Kernels on macOS and Settings on iPad/iPhone (#292, #294).
struct PyodideSettingsSection: View {
    @AppStorage(PyodideSettings.installPackagesKey, store: UITestHarness.defaults)
    private var installPackages = true

    var body: some View {
        Section {
            Toggle(PyodideSettings.installPackagesLabel, isOn: $installPackages)
                .onChange(of: installPackages) { _, _ in
                    NotificationCenter.default.post(name: .pyodideSettingsChanged, object: nil)
                }
        } header: {
            Text("Python (Pyodide)")
        } footer: {
            Text("Allows %pip and micropip in the in-app Python kernel to download packages that are not bundled with Ganymede. Bundled packages (numpy, pandas, matplotlib, ipywidgets) always work offline. Restart running Python kernels for changes to take effect.")
        }
    }
}
