import Flutter
import UIKit
import AVKit

/// AvPlayer 标准容器视图工厂（方案 A）。
///
/// Dart 侧用 `UiKitView(PlatformViewLink, viewType: "duanju/avplayer_view")` 承载；
/// 原生把 AvInstance 持有的 `AVPlayerViewController` 视图嵌进容器，由系统标准容器
/// 呈现本地画面并接管 AirPlay 视频路由 / 控制中心识别。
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

/// 承载 AVPlayerViewController.view 的容器。挂父控制器（containment）放在
/// `didMoveToWindow` 里做：平台视图被 Flutter 加入层级前，nextResponder 链上还
/// 没有父控制器。
private final class AvPlayerHostView: UIView {
    weak var playerVC: AVPlayerViewController?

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
        attachParentIfNeeded()
    }

    private func attachParentIfNeeded() {
        guard let vc = playerVC, vc.parent == nil else { return }
        // 平台视图内 responder 链通常找不到父控制器；回退到 key window 的
        // rootViewController 作为正规父控制器，完成 containment，系统才会把
        // 这个 AVPlayerViewController 识别为可外部输出的标准播放器。
        let parent = nearestViewController() ?? fallbackRootViewController()
        guard let parent else { return }
        parent.addChild(vc)
        vc.view.frame = bounds
        vc.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        vc.didMove(toParent: parent)
    }

    private func fallbackRootViewController() -> UIViewController? {
        UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .flatMap { $0.windows }
            .first { $0.isKeyWindow }?.rootViewController
    }

    private func nearestViewController() -> UIViewController? {
        var responder: UIResponder? = self
        while let r = responder {
            if let vc = r as? UIViewController { return vc }
            responder = r.next
        }
        return nil
    }
}

final class AvPlayerPlatformView: NSObject, FlutterPlatformView {
    private let container: AvPlayerHostView
    private weak var playerVC: AVPlayerViewController?

    init(frame: CGRect, bridge: AVPlayerBridge?, playerId: Int) {
        let host = AvPlayerHostView(frame: frame)
        self.container = host
        let vc = bridge?.instance(byId: playerId)?.playerVC
        self.playerVC = vc
        host.playerVC = vc
        if let vc {
            vc.view.frame = host.bounds
            vc.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            host.addSubview(vc.view)
        }
    }

    func view() -> UIView { container }

    func dispose() {
        guard let vc = playerVC else { return }
        vc.willMove(toParent: nil)
        vc.view.removeFromSuperview()
        vc.removeFromParent()
    }
}
