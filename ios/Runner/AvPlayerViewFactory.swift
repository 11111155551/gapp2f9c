import Flutter
import UIKit
import AVFoundation

/// AvPlayer 裸图层视图工厂（对齐红果 AvPlayerEngine）。
///
/// Dart 侧用 `UiKitView(viewType: "duanju/avplayer_view")` 承载；原生把 AvInstance
/// 的主 `playerLayer` 挂到宿主 HostView.layer，铺满并跟随宿主尺寸。AirPlay 外部
/// 视频识别与 PiP 控制器都绑这同一个图层，不再使用 AVPlayerViewController 容器。
///
/// 绑定是可重入的 `rebind()`：平台视图首建时实例可能尚未注册，首绑失败后，
/// 窗口挂载（didMoveToWindow）与后续布局（layoutSubviews）都会重新查实例补绑，
/// 避免图层一直挂不进宿主视图层级。
final class AvPlayerViewFactory: NSObject, FlutterPlatformViewFactory {
    private weak var bridge: AVPlayerBridge?

    init(bridge: AVPlayerBridge?) {
        self.bridge = bridge
    }

    func create(
        withFrame frame: CGRect,
        viewIdentifier viewId: Int64,
        arguments args: Any?
    ) -> FlutterPlatformView {
        let playerId = (args as? [String: Any])?["playerId"]
            .flatMap { $0 as? NSNumber }?.intValue ?? -1
        return AvPlayerPlatformView(frame: frame, bridge: bridge, playerId: playerId)
    }

    func createArgsCodec() -> FlutterMessageCodec & NSObjectProtocol {
        FlutterStandardMessageCodec.sharedInstance()
    }
}

/// 承载主 playerLayer 的宿主视图。图层由 AvInstance 持有，这里只负责挂载、
/// 铺满与尺寸跟随；平台视图 dispose 时摘下。
private final class AvPlayerHostView: UIView {
    weak var playerLayer: AVPlayerLayer?
    /// 挂到窗口 / 重新挂载时回调平台视图补绑（实例可能后注册）。
    var onAttach: (() -> Void)?

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .black
        isUserInteractionEnabled = false
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        backgroundColor = .black
        isUserInteractionEnabled = false
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        onAttach?()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        onAttach?()
        playerLayer?.frame = bounds
    }

    /// 幂等挂载：图层不在本宿主图层树内时挂上，并铺满当前 bounds。
    func attach() {
        guard let layer = playerLayer else { return }
        if layer.superlayer !== self.layer {
            layer.removeFromSuperlayer()
            layer.frame = bounds
            layer.videoGravity = .resizeAspect
            self.layer.addSublayer(layer)
        }
    }

    func detach() {
        playerLayer?.removeFromSuperlayer()
    }
}

final class AvPlayerPlatformView: NSObject, FlutterPlatformView {
    private let container: AvPlayerHostView
    private weak var bridge: AVPlayerBridge?
    private let playerId: Int
    private weak var playerLayer: AVPlayerLayer?

    init(frame: CGRect, bridge: AVPlayerBridge?, playerId: Int) {
        let host = AvPlayerHostView(frame: frame)
        self.container = host
        self.bridge = bridge
        self.playerId = playerId
        super.init()
        host.onAttach = { [weak self] in self?.rebind() }
        rebind()
    }

    func view() -> UIView { container }

    /// 重入补绑：每次都按 playerId 重新取实例图层，幂等挂载。首建时实例尚未
    /// 注册、或 id 错位时，回落最近在册实例兜底；仍取不到则等后续窗口挂载/布局重试。
    private func rebind() {
        guard let bridge = bridge else { return }
        let instance = bridge.instance(byId: playerId) ?? bridge.lastInstance
        guard let hit = instance else { return }
        hit.requestedPlayerId = playerId
        playerLayer = hit.playerLayer
        container.playerLayer = hit.playerLayer
        container.attach()
    }

    func dispose() {
        container.detach()
    }
}
