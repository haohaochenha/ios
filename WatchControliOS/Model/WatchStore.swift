import Foundation

/// 记住已配对手表的系统标识和几个开关。
final class WatchStore {
    private let defaults: UserDefaults
    private enum Key {
        static let identifier = "savedIdentifier"
        static let name = "name"
        static let autoReconnect = "autoReconnect"
        static let showAll = "showAll"
    }

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    var savedIdentifier: UUID? {
        get {
            guard let text = defaults.string(forKey: Key.identifier) else { return nil }
            return UUID(uuidString: text)
        }
        set { defaults.set(newValue?.uuidString, forKey: Key.identifier) }
    }

    var name: String? {
        get { defaults.string(forKey: Key.name) }
        set { defaults.set(newValue, forKey: Key.name) }
    }

    var autoReconnect: Bool {
        get { defaults.object(forKey: Key.autoReconnect) as? Bool ?? true }
        set { defaults.set(newValue, forKey: Key.autoReconnect) }
    }

    var showAll: Bool {
        get { defaults.bool(forKey: Key.showAll) }
        set { defaults.set(newValue, forKey: Key.showAll) }
    }
}
