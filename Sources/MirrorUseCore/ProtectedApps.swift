import Foundation

/// Apps no agent may read or operate through MirrorUse, whatever it asks.
///
/// The list is built in on purpose: there is no socket method or setting that changes it, so an agent can't
/// unlock it. It covers MirrorUse itself (its Resume and Stop controls), the places where an agent could
/// approve its own permissions or run shell commands (agent apps, terminals, editors with terminals), where
/// secrets live, and the system's security and network controls.
public enum ProtectedApps {
    public static let bundleIDs: Set<String> = [
        // MirrorUse itself
        MirrorUseVersion.hostBundleIdentifier,
        // System security, secrets and processes
        "com.apple.systempreferences", "com.apple.keychainaccess", "com.apple.Passwords",
        "com.apple.SecurityAgent", "com.apple.LocalAuthentication.UIAgent", "com.apple.coreautha",
        "com.apple.ActivityMonitor", "com.apple.ScriptEditor2", "com.apple.Automator", "com.apple.shortcuts",
        // Password managers
        "com.1password.1password", "com.agilebits.onepassword7", "com.bitwarden.desktop",
        // Terminals
        "com.apple.Terminal", "com.googlecode.iterm2", "com.mitchellh.ghostty", "dev.warp.Warp-Stable",
        "net.kovidgoyal.kitty", "org.alacritty", "io.alacritty",
        // Agent apps and editors with built-in terminals or agent approval prompts
        "com.anthropic.claudefordesktop", "com.openai.codex", "com.openai.chat", "com.google.antigravity",
        "com.todesktop.230313mzl4w4u92", "com.microsoft.VSCode", "com.exafunction.windsurf",
        // Network protection
        "com.nssurge.surge-mac",
    ]

    /// Names as a fallback for apps whose bundle ID differs between versions.
    public static let names: Set<String> = [
        "mirroruse", "system settings", "keychain access", "passwords", "activity monitor", "script editor",
        "automator", "1password", "bitwarden", "terminal", "iterm2", "ghostty", "warp", "kitty", "alacritty",
        "claude", "codex", "chatgpt", "antigravity", "cursor", "visual studio code", "windsurf", "surge",
        "securityagent",
    ]

    public static func isProtected(bundleID: String?, appName: String?) -> Bool {
        if let bundleID, bundleIDs.contains(bundleID) { return true }
        if let appName, names.contains(appName.lowercased()) { return true }
        return false
    }

    /// Discovery results without protected apps (their names, windows and titles aren't shown to agents).
    public static func withoutProtected(_ entries: [DiscoveredAppEntry]) -> [DiscoveredAppEntry] {
        entries.filter { !isProtected(bundleID: $0.bundleId, appName: $0.name) }
    }

    static func refusal(_ app: String) -> MirrorUseError {
        .permissionDenied(
            "\(app) is protected: agents can't read or operate it through MirrorUse (it holds secrets, shell access, agent permissions, network protection or MirrorUse's own controls). Ask the person to do this step."
        )
    }
}
