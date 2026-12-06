import Foundation

nonisolated extension URL {
    /// Existence-independent canonical form for ownership and prefix checks.
    ///
    /// `resolvingSymlinksInPath()` strips a leading `/private` only when the path
    /// already exists. On a device, containers live under `/private/var` (with
    /// `/var` a symlink), so a root canonicalized before creation stayed
    /// `/private/var/…` while files created beneath it later became `/var/…`,
    /// failing every descendant check with `invalidPath`. Resolve the deepest
    /// existing ancestor instead and re-append the not-yet-created components.
    /// Symlink rejection remains with the callers' existing checks.
    var canonicalFileURL: URL {
        var existing = standardizedFileURL
        var pending = [String]()
        while existing.path != "/", !FileManager.default.fileExists(atPath: existing.path) {
            pending.append(existing.lastPathComponent)
            existing.deleteLastPathComponent()
        }
        var result = existing.resolvingSymlinksInPath()
        for component in pending.reversed() { result.appendPathComponent(component) }
        return result
    }
}
