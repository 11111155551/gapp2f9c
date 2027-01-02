import Flutter
import UIKit
import AVKit
import AVFoundation

/// AirPlay 路由按钮平台视图工厂。
///
/// Dart 侧用 `UiKitView(viewType: "duanju/airplay_route")` 嵌入；原生承载一个
/// `AVRoutePickerView`（iOS 11+ 现代 AirPlay 选择器，替代旧 MPVolumeView），
/// 点击弹出系统输出设备选择器（投影仪 / 电视 / 音箱），优先列出视频设备。
///
/// 诊断用途：工厂持有最近创建的视图引用，供 `duanju/airplay_route` 的 `probe`
/// 回传「工厂是否被调用、视图尺寸、是否挂载到窗口、内部子视图数」。
final class AirPlayRouteButtonFactory: NSObject, FlutterPlatformViewFactory {
  static var lastView: AirPlayRouteButtonView?

  func create(
    withFrame frame: CGRect,
    viewIdentifier viewId: Int64,
    arguments args: Any?
  ) -> FlutterPlatformView {
    var view: AirPlayRouteButtonView!
    if Thread.isMainThread {
      view = AirPlayRouteButtonView(frame: frame)
    } else {
      DispatchQueue.main.sync {
        view = AirPlayRouteButtonView(frame: frame)
      }
    }
    Self.lastView = view
    return view
  }

  func createArgsCodec() -> FlutterMessageCodec & NSObjectProtocol {
    FlutterStandardMessageCodec.sharedInstance()
  }
}

final class AirPlayRouteButtonView: NSObject, FlutterPlatformView {
  let container: UIView
  let routePicker: AVRoutePickerView

  init(frame: CGRect) {
    let bounds = frame.width > 0 && frame.height > 0
      ? frame
      : CGRect(x: 0, y: 0, width: 44, height: 44)
    container = UIView(frame: bounds)
    container.backgroundColor = .clear
    routePicker = AVRoutePickerView(frame: bounds)
    // 优先把支持视频输出的设备（电视 / 投影仪）排到选择器前面。
    routePicker.prioritizesVideoDevices = true
    // 深色弹层背景下用白色图标，选中态用系统蓝。
    routePicker.tintColor = .white
    routePicker.activeTintColor = .systemBlue
    routePicker.autoresizingMask = [.flexibleWidth, .flexibleHeight]
    container.addSubview(routePicker)
    // 确保音频会话允许 AirPlay 输出，否则系统枚举不到无线路由。类别配齐一次，
    // 不做 deactivate（反复 deactivate 会丢掉已建立的 AirPlay 路由）；长视频策略
    // 由 Info.plist `AVInitialRouteSharingPolicy=LongFormVideo` 承担，运行时不再传
    // policy/options——该组合在部分机型抛 OSStatus -50 (paramErr)。
    let session = AVAudioSession.sharedInstance()
    try? session.setCategory(.playback, mode: .moviePlayback)
    try? session.setActive(true)
  }

  func view() -> UIView { container }

  /// 诊断快照：回传给 Dart 侧显示在投屏页 AirPlay 行下方。
  func probe() -> [String: Any] {
    [
      "created": true,
      "width": Double(container.bounds.width),
      "height": Double(container.bounds.height),
      "attached": container.window != nil,
      "subviews": routePicker.subviews.count,
    ]
  }
}
