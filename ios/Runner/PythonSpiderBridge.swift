//
//  PythonSpiderBridge.swift
//  Runner
//
//  iOS 侧 MethodChannel `com.guoapp/spider` 接入：把 validate/call/dispose
//  派发给 CandyPythonHost（内嵌 CPython）。协议与安卓 SpiderBridge.kt 对齐，
//  arguments 字段：kind/siteId/siteKey/scriptPath/ext/method/args。
//
//  ⚠️ 需在 macOS + Xcode 编译验证；Linux 云主机无 Swift/CPython 工具链。
//

import Flutter
import Foundation

final class PythonSpiderBridge {
    private let channel: FlutterMethodChannel

    /// Python 调用串行后台队列：爬虫的网络请求 / 解密 / HTML 解析不能
    /// 卡在 Flutter 主线程上（否则界面刷新被阻塞、点封面点列表都顿）。
    /// 串行化同时对齐安卓与 CandyPythonHost 内部锁的单实例语义，避免
    /// 并发抢占 GIL 与爬虫实例状态。
    private let workQueue = DispatchQueue(
        label: "com.guoapp.python-spider", qos: .userInitiated)

    init(messenger: FlutterBinaryMessenger) {
        channel = FlutterMethodChannel(
            name: "com.guoapp/spider", binaryMessenger: messenger)
        channel.setMethodCallHandler { [weak self] call, result in
            self?.handle(call, result: result)
        }
    }

    private func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
        let arguments = call.arguments as? [String: Any] ?? [:]

        switch call.method {
        case "validate":
            let scriptPath = Self.text(arguments["scriptPath"])
            workQueue.async {
                do {
                    // ObjC `validateScript:error:` 返回 BOOL + NSError**，Swift 自动桥接为 throws。
                    try CandyPythonHost.shared().validateScript(scriptPath)
                    self.respond(result, true)
                } catch {
                    self.respondError(result, error as NSError)
                }
            }

        case "call":
            let siteId = Self.text(arguments["siteId"])
            let siteKey = Self.text(arguments["siteKey"])
            let resolvedSiteKey = siteKey.isEmpty ? siteId : siteKey
            let scriptPath = Self.text(arguments["scriptPath"])
            let ext = Self.text(arguments["ext"])
            let method = Self.text(arguments["method"])
            let argsList = arguments["args"] as? [Any] ?? []
            let argsJson = Self.jsonString(argsList)

            workQueue.async {
                do {
                    // ObjC `callScript:...error:` 返回对象 + NSError**，Swift 自动桥接为 throws。
                    let raw = try CandyPythonHost.shared().callScript(
                        scriptPath,
                        ext: ext,
                        method: method,
                        argsJson: argsJson,
                        siteKey: resolvedSiteKey)
                    self.respond(result, raw)
                } catch {
                    self.respondError(result, error as NSError)
                }
            }

        case "dispose":
            workQueue.async {
                CandyPythonHost.shared().dispose()
                self.respond(result, nil)
            }

        default:
            result(FlutterMethodNotImplemented)
        }
    }

    // MARK: - 回主线程回调

    private func respond(_ result: @escaping FlutterResult, _ value: Any?) {
        DispatchQueue.main.async { result(value) }
    }

    private func respondError(_ result: @escaping FlutterResult, _ error: NSError?) {
        DispatchQueue.main.async { result(Self.flutterError(error)) }
    }

    // MARK: - 辅助

    private static func text(_ value: Any?) -> String {
        guard let value else { return "" }
        return String(describing: value)
    }

    /// args 数组 -> JSON 字符串；对齐安卓 gson.toJson(args)。失败兜底 "[]"。
    private static func jsonString(_ list: [Any]) -> String {
        if JSONSerialization.isValidJSONObject(list) == false {
            return "[]"
        }
        do {
            let data = try JSONSerialization.data(
                withJSONObject: list,
                options: [.fragmentsAllowed])
            return String(data: data, encoding: .utf8) ?? "[]"
        } catch {
            return "[]"
        }
    }

    /// NSError -> FlutterError，code 与安卓/约定错误码字符串对齐。
    private static func flutterError(_ error: NSError?) -> FlutterError {
        let code: String
        switch error?.code ?? 0 {
        case 1: code = "spider_not_found"
        case 2: code = "spider_invalid"
        case 3: code = "spider_method"
        case 4: code = "spider_dependency"
        case 5: code = "spider_timeout"
        default: code = "spider_error"
        }
        return FlutterError(
            code: code,
            message: error?.localizedDescription,
            details: nil)
    }
}
