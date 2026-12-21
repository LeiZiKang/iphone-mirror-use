import Foundation

public enum Island {
    public enum State { case alert, paused, expanded, compact, done, hidden }

    public static func state(alert: Bool, paused: Bool, active: Bool, hover: Bool, age: TimeInterval) -> State {
        if alert { return .alert }
        if paused { return age < 4 ? .paused : .hidden }
        if !active { return age < 1.2 ? .done : .hidden }
        return hover || age < 1.8 ? .expanded : .compact
    }

    public static func screen<T>(_ screens: [T], saved: String?, main: T?, name: (T) -> String) -> T? {
        screens.first { name($0) == saved } ?? main ?? screens.first
    }

    public static func clamp(_ y: CGFloat) -> CGFloat { min(0.92, max(0.08, y)) }

    public static func frame(in area: CGRect, size: CGSize, left: Bool, y: CGFloat) -> CGRect {
        let center = area.minY + clamp(y) * area.height
        return CGRect(x: left ? area.minX + 12 : area.maxX - size.width - 12,
                      y: max(area.minY + 16, min(center - size.height / 2, area.maxY - size.height - 16)),
                      width: size.width, height: size.height)
    }
}
