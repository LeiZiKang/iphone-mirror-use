import Foundation

public enum Presence: String, CaseIterable, Identifiable {
    case dockOnly, dockAndMenuBar, menuBarOnly

    public static let statusName = "io.github.leizikang.iphonemirroruse.statusitem"
    public var id: String { rawValue }
    public var title: String {
        switch self {
        case .dockOnly: "Dock Only"
        case .dockAndMenuBar: "Dock & Menu Bar"
        case .menuBarOnly: "Menu Bar Only"
        }
    }

    public static func stored(_ value: String) -> Self {
        value == "menuBar" ? .menuBarOnly : Self(rawValue: value) ?? .dockOnly
    }
}
