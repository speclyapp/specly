import Foundation
import SpeclyCore
import SpeclyHTTP
import SpeclyOpenAPI

/// A newer copy of the spec that differs in operations: kept until the user reviews it in the
/// spec-change sheet (worker-0's `SpecDiff` and `RequestRebaser`).
struct PendingSpecChange: Sendable {
    let parsed: ParsedSpec
    let diff: SpecDiff
    let checkedAt: Date
    let validators: SpecValidators

    /// Operations added, removed and changed.
    var changeCount: Int { diff.added.count + diff.removed.count + diff.changed.count }
}

/// Live-mode spec checks: fetch the spec again when an API opens and on the Settings interval,
/// and set ``AppModel/specSync`` from the real result only (never a made-up "just now").
@MainActor
extension AppModel {
    /// Starts checking the open spec: once now, then every ``AppSettings/specRefetch`` interval.
    func startSpecChecks() {
        specCheckTask?.cancel()
        guard isLive, live != nil else { return }
        guard specSource != nil else {
            specSync = .notLinked
            return
        }
        specSync = .checking
        specCheckTask = Task { [weak self] in
            while !Task.isCancelled {
                await self?.checkSpecNow()
                // Re-read the interval each step, so a change in Settings applies without reopening.
                var waited = 0
                while !Task.isCancelled {
                    let step = min(15, AppSettings.shared.specRefetchSeconds ?? 15)
                    guard let interval = AppSettings.shared.specRefetchSeconds else {
                        try? await Task.sleep(for: .seconds(step)); continue
                    }
                    if waited >= interval { break }
                    try? await Task.sleep(for: .seconds(step))
                    waited += step
                }
            }
        }
    }

    func stopSpecChecks() {
        specCheckTask?.cancel()
        specCheckTask = nil
    }

    /// Where the open spec is read from: the link in `collection.yaml`, else where the API was opened from.
    private var specSource: SpecSource? {
        if let diskStore { return diskStore.linkedSpecSource }
        return live.map { $0.specURL.isFileURL ? .file($0.specURL) : .url($0.specURL) }
    }

    /// One check against the spec's source. Only GET requests are made.
    func checkSpecNow() async {
        guard let live, let source = specSource else { return }
        let refetcher = SpecRefetcher(fetcher: NIOSpecFetcher())
        guard live.hasSpec else {
            // The collection links a spec that has not been read yet: there is no copy to compare with.
            let result = await refetcher.firstCopy(of: source, headers: specHeaders)
            guard !Task.isCancelled, specSource == source else { return }
            switch result {
            case let .success(copy):
                specValidators = copy.validators
                adoptLinkedSpec(copy.parsed)
                specSync = .checked(at: copy.checkedAt)
            case let .failure(failure):
                if failure.kind != .cancelled { specSync = .notChecked(failure) }
            }
            return
        }
        let result = await refetcher.refetch(source, previous: live.parsed, validators: specValidators, headers: specHeaders)
        // The API may have been closed or replaced while the check ran.
        guard !Task.isCancelled, self.live?.specURL == live.specURL else { return }
        apply(result)
    }

    private func apply(_ result: SpecRefetchResult) {
        switch result {
        case let .unchanged(checkedAt, validators):
            specValidators = validators
            if pendingSpecChange == nil { specSync = .checked(at: checkedAt) }
        case let .changed(parsed, diff, checkedAt, validators):
            if diff.isEmpty {
                // Only text the diff ignores changed: keep the new copy quietly.
                specValidators = validators
                replaceSpecQuietly(with: parsed)
                if pendingSpecChange == nil { specSync = .checked(at: checkedAt) }
            } else {
                let pending = PendingSpecChange(parsed: parsed, diff: diff, checkedAt: checkedAt, validators: validators)
                pendingSpecChange = pending
                specSync = .changed(count: pending.changeCount)
            }
        case let .failed(failure):
            if failure.kind == .cancelled { return }
            // A change already found stays up for review; the failed check only replaces "In sync".
            if pendingSpecChange != nil { return }
            specSync = .notChecked(failure)
        }
    }

    /// The spec text changed but no operation did: swap the copy, keep drafts, responses and the selection.
    private func replaceSpecQuietly(with parsed: ParsedSpec) {
        guard let live else { return }
        if isDiskCollection { return adoptLinkedSpec(parsed) }
        var updated = LiveAPI(parsed: parsed, specURL: live.specURL)
        updated.pageURL = live.pageURL
        self.live = updated
    }

    /// Uses a new copy of the spec a disk collection links. The requests stay the collection's own.
    func adoptLinkedSpec(_ parsed: ParsedSpec) {
        guard let diskStore, let source = diskStore.linkedSpecSource else { return }
        linkedSpec = (source.location, parsed)
        live = diskLiveAPI(for: diskStore, groups: diskStore.flattened().groups)
    }

    /// A send could not reach the server the spec comes from: the spec cannot be checked there either.
    /// A send to another server, or a spec in a file, says nothing about the spec.
    func noteSendCouldNotConnect(_ error: TransportError, url: String) {
        guard isLive, [.connect, .dns, .timeout, .tls, .tlsCertificate].contains(error.code),
              case let .url(specURL)? = specSource, let sent = URL(string: url),
              SpecRefetcher.origin(of: sent) == SpecRefetcher.origin(of: specURL) else { return }
        if case .changed = specSync { return }
        specSync = .notChecked(SpecRefetchFailure(
            kind: .network, reason: String(localized: "The server did not answer the last send"),
            checkedAt: Date(), url: specURL, detail: error.description))
    }
}
