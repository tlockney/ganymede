import DeviceBridge

/// The namespaces the share extension can use without the app: the ledger,
/// shared through the App Group, and the permissioned or stateless ones that
/// need no window. No notifications, folders or host events.
enum ShareBridge {
    @MainActor
    static func make(ledgerStore: LedgerStore? = nil, secrets: SharedSecrets? = nil) -> DeviceBridge {
        let bridge = DeviceBridge(ledger: PermissionLedger(store: ledgerStore ?? AppGroup.ledgerStore()))
        bridge.addLocation()
        bridge.addMaps()
        bridge.addMotion()
        bridge.addContacts()
        bridge.addReminders()
        bridge.addCalendar()
        bridge.addVision()
        bridge.addSecrets(secrets ?? AppGroup.sharedSecrets())
        return bridge
    }
}
