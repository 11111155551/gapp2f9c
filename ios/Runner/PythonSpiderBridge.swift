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
            do {
                // ObjC `validateScript:error:` 返回 BOOL + NSError**，Swift 自动桥接为 throws。
                try CandyPythonHost.shared().validateScript(scriptPath)
                result(true)
            } catch {
                result(Self.flutterError(error as NSError))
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

            do {
                // ObjC `callScript:...error:` 返回对象 + NSError**，Swift 自动桥接为 throws。
                //
                // 注意：Python 调用在主线程执行（暂未移到后台线程）。实测在 GCD 后台
                // 队列跑内嵌 CPython 会阻塞挂起（首页/详情/取流全部 75s 超时，旧主线程
                // 模型可正常返回分集列表）；嵌入式 CPython 的 GIL/线程状态在后台线程
                // 未验证通过，后续需用常驻单线程方案再评估后台化。
                let raw = try CandyPythonHost.shared().callScript(
                    scriptPath,
                    ext: ext,
                    method: method,
                    argsJson: argsJson,
                    siteKey: resolvedSiteKey)
                result(raw)
            } catch {
                result(Self.flutterError(error as NSError))
            }

        case "dispose":
            CandyPythonHost.shared().dispose()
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
