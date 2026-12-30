import Foundation

enum LegacyBrandMigration {
    private static let migratedFlagKey = "spotTransMigratedFromPressTransV1"
    private static let legacyBundleID = "com.presstrans.mac"

    static func migrateIfNeeded() {
        migrateUserDefaults()
        migrateApplicationSupport()
    }

    private static func migrateUserDefaults() {
        let defaults = UserDefaults.standard
        guard !defaults.bool(forKey: migratedFlagKey) else { return }
        if let legacyDomain = UserDefaults(suiteName: legacyBundleID)?.persistentDomain(forName: legacyBundleID) {
            for (key, value) in legacyDomain where defaults.object(forKey: key) == nil {
                defaults.set(value, forKey: key)
            }
        }
        defaults.set(true, forKey: migratedFlagKey)
    }

    private static func migrateApplicationSupport() {
        let fm = FileManager.default
        guard let appSupport = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else { return }
        let legacyDir = appSupport.appendingPathComponent("PressTrans", isDirectory: true)
        guard fm.fileExists(atPath: legacyDir.path) else { return }
        let newDir = appSupport.appendingPathComponent("SpotTrans", isDirectory: true)
        do {
            try fm.createDirectory(at: newDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: newDir.path)
        } catch {
            return
        }

        for filename in ["provider.json", "favorites.sqlite", "usage.sqlite"] {
            let src = legacyDir.appendingPathComponent(filename)
            let dst = newDir.appendingPathComponent(filename)
            guard fm.fileExists(atPath: src.path), !fm.fileExists(atPath: dst.path) else { continue }
            do {
                try fm.copyItem(at: src, to: dst)
                if filename == "provider.json" {
                    try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: dst.path)
                }
            } catch {
                // Best-effort non-destructive migration; skip if locked or unreadable.
            }
        }
    }
}
