import AppKit
import FileProvider

extension FileProviderExtension: NSFileProviderCustomAction {
    func performAction(identifier: NSFileProviderExtensionActionIdentifier, onItemsWithIdentifiers identifiers: [NSFileProviderItemIdentifier],
                       completionHandler: @escaping (Error?) -> Void) -> Progress {
        if let offline = ProviderOfflineAction(rawValue: identifier.rawValue) {
            return performOfflineAction(offline, onItemsWithIdentifiers: identifiers, completionHandler: completionHandler)
        }
        let progress = Progress(totalUnitCount: 1)
        let task = Task {
            do {
                try Task.checkCancellation()
                guard let action = ProviderBrowserAction(rawValue: identifier.rawValue), identifiers.count == 1 else {
                    throw CocoaError(.featureUnsupported)
                }
                guard let webdav = webdavClient, let database else { throw NSFileProviderError(.notAuthenticated) }
                guard let metadata = try await database.resolveItem(identifier: identifiers[0].rawValue, webdav: webdav), !metadata.isTrashed else {
                    throw NSFileProviderError(.noSuchItem)
                }
                if action == .share && !metadata.permissions.uppercased().contains("R") { throw WebDAVError.permissionDenied }
                if action == .versions && metadata.isDirectory { throw CocoaError(.featureUnsupported) }
                let link = try await webdav.privateLink(path: metadata.remotePath)
                let destination = try action.destination(privateLink: link)
                try Task.checkCancellation()
                try await MainActor.run {
                    guard !progress.isCancelled else { throw CocoaError(.userCancelled) }
                    guard self.webdavClient === webdav else { throw NSFileProviderError(.notAuthenticated) }
                    if action == .copyLink {
                        NSPasteboard.general.clearContents()
                        guard NSPasteboard.general.setString(destination.absoluteString, forType: .string) else { throw CocoaError(.fileWriteUnknown) }
                    } else if !NSWorkspace.shared.open(destination) {
                        throw CocoaError(.fileReadUnknown)
                    }
                }
                progress.completedUnitCount = 1
                completionHandler(nil)
            } catch {
                completionHandler(fileProviderError(error))
            }
        }
        progress.cancellationHandler = { task.cancel() }
        if progress.isCancelled { task.cancel() }
        return progress
    }
}

/// Finder offers "Keep Downloaded" only for its own providers, so the extension
/// declares the equivalent actions itself. They store the content policy as
/// local Finder metadata; macOS then materializes the items eagerly and no
/// longer evicts them.
enum ProviderOfflineAction: String {
    case keep = "eu.opencloud.keep-offline"
    case release = "eu.opencloud.remove-offline"

    var contentPolicy: NSFileProviderContentPolicy {
        self == .keep ? .downloadEagerlyAndKeepDownloaded : .inherited
    }
}

extension FileProviderExtension {
    func performOfflineAction(_ action: ProviderOfflineAction, onItemsWithIdentifiers identifiers: [NSFileProviderItemIdentifier],
                              completionHandler: @escaping (Error?) -> Void) -> Progress {
        let progress = Progress(totalUnitCount: Int64(max(identifiers.count, 1)))
        let task = Task {
            do {
                guard !identifiers.isEmpty else { throw CocoaError(.featureUnsupported) }
                guard let webdav = webdavClient, let database else { throw NSFileProviderError(.notAuthenticated) }
                var files: [NSFileProviderItemIdentifier] = []
                var parents = Set<NSFileProviderItemIdentifier>()
                for identifier in identifiers {
                    try Task.checkCancellation()
                    guard identifier != .rootContainer, identifier != .trashContainer, identifier != .workingSet,
                          let metadata = try await database.resolveItem(identifier: identifier.rawValue, webdav: webdav), !metadata.isTrashed else {
                        throw NSFileProviderError(.noSuchItem)
                    }
                    var local = FinderMetadata()
                    local.contentPolicy = action.contentPolicy.rawValue
                    _ = try await database.updateLocalMetadata(ocId: metadata.ocId, metadata: local, fields: [.contentPolicy])
                    if !metadata.isDirectory { files.append(identifier) }
                    parents.insert(metadata.parentOcId == ItemDatabase.rootContainerId || metadata.parentOcId.isEmpty
                        ? .rootContainer : NSFileProviderItemIdentifier(metadata.parentOcId))
                    progress.completedUnitCount += 1
                }
                for parent in parents { signalEnumerator(for: parent) }
                signalEnumerator(for: .workingSet)
                // The policy alone makes macOS fetch the content eventually;
                // requesting the files directly starts it right away.
                if action == .keep { requestKeepOfflineDownloads(files) }
                completionHandler(nil)
            } catch {
                completionHandler(fileProviderError(error))
            }
        }
        progress.cancellationHandler = { task.cancel() }
        if progress.isCancelled { task.cancel() }
        return progress
    }
}
