/*
 * Copyright (C) 2025 OpenCloud GmbH
 *
 * This program is free software; you can redistribute it and/or modify
 * it under the terms of the GNU General Public License as published by
 * the Free Software Foundation; either version 2 of the License, or
 * (at your option) any later version.
 *
 * This program is distributed in the hope that it will be useful, but
 * WITHOUT ANY WARRANTY; without even the implied warranty of MERCHANTABILITY
 * or FITNESS FOR A PARTICULAR PURPOSE. See the GNU General Public License
 * for more details.
 */

import FileProvider
import OSLog

/// Enumerates server directories and replays persistent changes from the requested anchor.
class FileProviderEnumerator: NSObject, NSFileProviderEnumerator {
    private let enumeratedItemIdentifier: NSFileProviderItemIdentifier
    private weak var fpExtension: FileProviderExtension?
    private let operationLock = NSLock()
    private var operations: [UUID: Task<Void, Never>] = [:]
    private var invalidated = false
    private static let pageSize = 500
    private struct Page: Codable {
        let container: String
        let epoch: String
        let after: String
    }
    private let logger = Logger(subsystem: Bundle.main.bundleIdentifier ?? "eu.opencloud.desktop.FileProviderExt", category: "FileProviderEnumerator")

    init(enumeratedItemIdentifier: NSFileProviderItemIdentifier, domain: NSFileProviderDomain, fpExtension: FileProviderExtension) {
        self.enumeratedItemIdentifier = enumeratedItemIdentifier
        self.fpExtension = fpExtension
        super.init()
    }

    func invalidate() {
        operationLock.lock()
        invalidated = true
        let tasks = Array(operations.values)
        operationLock.unlock()
        for task in tasks { task.cancel() }
    }

    private func startOperation(_ operation: @escaping () async -> Void) {
        let identifier = UUID()
        operationLock.lock()
        let task = Task {
            await operation()
            finishOperation(identifier)
        }
        operations[identifier] = task
        if invalidated { task.cancel() }
        operationLock.unlock()
    }

    private func finishOperation(_ identifier: UUID) {
        operationLock.lock()
        operations.removeValue(forKey: identifier)
        operationLock.unlock()
    }

    private func providerError(_ error: Error) -> Error {
        if case DatabaseError.expiredAnchor = error {
            return NSFileProviderError(.syncAnchorExpired)
        }
        return fileProviderError(error)
    }

    private func item(_ metadata: ItemMetadata) -> NSFileProviderItem {
        let parent = metadata.parentOcId == ItemDatabase.rootContainerId
            ? NSFileProviderItemIdentifier.rootContainer
            : NSFileProviderItemIdentifier(metadata.parentOcId)
        return FileProviderItem(metadata: metadata, parentItemIdentifier: parent, supportsTrash: fpExtension?.supportsTrash ?? false)
    }

    private func directory(ext: FileProviderExtension, webdav: WebDAVClient, database: ItemDatabase) async throws -> (path: String, parent: String) {
        if enumeratedItemIdentifier == .rootContainer {
            return ("/", ItemDatabase.rootContainerId)
        }
        var metadata = await database.itemMetadata(ocId: enumeratedItemIdentifier.rawValue)
        if metadata == nil {
            metadata = try await ext.resolveItemFromServer(identifier: enumeratedItemIdentifier, webdav: webdav, database: database)
        }
        guard let metadata = metadata, metadata.isDirectory else {
            throw NSFileProviderError(.noSuchItem)
        }
        return (metadata.remotePath, metadata.ocId)
    }

    private struct DirectorySnapshot {
        var items: [ItemMetadata]
        var missing: [ItemMetadata]
        /// The listed directory's own server etag.
        var etag: String?
        /// Server etags of child directories, keyed by provider identifier.
        var childDirectoryEtags: [String: String]
    }

    private func loadDirectory(path: String, parent: String, webdav: WebDAVClient, database: ItemDatabase) async throws -> DirectorySnapshot {
        // Capture before the network request so concurrent local writes are not deleted.
        try Task.checkCancellation()
        let previous = await database.childItems(parentOcId: parent)
        let started = Date()
        let response = try await webdav.listDirectory(path: path)
        var metadata: [ItemMetadata] = []
        var childDirectoryEtags: [String: String] = [:]
        for remote in response.dropFirst() {
            try Task.checkCancellation()
            let merged = try await database.mergeServerMetadata(ItemMetadata(from: remote, parentOcId: parent), fetchedAfter: started)
            metadata.append(merged)
            if remote.isDirectory { childDirectoryEtags[merged.ocId] = remote.etag }
        }
        let identifiers = Set(metadata.map { $0.ocId })
        return DirectorySnapshot(items: metadata, missing: previous.filter { !identifiers.contains($0.ocId) },
                                 etag: response.first?.etag, childDirectoryEtags: childDirectoryEtags)
    }

    private func refreshDirectory(path: String, parent: String, webdav: WebDAVClient, database: ItemDatabase) async throws -> [ItemMetadata] {
        if let metadata = await database.itemMetadata(ocId: parent), metadata.isTrashed {
            return try await FileProviderTrash.refresh(webdav: webdav, database: database, parent: metadata)
        }
        let snapshot = try await loadDirectory(path: path, parent: parent, webdav: webdav, database: database)
        if !snapshot.missing.isEmpty {
            // A child missing from one parent may have moved to another. Reconcile
            // known folders before discarding its identity and materialization state.
            try await refreshWorkingSet(webdav: webdav, database: database)
        }
        for missing in snapshot.missing {
            try Task.checkCancellation()
            let retirement = await fpExtension?.syncStatus.removalScope(metadata: missing, database: database)
            let deleted = try await database.deleteIfUnchanged(missing)
            // Keep the previous behaviour: retire failures unless the item was kept.
            var kept: ItemMetadata?
            if !deleted { kept = await database.itemMetadata(ocId: missing.ocId) }
            if kept == nil, let retirement { await fpExtension?.syncStatus.retireRemovedItems(retirement, database: database) }
        }
        return await database.childItems(parentOcId: parent)
    }

    /// How often the working set ignores etags and re-lists every cached folder,
    /// as a safety net for servers that do not propagate etags to parent folders.
    private static let fullRefreshInterval: TimeInterval = 6 * 60 * 60

    private func refreshWorkingSet(webdav: WebDAVClient, database: ItemDatabase) async throws {
        // Overlapping refreshes of one database could re-insert items another run
        // already deleted and then record the folder as current; run them one by one.
        try await WorkingSetRefreshGate.shared.serialized(ObjectIdentifier(database)) {
            try await self.performWorkingSetRefresh(webdav: webdav, database: database)
        }
    }

    private func performWorkingSetRefresh(webdav: WebDAVClient, database: ItemDatabase) async throws {
        // Refresh known folders, including parents of materialized nested files.
        // Opening another Finder window must not be required to discover their changes.
        if await webdav.supportsTrash {
            do { _ = try await FileProviderTrash.refresh(webdav: webdav, database: database) }
            catch WebDAVError.fileNotFound { /* The server may not offer an optional trash endpoint. */ }
            catch let error as CocoaError where error.code == .featureUnsupported {}
        }
        // OpenCloud (like ownCloud) propagates a change's etag to every parent folder;
        // the desktop client's own discovery relies on this. So walk down from the root
        // and only re-list cached folders whose etag differs from the one we saw when we
        // last listed them, instead of one PROPFIND per cached folder on every change.
        let full = await database.workingSetNeedsFullRefresh(olderThan: Self.fullRefreshInterval)
        var missing: [ItemMetadata] = []
        var listed: [(ocId: String, etag: String)] = []
        var skipped: [(path: String, ocId: String)] = []
        var queue: [(path: String, ocId: String)] = [("/", ItemDatabase.rootContainerId)]
        var visited = Set<String>()
        var index = 0
        while index < queue.count {
            try Task.checkCancellation()
            let folder = queue[index]
            index += 1
            guard visited.insert(folder.ocId).inserted else { continue }
            let snapshot: DirectorySnapshot
            do {
                snapshot = try await loadDirectory(path: folder.path, parent: folder.ocId, webdav: webdav, database: database)
            } catch WebDAVError.fileNotFound where folder.ocId != ItemDatabase.rootContainerId {
                if let current = await database.itemMetadata(ocId: folder.ocId) { missing.append(current) }
                continue
            }
            missing.append(contentsOf: snapshot.missing)
            if let etag = snapshot.etag, !etag.isEmpty { listed.append((folder.ocId, etag)) }
            for child in snapshot.items where child.isDirectory && !child.isTrashed {
                let known = await database.listedDirectoryEtag(ocId: child.ocId)
                let hasCachedChildren = await database.hasChildItems(parentOcId: child.ocId)
                guard known != nil || hasCachedChildren else {
                    // Nothing cached below it, so nothing to refresh, unless a missing
                    // item turns out to have moved into it (checked below).
                    skipped.append((child.remotePath, child.ocId))
                    continue
                }
                let current = snapshot.childDirectoryEtags[child.ocId] ?? ""
                if full || current.isEmpty || known != current {
                    queue.append((child.remotePath, child.ocId))
                }
            }
        }
        if !missing.isEmpty {
            // A missing item may have moved into a folder that was never opened.
            // List those folders before deleting anything, so a move stays a move.
            for folder in skipped where !visited.contains(folder.ocId) {
                try Task.checkCancellation()
                visited.insert(folder.ocId)
                do {
                    _ = try await loadDirectory(path: folder.path, parent: folder.ocId, webdav: webdav, database: database)
                } catch WebDAVError.fileNotFound {
                    continue
                }
            }
        }
        // Apply all moves before deletions, so moving a cached folder between known
        // parents keeps its descendants and their local state.
        var unresolvedParents = Set<String>()
        for item in missing {
            try Task.checkCancellation()
            let retirement = await fpExtension?.syncStatus.removalScope(metadata: item, database: database)
            let deleted = try await database.deleteIfUnchanged(item)
            var kept: ItemMetadata?
            if !deleted { kept = await database.itemMetadata(ocId: item.ocId) }
            if kept == nil {
                if let retirement { await fpExtension?.syncStatus.retireRemovedItems(retirement, database: database) }
            } else if kept?.parentOcId == item.parentOcId {
                // Changed locally while we were listing: retry this folder next time.
                unresolvedParents.insert(item.parentOcId)
            }
        }
        // Only now is everything below these folders known to be current.
        try await database.rememberListedDirectories(listed.filter { !unresolvedParents.contains($0.ocId) }, fullRefresh: full)
    }

    func enumerateItems(for observer: NSFileProviderEnumerationObserver, startingAt page: NSFileProviderPage) {
        guard let ext = fpExtension else {
            observer.finishEnumeratingWithError(NSFileProviderError(.notAuthenticated))
            return
        }
        startOperation {
            let activity = ext.syncStatus.begin(.metadata, key: "enumerate:" + self.enumeratedItemIdentifier.rawValue)
            do {
                try Task.checkCancellation()
                guard ext.isAuthenticated, let webdav = ext.webdavClient, let database = ext.database else {
                    throw NSFileProviderError(.notAuthenticated)
                }
                let anchor = try await database.currentSyncAnchor()
                let epoch = String(data: anchor, encoding: .utf8)!.components(separatedBy: ":")[0]
                let initial = page.rawValue == NSFileProviderPage.initialPageSortedByName as Data || page.rawValue == NSFileProviderPage.initialPageSortedByDate as Data
                let cursor: String?
                if initial {
                    cursor = nil
                } else {
                    guard let token = try? JSONDecoder().decode(Page.self, from: page.rawValue),
                          token.container == self.enumeratedItemIdentifier.rawValue, token.epoch == epoch else {
                        throw NSFileProviderError(.pageExpired)
                    }
                    cursor = token.after
                }
                let parent: String?
                switch self.enumeratedItemIdentifier {
                case .trashContainer:
                    if initial, await webdav.supportsTrash { _ = try await FileProviderTrash.refresh(webdav: webdav, database: database) }
                    parent = NSFileProviderItemIdentifier.trashContainer.rawValue
                case .workingSet:
                    if initial { try await self.refreshWorkingSet(webdav: webdav, database: database) }
                    parent = nil
                default:
                    let folder = try await self.directory(ext: ext, webdav: webdav, database: database)
                    if initial { _ = try await self.refreshDirectory(path: folder.path, parent: folder.parent, webdav: webdav, database: database) }
                    parent = folder.parent
                }
                let result = try await database.itemsPage(parentOcId: parent, after: cursor, limit: Self.pageSize)
                try Task.checkCancellation()
                let next = try result.next.map {
                    NSFileProviderPage(try JSONEncoder().encode(Page(container: self.enumeratedItemIdentifier.rawValue, epoch: epoch, after: $0)))
                }
                observer.didEnumerate(result.items.map(self.item))
                if initial && self.enumeratedItemIdentifier != .trashContainer { ext.remoteCheckSucceeded() }
                ext.syncStatus.finish(activity, error: nil, checkedRemote: initial && self.enumeratedItemIdentifier == .workingSet)
                observer.finishEnumerating(upTo: next)
            } catch {
                ext.syncStatus.finish(activity, error: self.providerError(error))
                let container = self.enumeratedItemIdentifier == .rootContainer ? "root" : self.enumeratedItemIdentifier == .workingSet ? "working-set" : self.enumeratedItemIdentifier == .trashContainer ? "trash" : "directory"
                self.logger.error("Enumeration failed [\(container, privacy: .public)]: \(fileProviderErrorDiagnostic(error), privacy: .public)")
                observer.finishEnumeratingWithError(self.providerError(error))
            }
        }
    }

    func enumerateChanges(for observer: NSFileProviderChangeObserver, from anchor: NSFileProviderSyncAnchor) {
        guard let ext = fpExtension else {
            observer.finishEnumeratingWithError(NSFileProviderError(.notAuthenticated))
            return
        }
        startOperation {
            let activity = ext.syncStatus.begin(.metadata, key: "enumerate:" + self.enumeratedItemIdentifier.rawValue)
            do {
                try Task.checkCancellation()
                guard ext.isAuthenticated, let webdav = ext.webdavClient, let database = ext.database else {
                    throw NSFileProviderError(.notAuthenticated)
                }
                try await database.validateSyncAnchor(anchor.rawValue)
                let parent: String?
                switch self.enumeratedItemIdentifier {
                case .trashContainer:
                    if await webdav.supportsTrash { _ = try await FileProviderTrash.refresh(webdav: webdav, database: database) }
                    parent = NSFileProviderItemIdentifier.trashContainer.rawValue
                case .workingSet:
                    try await self.refreshWorkingSet(webdav: webdav, database: database)
                    parent = nil
                default:
                    let folder = try await self.directory(ext: ext, webdav: webdav, database: database)
                    _ = try await self.refreshDirectory(path: folder.path, parent: folder.parent, webdav: webdav, database: database)
                    parent = folder.parent
                }
                let changes = try await database.changes(since: anchor.rawValue, parentOcId: parent)
                try Task.checkCancellation()
                observer.didUpdate(changes.updated.map(self.item))
                observer.didDeleteItems(withIdentifiers: changes.deleted.map { NSFileProviderItemIdentifier($0) })
                ext.remoteCheckSucceeded()
                ext.syncStatus.finish(activity, error: nil, checkedRemote: self.enumeratedItemIdentifier == .workingSet)
                observer.finishEnumeratingChanges(upTo: NSFileProviderSyncAnchor(changes.anchor), moreComing: changes.moreComing)
            } catch {
                ext.syncStatus.finish(activity, error: self.providerError(error))
                self.logger.error("Change enumeration failed: \(fileProviderErrorDiagnostic(error), privacy: .public)")
                observer.finishEnumeratingWithError(self.providerError(error))
            }
        }
    }

    func currentSyncAnchor(completionHandler: @escaping (NSFileProviderSyncAnchor?) -> Void) {
        guard let database = fpExtension?.database else {
            completionHandler(nil)
            return
        }
        startOperation {
            do {
                try Task.checkCancellation()
                completionHandler(NSFileProviderSyncAnchor(try await database.currentSyncAnchor()))
            } catch {
                completionHandler(nil)
            }
        }
    }
}

/// Runs working-set refreshes of the same database one after another. A caller
/// that is cancelled cancels its own run; queued runs still execute in order.
private actor WorkingSetRefreshGate {
    static let shared = WorkingSetRefreshGate()
    private var tails: [ObjectIdentifier: Task<Void, Error>] = [:]

    func serialized(_ key: ObjectIdentifier, _ operation: @escaping () async throws -> Void) async throws {
        let previous = tails[key]
        let task = Task<Void, Error> {
            if let previous { _ = await previous.result }
            try Task.checkCancellation()
            try await operation()
        }
        tails[key] = task
        defer { if tails[key] == task { tails[key] = nil } }
        try await withTaskCancellationHandler {
            try await task.value
        } onCancel: {
            task.cancel()
        }
    }
}
