import AppKit
import Foundation
import ImageIO
import Observation

@Observable
@MainActor
final class ThumbnailCache {
    static let defaultMaxConcurrentDecodes = 4

    private struct PendingRequest {
        let id: String
        let url: URL
        var maxPixelSize: Int
    }

    private(set) var images: [String: NSImage] = [:]
    @ObservationIgnored private(set) var decodedMaxPixelSizes: [String: Int] = [:]

    @ObservationIgnored private let maxConcurrentDecodes: Int
    @ObservationIgnored private let cleanup = CleanupBag()
    @ObservationIgnored private var pendingQueue: [PendingRequest] = []
    @ObservationIgnored private var inFlightMaxPixelSizes: [String: Int] = [:]
    @ObservationIgnored private var generation: UInt64 = 0

    init(maxConcurrentDecodes: Int = ThumbnailCache.defaultMaxConcurrentDecodes) {
        self.maxConcurrentDecodes = max(1, maxConcurrentDecodes)
    }

    deinit {
        cleanup.cancelAndRemoveAll()
    }

    func ensureLoaded(for asset: SourceWallpaper, maxPixelSize: Int) {
        enqueue(asset: asset, maxPixelSize: maxPixelSize)
        pumpQueue()
    }

    func ensureLoaded(for assets: [SourceWallpaper], maxPixelSize: Int) {
        guard !assets.isEmpty else { return }
        for asset in assets {
            enqueue(asset: asset, maxPixelSize: maxPixelSize)
        }
        pumpQueue()
    }

    func prune(keeping validIDs: Set<String>) {
        for id in Array(images.keys) where !validIDs.contains(id) {
            images.removeValue(forKey: id)
        }
        for id in Array(decodedMaxPixelSizes.keys) where !validIDs.contains(id) {
            decodedMaxPixelSizes.removeValue(forKey: id)
        }
        pendingQueue.removeAll { !validIDs.contains($0.id) }
        for id in Array(inFlightMaxPixelSizes.keys) where !validIDs.contains(id) {
            inFlightMaxPixelSizes.removeValue(forKey: id)
            cleanup.clearTask(forKey: id)
        }
        pumpQueue()
    }

    func cancelAll() {
        generation &+= 1
        pendingQueue.removeAll()
        inFlightMaxPixelSizes.removeAll()
        cleanup.cancelAndRemoveAll()
    }

    #if DEBUG
    func setPreviewImage(_ image: NSImage, for assetID: String, maxPixelSize: Int = 560) {
        images[assetID] = image
        decodedMaxPixelSizes[assetID] = max(1, maxPixelSize)
    }
    #endif

    private func enqueue(asset: SourceWallpaper, maxPixelSize: Int) {
        let id = asset.sha256Prefix
        let targetSize = max(1, maxPixelSize)

        if images[id] != nil, (decodedMaxPixelSizes[id] ?? 0) >= targetSize {
            return
        }

        if let inFlightSize = inFlightMaxPixelSizes[id] {
            if inFlightSize >= targetSize {
                return
            }
            // Cancel lower-tier decode so a solo-preview upgrade starts promptly.
            inFlightMaxPixelSizes.removeValue(forKey: id)
            cleanup.clearTask(forKey: id)
        }

        if let existingIndex = pendingQueue.firstIndex(where: { $0.id == id }) {
            pendingQueue[existingIndex].maxPixelSize = max(pendingQueue[existingIndex].maxPixelSize, targetSize)
        } else {
            pendingQueue.append(
                PendingRequest(id: id, url: asset.storedURL, maxPixelSize: targetSize)
            )
        }
    }

    private func pumpQueue() {
        while inFlightMaxPixelSizes.count < maxConcurrentDecodes, !pendingQueue.isEmpty {
            let request = pendingQueue.removeFirst()

            if images[request.id] != nil, (decodedMaxPixelSizes[request.id] ?? 0) >= request.maxPixelSize {
                continue
            }

            inFlightMaxPixelSizes[request.id] = request.maxPixelSize
            let requestGeneration = generation
            let taskKey = request.id

            let task = Task { @MainActor [weak self] in
                let decodeTask = Task.detached(priority: .userInitiated) { () -> CGImage? in
                    guard !Task.isCancelled else { return nil }
                    return autoreleasepool {
                        guard let source = CGImageSourceCreateWithURL(request.url as CFURL, nil) else {
                            return nil
                        }
                        let primaryIndex = CGImageSourceGetPrimaryImageIndex(source)
                        let options: [CFString: Any] = [
                            kCGImageSourceCreateThumbnailFromImageAlways: true,
                            kCGImageSourceCreateThumbnailWithTransform: true,
                            kCGImageSourceThumbnailMaxPixelSize: request.maxPixelSize,
                            kCGImageSourceShouldCache: false,
                        ]
                        return CGImageSourceCreateThumbnailAtIndex(source, primaryIndex, options as CFDictionary)
                    }
                }

                let cgImage = await withTaskCancellationHandler {
                    await decodeTask.value
                } onCancel: {
                    decodeTask.cancel()
                }

                guard let self, !Task.isCancelled, self.generation == requestGeneration else {
                    return
                }

                if self.inFlightMaxPixelSizes[request.id] == request.maxPixelSize {
                    self.inFlightMaxPixelSizes.removeValue(forKey: request.id)
                    self.cleanup.clearTask(forKey: taskKey)
                }

                if let cgImage,
                   self.images[request.id] == nil || (self.decodedMaxPixelSizes[request.id] ?? 0) < request.maxPixelSize
                {
                    self.images[request.id] = NSImage(
                        cgImage: cgImage,
                        size: NSSize(width: cgImage.width, height: cgImage.height)
                    )
                    self.decodedMaxPixelSizes[request.id] = request.maxPixelSize
                }

                self.pumpQueue()
            }

            cleanup.setTask(task, forKey: taskKey)
        }
    }
}
