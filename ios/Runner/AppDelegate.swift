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
        if call.method == "readSystemProxy" {
          // 小火箭这类工具是系统级 VPN/代理，读一眼系统代理设置就知道
          // 内嵌浏览器现在有没有出口；App 内请求也能借这条路。
          result(currentSystemProxyInfo())
          return
        }
        guard call.method == "setProxy" else {
          result(FlutterMethodNotImplemented)
          return
        }
        let address = (call.arguments as? [String: Any])?["address"] as? String ?? ""
        result(applyWebViewProxy(address))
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
        case "systemProxy":
          // 内核（Go）自己发 TCP，iOS 上不会自动吃系统代理，得把设置喂给它；
          // 喂不到就全走直连，墙外站点一律 read reset。这个分支是那条投喂线。
          result(currentSystemProxyInfo())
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
/// 名字不完全一致，写死会在编译期就失败。返回一份报告给 Dart 侧写日记，
/// 出问题时能直接看出是「没有这个 API」还是「类名对不上」。
/// 读系统的 HTTP/HTTPS/SOCKS 代理设置。
/// 内嵌 WKWebView 没有自己的代理开关，它只能走系统网络；系统里那层代理
/// （小火箭、Surge 之类）就是它唯一的出口，所以这里把设置读出来给界面看。
func currentSystemProxyInfo() -> [String: Any] {
  var out: [String: Any] = ["available": false]
  guard let raw = CFNetworkCopySystemProxySettings()?.takeRetainedValue() as? [String: Any] else {
    return out
  }
  func endpoint(_ enabledKey: String, _ hostKey: String, _ portKey: String) -> String? {
    var on = false
    if let flag = raw[enabledKey] as? Int { on = flag != 0 }
    if let flag = raw[enabledKey] as? Bool { on = flag }
    guard on, let host = raw[hostKey] as? String, !host.isEmpty else { return nil }
    var port = 0
    if let value = raw[portKey] as? Int { port = value }
    if let value = raw[portKey] as? NSNumber { port = value.intValue }
    guard port > 0 else { return nil }
    return "\(host):\(port)"
  }
  if let http = endpoint("HTTPEnable", "HTTPProxy", "HTTPPort") { out["http"] = http }
  if let https = endpoint("HTTPSEnable", "HTTPSProxy", "HTTPSPort") { out["https"] = https }
  if let socks = endpoint("SOCKSEnable", "SOCKSProxy", "SOCKSPort") { out["socks"] = socks }
  // 上面这份是「当前优先接口」的合并值，__SCOPE__ 里是真按接口分开的；
  // 优先接口没开代理而别的接口开着时，从这里补一条。
  if out["http"] == nil, out["https"] == nil, let scopes = raw["__SCOPE__"] as? [String: Any] {
    for (_, value) in scopes {
      guard let scope = value as? [String: Any] else { continue }
      if let flag = scope["HTTPEnable"] as? Int, flag != 0,
         let host = scope["HTTPProxy"] as? String, !host.isEmpty,
         let port = scope["HTTPPort"] as? Int, port > 0 {
        out["http"] = "\(host):\(port)"
        break
      }
      if let flag = scope["SOCKSEnable"] as? Int, flag != 0,
         let host = scope["SOCKSProxy"] as? String, !host.isEmpty,
         let port = scope["SOCKSPort"] as? Int, port > 0 {
        out["socks"] = "\(host):\(port)"
        break
      }
    }
  }
  out["available"] = (out["http"] as? String) != nil || (out["https"] as? String) != nil || (out["socks"] as? String) != nil
  return out
}

func applyWebViewProxy(_ address: String) -> [String: Any] {
  var report: [String: Any] = ["address": address, "applied": false]
  let store = WKWebsiteDataStore.default()
  let setter = NSSelectorFromString("setProxyConfigurations:")
  let hasSetter = store.responds(to: setter)
  report["hasSetter"] = hasSetter
  guard hasSetter else { return report }
  if address.isEmpty {
    _ = store.perform(setter, with: [Any]())
    report["applied"] = true
    return report
  }
  let parts = address.split(separator: ":")
  let host = parts.isEmpty ? "127.0.0.1" : String(parts[0])
  let port = parts.count > 1 ? (Int(parts[1]) ?? 31600) : 31600
  report["endpoint"] = "\(host):\(port)"
  guard let configuration = makeConnectProxyConfiguration(host: host, port: port, report: &report) else {
    return report
  }
  _ = store.perform(setter, with: [configuration])
  report["applied"] = true
  return report
}

func makeConnectProxyConfiguration(host: String, port: Int, report: inout [String: Any]) -> AnyObject? {
  let endpointNames = [
    "WKProxyConfigurationEndpoint",
    "WKProxyConfigurationEndPoint",
    "WKProxyEndpoint",
    "WKProxyConfigurationEndpointConfig",
  ]
  var endpoint: AnyObject?
  var endpointClass = ""
  for name in endpointNames {
    if endpoint != nil { break }
    guard let cls = NSClassFromString(name) else { continue }
    if let value = callHostPort(cls, "endpointWithHost:port:", host, port) {
      endpoint = value
      endpointClass = name
    } else if let value = callHostPortTLS(cls, "endpointWithHost:port:tls:", host, port, true) {
      endpoint = value
      endpointClass = name + "(tls)"
    }
  }
  report["endpointClass"] = endpointClass
  guard endpoint != nil else { return nil }
  for name in ["WKProxyConfiguration", "ProxyConfiguration", "WKProxyConfig"] {
    guard let cls = NSClassFromString(name) else { continue }
    if let value = callOneObject(cls, "proxyConfigurationWithHTTPCONNECTProxy:", endpoint!) {
      report["configClass"] = name
      return value
    }
    if let value = callObjectTLS(cls, "proxyConfigurationWithHTTPCONNECTProxy:tls:", endpoint!, true) {
      report["configClass"] = name + "(tls)"
      return value
    }
  }
  return nil
}

typealias HostPortFn = @convention(c) (AnyClass, Selector, NSString, Int) -> AnyObject?
typealias HostPortTLSFn = @convention(c) (AnyClass, Selector, NSString, Int, Bool) -> AnyObject?
typealias OneObjectFn = @convention(c) (AnyClass, Selector, AnyObject) -> AnyObject?
typealias ObjectTLSFn = @convention(c) (AnyClass, Selector, AnyObject, Bool) -> AnyObject?

func callHostPort(_ cls: AnyClass, _ name: String, _ host: String, _ port: Int) -> AnyObject? {
  let selector = NSSelectorFromString(name)
  guard let method = class_getClassMethod(cls, selector) else { return nil }
  let call = unsafeBitCast(method_getImplementation(method), to: HostPortFn.self)
  return call(cls, selector, host as NSString, port)
}

func callHostPortTLS(_ cls: AnyClass, _ name: String, _ host: String, _ port: Int, _ tls: Bool) -> AnyObject? {
  let selector = NSSelectorFromString(name)
  guard let method = class_getClassMethod(cls, selector) else { return nil }
  let call = unsafeBitCast(method_getImplementation(method), to: HostPortTLSFn.self)
  return call(cls, selector, host as NSString, port, tls)
}

func callOneObject(_ cls: AnyClass, _ name: String, _ argument: AnyObject) -> AnyObject? {
  let selector = NSSelectorFromString(name)
  guard let method = class_getClassMethod(cls, selector) else { return nil }
  let call = unsafeBitCast(method_getImplementation(method), to: OneObjectFn.self)
  return call(cls, selector, argument)
}

func callObjectTLS(_ cls: AnyClass, _ name: String, _ argument: AnyObject, _ tls: Bool) -> AnyObject? {
  let selector = NSSelectorFromString(name)
  guard let method = class_getClassMethod(cls, selector) else { return nil }
  let call = unsafeBitCast(method_getImplementation(method), to: ObjectTLSFn.self)
  return call(cls, selector, argument, tls)
}
