import Flutter
import UIKit
import WebKit
import DuanjuCore
import CFNetwork
import ObjectiveC
import AVFoundation
import MediaPlayer

@main
@objc class AppDelegate: FlutterAppDelegate, FlutterImplicitEngineDelegate {
  private var originalBrightness: CGFloat?
  private let volumeView = MPVolumeView(frame: CGRect(x: -100, y: -100, width: 1, height: 1))
  private var mediaControls: MediaControls?

  private var keyWindow: UIWindow? {
    UIApplication.shared.connectedScenes
      .compactMap { $0 as? UIWindowScene }
      .flatMap { $0.windows }
      .first { $0.isKeyWindow }
  }

  private var screen: UIScreen? { keyWindow?.screen }

  override func application(
    _ application: UIApplication,
    didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?
  ) -> Bool {
    ZgjEnsureCoreLinked()
    return super.application(application, didFinishLaunchingWithOptions: launchOptions)
  }

  func didInitializeImplicitFlutterEngine(_ engineBridge: FlutterImplicitEngineBridge) {
    GeneratedPluginRegistrant.register(with: engineBridge.pluginRegistry)
    if let registrar = engineBridge.pluginRegistry.registrar(forPlugin: "MediaControls") {
      mediaControls = MediaControls(messenger: registrar.messenger())
    }
    // 「登录与验证」用：把内嵌浏览器（WKWebView）里的整站 Cookie 交给 Dart。
    // 走 httpCookieStore 才能拿到 httpOnly 的登录会话与 cf_clearance，
    // 只靠 JS 的 document.cookie 会漏掉这些，验证就白过了。
    if let registrar = engineBridge.pluginRegistry.registrar(forPlugin: "WebLogin") {
      let channel = FlutterMethodChannel(name: "guoapp/weblogin", binaryMessenger: registrar.messenger())
      channel.setMethodCallHandler { call, result in
        guard call.method == "cookies" else {
          result(FlutterMethodNotImplemented)
          return
        }
        WKWebsiteDataStore.default().httpCookieStore.getAllCookies { cookies in
          let items: [[String: Any]] = cookies.map { cookie in
            [
              "name": cookie.name,
              "value": cookie.value,
              "domain": cookie.domain,
              "path": cookie.path,
              "secure": cookie.isSecure,
              "httpOnly": cookie.isHTTPOnly,
            ]
          }
          DispatchQueue.main.async { result(items) }
        }
      }
    }
    // 「登录与验证」用：让内嵌浏览器也走 App 内节点代理。
    // 内嵌浏览器是系统网络栈，Dart 侧的 HttpOverrides 管不到；iOS 17 起
    // WKWebsiteDataStore 能挂 HTTP CONNECT 代理，内核在旁边另开了 CONNECT 端口。
    if let registrar = engineBridge.pluginRegistry.registrar(forPlugin: "WebViewProxy") {
      let channel = FlutterMethodChannel(name: "guoapp/webview_proxy", binaryMessenger: registrar.messenger())
      channel.setMethodCallHandler { call, result in
        guard call.method == "setProxy" else {
          result(FlutterMethodNotImplemented)
          return
        }
        let address = (call.arguments as? [String: Any])?["address"] as? String ?? ""
        applyWebViewProxy(address)
        result(nil)
      }
    }
    if let registrar = engineBridge.pluginRegistry.registrar(forPlugin: "DeviceSettings") {
      let channel = FlutterMethodChannel(name: "duanju/device", binaryMessenger: registrar.messenger())
      channel.setMethodCallHandler { call, result in
        if call.method == "battery" {
          let device = UIDevice.current
          device.isBatteryMonitoringEnabled = true
          guard device.batteryLevel >= 0 else {
            result(nil)
            return
          }
          result(["level": Int((device.batteryLevel * 100).rounded()),
                  "charging": device.batteryState == .charging || device.batteryState == .full])
          return
        }
        let arguments = call.arguments as? [String: Any]
        switch call.method {
        case "getBrightness":
          result(self.screen.map { Double($0.brightness) })
          return
        case "setBrightness":
          guard let screen = self.screen, let value = arguments?["brightness"] as? Double else {
            result(nil)
            return
          }
          if self.originalBrightness == nil { self.originalBrightness = screen.brightness }
          screen.brightness = CGFloat(min(max(value, 0.01), 1))
          result(true)
          return
        case "resetBrightness":
          if let original = self.originalBrightness { self.screen?.brightness = original }
          self.originalBrightness = nil
          result(true)
          return
        case "volume":
          result(Double(AVAudioSession.sharedInstance().outputVolume))
          return
        case "setVolume":
          if let value = arguments?["volume"] as? Double {
            if self.volumeView.superview == nil { self.keyWindow?.addSubview(self.volumeView) }
            let slider = self.volumeView.subviews.first { $0 is UISlider } as? UISlider
            slider?.value = Float(min(max(value, 0), 1))
          }
          result(nil)
          return
        default:
          break
        }
        guard call.method == "systemProxy" else {
          result(FlutterMethodNotImplemented)
          return
        }
        let settings = CFNetworkCopySystemProxySettings()?.takeRetainedValue() as? [String: Any] ?? [:]
        func address(_ prefix: String) -> String {
          guard (settings["\(prefix)Enable"] as? NSNumber)?.boolValue == true,
                let host = settings["\(prefix)Proxy"] as? String,
                let port = settings["\(prefix)Port"] as? NSNumber,
                !host.isEmpty, port.intValue > 0 else { return "" }
          let name = host.contains(":") ? "[\(host)]" : host
          return "http://\(name):\(port.intValue)"
        }
        let http = address("HTTP")
        let https = address("HTTPS")
        result(["http": http, "https": https.isEmpty ? http : https,
                "bypass": settings["ExceptionsList"] as? [String] ?? [],
                "pac": (settings["ProxyAutoConfigEnable"] as? NSNumber)?.boolValue == true])
      }
    }
  }
}

final class MediaControls {
  private let channel: FlutterMethodChannel
  private var targets: [(MPRemoteCommand, Any)] = []
  private var observers: [NSObjectProtocol] = []
  private var artworkPath = ""
  private var artwork: MPMediaItemArtwork?
  private var playing = false
  private var resumeAfterInterruption = false

  init(messenger: FlutterBinaryMessenger) {
    channel = FlutterMethodChannel(name: "duanju/media", binaryMessenger: messenger)
    channel.setMethodCallHandler { [weak self] call, result in
      switch call.method {
      case "update":
        self?.update(call.arguments as? [String: Any] ?? [:])
      case "clear":
        self?.clear()
      default:
        result(FlutterMethodNotImplemented)
        return
      }
      result(nil)
    }
    let center = NotificationCenter.default
    observers.append(center.addObserver(
      forName: AVAudioSession.interruptionNotification, object: nil, queue: .main
    ) { [weak self] note in
      guard let self, !self.targets.isEmpty,
            let raw = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
            let type = AVAudioSession.InterruptionType(rawValue: raw) else { return }
      if type == .began {
        self.resumeAfterInterruption = self.playing
        if self.playing { self.send("pause") }
        return
      }
      let options = AVAudioSession.InterruptionOptions(
        rawValue: note.userInfo?[AVAudioSessionInterruptionOptionKey] as? UInt ?? 0)
      if self.resumeAfterInterruption && options.contains(.shouldResume) { self.send("play") }
      self.resumeAfterInterruption = false
    })
    observers.append(center.addObserver(
      forName: AVAudioSession.routeChangeNotification, object: nil, queue: .main
    ) { [weak self] note in
      guard let self, self.playing,
            let raw = note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt,
            AVAudioSession.RouteChangeReason(rawValue: raw) == .oldDeviceUnavailable else { return }
      self.send("pause")
    })
  }

  private func send(_ command: String, positionMs: Double? = nil) {
    var arguments: [String: Any] = ["command": command]
    if let positionMs { arguments["positionMs"] = positionMs }
    channel.invokeMethod("command", arguments: arguments)
  }

  private func bind(_ command: MPRemoteCommand, _ handler: @escaping (MPRemoteCommandEvent) -> Void) {
    let token = command.addTarget { event in
      handler(event)
      return .success
    }
    targets.append((command, token))
  }

  private func update(_ args: [String: Any]) {
    let commands = MPRemoteCommandCenter.shared()
    if targets.isEmpty {
      let session = AVAudioSession.sharedInstance()
      try? session.setCategory(.playback, mode: .moviePlayback)
      try? session.setActive(true)
      bind(commands.playCommand) { [weak self] _ in self?.send("play") }
      bind(commands.pauseCommand) { [weak self] _ in self?.send("pause") }
      bind(commands.togglePlayPauseCommand) { [weak self] _ in self?.send("toggle") }
      bind(commands.nextTrackCommand) { [weak self] _ in self?.send("next") }
      bind(commands.previousTrackCommand) { [weak self] _ in self?.send("previous") }
      bind(commands.changePlaybackPositionCommand) { [weak self] event in
        guard let event = event as? MPChangePlaybackPositionCommandEvent else { return }
        self?.send("seek", positionMs: event.positionTime * 1000)
      }
    }
    playing = args["playing"] as? Bool ?? false
    commands.previousTrackCommand.isEnabled = args["hasPrevious"] as? Bool ?? false
    commands.nextTrackCommand.isEnabled = args["hasNext"] as? Bool ?? false
    let path = args["artwork"] as? String ?? ""
    if path != artworkPath {
      artworkPath = path
      artwork = path.isEmpty ? nil : UIImage(contentsOfFile: path).map { image in
        MPMediaItemArtwork(boundsSize: image.size) { _ in image }
      }
    }
    let rate = (args["rate"] as? NSNumber)?.doubleValue ?? 1
    let duration = ((args["durationMs"] as? NSNumber)?.doubleValue ?? 0) / 1000
    var info: [String: Any] = [
      MPMediaItemPropertyTitle: args["title"] as? String ?? "",
      MPMediaItemPropertyArtist: args["subtitle"] as? String ?? "",
      MPNowPlayingInfoPropertyElapsedPlaybackTime: ((args["positionMs"] as? NSNumber)?.doubleValue ?? 0) / 1000,
      MPNowPlayingInfoPropertyPlaybackRate: playing ? rate : 0,
      MPNowPlayingInfoPropertyDefaultPlaybackRate: rate,
      MPNowPlayingInfoPropertyMediaType: MPNowPlayingInfoMediaType.video.rawValue,
    ]
    if duration > 0 { info[MPMediaItemPropertyPlaybackDuration] = duration }
    if let artwork { info[MPMediaItemPropertyArtwork] = artwork }
    let center = MPNowPlayingInfoCenter.default()
    center.nowPlayingInfo = info
  }

  private func clear() {
    for (command, token) in targets { command.removeTarget(token) }
    targets.removeAll()
    playing = false
    resumeAfterInterruption = false
    let center = MPNowPlayingInfoCenter.default()
    center.nowPlayingInfo = nil
  }
}

/// 给 WKWebView 挂 HTTP CONNECT 代理。
///
/// 全程走运行时动态调用：不同 SDK 里这几个 proxyConfigurations 相关的符号
/// 名字不完全一致，写死会在编译期就失败。拿不到方法时直接跳过，页面退回
/// 系统网络，不会崩。
func applyWebViewProxy(_ address: String) {
  let store = WKWebsiteDataStore.default()
  let setter = NSSelectorFromString("setProxyConfigurations:")
  guard store.responds(to: setter) else { return }
  var configurations: [Any] = []
  if !address.isEmpty {
    let parts = address.split(separator: ":")
    let host = parts.isEmpty ? "127.0.0.1" : String(parts[0])
    let port = parts.count > 1 ? (Int(parts[1]) ?? 31600) : 31600
    guard let configuration = makeConnectProxyConfiguration(host: host, port: port) else { return }
    configurations = [configuration]
  }
  _ = store.perform(setter, with: configurations)
}

func makeConnectProxyConfiguration(host: String, port: Int) -> AnyObject? {
  let endpointNames = ["WKProxyConfigurationEndpoint", "WKProxyConfigurationEndPoint", "WKProxyEndpoint"]
  var endpoint: AnyObject?
  for name in endpointNames where endpoint == nil {
    guard let cls = NSClassFromString(name) else { continue }
    let selector = NSSelectorFromString("endpointWithHost:port:")
    guard let method = class_getClassMethod(cls, selector) else { continue }
    typealias EndpointFn = @convention(c) (AnyClass, Selector, NSString, Int) -> AnyObject?
    let call = unsafeBitCast(method_getImplementation(method), to: EndpointFn.self)
    endpoint = call(cls, selector, host as NSString, port)
  }
  guard endpoint != nil else { return nil }
  for name in ["WKProxyConfiguration", "ProxyConfiguration"] {
    guard let cls = NSClassFromString(name) else { continue }
    let selector = NSSelectorFromString("proxyConfigurationWithHTTPCONNECTProxy:")
    guard let method = class_getClassMethod(cls, selector) else { continue }
    typealias ConfigFn = @convention(c) (AnyClass, Selector, AnyObject) -> AnyObject?
    let call = unsafeBitCast(method_getImplementation(method), to: ConfigFn.self)
    if let value = call(cls, selector, endpoint!) { return value }
  }
  return nil
}
