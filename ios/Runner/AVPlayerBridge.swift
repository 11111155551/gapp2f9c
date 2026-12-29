//
//  AVPlayerBridge.swift
//  Runner
//
//  iOS 系统 AVPlayer 备选内核桥接。MethodChannel `duanju/avplayer`，
// 协议与 lib/ios_av_player.dart 对齐。
//
// 视频面走 FlutterTexture 供帧：AVPlayerItemVideoOutput 取出 CVPixelBuffer，
// 经 FlutterTexture 交给 Dart 侧 `Texture(textureId:)` 渲染。
// （此前的 UiKitView 平台视图路线在本壳里视图挂不上窗口层级、bounds 0，
// 表现为有声无画；对照 mpv 插件走 registrar.textures() 可正常出画，故回到纹理路线。）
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
import QuartzCore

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

final class AvInstance {
    let id: Int
    let player: AVPlayer
    let texture: AvTexture
    let textureId: Int64
    weak var bridge: AVPlayerBridge?

    private weak var registry: FlutterTextureRegistry?
    private var output: AVPlayerItemVideoOutput?
    // 后台不可见渲染层：AVPlayer 本身是非可视化对象，挂一个后台 AVPlayerLayer
    // 才能让系统识别视频轨道并允许 AirPlay 外部视频输出；本地画面仍走 Flutter 纹理。
    private var hostView: UIView?
    private var playerLayer: AVPlayerLayer?
    private var displayLink: CADisplayLink?
    private var observers: [NSObjectProtocol] = []
    private var timeObserver: Any?
    private var next: (url: URL, headers: [String: String], tag: String)?
    private var currentTag: String?
    private var disposed = false
    private var lastSize: CGSize = .zero
    private var framesPumped: Int = 0

    /// 系统标准播放容器。AVPlayerViewController 被系统自动识别为可外部输出的
    /// 视频播放器（接管 AirPlay 视频路由 / 控制中心 / 锁屏识别）；本地画面由其内置
    /// 图层呈现，平台视图工厂把它的 view 嵌进 Flutter 视频位。
    let playerVC: AVPlayerViewController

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
        let vc = AVPlayerViewController()
        vc.player = player
        vc.showsPlaybackControls = false
        vc.allowsPictureInPicturePlayback = false
        if #available(iOS 16.0, *) {
            vc.videoGravity = .resizeAspect
        }
        self.playerVC = vc
        player.allowsExternalPlayback = true
        player.usesExternalPlaybackWhileExternalScreenIsActive = true
        attachAirPlayLayer()
    }

    // MARK: - AirPlay 后台渲染层

    /// 取当前 key window；兜底退回场景里第一个窗口。
    private func keyWindow() -> UIWindow? {
        UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .flatMap { $0.windows }
            .first { $0.isKeyWindow }
            ?? UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .flatMap { $0.windows }
            .first
    }

    /// 挂一个不可见但真正处在主窗口层级里的 AVPlayerLayer，让系统把该播放器
    /// 识别为可外部 AirPlay 视频输出；本地画面仍走 Flutter 纹理供帧。
    /// 可重复调用：已挂载则复用，不重复加 view。
    private func ensureHostLayer() {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            if let host = self.hostView, host.window != nil {
                self.playerLayer?.frame = host.bounds
                return
            }
            guard let window = self.keyWindow() else { return }
            let view = UIView(frame: window.bounds)
            view.isUserInteractionEnabled = false
            view.alpha = 0
            let layer = AVPlayerLayer(player: self.player)
            layer.frame = view.bounds
            layer.videoGravity = .resizeAspect
            view.layer.addSublayer(layer)
            window.addSubview(view)
            self.hostView = view
            self.playerLayer = layer
        }
    }

    private func attachAirPlayLayer() {
        ensureHostLayer()
    }

    // MARK: - 播放控制

    func open(url: URL, headers: [String: String], startMs: Double, play: Bool, tag: String?) {
        currentTag = tag
        next = nil
        activatePlaybackSession()
        // 播放时兜底确保渲染层已挂进主窗口层级（init 时窗口可能尚未就绪）。
        ensureHostLayer()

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
    /// 输出。先 deactivate 再重设类别，避免在已激活会话上带 policy 的重载抛错被
    /// `try?` 吞掉、类别停留在默认 soloAmbient（表现为静音拨杆压声、系统按 ambient
    /// 路由不推视频）。不带 longFormVideo policy，对齐 Apple 长视频示例最简写法。
    private func activatePlaybackSession() {
        let session = AVAudioSession.sharedInstance()
        try? session.setActive(false, options: .notifyOthersOnDeactivation)
        do {
            try session.setCategory(.playback, mode: .moviePlayback, options: [.allowAirPlay])
        } catch {
            NSLog("[AvPlayer] setCategory failed: \(error)")
        }
        do {
            try session.setActive(true)
        } catch {
            NSLog("[AvPlayer] setActive failed: \(error)")
        }
    }

    func play() { player.play() }

    func pause() { player.pause() }

    func stop() {
        player.pause()
        player.seek(to: .zero)
    }

    func seek(positionMs: Double) {
        let target = max(positionMs, 0)
        player.seek(to: CMTime(seconds: target / 1000.0, preferredTimescale: 600))
    }

    func setRate(_ rate: Double) {
        player.rate = Float(min(max(rate, 0.1), 4.0))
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
            "hostAttached": hostView?.window != nil,
            "layerInTree": playerLayer?.superlayer != nil,
            "obscured": player.isOutputObscuredDueToInsufficientExternalProtection,
            "sessionCategory": AVAudioSession.sharedInstance().category.rawValue,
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

    func networkSpeed() -> NSNull? { nil }

    // MARK: - 生命周期

    func dispose() {
        guard !disposed else { return }
        disposed = true
        displayLink?.invalidate()
        displayLink = nil
        if let timeObserver { player.removeTimeObserver(timeObserver) }
        for observer in observers { NotificationCenter.default.removeObserver(observer) }
        observers.removeAll()
        player.pause()
        player.replaceCurrentItem(with: nil)
        playerLayer?.player = nil
        playerLayer?.removeFromSuperlayer()
        hostView?.removeFromSuperview()
        playerLayer = nil
        hostView = nil
        playerVC.willMove(toParent: nil)
        playerVC.view.removeFromSuperview()
        playerVC.removeFromParent()
        playerVC.player = nil
        if let registry { registry.unregisterTexture(textureId) }
    }

    // MARK: - 内部装配

    private func attach(item: AVPlayerItem) {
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
            self?.emitPlaybackState(completed: true)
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
            // 方案 A：本地画面由 AVPlayerViewController 内置图层呈现，走平台视图
            // （surface 路线），不再把视频帧抽到 Flutter 纹理。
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
