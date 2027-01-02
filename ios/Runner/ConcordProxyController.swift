//
//  ConcordProxyController.swift
//  Runner
//
//  App 内本地代理生命周期控制器，对照果映 Android `LocalProxyController.kt`
//  移植到 iOS。无系统 VPN / TUN：核心只在本进程内监听 127.0.0.1 本地 mixed 端口，
//  仅代理本 app 按模块分流出去的流量，退出 app 即失效。
//
//  iOS 裁剪（Android 专属能力，系统不允许）：
//  - 不移植前台保活服务、开机自启；期望状态存 UserDefaults，下次开 App 由
//    `restoreIfDesired()` 恢复。
//  - ConnectivityManager 网络监听改用 NWPathMonitor。
//
//  ⚠️ 需在 macOS + Xcode 链接 libconcord_ios.a 后编译验证；Linux 云主机无工具链。
//

import Foundation
import Network
import Darwin

final class ConcordProxyController {
    static let shared = ConcordProxyController()

    private static let channelMethod = "com.guoapp.app2/vpn"
    private static let channelEvents = "com.guoapp.app2/vpn_events"

    private static let prefDesired = "guo_vpn_desired"
    private static let prefMode = "guo_vpn_mode"
    private static let prefSelections = "guo_vpn_selections"

    private let client = ConcordClient()
    private let queue = DispatchQueue(label: "concord-controller", qos: .userInitiated)
    private var listeners: [( [String: Any]) -> Void] = []

    private var running = false
    private var applied = false
    private var mode = "rule"
    private var port = 0
    private var currentNode = ""
    private var upTotal: Int64 = 0
    private var downTotal: Int64 = 0
    private var upSpeed: Int64 = 0
    private var downSpeed: Int64 = 0

    private var trafficWatch: ConcordWatchHandle?
    private var trafficGeneration = 0
    private var networkMonitor: NWPathMonitor?
    private var lastDns: [String] = []

    // 测速日志共享缓冲（引用计数），对照 Android 共享一份 log.watch。
    private let delayLogLock = NSLock()
    private var delayLogWatch: ConcordWatchHandle?
    private var delayLogUsers = 0
    private var delayLogLines: [String] = []

    private init() {
        client.onSessionLost = { [weak self] in
            DispatchQueue.main.async { self?.onCoreLost() }
        }
    }

    // MARK: - 状态与监听

    func addListener(_ listener: @escaping ([String: Any]) -> Void) {
        listeners.append(listener)
    }

    func removeListener(_ listener: @escaping ([String: Any]) -> Void) {
        listeners.removeAll { $0 === listener }
    }

    func status() -> [String: Any] {
        [
            "running": running,
            "mode": mode,
            "port": running ? port : 0,
            "currentNode": currentNode,
            "up": upTotal,
            "down": downTotal,
            "upSpeed": upSpeed,
            "downSpeed": downSpeed,
        ]
    }

    private func emit() {
        let snapshot = status()
        for listener in listeners { listener(snapshot) }
    }

    // MARK: - 期望状态持久化（UserDefaults，替代 Android SharedPreferences）

    private var isDesired: Bool {
        UserDefaults.standard.bool(forKey: Self.prefDesired)
    }

    private func setDesired(_ desired: Bool, mode: String? = nil) {
        UserDefaults.standard.set(desired, forKey: Self.prefDesired)
        if let mode { UserDefaults.standard.set(mode, forKey: Self.prefMode) }
    }

    private var savedMode: String {
        UserDefaults.standard.string(forKey: Self.prefMode) ?? "rule"
    }

    private var savedSelections: [String] {
        guard let raw = UserDefaults.standard.string(forKey: Self.prefSelections) else { return [] }
        return (try? JSONSerialization.jsonObject(with: Data(raw.utf8)) as? [String]) ?? []
    }

    private func saveSelection(_ group: String, _ name: String) {
        let prefix = "\(group)\u{0}"
        var kept = savedSelections.filter { !$0.hasPrefix(prefix) }
        kept.append("\(prefix)\(name)")
        if let data = try? JSONSerialization.data(withJSONObject: kept) {
            UserDefaults.standard.set(String(data: data, encoding: .utf8), forKey: Self.prefSelections)
        }
    }

    // MARK: - 目录与初始化

    private func homeDir() -> URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory())
        let home = base.appendingPathComponent("concord", isDirectory: true)
        try? FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        return home
    }

    private var coreInitialized = false

    private func ensureCoreInit() throws {
        if coreInitialized { return }
        ensureGeoData()
        do {
            _ = try client.call(
                method: "core.init",
                params: ["home": homeDir().path, "platform": "ios"]
            )
            coreInitialized = true
        } catch {
            // 透传异常，不置位。
            throw error
        }
    }

    /// 随包 geo 数据若存在于 App Bundle 则拷到 home；缺失则跳过（核心按需自行下载）。
    private func ensureGeoData() {
        let home = homeDir()
        let bundle = Bundle.main
        let pairs = [("geo/GEOIP.metadb", "geoip.metadb"), ("geo/GEOSITE.dat", "GeoSite.dat")]
        for (resourceName, fileName) in pairs {
            let target = home.appendingPathComponent(fileName)
            if FileManager.default.fileExists(atPath: target.path),
               (try? FileManager.default.attributesOfItem(atPath: target.path)[.size] as? NSNumber)?.intValue ?? 0 > 0 {
                continue
            }
            // Bundle 内可能在根目录或 geo/ 子目录；尝试定位资源。
            guard let source = bundle.url(forResource: (resourceName as NSString).deletingPathExtension,
                                          withExtension: (resourceName as NSString).pathExtension,
                                          subdirectory: "geo") else { continue }
            try? FileManager.default.copyItem(at: source, to: target)
        }
    }

    // MARK: - 启停

    /// 应用配置并启动本地 mixed 监听；返回完整状态。失败抛 ConcordCoreError。
    func start(configYaml: String, requestedMode: String) throws -> [String: Any] {
        let normalizedMode = try normalizeMode(requestedMode)
        guard !configYaml.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw ConcordCoreError.rejected("配置为空")
        }

        return try queue.sync {
            try ensureCoreInit()
            let home = homeDir()
            try write(text: configYaml, to: home.appendingPathComponent("profile.yaml"))

            var lastError: ConcordCoreError?
            // 端口探测-绑定存在固有竞态：失败换一个临时端口重试。
            for _ in 0..<3 {
                let candidate = probeFreePort()
                do {
                    let recipe = recipeYaml(home: home, mixedPort: candidate, mode: normalizedMode)
                    try write(text: recipe, to: home.appendingPathComponent("recipe.yaml"))
                    try applyRecipe(home: home)
                    try patchLocalOnly(mixedPort: candidate, mode: normalizedMode)
                    _ = try client.call(method: "engine.start")
                    try verifyListening(mixedPort: candidate)

                    running = true
                    applied = true
                    mode = normalizedMode
                    port = candidate
                    applySavedSelections()
                    refreshCurrentNode()
                    startTrafficWatch()
                    startNetworkWatch()
                    setDesired(true, mode: normalizedMode)
                    emit()
                    return status()
                } catch let error as ConcordCoreError {
                    lastError = error
                    _ = try? client.call(method: "engine.stop", timeoutMillis: 5_000)
                } catch {
                    lastError = .unavailable(error.localizedDescription)
                    _ = try? client.call(method: "engine.stop", timeoutMillis: 5_000)
                }
            }
            running = false
            port = 0
            emit()
            throw lastError ?? .rejected("代理启动失败")
        }
    }

    @discardableResult
    func stop() -> Bool {
        setDesired(false)
        queue.sync {
            trafficGeneration += 1
            trafficWatch?.close()
            trafficWatch = nil
            stopNetworkWatch()
            let wasRunning = running
            running = false
            port = 0
            upSpeed = 0
            downSpeed = 0
            if applied {
                _ = try? client.call(method: "engine.stop", timeoutMillis: 10_000)
            }
            emit()
            return wasRunning || applied
        }
    }

    /// 下次开 App 时：若用户上次留着代理，则用已存 profile 恢复。
    func restoreIfDesired() {
        guard isDesired else { return }
        let home = homeDir()
        let profile = home.appendingPathComponent("profile.yaml")
        guard let yaml = try? String(contentsOf: profile, encoding: .utf8), !yaml.isEmpty else { return }
        DispatchQueue.global().async {
            _ = try? self.start(configYaml: yaml, mode: self.savedMode)
        }
    }

    // MARK: - 代理查询与操作

    func groups() throws -> String {
        try ensureApplied()
        let result = try client.callObject(method: "proxy.groups")
        let data = try JSONSerialization.data(withJSONObject: result)
        return String(data: data, encoding: .utf8) ?? "{}"
    }

    @discardableResult
    func selectNode(group: String, name: String) throws -> Bool {
        try ensureApplied()
        let result = try client.callObject(
            method: "proxy.select",
            params: ["group": group, "proxy": name]
        )
        saveSelection(group, name)
        refreshCurrentNode()
        emit()
        return (result["changed"] as? NSNumber)?.boolValue ?? true
    }

    @discardableResult
    func setMode(requestedMode: String) throws -> Bool {
        let normalized = try normalizeMode(requestedMode)
        try ensureApplied()
        _ = try client.callObject(method: "config.patch", params: ["mode": normalized])
        mode = normalized
        if isDesired { setDesired(true, mode: normalized) }
        emit()
        return true
    }

    func testDelay(name: String, url: String, timeoutMs: Int) -> [String: Any] {
        guard applied else { return ["value": -2, "error": "代理尚未启动"] }
        var params: [String: Any] = ["proxy": name]
        if !url.isEmpty { params["url"] = url }
        if timeoutMs > 0 { params["timeout"] = timeoutMs }

        acquireDelayLog()
        defer { releaseDelayLog() }

        do {
            let timeout = (timeoutMs > 0 ? timeoutMs : 10_000) + 5_000
            let result = try client.callObject(method: "delay.test", params: params, timeoutMillis: Int64(timeout))
            let value = (result["value"] as? NSNumber)?.intValue ?? -2
            var error = ""
            if value <= 0 {
                Thread.sleep(forTimeInterval: 0.3)
                error = delayLogFor(name)
            }
            return ["value": (value > 0 || value == -1) ? value : -2, "error": value > 0 ? "" : error]
        } catch {
            return ["value": -2, "error": error.localizedDescription.isEmpty ? delayLogFor(name) : error.localizedDescription]
        }
    }

    func validateConfig(configYaml: String) -> String? {
        guard !configYaml.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return "配置为空" }
        do {
            try ensureCoreInit()
            let home = homeDir()
            let validateFile = home.appendingPathComponent("validate.yaml")
            try write(text: configYaml, to: validateFile)
            let result = try client.callObject(
                method: "config.validate",
                params: ["profile": ["path": validateFile.path]]
            )
            var issues: [String] = []
            if let list = result["issues"] as? [[String: Any]] {
                for issue in list {
                    if let message = issue["message"] as? String, !message.isEmpty { issues.append(message) }
                }
            }
            return issues.isEmpty ? nil : issues.joined(separator: "\n")
        } catch {
            return error.localizedDescription
        }
    }

    // MARK: - 内部：配置拼装与应用

    private func ensureApplied() throws {
        if !applied { throw ConcordCoreError.notRunning("代理尚未启动，无可用配置") }
    }

    private func normalizeMode(_ value: String) throws -> String {
        switch value.lowercased() {
        case "rule", "global", "direct": return value.lowercased()
        default: throw ConcordCoreError.rejected("未知模式: \(value)（应为 rule/global/direct）")
        }
    }

    private func recipeYaml(home: URL, mixedPort: Int, mode: String) -> String {
        """
        compose:
          source:
            path: "\(home.appendingPathComponent("profile.yaml").path)"
            inbounds: false
            system: false
          patch:
            - { op: replace, path: /mixed-port, value: \(mixedPort) }
            - { op: replace, path: /allow-lan, value: false }
            - { op: replace, path: /bind-address, value: "127.0.0.1" }
            - { op: replace, path: /mode, value: \(mode) }
            - { op: replace, path: /unified-delay, value: true }
            - { op: replace, path: /tcp-concurrent, value: true }
            - { op: replace, path: /ipv6, value: false }
            - { op: merge, path: /tun, value: { enable: false } }
            - op: replace
              path: /dns
              value: { enable: true, enhanced-mode: fake-ip, fake-ip-range: 198.18.0.1/16, nameserver: ["https://doh.pub/dns-query", "https://dns.alidns.com/dns-query"] }
              if: { path: /dns/enable, is-not: true }
        """
    }

    private func applyRecipe(home: URL) throws {
        let recipePath = home.appendingPathComponent("recipe.yaml").path
        _ = try client.callObject(
            method: "config.apply",
            params: [
                "source": [
                    "whole": [
                        "path": recipePath,
                        "selection": [:],
                        "options": [
                            "testUrl": "https://www.gstatic.com/generate_204",
                            "skipCertVerify": false,
                            "delayTestTimeout": 0,
                            "mitmCapture": false,
                        ],
                    ],
                ],
            ],
            timeoutMillis: 60_000,
        )
        let general = try client.callObject(method: "config.general")
        if (general["fellBack"] as? NSNumber)?.boolValue == true {
            throw ConcordCoreError.rejected("配置被核心拒绝，已回退到空配置（请检查订阅内容）")
        }
    }

    private func patchLocalOnly(mixedPort: Int, mode: String) throws {
        _ = try client.callObject(
            method: "config.patch",
            params: [
                "tun": ["enable": false],
                "allowLan": false,
                "bindAddress": "127.0.0.1",
                "mixedPort": mixedPort,
                "mode": mode,
                "unifiedDelay": true,
                "tcpConcurrent": true,
                "ipv6": false,
                "externalController": "",
                "authentication": [],
            ]
        )
    }

    private func applySavedSelections() {
        for entry in savedSelections {
            let parts = entry.split(separator: "\u{0}", maxSplits: 1).map(String.init)
            guard parts.count == 2 else { continue }
            _ = try? client.callObject(
                method: "proxy.select",
                params: ["group": parts[0], "proxy": parts[1]]
            )
        }
    }

    private func refreshCurrentNode() {
        do {
            let groups = try client.callObject(method: "proxy.groups")
            let list = (groups["groups"] as? [[String: Any]]) ?? []
            var first: String?
            var global: String?
            for group in list {
                guard let now = group["now"] as? String, !now.isEmpty else { continue }
                if first == nil { first = now }
                if group["name"] as? String == "GLOBAL" { global = now }
            }
            currentNode = global ?? first ?? currentNode
        } catch {
            // 保留旧值。
        }
    }

    // MARK: - 流量与网络监听

    private func startTrafficWatch() {
        let generation = trafficGeneration
        trafficWatch?.close()
        trafficWatch = client.watch(
            method: "traffic.watch",
            params: ["intervalMs": 1000, "onlyProxy": true],
            onSnapshot: { [weak self] data in self?.onTraffic(data) },
            onEvent: { [weak self] data in self?.onTraffic(data) },
            onLost: { [weak self] in
                guard let self, generation == self.trafficGeneration else { return }
                self.onCoreLost()
            }
        )
    }

    private func onTraffic(_ data: Any?) {
        guard running, let traffic = data as? [String: Any] else { return }
        upSpeed = (traffic["up"] as? NSNumber)?.int64Value ?? 0
        downSpeed = (traffic["down"] as? NSNumber)?.int64Value ?? 0
        upTotal = (traffic["totalUp"] as? NSNumber)?.int64Value ?? 0
        downTotal = (traffic["totalDown"] as? NSNumber)?.int64Value ?? 0
        emit()
    }

    private func onCoreLost() {
        guard running else { return }
        running = false
        port = 0
        upSpeed = 0
        downSpeed = 0
        trafficWatch = nil
        stopNetworkWatch()
        emit()
        // iOS 不做后台自动重启；下次开 App 由 restoreIfDesired 恢复。
    }

    private func startNetworkWatch() {
        if networkMonitor != nil { return }
        let monitor = NWPathMonitor()
        networkMonitor = monitor
        monitor.pathUpdateHandler = { [weak self] path in
            guard let self else { return }
            // iOS 无公开 API 读取当前接口 DNS 列表；仅上报接口变化，DNS 由核心用默认。
            let params: [String: Any] = ["interfaceChanged": true]
            _ = self.client.send(method: "network.update", params: params)
            _ = path
        }
        monitor.start(queue: queue)
    }

    private func stopNetworkWatch() {
        networkMonitor?.cancel()
        networkMonitor = nil
    }

    // MARK: - 测速日志共享缓冲

    private func acquireDelayLog() {
        delayLogLock.lock()
        delayLogUsers += 1
        if delayLogWatch != nil { delayLogLock.unlock(); return }
        delayLogWatch = client.watch(
            method: "log.watch",
            params: ["level": "warning"],
            onSnapshot: { _ in },
            onEvent: { [weak self] data in
                guard let self, let entry = data as? [String: Any],
                      let text = entry["text"] as? String, !text.isEmpty else { return }
                self.delayLogLock.lock()
                self.delayLogLines.append(text)
                while self.delayLogLines.count > 200 { self.delayLogLines.removeFirst() }
                self.delayLogLock.unlock()
            },
            onLost: {}
        )
        delayLogLock.unlock()
    }

    private func releaseDelayLog() {
        delayLogLock.lock()
        delayLogUsers -= 1
        if delayLogUsers <= 0 {
            delayLogUsers = 0
            delayLogWatch?.close()
            delayLogWatch = nil
            delayLogLines.removeAll()
        }
        delayLogLock.unlock()
    }

    private func delayLogFor(_ name: String) -> String {
        delayLogLock.lock()
        defer { delayLogLock.unlock() }
        return delayLogLines.last(where: { $0.contains(name) }) ?? ""
    }

    // MARK: - 端口工具

    private func probeFreePort() -> Int {
        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_addr.s_addr = INADDR_LOOPBACK
        addr.sin_port = 0
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        defer { close(fd) }
        withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                _ = bind(fd, sa, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        var name = sockaddr_in()
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        withUnsafeMutablePointer(to: &name) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                getsockname(fd, sa, &len)
            }
        }
        return Int(ntohs(name.sin_port))
    }

    private func verifyListening(mixedPort: Int) throws {
        let deadline = Date().addingTimeInterval(5)
        var lastError: Error?
        while Date() < deadline {
            do {
                try connectLocal(port: mixedPort, timeout: 0.5)
                return
            } catch {
                lastError = error
                Thread.sleep(forTimeInterval: 0.1)
            }
        }
        throw ConcordCoreError.rejected("本地代理端口 \(mixedPort) 未监听: \(lastError?.localizedDescription ?? "")")
    }

    private func connectLocal(port: Int, timeout: TimeInterval) throws {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        defer { close(fd) }
        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_addr.s_addr = INADDR_LOOPBACK
        addr.sin_port = ntohs(UInt16(port))
        let connected = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                connect(fd, sa, socklen_t(MemoryLayout<sockaddr_in>.size)) == 0
            }
        }
        if !connected {
            throw ConcordCoreError.rejected("连接 127.0.0.1:\(port) 失败")
        }
    }

    // MARK: - 文件写入

    private func write(text: String, to url: URL) throws {
        try text.write(to: url, atomically: true, encoding: .utf8)
    }
}
