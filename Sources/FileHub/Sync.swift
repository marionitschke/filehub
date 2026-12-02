import Foundation

/// "Nur Änderungen hochladen": compares an upload plan with the server and keeps only the files
/// that are new or changed. Folders to replace ("Alte Daten beim Upload löschen", e.g. dist) stay
/// all or nothing: if anything in them differs, they are replaced completely as before; if not,
/// they are left alone.
enum Sync {
    enum State: Equatable { case new, changed, unchanged }

    /// The server folders the plan touches, read level by level (FTPS: one login per level).
    struct RemoteIndex {
        /// Contents per folder that could be read.
        private(set) var children: [String: [RemoteEntry]] = [:]
        private var entries: [String: RemoteEntry] = [:]
        /// Folders that exist but could not be read: everything in them counts as new.
        var unreadable: [String] = []

        mutating func add(_ folder: String, _ contents: [RemoteEntry]) {
            children[folder] = contents
            for entry in contents { entries[entry.path] = entry }
        }

        func isListed(_ folder: String) -> Bool { children[folder] != nil }

        func entry(_ path: String) -> RemoteEntry? { entries[path] }

        /// A folder with everything below it, as `walk` would read it (links count as files).
        func tree(_ root: String) -> RemoteTree {
            var files: [RemoteEntry] = []
            var directories = [root]
            var level = [root]
            while !level.isEmpty {
                var next: [String] = []
                for folder in level {
                    for entry in children[folder] ?? [] {
                        if entry.isDirectory {
                            directories.append(entry.path)
                            next.append(entry.path)
                        } else {
                            files.append(entry)
                        }
                    }
                }
                level = next
            }
            return RemoteTree(root: root, files: files, directories: directories)
        }
    }

    struct Outcome {
        /// Only what goes up: new and changed files, missing folders, "Zuletzt hochladen" still last.
        var plan: UploadPlan
        /// Old versions of folders to replace, deleted before the upload.
        var replacing: [RemoteTree] = []
        /// Folders to replace that are identical on the server and stay as they are.
        var keptRoots: [String] = []
        var new = 0
        var changed = 0
        /// Unchanged files that go up again because their folder is replaced.
        var resent = 0
        var unchanged = 0
        var unchangedBytes: Int64 = 0

        var isEmpty: Bool { plan.files.isEmpty && plan.directories.isEmpty && replacing.isEmpty }

        /// "2 neu, 1 geändert, 4 erneut (Ordner wird ersetzt), 340 unverändert (12 MB) übersprungen"
        var summary: String {
            var parts = ["\(new) neu", "\(changed) geändert"]
            if resent > 0 { parts.append("\(resent) erneut (Ordner wird ersetzt)") }
            parts.append("\(unchanged) unverändert (\(Fmt.size(unchangedBytes))) übersprungen")
            return parts.joined(separator: ", ")
        }
    }

    /// Server time vs. Mac time without an upload record: listings often show minutes only, and the
    /// server's clock may be a little off.
    static let tolerance: TimeInterval = 60

    static func inside(_ path: String, _ root: String) -> Bool { path == root || path.hasPrefix(root + "/") }

    /// Reads the target folder and below it only the folders the plan contains, plus everything
    /// below folders to replace (their old version must be known completely to delete it).
    /// A folder link on the server is followed only where the plan has a folder of that name.
    static func scan(_ plan: UploadPlan, target: String, client: RemoteClient, cancel: Cancellation) throws -> RemoteIndex {
        let wanted = Set(plan.directories)
        let roots = plan.replaceDirectories
        var index = RemoteIndex()
        var level = [RemotePath.normalize(target)]
        var depth = 0
        while !level.isEmpty {
            if cancel.isCancelled { throw RemoteError.cancelled }
            depth += 1
            guard depth <= RemotePath.maxDepth + 1 else {
                throw RemoteError("Ordner lesen: mehr als \(RemotePath.maxDepth) Ebenen – vermutlich eine Verknüpfung im Kreis.")
            }
            let listings = try client.listMany(level, cancel: cancel)
            var next: [String] = []
            for folder in level {
                guard let listing = listings[folder] else { throw RemoteError("Ordner lesen: keine Antwort für „\(folder)“.") }
                switch listing {
                case .success(let entries):
                    index.add(folder, entries)
                    for entry in entries {
                        let inReplaced = roots.contains { inside(entry.path, $0) }
                        if entry.isDirectory && (wanted.contains(entry.path) || inReplaced)
                            || entry.kind == .link && wanted.contains(entry.path) {
                            next.append(entry.path)
                        }
                    }
                case .failure(let error):
                    // Below a folder to replace, an unknown rest would make deleting it fail later.
                    if roots.contains(where: { inside(folder, $0) && folder != $0 }) { throw error }
                    index.unreadable.append(folder)
                }
            }
            level = next
        }
        return index
    }

    /// New, changed or unchanged. With an upload record from FileHub the Mac file counts as changed
    /// exactly when its size or modification date differs from the uploaded one; without a record,
    /// when it is newer than the file on the server. A different size on the server always counts.
    static func state(_ file: UploadPlan.File, remote: RemoteEntry?, record: UploadRecords.Entry?,
                      tolerance: TimeInterval = tolerance) -> State {
        guard let remote else { return .new }
        guard remote.kind == .file else { return .changed }
        if let size = remote.size, size != file.size { return .changed }
        if let record { return record.matches(file) ? .unchanged : .changed }
        guard let local = file.modified, let uploaded = remote.modified else { return .changed }
        return local.timeIntervalSince(uploaded) > tolerance ? .changed : .unchanged
    }

    static func compare(_ plan: UploadPlan, with index: RemoteIndex, records: UploadRecords.Table,
                        tolerance: TimeInterval = tolerance) -> Outcome {
        let states = plan.files.map { state($0, remote: index.entry($0.remote), record: records[$0.remote], tolerance: tolerance) }
        func root(of path: String) -> String? { plan.replaceDirectories.first { inside(path, $0) } }

        // Folders to replace that exist: replaced as a whole if a file is new or changed, a local
        // folder is missing or the server has something the Mac does not.
        var outcome = Outcome(plan: plan)
        var replaced: Set<String> = []
        for root in plan.replaceDirectories where index.isListed(root) {
            let tree = index.tree(root)
            let localFiles = Set(plan.files.map(\.remote).filter { inside($0, root) })
            let localDirectories = Set(plan.directories.filter { inside($0, root) })
            let differs = zip(plan.files, states).contains { inside($0.0.remote, root) && $0.1 != .unchanged }
                || localDirectories.contains { !index.isListed($0) }
                || tree.files.contains { !localFiles.contains($0.path) }
                || tree.directories.contains { !localDirectories.contains($0) }
            if differs {
                replaced.insert(root)
                outcome.replacing.append(tree)
            } else {
                outcome.keptRoots.append(root)
            }
        }

        var files: [UploadPlan.File] = []
        var last = 0
        let lastStart = plan.files.count - plan.lastCount
        for (offset, (file, state)) in zip(plan.files, states).enumerated() {
            let send = root(of: file.remote).map(replaced.contains) == true || state != .unchanged
            switch state {
            case .new: outcome.new += 1
            case .changed: outcome.changed += 1
            case .unchanged where send: outcome.resent += 1
            case .unchanged:
                outcome.unchanged += 1
                outcome.unchangedBytes += file.size
            }
            guard send else { continue }
            files.append(file)
            if offset >= lastStart { last += 1 }
        }
        outcome.plan.files = files
        outcome.plan.lastCount = last
        outcome.plan.directories = plan.directories.filter { folder in
            root(of: folder).map(replaced.contains) == true || !index.isListed(folder)
        }
        outcome.plan.replaceDirectories = outcome.replacing.map(\.root)
        return outcome
    }
}

/// What FileHub uploaded, per connection: size and modification date of the Mac file at the time,
/// by server path. "Nur Änderungen hochladen" compares with it, so it does not depend on the
/// server's clock, time zone or how exactly its listing shows times. Mac dates only make sense on
/// this Mac, so the records are not exported. In ~/Library/Application Support/FileHub/uploads/.
enum UploadRecords {
    struct Entry: Codable, Equatable {
        var size: Int64
        /// Seconds since 1970.
        var modified: Double

        func matches(_ file: UploadPlan.File) -> Bool {
            guard let date = file.modified else { return false }
            return size == file.size && abs(date.timeIntervalSince1970 - modified) < 0.001
        }
    }

    typealias Table = [String: Entry]

    private struct Stored: Codable {
        var server: String
        var files: Table
    }

    static var directory: URL { ServerStore.directory.appendingPathComponent("uploads", isDirectory: true) }

    static func file(_ id: UUID) -> URL { directory.appendingPathComponent(id.uuidString + ".json") }

    /// Protocol, user, host and port: a connection pointed at another server starts without records.
    static func identity(_ profile: ServerProfile) -> String {
        "\(profile.proto.rawValue)://\(profile.user)@\(profile.host):\(profile.port)"
    }

    static func load(_ profile: ServerProfile) -> Table {
        guard let data = try? Data(contentsOf: file(profile.id)),
              let stored = try? JSONDecoder().decode(Stored.self, from: data),
              stored.server == identity(profile) else { return [:] }
        return stored.files
    }

    /// After a successful upload: forgets everything below replaced folders and, with an index, files
    /// that are gone from folders read for the comparison; then records the uploaded files.
    static func update(_ profile: ServerProfile, uploaded: [UploadPlan.File], replaced: [String],
                       index: Sync.RemoteIndex? = nil) throws {
        var files = load(profile)
        if !replaced.isEmpty {
            files = files.filter { path, _ in !replaced.contains { Sync.inside(path, $0) } }
        }
        if let index {
            files = files.filter { path, _ in !index.isListed(RemotePath.parent(path)) || index.entry(path) != nil }
        }
        for upload in uploaded {
            files[upload.remote] = upload.modified.map { Entry(size: upload.size, modified: $0.timeIntervalSince1970) }
        }
        try ServerStore.ensureDirectory()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        try ServerStore.writePrivate(try JSONEncoder().encode(Stored(server: identity(profile), files: files)),
                                     to: file(profile.id))
    }

    static func forget(_ id: UUID) {
        try? FileManager.default.removeItem(at: file(id))
    }
}
