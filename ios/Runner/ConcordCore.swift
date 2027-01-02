//
//  ConcordCore.swift
//  Runner
//
//  Concord 进程内核心的 FFI 封装 + JSON-RPC 2.0 会话客户端。
//  对照果映 Android `ConcordClient.kt` 移植；协议帧、握手、pending 应答、
//  watch 订阅（snapshot / $/event / $/credit / $/cancel）与超时语义保持一致。
//
//  ⚠️ 需在 macOS + Xcode 链接 libconcord_ios.a 后编译验证；Linux 云主机无工具链。
//

import Foundation

/// 核心调用错误；`kind` 对应核心 error.data.kind，便于 UI 区分 not_running 等。
enum ConcordCoreError: Error {
    case notRunning(String)
    case unavailable(String)
    case timeout(String)
    case rejected(String)

    var kind: String? {
        switch self {
        case .notRunning: return "not_running"
        default: return nil
        }
    }

    var message: String {
        switch self {
        case .notRunning(let m), .unavailable(let m), .timeout(let m), .rejected(let m):
            return m
        }
    }
}

/// 一次 watch 订阅的句柄；close 取消订阅并关闭流。
final class ConcordWatchHandle {
    fileprivate let client: ConcordClient
    fileprivate let callId: Int64
    fileprivate let subId: UInt64
    fileprivate var closed: Bool
    fileprivate let onLost: () -> Void

    init(client: ConcordClient, callId: Int64, subId: UInt64, onLost: @escaping () -> Void) {
        self.client = client
        self.callId = callId
        self.subId = subId
        self.onLost = onLost
        self.closed = false
    }

    func close() {
        client.cancel(watch: self)
    }
}

private final class Pending {
    let semaphore = DispatchSemaphore(value: 0)
    var result: Any?
    var error: ConcordCoreError?
    let onResult: (([String: Any], Int64) -> Void)?

    init(onResult: (([String: Any], Int64) -> Void)? = nil) {
        self.onResult = onResult
    }
}

private final class Watch {
    let callId: Int64
    let onBatch: (Any) -> Void
    init(callId: Int64, onBatch: @escaping (Any) -> Void) {
        self.callId = callId
        self.onBatch = onBatch
    }
}

final class ConcordClient {
    private static let protocolVersion: Int64 = 1
    private static let initialCredit = 4

    private var session: UInt64 = 0
    private var maxMessage: UInt64 = 0
    private var ended = false
    private var pending: [Int64: Pending] = [:]
    private var watches: [UInt64: Watch] = [:]
    private var endings: [Int64: () -> Void] = [:]
    private let lock = NSLock()
    private var nextId: Int64 = 0
    private let clientName: String
    private let timeoutMillis: Int64

    /// 核心会话意外断开时回调（在内部队列触发）。
    var onSessionLost: (() -> Void)?

    init(clientName: String = "guoapp", timeoutMillis: Int64 = 30_000) {
        self.clientName = clientName
        self.timeoutMillis = timeoutMillis
    }

    // MARK: - 同步调用

    /// 阻塞调用，返回核心 result（字典/数组/标量/null）。
    func call(method: String, params: [String: Any]? = nil, timeoutMillis: Int64? = nil) throws -> Any? {
        let pending = begin(method: method, params: params)
        let tmo = timeoutMillis ?? self.timeoutMillis
        let wait = pending.semaphore.wait(timeout: .now() + Double(tmo) / 1000.0)
        if wait == .timedOut {
            if pending.semaphore.signal() == 0 {
                cancel(callId: pendingId(of: pending))
            }
            throw ConcordCoreError.timeout("\(method) 未在 \(tmo)ms 内应答")
        }
        if let error = pending.error { throw error }
        return pending.result
    }

    func callObject(method: String, params: [String: Any]? = nil, timeoutMillis: Int64? = nil) throws -> [String: Any] {
        guard let value = try call(method: method, params: params, timeoutMillis: timeoutMillis),
              let object = value as? [String: Any] else {
            throw ConcordCoreError.rejected("\(method) 应答不是对象")
        }
        return object
    }

    /// Fire-and-forget；会话打不开返回 false。
    @discardableResult
    func send(method: String, params: [String: Any]? = nil) -> Bool {
        let box = begin(method: method, params: params)
        _ = box.pending.semaphore.wait(timeout: .now() + Double(timeoutMillis) / 1000.0)
        return box.sessionOpened
    }

    /// 订阅流方法（traffic.watch / log.watch 等）。
    func watch(method: String,
               params: [String: Any],
               onSnapshot: @escaping (Any) -> Void,
               onEvent: @escaping (Any) -> Void,
               onLost: @escaping () -> Void) -> ConcordWatchHandle {
        let streamParams = params.merging(["credit": Self.initialCredit]) { a, _ in a }
        let handle = ConcordWatchHandle(client: self, callId: 0, subId: 0, onLost: onLost)
        let pending = begin(method: method, params: streamParams, onLost: onLost) { [weak self] body, callId in
            guard let self else { return }
            let subId = (body["sub"] as? NSNumber)?.uint64Value ?? 0
            handle.callId = callId
            handle.subId = subId
            if let snapshot = body["snapshot"], !(snapshot is NSNull) {
                onSnapshot(snapshot)
            }
            let watch = Watch(callId: callId) { batch in
                let elements: [Any]
                if let array = batch as? [Any] {
                    elements = array
                } else {
                    elements = [batch]
                }
                for element in elements { onEvent(element) }
                self.notify(method: "$/credit", params: ["sub": subId, "n": 1])
            }
            self.lock.lock()
            self.watches[subId] = watch
            self.lock.unlock()
        }
        handle.callId = pending.callId
        return handle
    }

    func close() {
        lock.lock()
        let old = session
        session = 0
        ended = true
        let pendings = Array(pending.values)
        let watchList = Array(watches.values)
        let endingList = endings.values
        pending.removeAll()
        watches.removeAll()
        endings.removeAll()
        lock.unlock()

        for p in pendings { p.error = .unavailable("会话已关闭"); p.semaphore.signal() }
        for _ in watchList {}
        for ending in endingList { ending() }
        if old != 0 { concord_close(old) }
    }

    // MARK: - 会话建立与帧收发

    private final class PendingBox {
        let callId: Int64
        let pending: Pending
        var sessionOpened: Bool
        init(callId: Int64, pending: Pending) {
            self.callId = callId
            self.pending = pending
            self.sessionOpened = false
        }
    }

    private func begin(method: String,
                       params: [String: Any]?,
                       onResult: (([String: Any], Int64) -> Void)? = nil,
                       onLost: (() -> Void)? = nil) -> PendingBox {
        let id = nextId()
        let pending = Pending(onResult: onResult)
        let box = PendingBox(callId: id, pending: pending)

        do {
            try ensureReady()
        } catch let error as ConcordCoreError {
            pending.error = error
            pending.semaphore.signal()
            return box
        } catch {
            pending.error = .unavailable("\(error)")
            pending.semaphore.signal()
            return box
        }

        let envelope = self.envelope(id: id, method: method, params: params)
        lock.lock()
        if maxMessage > 0 && envelope.count > maxMessage {
            lock.unlock()
            pending.error = .rejected("\(method) 请求 \(envelope.count) 字节，超过核心上限 \(maxMessage)")
            pending.semaphore.signal()
            return box
        }
        pending[id] = pending
        if let onLost { endings[id] = onLost }
        lock.unlock()

        if ended || !sendFrame(handle: session, bytes: envelope) {
            lost()
        } else {
            box.sessionOpened = true
        }
        return box
    }

    private func ensureReady() throws {
        lock.lock()
        if session != 0 && !ended { lock.unlock(); return }
        lock.unlock()

        // 启动进程内核心；options 传 NULL 走内核默认 worker/内存配置。
        if concord_start(nil) != 0 {
            throw ConcordCoreError.notRunning("Concord 核心未启动")
        }

        let context = Unmanaged.passUnretained(self).toOpaque()
        let opened = concord_open_callback(Self.deliverTrampoline, context, Self.releaseTrampoline)
        if opened == 0 {
            throw ConcordCoreError.notRunning("Concord 核心未运行")
        }

        let opening = UInt64(opened)
        let helloId = nextId()
        let hello = Pending()
        lock.lock()
        session = opening
        ended = false
        pending[helloId] = hello
        lock.unlock()

        let greeting: [String: Any] = [
            "protocol": ["min": Self.protocolVersion, "max": Self.protocolVersion],
            "client": ["name": clientName, "version": ""],
        ]
        let ok = sendFrame(handle: opening, bytes: envelope(id: helloId, method: "core.hello", params: greeting))
        guard ok else {
            end(session: opening, error: .unavailable("核心拒绝了会话"))
            throw ConcordCoreError.unavailable("核心会话打开失败")
        }
        let wait = hello.semaphore.wait(timeout: .now() + Double(timeoutMillis) / 1000.0)
        if wait == .timedOut || hello.error != nil {
            let failure = hello.error ?? .unavailable("核心握手超时")
            end(session: opening, error: failure)
            throw failure
        }
        let greet = hello.result as? [String: Any]
        let limits = greet?["limits"] as? [String: Any]
        maxMessage = (limits?["maxMessage"] as? NSNumber)?.uint64Value ?? 0
        guard maxMessage > 0 else {
            let failure = ConcordCoreError.unavailable("core.hello 未给出消息上限")
            end(session: opening, error: failure)
            throw failure
        }
    }

    private func lost() {
        lock.lock()
        let old = session
        session = 0
        endLocked(error: .unavailable("核心会话已断开"))
        lock.unlock()
        if old != 0 { concord_close(old) }
        onSessionLost?()
    }

    private func end(session: UInt64, error: ConcordCoreError) {
        lock.lock()
        let wasEnded = ended
        ended = true
        if !wasEnded { concord_close(session) }
        endLocked(error: error)
        lock.unlock()
    }

    private func endLocked(error: ConcordCoreError) {
        let pendings = Array(pending.values)
        let endings = Array(self.endings.values)
        pending.removeAll()
        watches.removeAll()
        self.endings.removeAll()
        lock.unlock()
        for p in pendings { p.error = error; p.semaphore.signal() }
        for ending in endings { ending() }
        lock.lock()
    }

    // MARK: - 帧解析

    private func onFrame(bytes: [UInt8]) -> Bool {
        guard let data = Data(bytes: bytes.isEmpty ? nil : bytes),
              let message = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return true
        }

        if let id = message["id"] as? NSNumber {
            answer(id: id.int64Value, message: message)
        } else if let method = message["method"] as? String, method == "$/event",
                  let params = message["params"] as? [String: Any] {
            event(params: params)
        } else if message["error"] != nil {
            // 无法对应请求的拒绝消息，忽略。
        }
        return true
    }

    private func answer(id: Int64, message: [String: Any]) {
        lock.lock()
        let entry = pending.removeValue(forKey: id)
        lock.unlock()
        guard let entry else { return }

        if let errorObject = message["error"] as? [String: Any] {
            entry.error = Self.failure(from: errorObject)
            entry.semaphore.signal()
            return
        }
        let result = message["result"]
        let resultValue = (result is NSNull) ? nil : result
        if let object = resultValue as? [String: Any], let onResult = entry.onResult {
            onResult(object, id)
        }
        entry.result = resultValue
        entry.semaphore.signal()
    }

    private func event(params: [String: Any]) {
        let sub = (params["sub"] as? NSNumber)?.uint64Value ?? 0
        if let resync = params["resync"] as? Bool, resync {
            lock.lock()
            let watch = watches.removeValue(forKey: sub)
            let ending = endings.removeValue(forKey: watch?.callId ?? 0)
            lock.unlock()
            ending?()
            return
        }
        guard let data = params["data"] else { return }
        lock.lock()
        let watch = watches[sub]
        lock.unlock()
        watch?.onBatch(data)
    }

    private static func failure(from error: [String: Any]) -> ConcordCoreError {
        let data = error["data"] as? [String: Any]
        let kind = data?["kind"] as? String
        var issue: String?
        if let issues = data?["issues"] as? [[String: Any]] {
            issue = issues.first?["message"] as? String
        }
        let message = issue ?? (error["message"] as? String) ?? "核心调用失败"
        if kind == CoreCallExceptionKind.notRunning {
            return .notRunning(message)
        }
        return .rejected(message)
    }

    // MARK: - 工具

    private func notify(method: String, params: [String: Any]) {
        guard !ended else { return }
        let message: [String: Any] = ["jsonrpc": "2.0", "method": method, "params": params]
        guard let data = try? JSONSerialization.data(withJSONObject: message) else { return }
        if !sendFrame(handle: session, bytes: [UInt8](data)) { lost() }
    }

    private func cancel(callId: Int64) {
        notify(method: "$/cancel", params: ["id": callId])
    }

    fileprivate func cancel(watch: ConcordWatchHandle) {
        lock.lock()
        guard !watch.closed else { lock.unlock(); return }
        watch.closed = true
        let watch = watches.removeValue(forKey: watch.subId)
        let ending = endings.removeValue(forKey: watch?.callId ?? watch.callId)
        lock.unlock()
        ending?()
        cancel(callId: watch.callId)
    }

    private func envelope(id: Int64, method: String, params: [String: Any]?) -> [UInt8] {
        var message: [String: Any] = ["jsonrpc": "2.0", "id": id, "method": method]
        if let params { message["params"] = params }
        let data = (try? JSONSerialization.data(withJSONObject: message)) ?? Data()
        return [UInt8](data)
    }

    private func sendFrame(handle: UInt64, bytes: [UInt8]) -> Bool {
        guard handle != 0, !bytes.isEmpty else { return false }
        return bytes.withUnsafeBufferPointer { buf in
            guard let base = buf.baseAddress else { return false }
            return concord_send(handle, base, buf.count) != 0
        }
    }

    private func nextId() -> Int64 {
        lock.lock()
        nextId += 1
        let id = nextId
        lock.unlock()
        return id
    }

    private func pendingId(of pending: Pending) -> Int64 {
        lock.lock()
        defer { lock.unlock() }
        return pending.firstKey { $0 === pending } ?? 0
    }

    // MARK: - C 回调桥接

    private static let deliverTrampoline: @convention(c) (UnsafeMutableRawPointer?, UnsafePointer<UInt8>?, Int) -> Bool = { context, data, len in
        guard let context = context else { return false }
        let client = Unmanaged<ConcordClient>.fromOpaque(context).takeUnretainedValue()
        guard let data = data, len > 0 else { return true }
        let bytes = Array(UnsafeBufferPointer(start: data, count: len))
        return client.onFrame(bytes: bytes)
    }

    private static let releaseTrampoline: @convention(c) (UnsafeMutableRawPointer?) -> Void = { _ in
        // client 由控制器强持有，会话释放时无需额外回收。
    }
}

private enum CoreCallExceptionKind {
    static let notRunning = "not_running"
}

private extension Dictionary where Key == Int64, Value == Pending {
    func firstKey(where predicate: (Value) -> Bool) -> Key? {
        for (key, value) in self where predicate(value) { return key }
        return nil
    }
}
