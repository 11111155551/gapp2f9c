//
//  ConcordProxyBridge.swift
//  Runner
//
//  Flutter channels for the app-local Concord proxy. 对照果映 Android
//  `LocalProxyChannel.kt` 移植。
//
//  MethodChannel `com.guoapp.app2/vpn`：
//  - start(configYaml, mode) -> Map（完整状态，含 127.0.0.1 实际端口）
//  - stop() -> Bool
//  - status() -> Map
//  - groups() -> String（proxy.groups JSON）
//  - selectNode(group, name) -> Bool
//  - setMode(mode) -> Bool（rule / global / direct）
//  - testDelay(name, url, timeoutMs) -> {value, error}
//  - validateConfig(configYaml) -> String?（null = 通过）
//  EventChannel `com.guoapp.app2/vpn_events`：状态变更与约 1s 流量采样推送。
//
//  无 prepare()：不是系统 VPN，无授权弹窗、无 TUN、无状态栏 VPN 图标。
//
//  ⚠️ 需在 macOS + Xcode 编译验证；Linux 云主机无工具链。
//

import Flutter
import Foundation

final class ConcordProxyBridge: NSObject, FlutterStreamHandler {
    private let methodChannel: FlutterMethodChannel
    private let eventChannel: FlutterEventChannel
    private weak var eventSink: FlutterEventSink?
    private let controller: ConcordProxyController

    private lazy var worker = DispatchQueue(label: "concord-channel", qos: .userInitiated)

    init(messenger: FlutterBinaryMessenger) {
        controller = ConcordProxyController.shared
        methodChannel = FlutterMethodChannel(
            name: "com.guoapp.app2/vpn", binaryMessenger: messenger)
        eventChannel = FlutterEventChannel(
            name: "com.guoapp.app2/vpn_events", binaryMessenger: messenger)
        super.init()

        controller.addListener { [weak self] snapshot in
            DispatchQueue.main.async {
                self?.eventSink?(snapshot)
            }
        }

        methodChannel.setMethodCallHandler { [weak self] call, result in
            self?.handle(call, result: result)
        }
        eventChannel.setStreamHandler(self)
    }

    private func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
        let arguments = call.arguments as? [String: Any] ?? [:]

        // status 直接在主线程返回；其余在后台线程执行。
        if call.method == "status" {
            result(controller.status())
            return
        }

        worker.async { [weak self] in
            guard let self else { return }
            do {
                let value: Any?
                switch call.method {
                case "start":
                    let yaml = Self.text(arguments["configYaml"])
                    let mode = Self.text(arguments["mode"])
                    value = try self.controller.start(configYaml: yaml, mode: mode)
                case "stop":
                    value = self.controller.stop()
                case "groups":
                    value = try self.controller.groups()
                case "selectNode":
                    value = try self.controller.selectNode(
                        group: Self.text(arguments["group"]),
                        name: Self.text(arguments["name"]))
                case "setMode":
                    value = try self.controller.setMode(requestedMode: Self.text(arguments["mode"]))
                case "testDelay":
                    value = self.controller.testDelay(
                        name: Self.text(arguments["name"]),
                        url: Self.text(arguments["url"]),
                        timeoutMs: Self.int(arguments["timeoutMs"]))
                case "validateConfig":
                    value = try self.controller.validateConfig(configYaml: Self.text(arguments["configYaml"]))
                default:
                    DispatchQueue.main.async { result(FlutterMethodNotImplemented) }
                    return
                }
                DispatchQueue.main.async { result(value) }
            } catch let error as ConcordCoreError {
                DispatchQueue.main.async {
                    result(FlutterError(
                        code: error.kind ?? "core_error",
                        message: error.message,
                        details: nil))
                }
            } catch {
                DispatchQueue.main.async {
                    result(FlutterError(
                        code: "core_error",
                        message: error.localizedDescription,
                        details: nil))
                }
            }
        }
    }

    // MARK: - FlutterStreamHandler

    func onListen(withArguments arguments: Any?, eventSink events: @escaping FlutterEventSink) {
        eventSink = events
        events(controller.status())
    }

    func onCancel(withArguments arguments: Any?) {
        eventSink = nil
    }

    func dispose() {
        methodChannel.setMethodCallHandler(nil)
        eventChannel.setStreamHandler(nil)
        eventSink = nil
    }

    // MARK: - 参数解析

    private static func text(_ value: Any?) -> String {
        (value as? String) ?? ""
    }

    private static func int(_ value: Any?) -> Int {
        (value as? NSNumber)?.intValue ?? 0
    }
}
