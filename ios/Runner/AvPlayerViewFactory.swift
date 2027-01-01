import Flutter
import UIKit
import AVFoundation

/// AvPlayer 裸图层视图工厂（对齐红果 AvPlayerEngine）。
///
/// Dart 侧用 `UiKitView(viewType: "duanju/avplayer_view")` 承载；原生把 AvInstance
/// 的主 `playerLayer` 挂到宿主 HostView.layer，铺满并跟随宿主尺寸。AirPlay 外部
/// 视频识别与 PiP 控制器都绑这同一个图层，不再使用 AVPlayerViewController 容器。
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
        let playerId = (args as? [String: Any])?["playerId"] as? Int ?? -1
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
        attach()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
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
    private weak var playerLayer: AVPlayerLayer?

    init(frame: CGRect, bridge: AVPlayerBridge?, playerId: Int) {
        let host = AvPlayerHostView(frame: frame)
        self.container = host
        let layer = bridge?.instance(byId: playerId)?.playerLayer
        self.playerLayer = layer
        host.playerLayer = layer
        host.attach()
    }

    func view() -> UIView { container }

    func dispose() {
        container.detach()
    }
}
