import Foundation

/// Remembers the sort order per folder, like Finder's per-folder view
/// options. Only folders the user sorted by hand are stored; every other
/// folder opens with the default order (date modified, newest first).
struct FolderSortPreferences {
    struct Choice: Codable, Equatable {
        var sortBy: ViewMode.SortOption
        var sortOrder: ViewMode.SortOrder

        static let `default` = Choice(
            sortBy: ViewMode.default.sortBy,
            sortOrder: ViewMode.default.sortOrder
        )
    }

    static let storageKey = "com.intellilab.folder.sortByFolder"

    private let defaults: UserDefaults

    init(defaults: UserDefaults = ConfigStore.shared) {
        self.defaults = defaults
    }

    func choice(for folder: URL) -> Choice {
        storedChoices()[Self.key(for: folder)] ?? .default
    }

    func remember(_ choice: Choice, for folder: URL) {
        var choices = storedChoices()
        choices[Self.key(for: folder)] = choice
        guard let data = try? JSONEncoder().encode(choices) else { return }
        defaults.set(data, forKey: Self.storageKey)
    }

    private func storedChoices() -> [String: Choice] {
        guard let data = defaults.data(forKey: Self.storageKey),
              let choices = try? JSONDecoder().decode([String: Choice].self, from: data) else {
            return [:]
        }
        return choices
    }

    /// `/Users/me/Docs` and `/Users/me/Docs/` are the same folder.
    private static func key(for folder: URL) -> String {
        let path = folder.standardizedFileURL.path
        return path.count > 1 && path.hasSuffix("/") ? String(path.dropLast()) : path
    }
}
