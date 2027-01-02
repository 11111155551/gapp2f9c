//
//  AVPlayerBridge.swift
//  Runner
//
//  iOS 系统 AVPlayer 备选内核桥接。MethodChannel `duanju/avplayer`，
// 协议与 lib/ios_av_player.dart 对齐。
//
// 视频面：裸 AVPlayerLayer 直接挂到宿主 HostView.layer（对齐红果 AvPlayerEngine），
// 本地画面由该图层呈现；AirPlay 外部视频识别与 PiP 控制器都绑在这同一个图层上。
// 不再使用 AVPlayerViewController 容器，也不另建悬空 PiP 图层。
// 对齐红果：单播放器、单主图层，不挂抽帧 VideoOutput / Flutter 纹理面。
// mpv 仍是默认内核，本内核仅在设置里选中 PlayerEngine.avplayer 时启用。
//
// 能力边界：
// - 普通 http/https/m3u8 流 + 请求头：AVPlayer 原生播放；
// - 样本级 CENC：复用壳原生 Go 本地代理，拿到明文 http 流，AVPlayer 拉明文；
// - mpv 整文件 decryption_key 喂法：AVPlayer 不支持，这类流需另行适配；
// - 连播：setNext/clearNext/advanceNext 手动排队，不做无缝预缓冲；
// - 弹幕/内嵌字幕：降级。
//
//  ⚠️ 需在 macOS + Xcode 编译验证；Linux 云主机无 Swift/SDK 工具链。
//

import Flutter
import Foundation
import AVFoundation
import AVKit
import UIKit
import CoreMedia

// MARK: - 播放实例

final class AvInstance: NSObject, AVPictureInPictureControllerDelegate {
    let id: Int
    let player: AVPlayer
    weak var bridge: AVPlayerBridge?

    /// 主显示图层：裸 AVPlayerLayer 直接挂到宿主 HostView.layer。AirPlay 外部
    /// 视频识别与 PiP 控制器都绑这同一个图层，对齐红果 AvPlayerEngine：单播放器、
    /// 单主图层，不另挂抽帧 VideoOutput / Flutter 纹理面，避免多输出面干扰系统识别。
    let playerLayer: AVPlayerLayer

    private var observers: [NSObjectProtocol] = []
    private var sessionObservers: [NSObjectProtocol] = []
    private var statusTokens: [NSKeyValueObservation] = []
    private var resumeAfterInterruption = false
    /// 用户期望的播放速率（对齐原版 desiredRate）：中断/恢复后按此速率恢复，
    /// 而不是回到默认 1.0。
    private var desiredRate: Float = 1.0
    /// 用户期望播放态（对齐原版 wantsPlay）：中断结束据此判断是否自动续播。
    private var wantsPlay = false
    /// 当前条目是否已播完（对齐原版 completed）。
    private var completed = false
    private var timeObserver: Any?
    private var next: (url: URL, headers: [String: String], tag: String)?
    private var currentTag: String?
    private var disposed = false
    private var lastSize: CGSize = .zero
    /// 平台视图工厂按该 id 来取实例（诊断用：区分 id 错位 / 实例未注册 / bridge 为空）。
    var requestedPlayerId: Int = -1
    /// 外部视频播放（AirPlay）激活状态观察：外部会话起来后保持播放器在播，
    /// 避免外部会话期间被任一路径暂停、导致投影只建链不出流。
    private var externalPlaybackObserver: NSKeyValueObservation?

    /// 画中画：控制器绑主 playerLayer（图层在视图树内），仅手动进入。
    private var pipController: AVPictureInPictureController?
    private var pipPossibleObserver: NSKeyValueObservation?
    private var pipStarting = false
    /// 对齐红果 autoPiP：自动进入画中画开关，恒 false（只能由用户手动点小窗）。
    private let autoPiP = false
    /// 最近一次音频会话配置的错误（domain/code），带回 Dart 诊断，避免只写 NSLog。
    private var lastSessionError: String = ""

    init(
        id: Int,
        player: AVPlayer,
        bridge: AVPlayerBridge
    ) {
        self.id = id
        self.player = player
        self.bridge = bridge
        let layer = AVPlayerLayer(player: player)
        layer.videoGravity = .resizeAspect
        self.playerLayer = layer
        super.init()
        player.allowsExternalPlayback = true
        player.usesExternalPlaybackWhileExternalScreenIsActive = true
        // AirPlay 外部会话状态：接通/断开都作为事件回传 Dart；接通时若 0 速则
        // 主动恢复播放，保证外部有实时流。
        externalPlaybackObserver = player.observe(\.isExternalPlaybackActive, options: [.initial, .new]) { [weak self] player, _ in
            guard let self, !self.disposed else { return }
            let active = player.isExternalPlaybackActive
            self.emit(progress: ["type": "externalPlayback", "active": active])
            if active, let item = player.currentItem, item.status == .readyToPlay, player.rate == 0 {
                player.play()
            }
        }
        installSessionObservers()
        activatePlaybackSession()
    }

    /// 会话级中断 / 路由变化通知：跨条目常驻，dispose 时统一移除。
    private func installSessionObservers() {
        let center = NotificationCenter.default
        sessionObservers.append(center.addObserver(
            forName: AVAudioSession.interruptionNotification, object: nil, queue: .main
        ) { [weak self] note in
            guard let self, !self.disposed else { return }
            let raw = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt
            guard let type = AVAudioSession.InterruptionType(rawValue: raw ?? 0) else { return }
            if type == .began {
                self.resumeAfterInterruption = self.wantsPlay
                self.player.pause()
                return
            }
            let options = AVAudioSession.InterruptionOptions(
                rawValue: note.userInfo?[AVAudioSessionInterruptionOptionKey] as? UInt ?? 0)
            if self.wantsPlay, options.contains(.shouldResume) {
                self.player.play()
                self.player.rate = self.desiredRate
            }
            self.resumeAfterInterruption = false
        })
        sessionObservers.append(center.addObserver(
            forName: AVAudioSession.routeChangeNotification, object: nil, queue: .main
        ) { [weak self] note in
            guard let self, !self.disposed else { return }
            let raw = note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt
            guard let reason = AVAudioSession.RouteChangeReason(rawValue: raw ?? 0) else { return }
            if reason == .oldDeviceUnavailable {
                self.player.pause()
            }
        })
    }

    // MARK: - 播放控制

    func open(url: URL, headers: [String: String], startMs: Double, play: Bool, tag: String?) {
        currentTag = tag
        next = nil
        completed = false
        wantsPlay = play
        activatePlaybackSession()

        let options: [String: Any] = ["AVURLAssetHTTPHeaderFieldsKey": headers]
        let asset = AVURLAsset(url: url, options: options)
        let item = AVPlayerItem(asset: asset)
        attach(item: item)
        player.replaceCurrentItem(with: item)
        // 对齐红果 ensurePiP：open 阶段即建 PiP 控制器并挂 possible 观察，
        // 不等用户点小窗才建；possible 由系统在图层挂树/出帧后翻 true。
        ensurePipController()

        if startMs > 0 {
            player.seek(to: CMTime(seconds: startMs / 1000.0, preferredTimescale: 600))
        }
        if play { player.play() }
    }

    /// 把音频会话落到 playback 类别：绕过 Ring/Silent 静音拨杆，并允许 AirPlay
    /// 输出。类别只配齐一次，全程不 `setActive(false)`——反复 deactivate 会丢掉
    /// 已建立的 AirPlay 路由。对齐官方 video_player_avfoundation 2.12：
    /// 运行时只设 `category=.playback` + 空 options，**不设 mode、不设 policy**；
    /// 长视频 / AirPlay2 策略由 Info.plist `AVInitialRouteSharingPolicy=LongFormVideo`
    /// 承担。带 mode 的重载在部分真机抛 OSStatus -50 (paramErr)，故去掉。
    private func activatePlaybackSession() {
        let session = AVAudioSession.sharedInstance()
        do {
            try session.setCategory(.playback)
            lastSessionError = ""
        } catch {
            let ns = error as NSError
            lastSessionError = "category: \(ns.domain) \(ns.code) \(error.localizedDescription)"
            NSLog("[AvPlayer] setCategory failed: \(error)")
        }
        do {
            try session.setActive(true)
        } catch {
            let ns = error as NSError
            lastSessionError = "\(lastSessionError) | active: \(ns.domain) \(ns.code) \(error.localizedDescription)"
            NSLog("[AvPlayer] setActive failed: \(error)")
        }
    }

    // MARK: - 画中画（仅手动进入）

    private func ensurePipController() {
        guard pipController == nil else { return }
        // 绑主显示图层：图层在宿主视图树内，系统才判定 possible=true。
        guard let controller = AVPictureInPictureController(playerLayer: playerLayer) else { return }
        controller.delegate = self
        // 退后台不自动弹画中画：自动进入一律关闭，只能由用户手动点小窗（对齐红果 autoPiP）。
        controller.canStartPictureInPictureAutomaticallyFromInline = autoPiP
        pipController = controller
        // possible 变化回传 Dart：图层进树/尺寸就绪/首帧渲染后系统翻 true，
        // Dart 据此刷新按钮可用态；possible=false 时按钮置灰，避免点了静默失败。
        pipPossibleObserver = controller.observe(\.isPictureInPicturePossible, options: [.new]) { [weak self] controller, _ in
            guard let self, !self.disposed else { return }
            self.emit(progress: [
                "type": "pip",
                "active": controller.isPictureInPictureActive,
                "possible": controller.isPictureInPicturePossible,
            ])
        }
    }

    func pipStart() -> Bool {
        guard !disposed else { return false }
        ensurePipController()
        guard let controller = pipController,
              controller.isPictureInPicturePossible else { return false }
        pipStarting = true
        controller.startPictureInPicture()
        return true
    }

    func pipStop() {
        guard pipController?.isPictureInPictureActive == true else { return }
        pipController?.stopPictureInPicture()
    }

    func pipStatus() -> [String: Any] {
        ensurePipController()
        let controller = pipController
        return [
            "supported": AVPictureInPictureController.isPictureInPictureSupported(),
            "possible": controller?.isPictureInPicturePossible ?? false,
            "active": controller?.isPictureInPictureActive ?? false,
        ]
    }

    private func emitPip(active: Bool) {
        emit(progress: ["type": "pip", "active": active])
    }

    func pictureInPictureControllerWillStartPictureInPicture(_ controller: AVPictureInPictureController) {
        // 只允许本次手动点小窗进入；系统任何自动唤起（退后台、前后台切换、
        // 状态恢复）一律拦下，不再看 applicationState——退后台瞬间状态可能
        // 仍是 active，旧判断会把自动唤起放行。
        if !pipStarting {
            controller.stopPictureInPicture()
            return
        }
        pipStarting = true
    }

    func pictureInPictureControllerDidStartPictureInPicture(_ controller: AVPictureInPictureController) {
        pipStarting = false
        emitPip(active: true)
    }

    func pictureInPictureControllerDidStopPictureInPicture(_ controller: AVPictureInPictureController) {
        pipStarting = false
        emitPip(active: false)
    }

    func pictureInPictureController(
        _ controller: AVPictureInPictureController,
        failedToStartPictureInPictureWithError error: Error
    ) {
        pipStarting = false
        emit(errorMessage: error.localizedDescription)
    }

    func play() {
        wantsPlay = true
        completed = false
        player.play()
        if player.rate == 0 { player.rate = desiredRate }
    }

    func pause() {
        wantsPlay = false
        player.pause()
    }

    func stop() {
        wantsPlay = false
        player.pause()
        player.seek(to: .zero)
    }

    func seek(positionMs: Double) {
        let target = max(positionMs, 0)
        player.seek(to: CMTime(seconds: target / 1000.0, preferredTimescale: 600))
    }

    func setRate(_ rate: Double) {
        let clamped = Float(min(max(rate, 0.1), 4.0))
        desiredRate = clamped
        player.rate = clamped
    }

    func setVolume(_ volume: Double) {
        // Dart 侧音量 0–100（可到 200），AVPlayer.volume 只支持 0–1。
        let clamped = min(max(volume, 0), 100) / 100.0
        player.volume = Float(clamped)
    }

    // MARK: - 排队连播

    func setNext(url: URL, headers: [String: String], tag: String) {
        next = (url: url, headers: headers, tag: tag)
    }

    func clearNext() {
        next = nil
    }

    @discardableResult
    func advanceNext(play: Bool) -> Bool {
        guard let n = next else { return false }
        next = nil
        completed = false
        wantsPlay = play
        let options: [String: Any] = ["AVURLAssetHTTPHeaderFieldsKey": n.headers]
        let asset = AVURLAsset(url: n.url, options: options)
        let item = AVPlayerItem(asset: asset)
        attach(item: item)
        player.replaceCurrentItem(with: item)
        ensurePipController()
        currentTag = n.tag
        lastSize = .zero
        emit(transitionTag: n.tag, auto: true)
        if play { player.play() }
        return true
    }

    // MARK: - 诊断

    func diagnostics() -> [String: Any] {
        let item = player.currentItem
        ensurePipController()
        let pip = pipController
        let videoTracks = item?.tracks.filter { $0.assetTrack?.mediaType == .video }.count ?? 0
        let audioTracks = item?.tracks.filter { $0.assetTrack?.mediaType == .audio }.count ?? 0
        let videoSize = item?.tracks
            .first(where: { $0.assetTrack?.mediaType == .video })?
            .assetTrack?.naturalSize ?? .zero
        let nserr = item?.error as? NSError
        let assetUrl = (item?.asset as? AVURLAsset)?.url.absoluteString ?? ""
        return [
            "engine": "avplayer",
            "playing": player.rate > 0,
            "rate": Double(player.rate),
            "desiredRate": Double(desiredRate),
            "wantsPlay": wantsPlay,
            "completed": completed,
            "volume": Double(player.volume) * 100.0,
            "durationMs": (item?.duration.seconds ?? 0) * 1000.0,
            "positionMs": player.currentTime().seconds * 1000.0,
            "videoTracks": videoTracks,
            "audioTracks": audioTracks,
            "width": Int(videoSize.width),
            "height": Int(videoSize.height),
            "itemStatus": item?.status.rawValue ?? -1,
            "itemError": nserr?.localizedDescription ?? "",
            "errorCode": nserr?.code ?? 0,
            "errorDomain": nserr?.domain ?? "",
            "assetUrl": assetUrl,
            "bufferEmpty": item?.isPlaybackBufferEmpty ?? false,
            "externalActive": player.isExternalPlaybackActive,
            "allowsExternal": player.allowsExternalPlayback,
            "pipSupported": AVPictureInPictureController.isPictureInPictureSupported(),
            "pipPossible": pip?.isPictureInPicturePossible ?? false,
            "pipActive": pip?.isPictureInPictureActive ?? false,
            "protectedContent": item?.asset.hasProtectedContent ?? false,
            "hostAttached": playerLayer.superlayer != nil,
            "layerInTree": (playerLayer.superlayer?.delegate as? UIView)?.window != nil,
            "readyForDisplay": playerLayer.isReadyForDisplay,
            "bufferFull": item?.isPlaybackBufferFull ?? false,
            "hostSize": hostViewSize(),
            "layerFrame": "\(Int(playerLayer.frame.width))x\(Int(playerLayer.frame.height))",
            "instanceId": id,
            "requestedPlayerId": requestedPlayerId,
            "registryCount": bridge?.instanceIds.count ?? -1,
            "registryIds": bridge?.instanceIds.description ?? "n/a",
            "sessionActive": AVAudioSession.sharedInstance().category == .playback,
            "sessionError": lastSessionError,
            "obscured": player.isOutputObscuredDueToInsufficientExternalProtection,
            "sessionCategory": AVAudioSession.sharedInstance().category.rawValue,
            "sessionMode": AVAudioSession.sharedInstance().mode.rawValue,
            "sessionPolicy": AVAudioSession.sharedInstance().routeSharingPolicy.rawValue,
            "outputRoute": AVAudioSession.sharedInstance().currentRoute.outputs
                .map { $0.portType.rawValue }.joined(separator: ","),
            "framesPumped": 0,
            "copiedCount": 0,
            "lastBufferW": 0,
            "lastBufferH": 0,
            "bufferFormat": "",
            "avgLuma": 0,
            "brightRatio": 0.0,
        ]
    }

    /// 宿主视图当前尺寸（经图层 delegate 取回 UIView），用于判断视频面是否真在树内并有非零尺寸。
    private func hostViewSize() -> String {
        guard let host = playerLayer.superlayer?.delegate as? UIView else { return "none" }
        return "\(Int(host.bounds.width))x\(Int(host.bounds.height))"
    }

    func networkSpeed() -> NSNull? { nil }

    // MARK: - 生命周期

    func dispose() {
        guard !disposed else { return }
        disposed = true
        externalPlaybackObserver?.invalidate()
        externalPlaybackObserver = nil
        if let timeObserver { player.removeTimeObserver(timeObserver) }
        timeObserver = nil
        for observer in observers { NotificationCenter.default.removeObserver(observer) }
        observers.removeAll()
        for observer in sessionObservers { NotificationCenter.default.removeObserver(observer) }
        sessionObservers.removeAll()
        statusTokens.forEach { $0.invalidate() }
        statusTokens.removeAll()
        pipPossibleObserver?.invalidate()
        pipPossibleObserver = nil
        if pipController?.isPictureInPictureActive == true {
            pipController?.stopPictureInPicture()
        }
        pipController = nil
        player.pause()
        player.replaceCurrentItem(with: nil)
        playerLayer.player = nil
    }

    // MARK: - 内部装配

    private func attach(item: AVPlayerItem) {
        // 先拆掉上一条 item 的观察者、时间监听和状态观察，换片后旧通知/旧回调不再累积。
        teardownPreviousAttachments()

        // 前向预缓冲拉满（对齐 Exo 大缓冲档位）；AVPlayer 内部有自己的上限，
        // 超出部分由系统收敛。保持 VideoToolbox 硬解，不在选项里禁用。
        item.preferredForwardBufferDuration = 35

        observers.append(NotificationCenter.default.addObserver(
            forName: .AVPlayerItemDidPlayToEndTime,
            object: item,
            queue: .main
        ) { [weak self] _ in
            self?.completed = true
            self?.wantsPlay = false
            self?.emitPlaybackState(completed: true)
        })

        observers.append(NotificationCenter.default.addObserver(
            forName: .AVPlayerItemFailedToPlayToEndTime,
            object: item,
            queue: .main
        ) { [weak self] note in
            let err = note.userInfo?[AVPlayerItemFailedToPlayToEndTimeErrorKey] as? NSError
            self?.emit(errorMessage: err?.localizedDescription ?? "播放失败")
        })

        // item 状态失败：status 变 failed 立即回传错误，不等下一轮进度轮询。
        statusTokens.append(item.observe(\.status, options: [.new]) { [weak self] observed, _ in
            guard let self, !self.disposed, observed.status == .failed else { return }
            let err = observed.error as? NSError
            self.emit(errorMessage: err?.localizedDescription ?? "播放失败")
        })

        timeObserver = player.addPeriodicTimeObserver(
            forInterval: CMTime(seconds: 0.2, preferredTimescale: 600),
            queue: .main
        ) { [weak self] _ in
            self?.emitProgress()
        }
    }

    /// 移除上一条 item 挂载的全部观察者、时间监听与状态 KVO。
    private func teardownPreviousAttachments() {
        for observer in observers {
            NotificationCenter.default.removeObserver(observer)
        }
        observers.removeAll()
        if let timeObserver {
            player.removeTimeObserver(timeObserver)
        }
        timeObserver = nil
        statusTokens.forEach { $0.invalidate() }
        statusTokens.removeAll()
    }

    private func emitProgress() {
        guard !disposed, let item = player.currentItem else { return }

        if let error = item.error {
            emit(errorMessage: error.localizedDescription)
            return
        }

        let position = max(item.currentTime().seconds, 0)
        let duration = item.duration.seconds.isFinite ? item.duration.seconds : 0
        let buffered: Double
        if let range = item.loadedTimeRanges.first {
            buffered = CMTimeRangeGetEnd(range.timeRangeValue).seconds
        } else {
            buffered = position
        }

        let playing = player.rate > 0
        let buffering = item.isPlaybackBufferEmpty
        let completed = item.duration.seconds.isFinite && position >= duration - 0.4 && duration > 0

        emitProgress(
            positionMs: position * 1000,
            bufferedMs: max(buffered, position) * 1000,
            durationMs: duration * 1000,
            playing: playing,
            completed: completed,
            buffering: buffering
        )
        checkVideoSize(item: item)
    }

    private func checkVideoSize(item: AVPlayerItem) {
        let hasVideo = item.tracks.contains { $0.assetTrack?.mediaType == .video }
        let hasAudio = item.tracks.contains { $0.assetTrack?.mediaType == .audio }
        emitTracks(hasVideo: hasVideo, hasAudio: hasAudio)
        for track in item.tracks {
            guard track.assetTrack?.mediaType == .video else { continue }
            let size = track.assetTrack?.naturalSize ?? .zero
            guard size.width > 0, size.height > 0, size != lastSize else { continue }
            lastSize = size
            var rotation: Int = 0
            if let transform = track.assetTrack?.preferredTransform {
                let a = transform.a, b = transform.b
                if abs(a) < 0.1 && abs(b) > 0.1 {
                    rotation = b > 0 ? 90 : 270
                } else if abs(a) < -0.1 && abs(b) < 0.1 {
                    rotation = 180
                }
            }
            emitVideoSize(width: Int(size.width), height: Int(size.height), rotation: rotation)
            break
        }
    }

    // MARK: - 事件回传

    private func emit(progress: [String: Any]) {
        bridge?.emit(id: id, body: progress)
    }

    private func emitProgress(
        positionMs: Double,
        bufferedMs: Double,
        durationMs: Double,
        playing: Bool,
        completed: Bool,
        buffering: Bool
    ) {
        emit(progress: [
            "type": "state",
            "playing": playing,
            "completed": completed,
            "buffering": buffering,
            "positionMs": positionMs,
            "bufferedMs": bufferedMs,
            "durationMs": durationMs,
        ])
        emit(progress: [
            "type": "progress",
            "positionMs": positionMs,
            "bufferedMs": bufferedMs,
            "durationMs": durationMs,
        ])
    }

    private func emitPlaybackState(completed: Bool) {
        emit(progress: [
            "type": "playbackState",
            "playing": player.rate > 0,
            "completed": completed,
            "buffering": player.currentItem?.isPlaybackBufferEmpty ?? false,
        ])
    }

    private func emitTracks(hasVideo: Bool, hasAudio: Bool) {
        emit(progress: [
            "type": "tracks",
            "hasVideo": hasVideo,
            "hasAudio": hasAudio,
        ])
    }

    private func emit(transitionTag tag: String, auto: Bool) {
        emit(progress: ["type": "transition", "tag": tag, "auto": auto])
    }

    private func emit(errorMessage: String) {
        emit(progress: ["type": "error", "message": errorMessage])
    }

    private func emitVideoSize(width: Int, height: Int, rotation: Int) {
        emit(progress: [
            "type": "videoSize",
            "width": width,
            "height": height,
            "rotation": rotation,
        ])
    }
}

// MARK: - 通道桥接

final class AVPlayerBridge {
    private let channel: FlutterMethodChannel
    private var instances: [Int: AvInstance] = [:]
    private var nextId = 1

    init(messenger: FlutterBinaryMessenger, registry: FlutterTextureRegistry) {
        channel = FlutterMethodChannel(name: "duanju/avplayer", binaryMessenger: messenger)
        channel.setMethodCallHandler { [weak self] call, result in
            self?.handle(call, result: result)
        }
    }

    func instance(byId id: Int) -> AvInstance? {
        instances[id]
    }

    /// 诊断用：当前在册实例 id 列表与在册实例（平台视图兜底挂载用）。
    var instanceIds: [Int] { Array(instances.keys) }
    var lastInstance: AvInstance? { instances.values.first }

    private func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
        let args = call.arguments as? [String: Any] ?? [:]

        switch call.method {
        case "create":
            let id = nextId
            nextId += 1
            let player = AVPlayer()
            player.automaticallyWaitsToMinimizeStalling = true
            player.preventsDisplaySleepDuringVideoPlayback = true
            let instance = AvInstance(
                id: id,
                player: player,
                bridge: self
            )
            instances[id] = instance
            // 本地画面由裸 playerLayer 呈现，走平台视图（surface 路线），
            // 对齐红果：单播放器单主图层，不另抽帧到 Flutter 纹理。
            result(["id": id, "useSurfaceView": true, "textureId": 0])

        case "open":
            guard let id = args["id"] as? Int,
                  let instance = instances[id],
                  let urlString = args["url"] as? String,
                  let url = URL(string: urlString) else {
                result(nil); return
            }
            let headers = (args["headers"] as? [String: String]) ?? [:]
            let startMs = (args["startMs"] as? Double) ?? 0
            let play = args["play"] as? Bool ?? true
            let tag = args["tag"] as? String
            instance.open(url: url, headers: headers, startMs: startMs, play: play, tag: tag)
            result(nil)

        case "play":
            instances[args["id"] as? Int ?? -1]?.play()
            result(nil)

        case "pause":
            instances[args["id"] as? Int ?? -1]?.pause()
            result(nil)

        case "stop":
            instances[args["id"] as? Int ?? -1]?.stop()
            result(nil)

        case "seek":
            let positionMs = (args["positionMs"] as? Double) ?? 0
            instances[args["id"] as? Int ?? -1]?.seek(positionMs: positionMs)
            result(nil)

        case "setRate":
            let rate = (args["rate"] as? Double) ?? 1.0
            instances[args["id"] as? Int ?? -1]?.setRate(rate)
            result(nil)

        case "setVolume":
            let volume = (args["volume"] as? Double) ?? 100.0
            instances[args["id"] as? Int ?? -1]?.setVolume(volume)
            result(nil)

        case "setNext":
            guard let id = args["id"] as? Int,
                  let instance = instances[id],
                  let urlString = args["url"] as? String,
                  let url = URL(string: urlString) else {
                result(nil); return
            }
            let headers = (args["headers"] as? [String: String]) ?? [:]
            let tag = args["tag"] as? String ?? ""
            instance.setNext(url: url, headers: headers, tag: tag)
            result(nil)

        case "clearNext":
            instances[args["id"] as? Int ?? -1]?.clearNext()
            result(nil)

        case "advanceNext":
            let play = args["play"] as? Bool ?? true
            let ok = instances[args["id"] as? Int ?? -1]?.advanceNext(play: play) ?? false
            result(ok)

        case "networkSpeed":
            result(instances[args["id"] as? Int ?? -1]?.networkSpeed())

        case "diagnostics":
            result(instances[args["id"] as? Int ?? -1]?.diagnostics())

        case "pipStart":
            result(instances[args["id"] as? Int ?? -1]?.pipStart() ?? false)

        case "pipStop":
            instances[args["id"] as? Int ?? -1]?.pipStop()
            result(nil)

        case "pipStatus":
            result(instances[args["id"] as? Int ?? -1]?.pipStatus())

        case "dispose":
            if let id = args["id"] as? Int, let instance = instances.removeValue(forKey: id) {
                instance.dispose()
            }
            result(nil)

        default:
            result(FlutterMethodNotImplemented)
        }
    }

    func emit(id: Int, body: [String: Any]) {
        var event = body
        event["id"] = id
        channel.invokeMethod("event", arguments: event)
    }
}
