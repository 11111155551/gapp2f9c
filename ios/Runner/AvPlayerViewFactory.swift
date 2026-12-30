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

/// 承载 AVPlayerViewController.view 的容器。按官方内联接法（embedInline）完成
/// containment：addChild → addSubview → AutoLayout 填满 → didMove(toParent:)。
/// 平台视图被 Flutter 加入层级前 responder 链上可能还没有父控制器，故在
/// `didMoveToWindow` 与创建后各挂一次，父控制器找不到时回退 key window 根 VC。
private final class AvPlayerHostView: UIView {
    weak var playerVC: AVPlayerViewController?
    /// 本容器自己建立的四条填满约束；只建一次，重复 attach 不叠加、不动容器内部约束。
    private var edgeConstraints: [NSLayoutConstraint] = []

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

    /// 补正规挂载：重复调用幂等，晚就绪兜底重挂。
    func attach() {
        guard let vc = playerVC else { return }
        let parent = nearestViewController() ?? fallbackRootViewController()
        guard let parent else { return }

        if vc.parent == nil {
            parent.addChild(vc)
        } else if vc.parent !== parent {
            // 父控制器晚就绪变更：先从旧 parent 脱离，再挂到新 parent。
            vc.willMove(toParent: nil)
            vc.removeFromParent()
            parent.addChild(vc)
        }

        if vc.view.superview != self {
            addSubview(vc.view)
        }
        vc.view.translatesAutoresizingMaskIntoConstraints = false

        if edgeConstraints.isEmpty {
            edgeConstraints = [
                vc.view.topAnchor.constraint(equalTo: topAnchor),
                vc.view.leadingAnchor.constraint(equalTo: leadingAnchor),
                vc.view.trailingAnchor.constraint(equalTo: trailingAnchor),
                vc.view.bottomAnchor.constraint(equalTo: bottomAnchor),
            ]
            NSLayoutConstraint.activate(edgeConstraints)
        }

        if vc.parent === parent {
            vc.didMove(toParent: parent)
        }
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
        host.attach()
    }

    func view() -> UIView { container }

    func dispose() {
        guard let vc = playerVC else { return }
        vc.willMove(toParent: nil)
        vc.view.removeFromSuperview()
        vc.removeFromParent()
    }
}
