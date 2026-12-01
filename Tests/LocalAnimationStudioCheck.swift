import Foundation
import DropyCore

@main struct AnimationStudioChecks {
    @MainActor static func main() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        try verifyGestureUndoHistory(in: folder)
        try verifyDuplicatePreservesLocalEdits(in: folder)
        try verifyOriginalFileURL(in: folder)
        try verifyCrowdedKeyframes(in: folder)
        try verifyNonFiniteKeyEdits(in: folder)
        try verifySpringConversionPreservesDelay(in: folder)
        try await verifyQueuedSavesKeepPendingEdit(in: folder)
        try await verifyExternalEditsSurviveAutosave(in: folder)
        try await verifyLatestExternalEditDuringGesture(in: folder)
        try await verifyDeletionDoesNotResurrectPendingEdits(in: folder)
        print("Animation Studio checks passed (original paths, crowded keys, numeric inputs, conversion delays, outside edits, gestures, deletion; no windows shown)")
    }

    @MainActor private static func fixture(in root: URL, filename: String = "studio.json",
                                           animation: DropyAnimation = MotionStyle.balanced.animation) throws
        -> (library: AnimationLibrary, model: AnimationStudioModel, file: URL) {
        let folder = root.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appendingPathComponent(filename)
        try AnimationFile.data(for: animation).write(to: file)
        let library = AnimationLibrary(folder: folder)
        library.scan(notify: false)
        let id = file.deletingPathExtension().lastPathComponent
        let model = AnimationStudioModel(library: library, fileID: id, animation: animation)
        return (library, model, file)
    }

    @MainActor private static func verifyGestureUndoHistory(in folder: URL) throws {
        let (_, model, file) = try fixture(in: folder)
        let original = model.animation
        model.rename("Previous edit")
        let previous = model.animation
        model.beginGesture()
        model.rename("Current drag")
        let dragged = model.animation
        precondition(model.canUndo)
        model.undo()
        precondition(model.animation == previous && model.canRedo,
                     "Undo must restore the start of the active drag, not skip to an older edit")
        for step in 1...3 {
            model.live { $0.name = "Late drag update \(step)" }
            model.rename("Late slider update \(step)")
            precondition(model.animation == previous && model.canRedo,
                         "Continued pointer motion after Undo must not split the interrupted gesture")
        }
        model.endGesture() // The eventual mouse-up must not change history again.
        precondition(model.canRedo)
        model.redo()
        precondition(model.animation == dragged)
        model.undo()
        model.undo()
        precondition(model.animation == original)
        model.beginGesture()
        model.rename("Replacement drag")
        precondition(model.canUndo && !model.canRedo,
                     "A new drag invalidates the old redo branch before mouse-up")
        model.redo()
        precondition(model.animation.name == "Replacement drag" && !model.canRedo)
        model.endGesture()
        model.undo()
        precondition(model.animation == original && model.canRedo)
        // An unchanged gesture must preserve an existing redo branch.
        model.beginGesture()
        model.redo()
        precondition(model.animation.name == "Replacement drag")
        model.endGesture()
        model.saveNow()
        precondition(AnimationLibrary.read(file).animation == model.animation)

        let (_, fresh, _) = try fixture(in: folder)
        fresh.beginGesture()
        fresh.rename("First drag")
        precondition(fresh.canUndo, "The first live drag must enable Undo")
        fresh.undo()
        precondition(fresh.animation == original && fresh.canRedo)
        fresh.endGesture()
        fresh.redo()
        precondition(fresh.animation.name == "First drag")
        fresh.beginGesture()
        fresh.rename("New drag after release")
        fresh.endGesture()
        precondition(fresh.animation.name == "New drag after release", "A new interaction must accept edits normally")
        fresh.undo()
        precondition(fresh.animation.name == "First drag")
    }

    @MainActor private static func verifyDuplicatePreservesLocalEdits(in folder: URL) throws {
        for name in [nil, "New Animation"] as [String?] {
            let (library, model, file) = try fixture(in: folder)
            var external = model.animation
            external.name = "External version"
            external.author = "External author"
            model.rename("Studio version")
            model.describe("Unsaved Studio edits", author: "Studio author")
            let snapshot = model.animation
            let externalData = AnimationFile.data(for: external)
            // No catalog update has arrived yet. Saving the original during
            // duplication will discover and adopt the external edit.
            try externalData.write(to: file, options: .atomic)
            var openedID: String?
            model.openFile = { openedID = $0 }
            model.duplicate(named: name)
            let duplicateID = name == nil ? "studio-version-copy" : "new-animation"
            precondition(openedID == duplicateID, "Duplicate must open a copy of the visible Studio version")
            var expected = snapshot
            expected.name = name ?? "Studio version Copy"
            precondition(library.entry(duplicateID)?.animation == expected,
                         "The copy must preserve the local edits present when the command was invoked")
            let originalData = try Data(contentsOf: file)
            precondition(originalData == externalData && model.animation == external,
                         "Saving a copy must still respect changes to the original on disk")
        }
    }

    @MainActor private static func verifyOriginalFileURL(in folder: URL) throws {
        let (library, model, file) = try fixture(in: folder, filename: "Uppercase.JSON")
        precondition(model.url.lastPathComponent == "Uppercase.JSON")
        precondition(library.quotedPath(for: "Uppercase") == AnimationText.shellQuoted(file.path))
        model.rename("Edited uppercase file")
        model.saveNow()
        precondition(AnimationLibrary.read(file).animation?.name == "Edited uppercase file")
    }

    @MainActor private static func verifyCrowdedKeyframes(in folder: URL) throws {
        for spacing in [0.001, 0.0002] {
            var animation = MotionStyle.balanced.animation
            animation.open.height = .keyframes([
                MotionKeyframe(time: 0, value: 0), MotionKeyframe(time: spacing, value: 0.2),
                MotionKeyframe(time: 2 * spacing, value: 1),
            ])
            let (_, model, file) = try fixture(in: folder, animation: animation)
            model.moveKey(1, time: spacing, value: 0.4)
            precondition(model.keys?[1].time == spacing)
            precondition(model.keys?[1].value == 0.4)
            model.saveNow()
            let result = AnimationLibrary.read(file)
            precondition(result.errors.isEmpty)
            if case .keyframes(let keys) = result.animation?.open.height {
                precondition(zip(keys, keys.dropFirst()).allSatisfy { $0.time < $1.time })
                precondition(keys[1].time == spacing, "Dragging must not reorder closely spaced imported keys")
            } else { preconditionFailure("Expected a saved keyframe curve") }
        }
    }

    @MainActor private static func verifyNonFiniteKeyEdits(in folder: URL) throws {
        var animation = MotionStyle.balanced.animation
        animation.open.height = .keyframes([
            .init(time: 0, value: 0), .init(time: 0.2, value: 0.5), .init(time: 0.4, value: 1),
        ])
        let (_, model, file) = try fixture(in: folder, animation: animation)
        let original = try Data(contentsOf: file)
        for invalid in [Double.nan, .infinity, -.infinity] {
            model.moveKey(1, time: 0.25, value: invalid)
            model.moveKey(1, time: invalid, value: 0.8)
            model.addKey(time: invalid, value: 0.7)
            model.addKey(time: 0.3, value: invalid)
            precondition(model.animation == animation && !model.canUndo,
                         "Invalid key inputs must leave the curve and undo history intact")
            model.saveNow()
            let saved = try Data(contentsOf: file)
            precondition(saved == original)
        }
        model.moveKey(1, time: 0.25, value: 0.8)
        precondition(model.keys?[1].time == 0.25 && model.keys?[1].value == 0.8)
        model.addKey(time: 0.3, value: 0.9)
        precondition(model.keys?.count == 4 && model.errors.isEmpty)
    }

    @MainActor private static func verifySpringConversionPreservesDelay(in folder: URL) throws {
        for initialHold in [false, true] {
            var animation = MotionStyle.balanced.animation
            var keys: [MotionKeyframe] = [.init(time: 0.2, value: 0), .init(time: 0.6, value: 1)]
            if initialHold { keys.insert(.init(time: 0, value: 0), at: 0) }
            animation.open.height = .keyframes(keys)
            let (_, model, file) = try fixture(in: folder, animation: animation)
            model.setKind(keyframes: false)
            precondition(model.spring?.delay == 0.2)
            precondition(abs((model.spring?.spring.response ?? 0) - 0.4 / 1.4) < 1e-9)
            precondition(model.curve?.value(at: 0.19) == 0)
            precondition((model.curve?.value(at: 0.3) ?? 0) > 0)
            model.saveNow()
            precondition(AnimationLibrary.read(file).errors.isEmpty)
            model.undo()
            precondition(model.animation == animation)
        }
    }

    @MainActor private static func verifyQueuedSavesKeepPendingEdit(in folder: URL) async throws {
        let (_, model, file) = try fixture(in: folder)
        // Both saves publish catalog updates before the observation can run.
        model.rename("First save")
        model.saveNow()
        model.rename("Second save")
        model.saveNow()
        model.rename("Pending edit")
        try await settleUpdates()
        precondition(model.animation.name == "Pending edit",
                     "A queued notification from an older save must not replace the current edit")
        model.saveNow()
        precondition(AnimationLibrary.read(file).animation?.name == "Pending edit")
        model.undo()
        precondition(model.animation.name == "Second save")
        model.undo()
        precondition(model.animation.name == "First save",
                     "Handling save notifications must not add rewind steps to undo history")
    }

    @MainActor private static func settleUpdates() async throws {
        try await Task.sleep(for: .milliseconds(30))
    }

    @MainActor private static func verifyExternalEditsSurviveAutosave(in folder: URL) async throws {
        for gesture in [false, true] {
            let (library, model, file) = try fixture(in: folder)
            if gesture { model.beginGesture() }
            model.rename("Pending Studio edit")
            let external = Data("{ unfinished external edit".utf8)
            try external.write(to: file)
            library.scan()
            try await settleUpdates()
            if gesture { model.endGesture() }
            model.saveNow()
            try await Task.sleep(for: .milliseconds(400))
            let preserved = try Data(contentsOf: file)
            precondition(preserved == external, "A pending autosave or close must not replace an external invalid edit")
            precondition(!model.errors.isEmpty)
        }

        // Closing a model after an outside formatting/comment change must not
        // rewrite the document just because its serialization differs.
        let (library, model, file) = try fixture(in: folder)
        let external = Data("// keep my comment\n".utf8) + AnimationFile.data(for: model.animation)
        try external.write(to: file)
        library.scan()
        try await settleUpdates()
        model.saveNow()
        let preserved = try Data(contentsOf: file)
        precondition(preserved == external)

        // A manual save must notice an external edit even without a delivered
        // catalog update, and that valid outside edit must remain undoable.
        model.rename("Unsaved local work")
        var outside = model.animation
        outside.name = "Outside change"
        let outsideData = AnimationFile.data(for: outside)
        try outsideData.write(to: file)
        model.saveNow()
        precondition(model.animation.name == "Outside change" && model.canUndo)
        let savedOutside = try Data(contentsOf: file)
        precondition(savedOutside == outsideData)
        try await settleUpdates()
        model.undo()
        precondition(model.animation.name == "Unsaved local work")
        model.saveNow()
    }

    @MainActor private static func verifyLatestExternalEditDuringGesture(in folder: URL) async throws {
        for localEdit in [false, true] {
            let (library, model, file) = try fixture(in: folder)
            let original = model.animation
            let originalData = try Data(contentsOf: file)
            model.beginGesture()
            if localEdit { model.rename("Local drag edit") }
            var outside = original
            outside.name = "Intermediate external version"
            try AnimationFile.data(for: outside).write(to: file)
            library.scan()
            try await settleUpdates()
            try originalData.write(to: file)
            library.scan()
            try await settleUpdates()
            model.endGesture()
            precondition(model.animation.name == (localEdit ? "Local drag edit" : original.name),
                         "A reverted external edit must not reappear after the gesture")
            try await Task.sleep(for: .milliseconds(450))
            precondition(AnimationLibrary.read(file).animation == model.animation,
                         "Local drag autosave must resume after a temporary outside edit")
            if localEdit {
                model.undo()
                precondition(model.animation == original)
            }
        }
    }

    @MainActor private static func verifyDeletionDoesNotResurrectPendingEdits(in folder: URL) async throws {
        for notify in [false, true] {
            let (library, model, file) = try fixture(in: folder, filename: "Deleted.JSON")
            model.rename("Pending edit before deletion")
            try FileManager.default.removeItem(at: file)
            if notify {
                library.scan()
                try await settleUpdates()
            }
            model.saveNow()
            try await Task.sleep(for: .milliseconds(400))
            precondition(!FileManager.default.fileExists(atPath: file.path), "An old autosave or window close must not resurrect a deleted file")
            precondition(model.fileMissing && model.animation.name == "Pending edit before deletion")
            // Preserve the documented recovery behavior: a new deliberate edit
            // after deletion can recreate the file, at its original path.
            model.rename("New explicit edit after deletion")
            model.saveNow()
            precondition(!model.fileMissing && model.url.lastPathComponent == "Deleted.JSON")
            precondition(AnimationLibrary.read(file).animation?.name == "New explicit edit after deletion")
        }
    }
}
