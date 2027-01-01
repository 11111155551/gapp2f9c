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
// VideoOutput 抽帧仍挂在实例上作兼容备用，Dart 表面路线不渲染该纹理。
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
import CoreVideo

// MARK: - Flutter 纹理供帧

/// 把 AVPlayerItemVideoOutput 取出的 CVPixelBuffer 交给 Flutter 渲染。
/// 协议要求返回 `Unmanaged<CVPixelBuffer>?`，并用 passRetained 交付所有权。
final class AvTexture: NSObject, FlutterTexture {
    private let lock = NSLock()
    private var latest: CVPixelBuffer?

    /// Flutter 侧取帧次数（copyPixelBuffer 被调用），与 framesPumped 对照判断
    /// 纹理是否真正绑定到 Flutter 渲染。
    var copiedCount: Int = 0
    var lastBufferW: Int = 0
    var lastBufferH: Int = 0
    var lastBufferFormat: String = ""
    /// 中心区域平均亮度(0-255)与亮像素占比，用于判断 buffer 内容是否真的有画面。
    var avgLuma: Int = 0
    var brightRatio: Double = 0

    func setBuffer(_ buffer: CVPixelBuffer) {
        let (luma, bright) = AvTexture.sampleLuma(buffer)
        lock.lock()
        defer { lock.unlock() }
        latest = buffer
        lastBufferW = CVPixelBufferGetWidth(buffer)
        lastBufferH = CVPixelBufferGetHeight(buffer)
        lastBufferFormat = AvTexture.fourCC(CVPixelBufferGetPixelFormatType(buffer))
        avgLuma = luma
        brightRatio = bright
    }

    func copyPixelBuffer() -> Unmanaged<CVPixelBuffer>? {
        lock.lock()
        defer { lock.unlock() }
        guard let buffer = latest else { return nil }
        copiedCount += 1
        return Unmanaged.passRetained(buffer)
    }

    private static func sampleLuma(_ buffer: CVPixelBuffer) -> (Int, Double) {
        CVPixelBufferLockBaseAddress(buffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        let w = CVPixelBufferGetWidth(buffer)
        let h = CVPixelBufferGetHeight(buffer)
        guard let base = CVPixelBufferGetBaseAddress(buffer) else { return (0, 0) }
        let stride = CVPixelBufferGetBytesPerRow(buffer)
        let cw = min(48, w), ch = min(48, h)
        let x0 = (w - cw) / 2, y0 = (h - ch) / 2
        var sum = 0, bright = 0, n = 0
        for y in 0..<ch {
            let row = base.advanced(by: (y0 + y) * stride)
            for x in 0..<cw {
                let p = row.advanced(by: x0 * 4 + x * 4)
                let b = p.load(as: UInt8.self)
                let g = p.advanced(by: 1).load(as: UInt8.self)
                let r = p.advanced(by: 2).load(as: UInt8.self)
                let l = (Int(r) + Int(g) + Int(b)) / 3
                sum += l
                if l > 32 { bright += 1 }
                n += 1
            }
        }
        guard n > 0 else { return (0, 0) }
        return (sum / n, Double(bright) / Double(n))
    }

    private static func fourCC(_ v: OSType) -> String {
        let bytes = [UInt8((v >> 24) & 0xff), UInt8((v >> 16) & 0xff),
                     UInt8((v >> 8) & 0xff), UInt8(v & 0xff)]
        return String(bytes: bytes, encoding: .ascii) ?? ""
    }
}

// MARK: - 播放实例

final class AvInstance: NSObject, AVPictureInPictureControllerDelegate {
    let id: Int
    let player: AVPlayer
    let texture: AvTexture
    let textureId: Int64
    weak var bridge: AVPlayerBridge?

    /// 主显示图层：裸 AVPlayerLayer 直接挂到宿主 HostView.layer。AirPlay 外部
    /// 视频识别与 PiP 控制器都绑这同一个图层，避免容器内嵌 Flutter 时父子控制器
    /// 链不完整、以及双可视化面干扰系统识别。
    let playerLayer: AVPlayerLayer

    private weak var registry: FlutterTextureRegistry?
    private var output: AVPlayerItemVideoOutput?
    private var displayLink: CADisplayLink?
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
    private var framesPumped: Int = 0
    /// 外部视频播放（AirPlay）激活状态观察：外部会话起来后保持播放器在播，
    /// 避免外部会话期间被任一路径暂停、导致投影只建链不出流。
    private var externalPlaybackObserver: NSKeyValueObservation?

    /// 画中画：控制器绑主 playerLayer（图层在视图树内），仅手动进入。
    private var pipController: AVPictureInPictureController?
    private var pipStarting = false

    init(
        id: Int,
        player: AVPlayer,
        texture: AvTexture,
        textureId: Int64,
        registry: FlutterTextureRegistry,
        bridge: AVPlayerBridge
    ) {
        self.id = id
        self.player = player
        self.texture = texture
        self.textureId = textureId
        self.registry = registry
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

        if startMs > 0 {
            player.seek(to: CMTime(seconds: startMs / 1000.0, preferredTimescale: 600))
        }
        if play { player.play() }
    }

    /// 把音频会话落到 playback 类别：绕过 Ring/Silent 静音拨杆，并允许 AirPlay
    /// 输出。类别只在首次配齐一次，全程不 `setActive(false)`——反复 deactivate
    /// 会丢掉已建立的 AirPlay 路由；仅当会话未激活时再激活。policy 用
    /// longFormVideo 配对 Info.plist 的 LongFormVideo：不设此策略的视频内容会被
    /// 留在本机，即便系统在把长视频路由到 AirPlay 也不外推。
    private func activatePlaybackSession() {
        let session = AVAudioSession.sharedInstance()
        do {
            try session.setCategory(.playback, mode: .moviePlayback, policy: .longFormVideo, options: [.allowAirPlay])
        } catch {
            NSLog("[AvPlayer] setCategory failed: \(error)")
        }
        do {
            try session.setActive(true)
        } catch {
            NSLog("[AvPlayer] setActive failed: \(error)")
        }
    }

    // MARK: - 画中画（仅手动进入）

    private func ensurePipController() {
        guard pipController == nil else { return }
        // 绑主显示图层：图层在宿主视图树内，系统才判定 possible=true。
        guard let controller = AVPictureInPictureController(playerLayer: playerLayer) else { return }
        controller.delegate = self
        // 退后台不自动弹画中画：自动进入一律关闭，只能由用户手动点小窗。
        controller.canStartPictureInPictureAutomaticallyFromInline = false
        pipController = controller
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
        // 退到后台不悬浮：只有 App 在前台、由用户手动点小窗（pipStart 已置 pipStarting）才允许进入。
        if !pipStarting && UIApplication.shared.applicationState != .active {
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
        currentTag = n.tag
        lastSize = .zero
        emit(transitionTag: n.tag, auto: true)
        if play { player.play() }
        return true
    }

    // MARK: - 诊断

    func diagnostics() -> [String: Any] {
        let item = player.currentItem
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
            "protectedContent": item?.asset.hasProtectedContent ?? false,
            "hostAttached": playerLayer.superlayer != nil,
            "layerInTree": (playerLayer.superlayer?.delegate as? UIView)?.window != nil,
            "hostSize": hostViewSize(),
            "obscured": player.isOutputObscuredDueToInsufficientExternalProtection,
            "sessionCategory": AVAudioSession.sharedInstance().category.rawValue,
            "sessionMode": AVAudioSession.sharedInstance().mode.rawValue,
            "sessionPolicy": AVAudioSession.sharedInstance().routeSharingPolicy.rawValue,
            "outputRoute": AVAudioSession.sharedInstance().currentRoute.outputs
                .map { $0.portType.rawValue }.joined(separator: ","),
            "framesPumped": framesPumped,
            "copiedCount": texture.copiedCount,
            "lastBufferW": texture.lastBufferW,
            "lastBufferH": texture.lastBufferH,
            "bufferFormat": texture.lastBufferFormat,
            "avgLuma": texture.avgLuma,
            "brightRatio": texture.brightRatio,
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
        displayLink?.invalidate()
        displayLink = nil
        if let timeObserver { player.removeTimeObserver(timeObserver) }
        timeObserver = nil
        for observer in observers { NotificationCenter.default.removeObserver(observer) }
        observers.removeAll()
        for observer in sessionObservers { NotificationCenter.default.removeObserver(observer) }
        sessionObservers.removeAll()
        statusTokens.forEach { $0.invalidate() }
        statusTokens.removeAll()
        if pipController?.isPictureInPictureActive == true {
            pipController?.stopPictureInPicture()
        }
        pipController = nil
        player.pause()
        player.replaceCurrentItem(with: nil)
        playerLayer.player = nil
        if let registry { registry.unregisterTexture(textureId) }
    }

    // MARK: - 内部装配

    private func attach(item: AVPlayerItem) {
        // 先拆掉上一条 item 的观察者、时间监听和状态观察，换片后旧通知/旧回调不再累积。
        teardownPreviousAttachments()

        // 前向预缓冲拉满（对齐 Exo 大缓冲档位）；AVPlayer 内部有自己的上限，
        // 超出部分由系统收敛。保持 VideoToolbox 硬解，不在选项里禁用。
        item.preferredForwardBufferDuration = 35

        let attrs: [String: Any] = [String(kCVPixelBufferPixelFormatTypeKey): kCVPixelFormatType_32BGRA]
        let output = AVPlayerItemVideoOutput(pixelBufferAttributes: attrs)
        item.add(output)
        self.output = output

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

        if displayLink == nil {
            displayLink = CADisplayLink(target: self, selector: #selector(pumpFrame))
            displayLink?.add(to: .main, forMode: .common)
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
        output = nil
    }

    @objc private func pumpFrame() {
        guard !disposed,
              let output,
              let item = player.currentItem,
              item.status == .readyToPlay else { return }
        let itemTime = item.currentTime()
        guard itemTime.isValid,
              output.hasNewPixelBuffer(forItemTime: itemTime) else { return }
        guard let buffer = output.copyPixelBuffer(forItemTime: itemTime, itemTimeForDisplay: nil) else { return }
        framesPumped += 1
        texture.setBuffer(buffer)
        registry?.textureFrameAvailable(textureId)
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
    private let registry: FlutterTextureRegistry
    private var instances: [Int: AvInstance] = [:]
    private var nextId = 1

    init(messenger: FlutterBinaryMessenger, registry: FlutterTextureRegistry) {
        channel = FlutterMethodChannel(name: "duanju/avplayer", binaryMessenger: messenger)
        self.registry = registry
        channel.setMethodCallHandler { [weak self] call, result in
            self?.handle(call, result: result)
        }
    }

    func instance(byId id: Int) -> AvInstance? {
        instances[id]
    }

    private func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
        let args = call.arguments as? [String: Any] ?? [:]

        switch call.method {
        case "create":
            let id = nextId
            nextId += 1
            let player = AVPlayer()
            player.automaticallyWaitsToMinimizeStalling = true
            player.preventsDisplaySleepDuringVideoPlayback = true
            let texture = AvTexture()
            let textureId = registry.register(texture)
            let instance = AvInstance(
                id: id,
                player: player,
                texture: texture,
                textureId: textureId,
                registry: registry,
                bridge: self
            )
            instances[id] = instance
            // 本地画面由裸 playerLayer 呈现，走平台视图（surface 路线），
            // 不再把视频帧抽到 Flutter 纹理。
            result(["id": id, "useSurfaceView": true, "textureId": textureId])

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
