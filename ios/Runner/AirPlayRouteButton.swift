import Flutter
import UIKit
import MediaPlayer

/// AirPlay 路由按钮平台视图工厂。
///
/// Dart 侧用 `UiKitView(viewType: "duanju/airplay_route")` 嵌入；原生承载一个
/// MPVolumeView，隐藏音量滑条，只保留系统 AirPlay / 外接显示器路由按钮，
/// 点击弹出系统输出设备选择器（投影仪 / 电视 / 音箱）。
///
/// 诊断用途：工厂持有最近创建的视图引用，供 `duanju/airplay_route` 的 `probe`
/// 回传「工厂是否被调用、视图尺寸、是否挂载到窗口、内部子视图数」，用于在真机
/// 上区分「平台视图没挂上」还是「MPVolumeView 路由钮没渲染」。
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
  let volume: MPVolumeView

  init(frame: CGRect) {
    let bounds = frame.width > 0 && frame.height > 0
      ? frame
      : CGRect(x: 0, y: 0, width: 44, height: 44)
    container = UIView(frame: bounds)
    container.backgroundColor = .clear
    volume = MPVolumeView(frame: bounds)
    volume.showsVolumeSlider = false
    volume.backgroundColor = .clear
    volume.autoresizingMask = [.flexibleWidth, .flexibleHeight]
    container.addSubview(volume)
  }

  func view() -> UIView { container }

  /// 诊断快照：回传给 Dart 侧显示在投屏页 AirPlay 行下方。
  func probe() -> [String: Any] {
    [
      "created": true,
      "width": Double(container.bounds.width),
      "height": Double(container.bounds.height),
      "attached": container.window != nil,
      "subviews": volume.subviews.count,
    ]
  }
}
