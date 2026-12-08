import Foundation
import Darwin
import DropyCore

private final class WatcherLifetimeProbe: Sendable {}

@main struct AnimationLibraryChecks {
    @MainActor static func main() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let library = AnimationLibrary(folder: folder)
        try verifyExplicitActivation(in: folder)
        try verifyStableCatalogOrder(in: folder)
        try verifyFreeIDWithOccupiedPaths(in: folder)
        try verifyBoundedReads(in: folder)
        try verifyReadFailureChanges(in: folder)
        try verifyPreservedTimestampEdits(in: folder)
        try verifyWatchedFileChanges(in: folder)
        let personalDocuments: [(String, Data)] = [
            ("README.md", Data(repeating: 120, count: AnimationFile.maximumSize + 1)),
            ("AGENTS.md", Data([0xff, 0xfe, 0x41, 0x00])),
            ("CLAUDE.md", Data("My animation instructions\n".utf8)),
        ]
        for (name, data) in personalDocuments {
            try data.write(to: folder.appendingPathComponent(name))
        }
        library.prepareFolder()
        for (name, data) in personalDocuments {
            let saved = try Data(contentsOf: folder.appendingPathComponent(name))
            precondition(saved == data,
                         "Preparing animations must preserve the person's \(name), regardless of size or encoding")
        }
        let readme = folder.appendingPathComponent("README.md")
        try Data((AnimationGuide.generatedMarker + "old generated guide").utf8).write(to: readme)
        library.prepareFolder()
        let refreshed = try String(contentsOf: readme, encoding: .utf8)
        precondition(refreshed.hasPrefix(AnimationGuide.generatedMarker) && !refreshed.contains("old generated guide"))
        precondition(FileManager.default.fileExists(atPath: library.examplesFolder.appendingPathComponent("pop.json").path))

        let original = MotionStyle.balanced.animation
        let existing = try library.save(original, as: "My-Animation")
        let originalData = try Data(contentsOf: existing)
        // Even a stale catalog or a case-insensitive filesystem must not allow a
        // create operation to overwrite a file that is already on disk.
        for id in ["My-Animation", "my-animation"] {
            let target = folder.appendingPathComponent("\(id).json")
            guard FileManager.default.fileExists(atPath: target.path) else { continue }
            do {
                try library.save(MotionStyle.rapid.animation, as: id)
                preconditionFailure("Creating an animation must refuse an existing target")
            } catch {
                let saved = try Data(contentsOf: existing)
                precondition(saved == originalData, "A refused creation must leave the existing animation intact")
            }
        }
        let copyID = library.freeID(for: "My Animation")
        let copy = try library.save(MotionStyle.rapid.animation, as: copyID)
        precondition(copy != existing && library.entry(copyID)?.animation != nil)
        try await verifyWatcherLifetime(in: folder)
        print("Animation library checks passed (documents preserved, generated guide refreshed, creation refuses overwrites)")
    }

    @MainActor private static func verifyExplicitActivation(in root: URL) throws {
        let folder = root.appendingPathComponent("activation")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let library = AnimationLibrary(folder: folder)
        var custom = MotionStyle.rapid.animation
        custom.name = "My Balanced Animation"
        try library.save(custom, as: "balanced")
        try library.save(custom, as: "personal.v2")
        try Data("{ invalid".utf8).write(to: folder.appendingPathComponent("smooth.json"))
        library.scan(notify: false)
        precondition(library.activation(for: "balanced") == .builtIn(.balanced))
        for target in ["balanced.json", "balanced.JSON"] {
            guard let activation = library.activation(for: target) else { preconditionFailure("Custom file must resolve") }
            precondition(activation == .custom("balanced"))
            // The command serializes the target and the running app resolves it
            // again: that round-trip must not turn a file into a built-in style.
            precondition(library.activation(for: activation.target) == activation)
            var preferences = DropyPreferences()
            activation.apply(to: &preferences)
            precondition(preferences.customAnimation == "balanced")
            precondition(library.choice(for: preferences).animation == custom)
            library.activation(for: "balanced")?.apply(to: &preferences)
            precondition(preferences.customAnimation == nil && preferences.motionStyle == .balanced)
        }
        for target in ["personal.v2", "personal.v2.json"] {
            let activation = library.activation(for: target)
            precondition(activation == .custom("personal.v2"))
            precondition(activation.flatMap { library.activation(for: $0.target) } == activation)
        }
        for target in ["smooth.json", "missing.json", "../balanced.json", "/tmp/balanced.json", "~balanced"] {
            precondition(library.activation(for: target) == nil, "An explicit invalid or outside file must never select a built-in")
        }
        precondition(library.activation(for: "smooth") == .builtIn(.smooth))
    }

    @MainActor private static func verifyFreeIDWithOccupiedPaths(in root: URL) throws {
        let folder = root.appendingPathComponent("occupied-paths")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }

        // Start with an empty catalog to simulate changes made since the last scan.
        let library = AnimationLibrary(folder: folder)
        let oldFile = folder.appendingPathComponent("draft.JSON")
        let oldData = AnimationFile.data(for: MotionStyle.rapid.animation)
        try oldData.write(to: oldFile)
        let brokenLink = folder.appendingPathComponent("draft-2.json")
        let missingTarget = folder.appendingPathComponent("missing-target").path
        try FileManager.default.createSymbolicLink(atPath: brokenLink.path, withDestinationPath: missingTarget)

        let id = library.freeID(for: "Draft")
        precondition(id == "draft-3", "Copy naming must skip both the existing animation and the dangling symlink")
        let copy = try library.save(MotionStyle.balanced.animation, as: id)
        precondition(copy.lastPathComponent == "draft-3.json")
        let oldContents = try Data(contentsOf: oldFile)
        precondition(oldContents == oldData)
        let linkDestination = try FileManager.default.destinationOfSymbolicLink(atPath: brokenLink.path)
        precondition(linkDestination == missingTarget)
        precondition(!FileManager.default.fileExists(atPath: missingTarget))
    }

    @MainActor private static func verifyStableCatalogOrder(in root: URL) throws {
        let folder = root.appendingPathComponent("equal-names")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let ids = ["zeta", "alpha", "echo", "bravo", "delta", "charlie"]
        let data = AnimationFile.data(for: MotionStyle.balanced.animation)
        for id in ids { try data.write(to: folder.appendingPathComponent(id + ".json")) }
        var first = MotionStyle.balanced.animation
        first.name = "A first title"
        try AnimationFile.data(for: first).write(to: folder.appendingPathComponent("zz-first.json"))
        let library = AnimationLibrary(folder: folder)
        library.scan(notify: false)
        let expected = ["zz-first"] + ids.sorted()
        precondition(library.entries.map(\.id) == expected,
                     "Display name orders the catalog first; equal names must use stable file identities")
        var notifications = 0
        library.onChange = { notifications += 1 }
        library.scan()
        precondition(notifications == 0)
        // Recreating files in a different order must not rearrange equal-name rows.
        for id in ids.reversed() {
            let file = folder.appendingPathComponent(id + ".json")
            try FileManager.default.removeItem(at: file)
            try data.write(to: file)
        }
        library.scan()
        precondition(library.entries.map(\.id) == expected)
        library.scan()
        precondition(library.entries.map(\.id) == expected)
    }

    @MainActor private static func waitUntil(_ condition: () -> Bool) async {
        for _ in 0..<300 {
            if condition() { return }
            try? await Task.sleep(for: .milliseconds(10))
        }
        preconditionFailure("Timed out waiting for a folder-watcher lifecycle event")
    }

    @MainActor private static func verifyReadFailureChanges(in folder: URL) throws {
        let target = folder.appendingPathComponent("oversized")
        let link = folder.appendingPathComponent("read-failure.json")
        defer {
            try? FileManager.default.removeItem(at: link)
            try? FileManager.default.removeItem(at: target)
        }
        try Data(repeating: 0, count: AnimationFile.maximumSize + 1).write(to: target)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)

        let library = AnimationLibrary(folder: folder)
        var watch = AnimationLibrary.FileChanges()
        library.scan(notify: false)
        let oversized = AnimationLibrary.read(link)
        precondition(oversized.errors.first?.message.contains("at most") == true)
        precondition(library.entry("read-failure")?.result == oversized)
        precondition(watch.poll(link) == oversized)
        precondition(watch.poll(link) == nil)

        // Removing the target leaves the catalog entry and the link's mtime intact.
        try FileManager.default.removeItem(at: target)
        library.scan(notify: false)
        let unreadable = AnimationLibrary.read(link)
        precondition(unreadable.errors.first?.message == "The file could not be read.")
        precondition(library.entry("read-failure")?.result == unreadable)
        precondition(watch.poll(link) == unreadable)
        precondition(watch.poll(link) == nil)
    }

    @MainActor private static func verifyBoundedReads(in folder: URL) throws {
        let file = folder.appendingPathComponent("bounded-read.json")
        let link = folder.appendingPathComponent("bounded-link.json")
        let fifo = folder.appendingPathComponent("pipe.json")
        defer {
            for url in [file, link, fifo] { try? FileManager.default.removeItem(at: url) }
        }
        let exact = Data(repeating: 120, count: AnimationFile.maximumSize)
        try exact.write(to: file)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: file)
        precondition(AnimationLibrary.data(at: file) == exact)
        precondition(AnimationLibrary.data(at: link) == exact)
        try Data(repeating: 120, count: AnimationFile.maximumSize + 1).write(to: file)
        precondition(AnimationLibrary.data(at: file) == nil)
        precondition(AnimationLibrary.data(at: link) == nil, "Symlinks must not bypass the read limit")
        precondition(mkfifo(fifo.path, 0o600) == 0)
        precondition(AnimationLibrary.data(at: fifo) == nil, "A named pipe must be refused without waiting for a writer")
        precondition(AnimationLibrary.data(at: folder) == nil)
    }

    @MainActor private static func verifyWatchedFileChanges(in folder: URL) throws {
        let file = folder.appendingPathComponent("terminal-watch.json")
        defer { try? FileManager.default.removeItem(at: file) }
        let date = Date(timeIntervalSince1970: 1_000)
        var animation = MotionStyle.balanced.animation
        animation.name = "Before"
        func write() throws {
            try AnimationFile.data(for: animation).write(to: file, options: .atomic)
            try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: file.path)
        }
        try write()
        var changes = AnimationLibrary.FileChanges()
        precondition(changes.poll(file)?.animation?.name == "Before")
        precondition(changes.poll(file) == nil)
        try FileManager.default.setAttributes([.modificationDate: date.addingTimeInterval(1)], ofItemAtPath: file.path)
        precondition(changes.poll(file)?.animation?.name == "Before",
                     "Saving identical content must still replay when its timestamp changes")
        precondition(changes.poll(file) == nil)
        animation.name = "After!"
        try write()
        precondition(changes.poll(file)?.animation?.name == "After!",
                     "Terminal watch must detect changed bytes even when mtime is preserved")
        precondition(changes.poll(file) == nil)
        try Data("{ unfinished".utf8).write(to: file)
        precondition(changes.poll(file)?.errors.isEmpty == false)
        precondition(changes.poll(file) == nil, "An unchanged invalid file should only be reported once")
        try write()
        precondition(changes.poll(file)?.animation?.name == "After!")
        try FileManager.default.removeItem(at: file)
        precondition(changes.poll(file)?.errors.isEmpty == false)
        precondition(changes.poll(file) == nil, "Missing-file diagnostics must not repeat on every poll")
        try write()
        precondition(changes.poll(file)?.animation?.name == "After!",
                     "A recreated file must be played again, including when it restores the same content and mtime")
        var initiallyMissing = AnimationLibrary.FileChanges()
        try FileManager.default.removeItem(at: file)
        precondition(initiallyMissing.poll(file)?.errors.isEmpty == false)
        precondition(initiallyMissing.poll(file) == nil)
    }

    @MainActor private static func verifyPreservedTimestampEdits(in folder: URL) throws {
        let file = folder.appendingPathComponent("timestamp-edit.json")
        defer { try? FileManager.default.removeItem(at: file) }
        let date = Date(timeIntervalSince1970: 1_000)
        try Data(#"{"dropyAnimation":1,"name":"Before"}"#.utf8).write(to: file)
        try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: file.path)
        let library = AnimationLibrary(folder: folder)
        library.scan(notify: false)
        precondition(library.entry("timestamp-edit")?.name == "Before")
        var changes = 0
        library.onChange = { changes += 1 }
        library.scan()
        precondition(changes == 0)
        try Data(#"{"dropyAnimation":1,"name":"After!"}"#.utf8).write(to: file)
        try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: file.path)
        library.scan()
        precondition(library.entry("timestamp-edit")?.name == "After!", "Preserved timestamps must not hide content changes")
        precondition(changes == 1)
        library.scan()
        precondition(changes == 1, "An unchanged snapshot must not trigger another update")
    }

    @MainActor private static func verifyWatcherLifetime(in folder: URL) async throws {
        var events = 0
        var probe: WatcherLifetimeProbe? = WatcherLifetimeProbe()
        weak var callbackContext = probe
        var watcher = AnimationFolderWatcher(folder: folder) { [probe = probe!] in
            withExtendedLifetime(probe) {}
            events += 1
        }
        precondition(watcher != nil)
        probe = nil
        precondition(callbackContext != nil)
        try Data("event".utf8).write(to: folder.appendingPathComponent("watcher-event.txt"))
        await waitUntil { events > 0 }
        watcher = nil
        await waitUntil { callbackContext == nil }
        let stoppedAt = events
        try Data("after teardown".utf8).write(to: folder.appendingPathComponent("after-teardown.txt"))
        try await Task.sleep(for: .milliseconds(300))
        precondition(events == stoppedAt, "A released watcher must not keep delivering callbacks")

        var watchingLibrary: AnimationLibrary? = AnimationLibrary(folder: folder)
        weak var releasedLibrary = watchingLibrary
        watchingLibrary?.start()
        watchingLibrary?.start()
        precondition(watchingLibrary?.isWatching == true)
        let data = AnimationFile.data(for: MotionStyle.balanced.animation)
        try data.write(to: folder.appendingPathComponent("watcher-added.json"))
        await waitUntil { watchingLibrary?.entry("watcher-added") != nil }
        watchingLibrary?.stop()
        watchingLibrary?.stop()
        precondition(watchingLibrary?.isWatching == false)
        try data.write(to: folder.appendingPathComponent("while-stopped.json"))
        try await Task.sleep(for: .milliseconds(300))
        precondition(watchingLibrary?.entry("while-stopped") == nil)
        watchingLibrary?.start()
        precondition(watchingLibrary?.entry("while-stopped") != nil)
        watchingLibrary = nil
        precondition(releasedLibrary == nil, "A live watcher must not retain its library")
        print("Folder watcher checks passed (real events, context release, stop/restart, owner destruction)")
    }
}
