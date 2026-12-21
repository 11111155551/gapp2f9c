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
            // 异步在常驻后台线程执行，handler 不阻塞主线程；completion 已回主线程回调。
            CandyPythonHost.shared().validateScriptAsync(scriptPath) { ok, error in
                if let error = error {
                    result(Self.flutterError(error))
                } else {
                    result(ok)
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

            // 异步在常驻后台线程执行 CPython，主线程不再被爬虫占用；
            // 后台线程跑完回主线程再 result，避免翻分类/进首页时 UI 卡顿。
            CandyPythonHost.shared().callScriptAsync(
                scriptPath,
                ext: ext,
                method: method,
                argsJson: argsJson,
                siteKey: resolvedSiteKey
            ) { raw, error in
                if let error = error {
                    result(Self.flutterError(error))
                } else {
                    result(raw)
                }
            }

        case "dispose":
            CandyPythonHost.shared().disposeAsync()
            result(nil)

        default:
            result(FlutterMethodNotImplemented)
        }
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
    /// 闭包回调的 error 经 ObjC 桥接为 any Error，这里统一收 Error?，内部转 NSError。
    private static func flutterError(_ error: Error?) -> FlutterError {
        let nsError = error as NSError?
        let code: String
        switch nsError?.code ?? 0 {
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
