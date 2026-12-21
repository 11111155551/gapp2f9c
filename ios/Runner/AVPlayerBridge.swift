//
//  AVPlayerBridge.swift
//  Runner
//
//  iOS 系统 AVPlayer 备选内核桥接。MethodChannel `duanju/avplayer`，
// 协议与 lib/ios_av_player.dart 对齐。
//
// 视频面走 PlatformView（UIView + AVPlayerLayer）由系统直接渲染硬解帧，
// 不走 CVPixelBuffer 帧采集；Dart 侧用 UiKitView 接入 viewType
// `duanju/avplayer_view`，creationParams 带 playerId。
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
import UIKit
import AVFoundation
import CoreMedia

// MARK: - 原生视图（AVPlayerLayer 直接渲染）

final class AvPlayerLayerView: UIView {
    override class var layerClass: AnyClass { AVPlayerLayer.self }
    var playerLayer: AVPlayerLayer { layer as! AVPlayerLayer }

    override func layoutSubviews() {
        super.layoutSubviews()
        // 显式把 layer 帧同步到视图边界，避免平台视图容器重排后
        // AVPlayerLayer 仍停留在零帧而不合成视频（表现为有声无画）。
        playerLayer.frame = bounds
    }
}

final class AvPlatformView: NSObject, FlutterPlatformView {
    private let playerView: AvPlayerLayerView

    init(view: AvPlayerLayerView) {
        playerView = view
        super.init()
    }

    func view() -> UIView { playerView }
}

final class AvViewFactory: NSObject, FlutterPlatformViewFactory {
    weak var bridge: AVPlayerBridge?

    init(bridge: AVPlayerBridge) {
        self.bridge = bridge
        super.init()
    }

    func create(
        withFrame frame: CGRect,
        viewIdentifier viewId: Int64,
        arguments args: Any?
    ) -> FlutterPlatformView {
        let pid = (args as? [String: Any])?["playerId"] as? Int ?? 0
        // 视图与实例一一对应：直接返回实例持有的 layer，避免 factory 时机
        // 取不到实例时绑到一个空 AVPlayer（表现为有声无画）。
        let view = bridge?.view(byId: pid) ?? AvPlayerLayerView()
        return AvPlatformView(view: view)
    }
}

// MARK: - 播放实例

final class AvInstance {
    let id: Int
    let player: AVPlayer
    let view = AvPlayerLayerView()
    weak var bridge: AVPlayerBridge?

    private var observers: [NSObjectProtocol] = []
    private var timeObserver: Any?
    private var next: (url: URL, headers: [String: String], tag: String)?
    private var currentTag: String?
    private var disposed = false
    private var lastSize: CGSize = .zero

    init(
        id: Int,
        player: AVPlayer,
        bridge: AVPlayerBridge
    ) {
        self.id = id
        self.player = player
        self.bridge = bridge
        view.playerLayer.player = player
        view.playerLayer.videoGravity = .resize
    }

    // MARK: - 播放控制

    func open(url: URL, headers: [String: String], startMs: Double, play: Bool, tag: String?) {
        currentTag = tag
        next = nil
        let session = AVAudioSession.sharedInstance()
        try? session.setCategory(.playback, mode: .moviePlayback)
        try? session.setActive(true)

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
            "itemError": item?.error?.localizedDescription ?? "",
            "viewInWindow": view.window != nil,
            "playerAttached": view.playerLayer.player != nil,
            "viewW": Int(view.bounds.width),
            "viewH": Int(view.bounds.height),
            "layerW": Int(view.playerLayer.frame.width),
            "layerH": Int(view.playerLayer.frame.height),
        ]
    }

    func networkSpeed() -> NSNull? { nil }

    // MARK: - 生命周期

    func dispose() {
        guard !disposed else { return }
        disposed = true
        if let timeObserver { player.removeTimeObserver(timeObserver) }
        for observer in observers { NotificationCenter.default.removeObserver(observer) }
        observers.removeAll()
        player.pause()
        player.replaceCurrentItem(with: nil)
    }

    // MARK: - 内部装配

    private func attach(item: AVPlayerItem) {
        // 前向预缓冲拉满（对齐 Exo 大缓冲档位）；AVPlayer 内部有自己的上限，
        // 超出部分由系统收敛。保持 VideoToolbox 硬解，不在选项里禁用。
        item.preferredForwardBufferDuration = 35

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

    private func emitVideoSize(width: Int, height: Int, rotation: Int) {
        emit(progress: [
            "type": "videoSize",
            "width": width,
            "height": height,
            "rotation": rotation,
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
}

// MARK: - 通道桥接

final class AVPlayerBridge {
    private let channel: FlutterMethodChannel
    private var instances: [Int: AvInstance] = [:]
    private var nextId = 1

    init(messenger: FlutterBinaryMessenger) {
        channel = FlutterMethodChannel(name: "duanju/avplayer", binaryMessenger: messenger)
        channel.setMethodCallHandler { [weak self] call, result in
            self?.handle(call, result: result)
        }
    }

    func instance(byId id: Int) -> AvInstance? {
        instances[id]
    }

    func view(byId id: Int) -> AvPlayerLayerView? {
        instances[id]?.view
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
            let instance = AvInstance(
                id: id,
                player: player,
                bridge: self
            )
            instances[id] = instance
            result(["id": id, "useSurfaceView": true, "surfaceViewId": id])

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
