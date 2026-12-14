//
//  BVideoPlayPlugin.swift
//  BilibiliLive
//
//  Created by yicheng on 2024/5/24.
//

import AVKit
import UIKit

class BVideoPlayPlugin: NSObject, CommonPlayerPlugin {
    var onLoadFailure: ((String) -> Void)?
    var onStallRecoveryFailure: (() -> Void)?

    private weak var playerVC: AVPlayerViewController?
    private var playerDelegate: BilibiliVideoResourceLoaderDelegate?
    private let playInfo: PlayInfo
    private let playData: PlayerDetailData
    private let reportWatchHistory: Bool
    private let minimizeStalling: Bool
    private let isMuted: Bool
    private let mediaWarmupManager: PlayerMediaWarmupManager?
    private var currentQualityId: Int?
    private var pendingPlaybackStart: (time: CMTime, shouldResume: Bool, alreadySeeked: Bool)?
    var handlesPlaybackStart: Bool { true }
    // 記錄最近一次實際使用的畫質模式，切換 CDN host 時原樣復用。
    private var currentQualitySelection = BVideoQualitySelection.settingsDefault

    private var networkLogTimer: Timer?
    private var lastNetworkLogAt: TimeInterval?
    private var lastStalls = 0
    private var lastDroppedFrames = 0
    private var cdnProbeReport = ""
    private var isProbingCDN = false
    private var lastKnownPlaybackRate: Double
    private weak var loadingStatusLabel: UILabel?
    /// 当前会话实际传输模式（创建播放资源时快照；设置只影响新建会话）。
    private var transportMode: MediaTransportMode = .direct
    /// 加速不可恢复时的播放器级直连恢复次数（有界，避免无限重试）。
    private var acceleratedRecoveryAttempts = 0
    private let maxAcceleratedRecoveries = 1
    /// 单调时钟记录的连续等待起点（systemUptime 秒）。nil 表示当前不在等待。
    private var acceleratedWaitingSince: TimeInterval?

    /// Falls back to direct transport after 60s of continuous waiting; progress or a user pause resets it.
    private func noteAcceleratedWaiting(isWaiting: Bool) {
        guard isWaiting else {
            acceleratedWaitingSince = nil
            return
        }
        let now = ProcessInfo.processInfo.systemUptime
        guard let since = acceleratedWaitingSince else {
            acceleratedWaitingSince = now
            return
        }
        guard now - since >= 60 else { return }
        acceleratedWaitingSince = nil
        Logger.info("[cdn] 加速模式持续等待超 60s，尝试直连恢复")
        Task { @MainActor [weak self] in
            await self?.recoverAcceleratedToDirect()
        }
    }

    private var stallMonitor = PlaybackStallMonitor()
    private var isEvaluatingHostSwitch = false
    private var hostRecoveryTask: Task<Void, Never>?
    private var hostRecoveryID = 0
    private let networkLogInterval: TimeInterval = 5
    /// 以實際可播放時間設定緩衝；1.75x 以上提高到 20 秒，上限 40 媒體秒，
    /// 避免直接回到固定 60 秒而增加 seek 的分片請求負擔。
    private let baseForwardBufferDuration: TimeInterval = 15
    private let maximumForwardBufferDuration: TimeInterval = 40
    /// CDN 实测吞吐至少要高于「平均码率 × 播放速度」一些，才能吸收分片峰值与网络抖动。
    private let throughputHeadroom = 1.5
    private var loadTask: Task<Void, Never>?
    private var loadGeneration = 0
    private var preparingLoadGeneration: Int?

    init(playInfo: PlayInfo,
         detailData: PlayerDetailData,
         reportWatchHistory: Bool = true,
         minimizeStalling: Bool = true,
         isMuted: Bool = false,
         initialPlaybackRate: Float = Settings.mediaPlayerSpeed.value,
         mediaWarmupManager: PlayerMediaWarmupManager? = nil)
    {
        self.playInfo = playInfo
        playData = detailData
        self.reportWatchHistory = reportWatchHistory
        self.minimizeStalling = minimizeStalling
        self.isMuted = isMuted
        lastKnownPlaybackRate = Double(initialPlaybackRate)
        self.mediaWarmupManager = mediaWarmupManager
        currentQualityId = playData.videoPlayURLInfo.quality
    }

    deinit {
        networkLogTimer?.invalidate()
        hostRecoveryTask?.cancel()
    }

    /// 供 DebugPlugin 浮层显示的网络诊断信息
    var networkDebugInfo: String {
        var lines = [String]()
        if let mode = playerDelegate?.effectiveTransportMode, mode != .direct {
            lines.append("transport: \(mode == .accelerated ? "accel" : "proxy")")
        }
        if let host = playerDelegate?.currentSegmentHost {
            lines.append("segment host: \(host)")
        }
        if let accel = playerDelegate?.accelerationDebugInfo, !accel.isEmpty {
            lines.append(accel)
        }
        if !cdnProbeReport.isEmpty {
            lines.append(cdnProbeReport)
        }
        return lines.joined(separator: "\n")
    }

    func playerDidFail(player _: AVPlayer) {
        // 加速传输整体失败时有限恢复为直连；用户暂停时不擅自续播（由恢复路径保护）。
        guard transportMode == .accelerated else { return }
        Task { @MainActor [weak self] in
            await self?.recoverAcceleratedToDirect()
        }
    }

    func addViewToPlayerOverlay(container: UIView) {
        let label = UILabel()
        label.backgroundColor = UIColor.black.withAlphaComponent(0.7)
        label.textColor = .white
        label.font = .systemFont(ofSize: 24)
        label.textAlignment = .center
        label.layer.cornerRadius = 12
        label.layer.masksToBounds = true
        label.isHidden = true
        container.addSubview(label)
        label.snp.makeConstraints { make in
            make.centerX.equalToSuperview()
            make.bottom.equalToSuperview().inset(100)
            make.width.equalTo(340)
            make.height.equalTo(54)
        }
        loadingStatusLabel = label
    }

    private func showLoadingStatus(_ message: String?) {
        guard Thread.isMainThread else {
            DispatchQueue.main.async { [weak self] in
                self?.showLoadingStatus(message)
            }
            return
        }
        loadingStatusLabel?.text = message
        loadingStatusLabel?.isHidden = message == nil
    }

    func setPlaybackRate(_ rate: Float) {
        lastKnownPlaybackRate = Double(rate)
        if let player = playerVC?.player {
            updateForwardBuffer(for: player)
        }
    }

    func playerDidLoad(playerVC: AVPlayerViewController) {
        self.playerVC = playerVC
        playerVC.player = nil
        startLoad(urlInfo: playData.videoPlayURLInfo,
                  playerInfo: playData.playerInfo,
                  qualitySelection: currentQualitySelection)
    }

    func playerWillStart(player: AVPlayer) {
        guard let start = pendingPlaybackStart else { return }
        pendingPlaybackStart = nil
        let generation = loadGeneration
        // 等所有 ready hooks（含倍速設定）完成後才跳轉；舊載入的完成回呼不得啟動新影片。
        Task { @MainActor [weak self, weak player] in
            guard let self, let player,
                  self.loadGeneration == generation, self.playerVC?.player === player
            else { return }
            player.pause()
            let restored: Bool
            if start.alreadySeeked {
                restored = true
            } else if start.time > .zero {
                restored = await player.seek(to: start.time,
                                             toleranceBefore: .zero,
                                             toleranceAfter: .zero)
            } else {
                restored = true
            }
            guard self.loadGeneration == generation, self.playerVC?.player === player,
                  !Task.isCancelled
            else { return }
            guard restored else {
                Logger.warn("[player] 恢復播放進度失敗，保持暫停")
                return
            }
            if start.shouldResume {
                player.play()
            }
            self.showLoadingStatus(nil)
        }
    }

    func playerDidStart(player: AVPlayer) {
        updateForwardBuffer(for: player)
        startNetworkLogging()
    }

    func playerDidChange(player: AVPlayer) {
        stallMonitor.resetPlayback()
        // 起播就卡在 waiting 時未必有 playerDidStart 或 access log，仍須監測。
        startNetworkLogging()
    }

    func playerDidStall(player: AVPlayer) {
        checkPlaybackHealth()
    }

    func playerDidEnd(player: AVPlayer) {
        stallMonitor.resetPlayback()
        stopNetworkLogging()
    }

    func playerDidCleanUp(player: AVPlayer) {
        stopNetworkLogging()
        stallMonitor.resetPlayback()
        player.pause()
        player.replaceCurrentItem(with: nil)
    }

    func addMenuItems(current: inout [UIMenuElement]) -> [UIMenuElement] {
        // 挂进「播放设置」，与 Debug 并列（依赖 SpeedChangerPlugin 先创建 setting 菜单）
        let action = UIAction(title: isProbingCDN ? "CDN 测速中…" : "CDN 测速",
                              image: UIImage(systemName: "speedometer"))
        { [weak self] _ in
            self?.probeCDN()
        }
        if let setting = current.compactMap({ $0 as? UIMenu })
            .first(where: { $0.identifier == UIMenu.Identifier(rawValue: "setting") }),
            let index = current.firstIndex(of: setting)
        {
            current[index] = setting.replacingChildren(setting.children + [action])
            return []
        }
        return []
    }

    private func probeCDN() {
        guard !isProbingCDN else { return }
        let candidates = playerDelegate?.cdnCandidates ?? []
        guard !candidates.isEmpty else {
            cdnProbeReport = "无候选 CDN"
            return
        }
        let currentHost = playerDelegate?.currentSegmentHost
        isProbingCDN = true
        cdnProbeReport = "CDN 测速中…"
        showLoadingStatus("正在測試 CDN…")
        Task { @MainActor [weak self] in
            let report = await CDNDiagnostics.run(urls: candidates, currentHost: currentHost)
            self?.cdnProbeReport = report
            self?.isProbingCDN = false
            self?.showLoadingStatus(nil)
        }
    }

    private func startNetworkLogging() {
        guard networkLogTimer == nil else { return }
        let timer = Timer(timeInterval: 1, repeats: true) { [weak self] _ in
            guard let self else { return }
            self.checkPlaybackHealth()
            let now = ProcessInfo.processInfo.systemUptime
            if self.lastNetworkLogAt.map({ now - $0 >= self.networkLogInterval }) ?? true {
                self.lastNetworkLogAt = now
                self.logNetworkStatus()
            }
        }
        networkLogTimer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    private func stopNetworkLogging() {
        networkLogTimer?.invalidate()
        networkLogTimer = nil
        lastNetworkLogAt = nil
    }

    private func logNetworkStatus() {
        guard let player = playerVC?.player,
              let item = player.currentItem,
              let event = item.accessLog()?.events.last
        else { return }
        // event.uri 是内部 variant playlist 的地址（我们用的是自定义 atv://dash/N scheme），
        // 解析出来的 host 恒为 "dash"，跟实际连的 CDN 无关；真实 host 记录在 playerDelegate 里。
        let host = playerDelegate?.currentSegmentHost ?? "-"
        let observedBps = event.observedBitrate
        let indicatedBps = event.indicatedBitrate
        let effectiveIndicated = effectiveIndicatedBitrate(from: indicatedBps)
        let observed = String(format: "%.1f", observedBps / 1_000_000)
        let indicated = String(format: "%.1f", indicatedBps / 1_000_000)
        let effective = String(format: "%.1f", effectiveIndicated / 1_000_000)
        let stalls = event.numberOfStalls
        let dropped = event.numberOfDroppedVideoFrames
        let tcs = player.timeControlStatus
        let waiting = player.reasonForWaitingToPlay?.rawValue ?? "-"
        let keepUp = item.isPlaybackLikelyToKeepUp
        let buffered = bufferedSeconds(of: item)
        let playbackRate = effectivePlaybackRate(for: player)
        let requiredMbps = requiredThroughputMbps(playbackRate: playbackRate)
        let stallDelta = stalls - lastStalls
        let position = item.currentTime().seconds
        let resolution = item.presentationSize
        Logger.info("playback host \(host) rate \(String(format: "%.2f", playbackRate))x position \(String(format: "%.1f", position))s resolution \(Int(resolution.width))x\(Int(resolution.height)) required \(String(format: "%.1f", requiredMbps))Mbps observed \(observed)Mbps indicated \(indicated)Mbps effective \(effective)Mbps stalls \(stalls)(+\(stallDelta)) dropped \(dropped)(+\(dropped - lastDroppedFrames)) serverChanges \(event.numberOfServerAddressChanges) tcs \(tcs.rawValue) wait \(waiting) keepUp \(keepUp) buffered \(String(format: "%.1f", buffered))s")
        lastStalls = stalls
        lastDroppedFrames = dropped
    }

    /// 用户明确暂停（.paused）。卡缓冲/断网时是 .waitingToPlayAtSpecifiedRate，仍应做健康检测。
    private var isUserPaused: Bool {
        playerVC?.player?.timeControlStatus == .paused
    }

    private var isWaitingToPlay: Bool {
        playerVC?.player?.timeControlStatus == .waitingToPlayAtSpecifiedRate
    }

    /// access log 的 indicated 在起播/loading 时常为 0 或负值；日志里的 effective 用流声明平均带宽兜底。
    private func effectiveIndicatedBitrate(from accessLogIndicated: Double) -> Double {
        if accessLogIndicated > 0 { return accessLogIndicated }
        guard let declared = playerDelegate?.primaryVideoBandwidth, declared > 0 else { return 0 }
        return Double(declared)
    }

    /// AVPlayer.rate 是目前選擇的播放速度；等待緩衝時沿用最後的非零速率，
    /// 避免將倍速吞吐需求誤算成 0 或退回預設值。
    private func effectivePlaybackRate(for player: AVPlayer) -> Double {
        if player.rate > 0 {
            lastKnownPlaybackRate = Double(player.rate)
        }
        return lastKnownPlaybackRate
    }

    private func requiredThroughputMbps(playbackRate: Double) -> Double {
        let averageBitrate = Double((playerDelegate?.primaryVideoBandwidth ?? 0) +
            PlayerMediaFactory.audioBandwidth(from: playData.videoPlayURLInfo))
        return averageBitrate * playbackRate * throughputHeadroom / 1_000_000
    }

    private func forwardBufferDuration(playbackRate: Double) -> TimeInterval {
        let playableSeconds: TimeInterval = playbackRate >= 1.75 ? 20 : baseForwardBufferDuration
        return min(maximumForwardBufferDuration, playableSeconds * max(1, playbackRate))
    }

    private func updateForwardBuffer(for player: AVPlayer) {
        guard let item = player.currentItem else { return }
        let playbackRate = effectivePlaybackRate(for: player)
        let duration = forwardBufferDuration(playbackRate: playbackRate)
        guard item.preferredForwardBufferDuration != duration else { return }
        item.preferredForwardBufferDuration = duration
        Logger.info("[buffer] rate \(String(format: "%.2f", playbackRate))x, forward buffer \(String(format: "%.0f", duration))s media time")
    }

    private func bufferedSeconds(of item: AVPlayerItem) -> Double {
        let current = item.currentTime().seconds
        guard current.isFinite else { return 0 }

        // seek 后 loadedTimeRanges 可能同时保留旧位置与新位置，不能假设第一个 range
        // 就是当前播放区间。
        for value in item.loadedTimeRanges {
            let range = value.timeRangeValue
            let start = range.start.seconds
            let end = start + range.duration.seconds
            guard start.isFinite, end.isFinite else { continue }
            if current >= start, current <= end {
                return max(0, end - current)
            }
        }
        return 0
    }

    private func checkPlaybackHealth() {
        guard let player = playerVC?.player, let item = player.currentItem else { return }
        // 加速模式已在下载器内做 CDN 调度、竞速和隔离，不再重复测速/换 host；
        // 只有整体不可恢复时才走有限的播放器级直连恢复，避免两层同时竞争控制权。
        if transportMode == .accelerated {
            // The player stays paused until its first item is ready, so a pending start
            // counts as waiting too.
            let isStarting = pendingPlaybackStart?.shouldResume == true
            noteAcceleratedWaiting(isWaiting: preparingLoadGeneration == nil && (isWaitingToPlay || isStarting))
            return
        }
        let position = item.currentTime().seconds
        let duration = item.duration.seconds
        let hasEnded = duration.isFinite && position.isFinite && position >= duration
        let shouldRecover = stallMonitor.shouldRecover(
            at: ProcessInfo.processInfo.systemUptime,
            position: position,
            isPlayingOrWaiting: player.timeControlStatus != .paused &&
                item.status != .failed && !hasEnded && pendingPlaybackStart == nil &&
                preparingLoadGeneration == nil,
            isRecovering: isEvaluatingHostSwitch
        )
        guard shouldRecover else { return }

        let currentHost = playerDelegate?.currentSegmentHost ?? playerDelegate?.prewarmedVideoHost ?? "-"
        let requiredMbps = requiredThroughputMbps(playbackRate: effectivePlaybackRate(for: player))
        Logger.info("[cdn] 播放進度持續 \(Int(stallMonitor.stallDuration)) 秒未推進，測試備援 (host=\(currentHost), waiting=\(isWaitingToPlay))")
        // 先同步設旗標，避免 timer 與 stall notification 同時啟動兩次恢復。
        isEvaluatingHostSwitch = true
        hostRecoveryID += 1
        let recoveryID = hostRecoveryID
        hostRecoveryTask = Task { @MainActor [weak self] in
            await self?.evaluateHostSwitch(currentHost: currentHost,
                                           requiredMbps: requiredMbps,
                                           stalledPosition: position,
                                           recoveryID: recoveryID)
        }
    }

    @MainActor
    private func evaluateHostSwitch(currentHost: String,
                                    requiredMbps: Double,
                                    stalledPosition: Double,
                                    recoveryID: Int) async
    {
        defer {
            if hostRecoveryID == recoveryID {
                isEvaluatingHostSwitch = false
                hostRecoveryTask = nil
                if pendingPlaybackStart == nil { showLoadingStatus(nil) }
            }
        }
        guard !Task.isCancelled, !isUserPaused else { return }
        let candidates = playerDelegate?.cdnCandidates ?? []
        guard candidates.contains(where: { URLComponents(string: $0)?.host != currentHost }) else {
            onStallRecoveryFailure?()
            return
        }
        showLoadingStatus("正在測試備援 CDN…")

        Logger.info("[cdn] \(currentHost) 因卡顿重新测速 \(candidates.count) 个候选")
        let generation = loadGeneration
        await CDNDiagnostics.invalidate(host: currentHost)
        let results = await CDNDiagnostics.probeForRecovery(urls: candidates, currentHost: currentHost, requiredMbps: requiredMbps)
        guard !Task.isCancelled, hostRecoveryID == recoveryID,
              loadGeneration == generation, let player = playerVC?.player,
              let item = player.currentItem, item.status != .failed
        else { return }
        // 测速是异步的，期间用户可能已手动暂停；换源会重建 AVPlayer，必须取消
        guard !isUserPaused else {
            Logger.info("[cdn] 用户已暂停，取消 host 切换")
            return
        }
        // 測速期間已恢復播放或使用者 seek，就取消舊位置的恢復，不額外重建播放器。
        if PlaybackStallMonitor.positionChanged(from: stalledPosition, to: item.currentTime().seconds) {
            stallMonitor.resetPlayback()
            return
        }
        let ranked = results.filter { $0.effectiveMbps != nil }.sorted { ($0.effectiveMbps ?? -1) > ($1.effectiveMbps ?? -1) }
        guard !ranked.isEmpty else {
            Logger.info("[cdn] 候选测速全部失败，保持 \(currentHost)")
            onStallRecoveryFailure?()
            return
        }

        // 优先更快的非当前节点；若短测速仍显示当前最快，则取第二名做强制尝试
        let alternate = ranked.first(where: { $0.host != currentHost })
        guard let target = alternate, let targetMbps = target.effectiveMbps else {
            Logger.info("[cdn] 没有其他可用候选，保持 \(currentHost)")
            onStallRecoveryFailure?()
            return
        }
        let currentProbeMbps = ranked.first(where: { $0.host == currentHost })?.effectiveMbps
        let currentMbps = Self.recoveryComparisonMbps(
            probedMbps: currentProbeMbps,
            observedBitrate: playerVC?.player?.currentItem?.accessLog()?.events.last?.observedBitrate
        )
        let reason: String
        if requiredMbps > 0, targetMbps >= requiredMbps,
           currentMbps.map({ $0 < requiredMbps }) ?? true
        {
            reason = "满足倍速吞吐需求"
        } else if let currentMbps, targetMbps > currentMbps * 1.3 {
            reason = "测速明显更快"
        } else if let currentMbps, targetMbps >= currentMbps * 0.7 {
            // 短测速乐观且接近时，当前节点已真实卡顿，强制换一个试试
            reason = "测速接近但已卡顿，强制尝试"
        } else if currentMbps == nil {
            reason = "当前节点测速失败"
        } else {
            // 目前節點已實際停住，短 Range 測速即使較高也不能否決可連線的備援。
            reason = "持續卡頓，嘗試可用備援"
        }

        Logger.info("[cdn] 切换 host: \(currentHost) -> \(target.host) (实测\(String(format: "%.1f", targetMbps))Mbps, 需求\(String(format: "%.1f", requiredMbps))Mbps, \(reason))")
        showLoadingStatus("正在切換 CDN…")
        if !(await switchHost(to: target.host)), !Task.isCancelled,
           hostRecoveryID == recoveryID, !isUserPaused
        {
            onStallRecoveryFailure?()
        }
    }

    /// 已有緩衝風險時，熱檔頭的瞬間速度不能蓋過播放器實際下載吞吐。
    private static func recoveryComparisonMbps(probedMbps: Double?, observedBitrate: Double?) -> Double? {
        guard let probedMbps, let observedBitrate,
              observedBitrate.isFinite, observedBitrate > 0
        else { return probedMbps }
        return min(probedMbps, observedBitrate / 1_000_000)
    }

    @MainActor
    private func switchHost(to host: String) async -> Bool {
        guard let previousPlayer = playerVC?.player, !isUserPaused else { return false }
        do {
            let generation = beginLoadGeneration(cancelRecovery: false)
            try await playmedia(urlInfo: playData.videoPlayURLInfo,
                                playerInfo: playData.playerInfo,
                                generation: generation,
                                qualitySelection: currentQualitySelection,
                                preferredHost: host,
                                isQualitySwitch: true,
                                forceTransport: transportMode)
            return playerVC?.player !== previousPlayer
        } catch is CancellationError {
            return false
        } catch {
            Logger.warn("[cdn] 切换 host 失败: \(error)")
            return false
        }
    }

    func playerDidDismiss(playerVC: AVPlayerViewController) {
        guard reportWatchHistory else { return }
        guard let currentTime = playerVC.player?.currentTime().seconds, currentTime > 0 else { return }
        WebRequest.reportWatchHistory(aid: playData.aid, cid: playData.cid, currentTime: Int(currentTime), epid: playData.epid, seasonId: playData.seasonId, subType: playData.subType)
    }

    func playerWillCleanUp(playerVC: AVPlayerViewController) {
        invalidatePendingLoad(tearingDown: true)
        showLoadingStatus(nil)
    }

    private func startLoad(urlInfo: VideoPlayURLInfo,
                           playerInfo: PlayerInfo?,
                           qualitySelection: BVideoQualitySelection,
                           isQualitySwitch: Bool = false)
    {
        acceleratedRecoveryAttempts = 0
        acceleratedWaitingSince = nil
        transportMode = Settings.multiCDNEnabled ? .accelerated : .direct
        let generation = beginLoadGeneration()
        loadTask = Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                try await self.playmedia(urlInfo: urlInfo,
                                         playerInfo: playerInfo,
                                         generation: generation,
                                         qualitySelection: qualitySelection,
                                         isQualitySwitch: isQualitySwitch)
            } catch is CancellationError {
                return
            } catch {
                guard !Task.isCancelled,
                      self.loadGeneration == generation,
                      self.playerVC != nil
                else { return }
                Logger.warn("[player] Failed to prepare media: \(error)")
                self.onLoadFailure?(error.localizedDescription)
            }
        }
    }

    private func cancelHostRecovery() {
        hostRecoveryTask?.cancel()
        hostRecoveryTask = nil
        hostRecoveryID += 1
        isEvaluatingHostSwitch = false
    }

    private func beginLoadGeneration(cancelRecovery: Bool = true) -> Int {
        if cancelRecovery { cancelHostRecovery() }
        loadTask?.cancel()
        loadTask = nil
        loadGeneration += 1
        return loadGeneration
    }

    private func invalidatePendingLoad(tearingDown: Bool) {
        cancelHostRecovery()
        loadTask?.cancel()
        loadTask = nil
        loadGeneration += 1
        playerDelegate = nil
        preparingLoadGeneration = nil
        pendingPlaybackStart = nil
        showLoadingStatus(nil)
        if tearingDown {
            playerVC = nil
        }
    }

    private func ensureActiveLoad(_ generation: Int) throws -> AVPlayerViewController {
        guard !Task.isCancelled,
              loadGeneration == generation,
              let playerVC
        else {
            throw CancellationError()
        }
        return playerVC
    }

    @MainActor
    private func playmedia(urlInfo: VideoPlayURLInfo,
                           playerInfo: PlayerInfo?,
                           generation: Int,
                           qualitySelection: BVideoQualitySelection,
                           preferredHost: String? = nil,
                           isQualitySwitch: Bool = false,
                           forceTransport: MediaTransportMode? = nil,
                           restart: (time: CMTime, shouldResume: Bool)? = nil) async throws
    {
        _ = try ensureActiveLoad(generation)
        preparingLoadGeneration = generation
        defer {
            if preparingLoadGeneration == generation { preparingLoadGeneration = nil }
        }
        let prepared = try await preparedMedia(urlInfo: urlInfo,
                                               playerInfo: playerInfo,
                                               qualitySelection: qualitySelection,
                                               preferredHost: preferredHost,
                                               isQualitySwitch: isQualitySwitch,
                                               forceTransport: forceTransport)
        // The await above may finish after a newer load generation. Validate
        // before retaining its resource-loader delegate or touching the player.
        let playerVC = try ensureActiveLoad(generation)
        if isQualitySwitch, restart == nil, let oldPlayer = playerVC.player {
            let seconds = oldPlayer.currentTime().seconds
            guard seconds.isFinite, seconds >= 0 else {
                Logger.warn("[player] 無有效播放進度，取消切換")
                return
            }
        }
        let delegate = prepared.delegate

        // AVKit 不允许在同一场全屏播放里反复切换该属性，因此只在首次装配资源时计算一次。
        if !isQualitySwitch {
            playerVC.appliesPreferredDisplayCriteriaAutomatically = shouldApplyContentMatch(delegate: delegate)
        }

        guard await prepare(toPlay: prepared.asset,
                            generation: generation,
                            preservingPlayback: isQualitySwitch,
                            restart: restart)
        else { return }
        playerDelegate = delegate
        // 以实际传输模式为准：代理启动失败时播放列表已回退直连 URI，不得按加速处理。
        transportMode = delegate.effectiveTransportMode
        acceleratedWaitingSince = nil
        currentQualitySelection = qualitySelection
        lastStalls = 0
        lastDroppedFrames = 0
    }

    @MainActor
    private func preparedMedia(urlInfo: VideoPlayURLInfo,
                               playerInfo: PlayerInfo?,
                               qualitySelection: BVideoQualitySelection,
                               preferredHost: String?,
                               isQualitySwitch: Bool,
                               forceTransport: MediaTransportMode? = nil) async throws -> PreparedPlayerMedia
    {
        // 传输模式快照：设置只影响新建播放资源，已开始的不重建
        let mode = forceTransport ?? (Settings.multiCDNEnabled ? .accelerated : .direct)
        // 所有起播路徑（含已暖機資源）先驗證目前影片與倍速需要的吞吐。
        // 明確選定的節點與執行中的切換則維持指定 host。
        var resolvedHost = preferredHost ?? CDNNodeStore.fixedSelectedHost
        if resolvedHost == nil, mode != .accelerated {
            let candidates = PlayerMediaFactory.primaryCDNCandidates(from: urlInfo, qualitySelection: qualitySelection)
            showLoadingStatus("正在選擇穩定 CDN…")
            defer { showLoadingStatus(nil) }
            resolvedHost = await CDNDiagnostics.pickFastestHost(
                urls: candidates,
                requiredMbps: PlayerMediaFactory.requiredThroughputMbps(from: urlInfo,
                                                                        qualitySelection: qualitySelection,
                                                                        playbackRate: lastKnownPlaybackRate)
            )
            try Task.checkCancellation()
        }
        // Accelerated mode skips the startup probe, so warmed media is usable without a resolved host.
        if !isQualitySwitch,
           qualitySelection == .settingsDefault,
           resolvedHost != nil || mode == .accelerated,
           let mediaWarmupManager
        {
            return try await mediaWarmupManager.preparedMedia(for: playInfo,
                                                              preferredHost: resolvedHost,
                                                              transportMode: mode)
        }

        return try await PlayerMediaFactory.prepare(aid: playData.aid,
                                                    urlInfo: urlInfo,
                                                    playerInfo: playerInfo,
                                                    qualitySelection: qualitySelection,
                                                    preferredHost: resolvedHost,
                                                    transportMode: mode)
    }

    /// Bounded fallback that rebuilds the media as direct, keeping position and pause intent.
    @MainActor
    private func recoverAcceleratedToDirect() async {
        guard transportMode == .accelerated else { return }
        guard acceleratedRecoveryAttempts < maxAcceleratedRecoveries else {
            Logger.info("[cdn] 加速恢复次数已达上限，不再自动恢复")
            return
        }
        guard let player = playerVC?.player else { return }

        // A player that never became ready, or already failed, cannot report a reliable
        // position or intent, so restart from an explicit one. A stalled player keeps its
        // own progress through prepare(preservingPlayback:), as a CDN host switch does.
        let restart: (time: CMTime, shouldResume: Bool)?
        if let pending = pendingPlaybackStart {
            restart = (pending.time, pending.shouldResume)
        } else if player.currentItem?.status == .failed {
            let seconds = player.currentTime().seconds
            let position = seconds.isFinite && seconds > 0 ? seconds : Double(max(0, playData.playerStartPos ?? 0))
            restart = (CMTime(seconds: position, preferredTimescale: 600), true)
        } else {
            guard !isUserPaused else { return }
            restart = nil
        }
        acceleratedRecoveryAttempts += 1
        Logger.info("[cdn] 加速传输不可恢复，第 \(acceleratedRecoveryAttempts) 次回退直连")

        do {
            let generation = beginLoadGeneration()
            try await playmedia(urlInfo: playData.videoPlayURLInfo,
                                playerInfo: playData.playerInfo,
                                generation: generation,
                                qualitySelection: currentQualitySelection,
                                isQualitySwitch: true,
                                forceTransport: .direct,
                                restart: restart)
        } catch is CancellationError {
            return
        } catch {
            Logger.warn("[cdn] 加速回退直连失败: \(error)")
        }
        // The stalled player is still installed, so nothing recovered. A failed item is
        // already reported through playerDidFail.
        if !Task.isCancelled, playerVC?.player === player, player.currentItem?.status != .failed {
            onStallRecoveryFailure?()
        }
    }

    @MainActor
    func switchQuality(to selection: BVideoQualitySelection) async {
        guard playerVC?.player != nil else { return }

        currentQualityId = selection.qualityId

        // 重新加载视频，使用新的画质
        do {
            let generation = beginLoadGeneration()
            try await playmedia(urlInfo: playData.videoPlayURLInfo,
                                playerInfo: playData.playerInfo,
                                generation: generation,
                                qualitySelection: selection,
                                isQualitySwitch: true,
                                forceTransport: acceleratedRecoveryAttempts >= maxAcceleratedRecoveries ? .direct : nil)
        } catch is CancellationError {
            return
        } catch {
            Logger.warn("[quality] Failed to switch quality: \(error)")
        }
    }

    private func shouldApplyContentMatch(delegate: BilibiliVideoResourceLoaderDelegate) -> Bool {
        guard Settings.contentMatch else { return false }
        guard Settings.contentMatchOnlyInHDR else { return true }
        return delegate.isHDR == true
    }

    @MainActor
    private func prepare(toPlay asset: AVURLAsset,
                         generation: Int,
                         preservingPlayback: Bool,
                         restart: (time: CMTime, shouldResume: Bool)?) async -> Bool
    {
        guard loadGeneration == generation,
              !Task.isCancelled,
              let playerVC
        else { return false }
        let playerItem = AVPlayerItem(asset: asset)

        // 设置 preferredPeakBitRate 为一个很高的值，让 AVPlayer 优先选择高码率流
        // 0 表示无限制，让 AVPlayer 根据网络条件自动选择最高可用码率
        playerItem.preferredPeakBitRate = 0

        // 1.75x／2x 保留約 20 秒實際播放緩衝，其餘速率保留原本約 15 秒。
        playerItem.preferredForwardBufferDuration = forwardBufferDuration(
            playbackRate: lastKnownPlaybackRate
        )

        let player = AVPlayer(playerItem: playerItem)
        // 字幕由使用者透過 AVPlayerViewController 的字幕選單明確控制。
        // 若保留自動 media selection，倒退造成 HLS/WebVTT 重新載入時，
        // AVPlayer 可能依系統偏好短暫重新選取已關閉的字幕。
        player.appliesMediaSelectionCriteriaAutomatically = false
        player.automaticallyWaitsToMinimizeStalling = minimizeStalling
        player.isMuted = isMuted
        player.defaultRate = Float(lastKnownPlaybackRate)
        guard loadGeneration == generation, !Task.isCancelled else {
            player.pause()
            player.replaceCurrentItem(with: nil)
            return false
        }
        // 舊播放器留在畫面上，等新來源跳到原進度後再交換，避免閃出影片開頭。
        if let restart {
            pendingPlaybackStart = (restart.time, restart.shouldResume, false)
        } else if preservingPlayback, let oldPlayer = playerVC.player {
            let time = oldPlayer.currentTime()
            let shouldResume = oldPlayer.timeControlStatus != .paused
            oldPlayer.pause()
            let seekTimeout = Task { @MainActor in
                try? await Task.sleep(nanoseconds: 8_000_000_000)
                guard !Task.isCancelled else { return }
                player.currentItem?.cancelPendingSeeks()
            }
            let restored = await player.seek(to: time, toleranceBefore: .zero, toleranceAfter: .zero)
            seekTimeout.cancel()
            guard loadGeneration == generation, !Task.isCancelled,
                  self.playerVC === playerVC, playerVC.player === oldPlayer, restored
            else {
                if shouldResume, playerVC.player === oldPlayer { oldPlayer.play() }
                player.replaceCurrentItem(with: nil)
                return false
            }
            player.isMuted = oldPlayer.isMuted
            player.volume = oldPlayer.volume
            player.defaultRate = oldPlayer.defaultRate
            pendingPlaybackStart = (time, shouldResume, true)
        } else {
            let seconds = max(0, playData.playerStartPos ?? 0)
            pendingPlaybackStart = (CMTime(seconds: Double(seconds), preferredTimescale: 600), true, false)
        }
        guard loadGeneration == generation, !Task.isCancelled else {
            player.pause()
            player.replaceCurrentItem(with: nil)
            return false
        }
        playerVC.player = player
        return true
    }
}
