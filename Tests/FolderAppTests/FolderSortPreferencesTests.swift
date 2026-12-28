import Foundation
import Testing
@testable import FolderApp

private func isolatedDefaults() -> UserDefaults {
    let name = "FolderSortTests-\(UUID().uuidString)"
    let defaults = UserDefaults(suiteName: name)!
    defaults.removePersistentDomain(forName: name)
    return defaults
}

@Test func aFolderWithoutItsOwnChoiceUsesTheDefaultOrder() {
    let preferences = FolderSortPreferences(defaults: isolatedDefaults())

    let choice = preferences.choice(for: URL(fileURLWithPath: "/Users/test/Documents"))

    #expect(choice == FolderSortPreferences.Choice(sortBy: .dateModified, sortOrder: .descending))
}

@Test func eachFolderKeepsItsOwnSortChoice() {
    let defaults = isolatedDefaults()
    let documents = URL(fileURLWithPath: "/Users/test/Documents")
    let downloads = URL(fileURLWithPath: "/Users/test/Downloads")
    FolderSortPreferences(defaults: defaults).remember(.init(sortBy: .name, sortOrder: .ascending), for: documents)
    FolderSortPreferences(defaults: defaults).remember(.init(sortBy: .size, sortOrder: .descending), for: downloads)

    // A fresh instance reads what was stored, as after restarting Folder.
    let reloaded = FolderSortPreferences(defaults: defaults)
    #expect(reloaded.choice(for: documents) == .init(sortBy: .name, sortOrder: .ascending))
    #expect(reloaded.choice(for: downloads) == .init(sortBy: .size, sortOrder: .descending))
    #expect(reloaded.choice(for: URL(fileURLWithPath: "/Users/test/Desktop")) == .default)
}

@Test func aTrailingSlashIsTheSameFolder() {
    let preferences = FolderSortPreferences(defaults: isolatedDefaults())
    preferences.remember(.init(sortBy: .type, sortOrder: .ascending), for: URL(fileURLWithPath: "/Users/test/Docs/"))

    #expect(preferences.choice(for: URL(fileURLWithPath: "/Users/test/Docs")).sortBy == .type)
}

@MainActor
@Test func theBrowserAppliesTheFolderSortWhenNavigating() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("SortNav-\(UUID().uuidString)")
    let first = root.appendingPathComponent("First", isDirectory: true)
    let second = root.appendingPathComponent("Second", isDirectory: true)
    try FileManager.default.createDirectory(at: first, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: second, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    for (index, name) in ["b.txt", "a.txt", "c.txt"].enumerated() {
        let file = first.appendingPathComponent(name)
        try Data(repeating: 0, count: index + 1).write(to: file)
    }

    let preferences = FolderSortPreferences(defaults: isolatedDefaults())
    let model = FileExplorerViewModel(initialPath: first, sortPreferences: preferences)
    model.setSortOption(.name)
    if model.viewMode.sortOrder == .descending { model.toggleSortOrder() }
    #expect(preferences.choice(for: first) == .init(sortBy: .name, sortOrder: .ascending))

    model.navigate(to: second)
    #expect(model.viewMode.sortBy == .dateModified, "An unsorted folder opens with the default order")
    #expect(model.viewMode.sortOrder == .descending)

    model.navigate(to: first)
    #expect(model.viewMode.sortBy == .name)
    #expect(model.viewMode.sortOrder == .ascending)
    let deadline = Date().addingTimeInterval(3)
    while model.items.count < 3 && Date() < deadline {
        try await Task.sleep(nanoseconds: 20_000_000)
    }
    #expect(model.items.map(\.name) == ["a.txt", "b.txt", "c.txt"])

    model.navigateBack()
    #expect(model.viewMode.sortBy == .dateModified, "Going back restores that folder's own order too")
}
