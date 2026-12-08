import Foundation
import Photos
import UIKit

struct RecentPhotoAsset: Identifiable, Equatable {
    let id: String
    let fileName: String
}

/// PhotoKit recent photos loader powering the DeepSeek-style horizontal quick-pick strip inside the attachment drawer.
@MainActor
final class RecentPhotosStore: ObservableObject {
    @Published private(set) var items: [RecentPhotoAsset] = []
    @Published private(set) var thumbnails: [String: UIImage] = [:]
    @Published private(set) var isLoading = false
    @Published private(set) var permissionDenied = false

    private var assetsById: [String: PHAsset] = [:]
    private var activeRequestIds: [PHImageRequestID] = []
    private var pendingThumbnails: [String: UIImage] = [:]
    private var thumbnailFlushScheduled = false
    private var loadGeneration = 0

    private func cancelPendingRequests() {
        guard !activeRequestIds.isEmpty else { return }
        let manager = PHImageManager.default()
        for reqId in activeRequestIds {
            manager.cancelImageRequest(reqId)
        }
        activeRequestIds.removeAll(keepingCapacity: false)
    }

    func purgeThumbnails() {
        loadGeneration += 1
        cancelPendingRequests()
        pendingThumbnails.removeAll(keepingCapacity: false)
        thumbnailFlushScheduled = false
        thumbnails.removeAll(keepingCapacity: false)
    }

    private func enqueueThumbnail(_ image: UIImage, for assetId: String, generation: Int) {
        guard generation == loadGeneration else { return }
        pendingThumbnails[assetId] = image
        guard !thumbnailFlushScheduled else { return }
        thumbnailFlushScheduled = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.035) { [weak self] in
            guard let self else { return }
            self.thumbnailFlushScheduled = false
            guard generation == self.loadGeneration, !self.pendingThumbnails.isEmpty else {
                self.pendingThumbnails.removeAll(keepingCapacity: false)
                return
            }
            var merged = self.thumbnails
            for (k, v) in self.pendingThumbnails {
                merged[k] = v
            }
            self.pendingThumbnails.removeAll(keepingCapacity: false)
            self.thumbnails = merged
        }
    }

    func loadRecentPhotos(limit: Int = 16) {
        loadGeneration += 1
        cancelPendingRequests()
        pendingThumbnails.removeAll(keepingCapacity: false)
        let gen = loadGeneration
        isLoading = true
        permissionDenied = false

        Task { [self] in
            let status = await requestPhotoPermissionIfNeeded()
            guard gen == self.loadGeneration else { return }
            guard status == .authorized || status == .limited else {
                self.items = []
                self.assetsById = [:]
                self.permissionDenied = (status == .denied || status == .restricted)
                self.isLoading = false
                return
            }

            let fetched: [(asset: PHAsset, item: RecentPhotoAsset)] = await Task.detached(priority: .userInitiated) {
                let options = PHFetchOptions()
                options.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: false)]
                options.fetchLimit = max(1, min(limit, 24))
                let result = PHAsset.fetchAssets(with: .image, options: options)
                var list: [(PHAsset, RecentPhotoAsset)] = []
                list.reserveCapacity(result.count)
                result.enumerateObjects { asset, idx, _ in
                    // Avoid synchronous `PHAssetResource.assetResources(for:)` XPC per asset (which stalls 0.5–2s).
                    let ts = Int((asset.creationDate ?? Date()).timeIntervalSince1970)
                    let name = "photo_\(ts)_\(idx).jpg"
                    list.append((asset, RecentPhotoAsset(id: asset.localIdentifier, fileName: name)))
                }
                return list
            }.value

            guard gen == self.loadGeneration else { return }
            var map: [String: PHAsset] = [:]
            map.reserveCapacity(fetched.count)
            for pair in fetched {
                map[pair.item.id] = pair.asset
            }
            self.assetsById = map
            self.items = fetched.map(\.item)
            self.isLoading = false

            let pixelSide: CGFloat = ChatMemoryBudget.isConstrainedDevice ? 168 : 216
            let targetPixels = CGSize(width: pixelSide, height: pixelSide)
            let reqOpts = PHImageRequestOptions()
            reqOpts.deliveryMode = .highQualityFormat
            reqOpts.resizeMode = .fast
            reqOpts.isNetworkAccessAllowed = true
            let manager = PHImageManager.default()

            for pair in fetched {
                let assetId = pair.item.id
                if self.thumbnails[assetId] != nil { continue }
                let reqId = manager.requestImage(
                    for: pair.asset,
                    targetSize: targetPixels,
                    contentMode: .aspectFill,
                    options: reqOpts
                ) { [weak self] image, _ in
                    guard let image else { return }
                    Task { @MainActor [weak self] in
                        self?.enqueueThumbnail(image, for: assetId, generation: gen)
                    }
                }
                self.activeRequestIds.append(reqId)
            }
        }
    }

    func loadFullImageData(assetId: String) async -> (data: Data, fileName: String)? {
        let cachedAsset = assetsById[assetId]
        let fallbackName = items.first(where: { $0.id == assetId })?.fileName
            ?? "photo_\(Int(Date().timeIntervalSince1970)).jpg"

        let asset: PHAsset?
        if let cachedAsset {
            asset = cachedAsset
        } else {
            asset = await Task.detached(priority: .userInitiated) {
                PHAsset.fetchAssets(withLocalIdentifiers: [assetId], options: nil).firstObject
            }.value
        }
        guard let asset else { return nil }

        return await withCheckedContinuation { continuation in
            let options = PHImageRequestOptions()
            options.version = .current
            options.deliveryMode = .highQualityFormat
            options.isNetworkAccessAllowed = true
            let lock = NSLock()
            var resumed = false
            PHImageManager.default().requestImageDataAndOrientation(for: asset, options: options) { data, dataUTI, _, _ in
                lock.lock()
                if resumed {
                    lock.unlock()
                    return
                }
                resumed = true
                lock.unlock()
                guard let rawData = data, !rawData.isEmpty else {
                    continuation.resume(returning: nil)
                    return
                }
                let normalized: (data: Data, fileName: String) = autoreleasepool {
                    var fileName = fallbackName
                    if !fileName.contains(".") {
                        let ext: String
                        if let uti = dataUTI?.lowercased(), uti.contains("png") {
                            ext = "png"
                        } else if let uti = dataUTI?.lowercased(), uti.contains("heic") || uti.contains("heif") {
                            ext = "heic"
                        } else {
                            ext = "jpg"
                        }
                        fileName = "\(fileName).\(ext)"
                    }
                    let out = AttachmentStore.normalizeImageForUpload(data: rawData, fileName: fileName)
                    return (out.data, out.fileName)
                }
                continuation.resume(returning: normalized)
            }
        }
    }

    private func requestPhotoPermissionIfNeeded() async -> PHAuthorizationStatus {
        let current = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        if current != .notDetermined {
            return current
        }
        return await withCheckedContinuation { continuation in
            PHPhotoLibrary.requestAuthorization(for: .readWrite) { status in
                continuation.resume(returning: status)
            }
        }
    }
}
