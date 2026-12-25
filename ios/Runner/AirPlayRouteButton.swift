import Flutter
import UIKit
import MediaPlayer

/// AirPlay 路由按钮平台视图工厂。
///
/// Dart 侧用 `UiKitView(viewType: "duanju/airplay_route")` 嵌入；原生承载一个
/// MPVolumeView，隐藏音量滑条，只保留系统 AirPlay / 外接显示器路由按钮，
/// 点击弹出系统输出设备选择器（投影仪 / 电视 / 音箱）。
final class AirPlayRouteButtonFactory: NSObject, FlutterPlatformViewFactory {
  func create(
    withFrame frame: CGRect,
    viewIdentifier viewId: Int64,
    arguments args: Any?
  ) -> FlutterPlatformView {
    AirPlayRouteButtonView(frame: frame)
  }
}

final class AirPlayRouteButtonView: NSObject, FlutterPlatformView {
  private let container: UIView

  init(frame: CGRect) {
    let bounds = frame.width > 0 && frame.height > 0
      ? frame
      : CGRect(x: 0, y: 0, width: 44, height: 44)
    container = UIView(frame: bounds)
    container.backgroundColor = .clear
    let volume = MPVolumeView(frame: bounds)
    volume.showsVolumeSlider = false
    volume.backgroundColor = .clear
    volume.autoresizingMask = [.flexibleWidth, .flexibleHeight]
    container.addSubview(volume)
  }

  func view() -> UIView { container }
}
