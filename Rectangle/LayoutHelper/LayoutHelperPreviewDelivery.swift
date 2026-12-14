import Cocoa

/// Gets window thumbnails from the preview store onto the chooser's cards for one open region.
///
/// Before the chooser first appears it waits briefly for the first few thumbnails, so the panel
/// does not open as a wall of placeholders. Once it is visible, thumbnails that arrive close
/// together are delivered in one batch so the cards are re-laid out once instead of once per image.
final class LayoutHelperPreviewDelivery {
    private static let batchInterval: TimeInterval = 0.095
    private static let initialRevealGraceInterval: TimeInterval = 0.14

    /// Called when the first thumbnails are ready (or the grace period ran out) and the chooser can be shown.
    var onInitialPreviewsReady: (() -> Void)?
    /// The preview key for each candidate window in the current region.
    var keys: [CGWindowID: LayoutHelperPreviewKey] = [:]
    /// Whether the chooser has been revealed for the current region.
    private(set) var revealed = false

    private let store: LayoutHelperPreviewStore
    private let panel: LayoutHelperPanel
    /// Bumped by `reset()` so callbacks for an earlier region or session are ignored.
    private var generation: UInt64 = 0
    private var pendingImages: [LayoutHelperPreviewKey: NSImage] = [:]
    private var batchDelivery: DispatchWorkItem?
    private var initialReveal: DispatchWorkItem?
    private var failedInitialKeys = Set<LayoutHelperPreviewKey>()

    init(store: LayoutHelperPreviewStore, panel: LayoutHelperPanel) {
        self.store = store
        self.panel = panel
    }

    /// Starts over for a new region or session.
    func reset() {
        generation &+= 1
        cancelQueuedImages()
        cancelInitialReveal()
        revealed = false
        keys.removeAll()
    }

    /// Drops thumbnails that arrived but have not been handed to the panel yet.
    func cancelQueuedImages() {
        batchDelivery?.cancel()
        batchDelivery = nil
        pendingImages.removeAll()
    }

    /// Cached thumbnails for `ids`. While a batch is queued, its images are left out so they arrive together.
    func cachedImages(for ids: [CGWindowID]) -> [CGWindowID: NSImage] {
        let deferQueued = panel.isVisible && batchDelivery != nil
        return Dictionary(uniqueKeysWithValues: ids.compactMap { id in
            guard let key = keys[id], !(deferQueued && pendingImages[key] != nil),
                  let image = store.cached(key) else { return nil }
            return (id, image)
        })
    }

    /// Requests thumbnails for the first `targetCount` of `ids` and calls `onInitialPreviewsReady`
    /// once they have all arrived or failed, or after a short grace period, whichever comes first.
    func requestInitialPreviews(for ids: [CGWindowID], targetCount: Int) {
        let keys = ids.compactMap { self.keys[$0] }
        let requested = generation
        if initialReveal == nil {
            let work = DispatchWorkItem { [weak self] in
                guard let self, self.generation == requested, !self.panel.isVisible else { return }
                self.initialReveal = nil
                self.revealed = true
                self.onInitialPreviewsReady?()
            }
            initialReveal = work
            DispatchQueue.main.asyncAfter(deadline: .now() + Self.initialRevealGraceInterval, execute: work)
        }
        let checkReady: () -> Void = { [weak self] in
            guard let self, self.generation == requested, !self.panel.isVisible else { return }
            let settledCount = keys.prefix(max(1, targetCount)).filter {
                self.store.cached($0) != nil || self.failedInitialKeys.contains($0)
            }.count
            if settledCount >= max(1, targetCount) {
                self.markRevealed()
                self.onInitialPreviewsReady?()
            }
        }
        store.request(keys, waitForFootprint: false, onFailure: { [weak self] key in
            self?.failedInitialKeys.insert(key)
            checkReady()
        }) { _, _ in
            checkReady()
        }
    }

    /// Records that the chooser is being shown, ending any wait for initial thumbnails.
    func markRevealed() {
        cancelInitialReveal()
        revealed = true
    }

    /// Requests thumbnails for the cards the panel shows, visible ones first, and delivers them in batches.
    func requestVisiblePreviews() {
        guard panel.isVisible else { return }
        let requested = generation
        store.request(panel.previewRequestIDs.compactMap { keys[$0] }, onFailure: { [weak self] key in
            guard let self, self.generation == requested, self.panel.isVisible, self.keys[key.id] == key else { return }
            self.panel.previewFailed(for: key.id)
        }) { [weak self] key, image in
            guard let self, self.generation == requested, self.keys[key.id] == key else { return }
            self.pendingImages[key] = image
            // Deliver at once when this completes every card still waiting on screen.
            let missing = self.panel.missingVisiblePreviewIDs
            let readyIDs = Set(self.pendingImages.keys.filter { self.keys[$0.id] == $0 }.map(\.id))
            if !missing.isEmpty, Set(missing).isSubset(of: readyIDs) {
                self.flushQueuedImages(generation: requested)
                return
            }
            guard self.batchDelivery == nil else { return }
            let work = DispatchWorkItem { [weak self] in self?.flushQueuedImages(generation: requested) }
            self.batchDelivery = work
            DispatchQueue.main.asyncAfter(deadline: .now() + Self.batchInterval, execute: work)
        }
    }

    private func flushQueuedImages(generation requested: UInt64) {
        let images = pendingImages
        cancelQueuedImages()
        guard generation == requested, panel.isVisible else { return }
        panel.updateImages(Dictionary(uniqueKeysWithValues: images.compactMap { key, image in
            keys[key.id] == key ? (key.id, image) : nil
        }))
    }

    private func cancelInitialReveal() {
        initialReveal?.cancel()
        initialReveal = nil
        failedInitialKeys.removeAll()
    }
}
