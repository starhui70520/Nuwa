import Foundation
import Photos
import UIKit

/// 模块职责：基于 `PhotoKit` 异步加载系统相册近期图片缩略图与原图上传数据，驱动聊天输入栏附件抽屉内的 DeepSeek 风格横向快捷选图条。
/// 调用链与依赖：上游由 `ChatComposerView` / `InlineCameraTrayView` 观察与调用；下游依赖系统 `Photos` 框架、`ThumbnailBatch`（35ms 微批合并发布）、`ChatMemoryBudget` 及 `AttachmentStore.normalizeImageForUpload`。
/// 核心约束：
/// 1. 避免同步 XPC 卡顿：枚举 `PHAsset` 时绝不调用每次耗时 0.5~2s 的 `PHAssetResource.assetResources(for:)`，统一使用拍摄时间戳合成轻量文件名。
/// 2. 内存预算与代数隔离：受限内存设备自动缩减缩略图目标像素（168px vs 216px），抽屉收起或收到内存警告时可通过 `purgeThumbnails()` 递增批次代数、取消在途缩略图与原图 `PHImageRequestID` 并释放缩略图缓存。
/// 3. 原图按资产整组取消：同一 `localIdentifier` 的渐进/降质回调共用一个请求；`cancelFullImage` / `cancelAllFullImages` 取消该请求并只恢复一次 continuation。启动 iCloud 原图前由调用方预检附件槽位预算。

/// 相册近期图片条目轻量标识模型。
struct RecentPhotoAsset: Identifiable, Equatable {
    let id: String
    let fileName: String
}

/// 驱动附件面板横向近期照片快捷条的主线程可观察数据源。
@MainActor
final class RecentPhotosStore: ObservableObject {
    @Published private(set) var items: [RecentPhotoAsset] = []
    @Published private(set) var thumbnails: [String: UIImage] = [:]
    @Published private(set) var isLoading = false
    @Published private(set) var permissionDenied = false

    private var assetsById: [String: PHAsset] = [:]
    private var activeRequestIds: [PHImageRequestID] = []
    private var fullImageRequests: [String: FullImageRequest] = [:]
    private var batch = ThumbnailBatch<UIImage>()

    /// 同一原图资产的 PhotoKit 请求与只恢复一次的续体。渐进回调属于这一组，取消时整组作废。
    private nonisolated final class FullImageRequest: @unchecked Sendable {
        let id: PHImageRequestID
        private let lock = NSLock()
        private var continuation: CheckedContinuation<FullImageLoad, Never>?
        private var resumed = false

        init(id: PHImageRequestID, continuation: CheckedContinuation<FullImageLoad, Never>) {
            self.id = id
            self.continuation = continuation
        }

        nonisolated func resume(_ value: FullImageLoad) {
            lock.lock()
            let pending = resumed ? nil : continuation
            resumed = true
            continuation = nil
            lock.unlock()
            pending?.resume(returning: value)
        }
    }

    /// 承接可能同步返回的 PhotoKit 回调，避免请求句柄尚未绑定时丢失最终图或取消。
    private nonisolated final class FullImageDelivery: @unchecked Sendable {
        private let lock = NSLock()
        private var request: FullImageRequest?
        private var early: FullImageLoad?

        nonisolated func bind(_ request: FullImageRequest) {
            lock.lock()
            let queued = early
            self.request = request
            early = nil
            lock.unlock()
            if let queued { request.resume(queued) }
        }

        nonisolated func deliver(_ value: FullImageLoad) {
            lock.lock()
            let request = self.request
            if request == nil { early = value }
            lock.unlock()
            request?.resume(value)
        }
    }

    /// 原图拉取结果。取消与失败分开，避免收起抽屉时把未确认照片写成失败芯片。
    nonisolated enum FullImageLoad: Sendable {
        case ready(Data, String)
        case failed
        case cancelled
    }

    /// 已在草稿和在途原图请求占用的槽位达到上限时，不再发起 iCloud 原图下载。
    static func canStartOriginalLoad(existingAttachments: Int, inFlight: Int, maxCount: Int = AttachmentStore.maxCount) -> Bool {
        existingAttachments >= 0 && inFlight >= 0 && existingAttachments + inFlight < maxCount
    }

    private func cancelPendingRequests() {
        guard !activeRequestIds.isEmpty else { return }
        let manager = PHImageManager.default()
        for reqId in activeRequestIds {
            manager.cancelImageRequest(reqId)
        }
        activeRequestIds.removeAll(keepingCapacity: false)
    }

    /// 取消某一原图资产的整组请求（含尚未回调的 iCloud 下载）。
    func cancelFullImage(assetId: String) {
        guard let request = fullImageRequests.removeValue(forKey: assetId) else { return }
        PHImageManager.default().cancelImageRequest(request.id)
        request.resume(.cancelled)
    }

    /// 取消全部在途原图请求。
    func cancelAllFullImages() {
        let pending = fullImageRequests
        fullImageRequests.removeAll(keepingCapacity: false)
        let manager = PHImageManager.default()
        for request in pending.values {
            manager.cancelImageRequest(request.id)
            request.resume(.cancelled)
        }
    }

    /// 推进缩略图批次代数、取消所有在途 PhotoKit 缩略图与原图请求并清空内存中的 `UIImage` 字典。
    func purgeThumbnails() {
        batch.restart()
        cancelPendingRequests()
        cancelAllFullImages()
        isLoading = false
        thumbnails.removeAll(keepingCapacity: false)
    }

    private func enqueueThumbnail(_ image: UIImage, for assetId: String, generation: Int) {
        guard batch.enqueue(image, id: assetId, generation: generation) else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.035) { [weak self] in
            guard let self, let updates = self.batch.drain(generation: generation) else { return }
            self.thumbnails.merge(updates) { _, newest in newest }
        }
    }

    /// 请求相册读取权限（含 `.limited` 模式支持），后台拉取最新 `limit`（上限 24）张照片元数据并微批异步解码缩略图。
    func loadRecentPhotos(limit: Int = 16) {
        let gen = batch.restart()
        cancelPendingRequests()
        isLoading = true
        permissionDenied = false

        Task { [self] in
            let status = await requestPhotoPermissionIfNeeded()
            guard gen == self.batch.generation else { return }
            guard status == .authorized || status == .limited else {
                self.items = []
                self.thumbnails = [:]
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

            guard gen == self.batch.generation else { return }
            var map: [String: PHAsset] = [:]
            map.reserveCapacity(fetched.count)
            for pair in fetched {
                map[pair.item.id] = pair.asset
            }
            self.thumbnails = self.thumbnails.filter { map[$0.key] != nil }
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

    /// 按 `PHAsset.localIdentifier` 拉取照片当前版本完整数据（支持 iCloud 网络拉取），并在 `autoreleasepool` 中完成上传前图像格式归一化。
    /// 降质中间回调留在同一请求组内，只在最终图、失败或取消时恢复一次。
    func loadFullImageData(assetId: String) async -> FullImageLoad {
        cancelFullImage(assetId: assetId)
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
        guard let asset else { return .failed }

        let outcome: FullImageLoad = await withCheckedContinuation { continuation in
            let options = PHImageRequestOptions()
            options.version = .current
            options.deliveryMode = .highQualityFormat
            options.isNetworkAccessAllowed = true
            options.isSynchronous = false
            let manager = PHImageManager.default()
            let delivery = FullImageDelivery()
            let reqId = manager.requestImageDataAndOrientation(for: asset, options: options) { data, dataUTI, _, info in
                let cancelled = (info?[PHImageCancelledKey] as? Bool) == true
                if cancelled {
                    delivery.deliver(.cancelled)
                    return
                }
                if (info?[PHImageResultIsDegradedKey] as? Bool) == true {
                    return
                }
                guard let rawData = data, !rawData.isEmpty else {
                    delivery.deliver(.failed)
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
                delivery.deliver(.ready(normalized.data, normalized.fileName))
            }
            let request = FullImageRequest(id: reqId, continuation: continuation)
            delivery.bind(request)
            fullImageRequests[assetId] = request
        }
        fullImageRequests.removeValue(forKey: assetId)
        return outcome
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
