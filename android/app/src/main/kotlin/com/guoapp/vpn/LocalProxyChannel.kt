package com.guoapp.vpn

import android.content.Context
import android.os.Handler
import android.os.Looper
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.EventChannel
import io.flutter.plugin.common.MethodChannel
import java.util.concurrent.Executors

/**
 * Flutter channels for the app-local Concord proxy.
 *
 * MethodChannel `com.guoapp.app2/vpn`:
 * - `start(configYaml: String, mode: String) -> Map` (full status map, same
 *   shape as `status()`; `port` is the 127.0.0.1 mixed port; failures are
 *   PlatformExceptions)
 * - `stop() -> Boolean`
 * - `status() -> Map{running, mode, port, currentNode, up, down, upSpeed, downSpeed}`
 * - `groups() -> String` (core `proxy.groups` JSON `{order,groups,nodes}`;
 *   PlatformException before first start)
 * - `selectNode(group: String, name: String) -> Boolean`
 * - `setMode(mode: String) -> Boolean` (`rule` / `global` / `direct`)
 * - `testDelay(name: String, url: String, timeoutMs: Int) -> Int`
 *   (real ms via node >0, -1 timeout, -2 failure)
 * - `validateConfig(configYaml: String) -> String?` (null = valid)
 *
 * There is deliberately no `prepare()`: this is not a system VPN, so no
 * VpnService consent dialog, no TUN, no status-bar VPN icon. The proxy only
 * listens on 127.0.0.1 inside this app's process.
 *
 * EventChannel `com.guoapp.app2/vpn_events` pushes the status map on state
 * changes and on each ~1s traffic sample while running.
 */
class LocalProxyChannel(context: Context, flutterEngine: FlutterEngine) {
    private val mainHandler = Handler(Looper.getMainLooper())
    private val worker = Executors.newCachedThreadPool { task ->
        Thread(task, "concord-channel").apply { isDaemon = true }
    }
    private var eventSink: EventChannel.EventSink? = null
    private val statusListener: (Map<String, Any?>) -> Unit = { snapshot ->
        mainHandler.post { eventSink?.success(snapshot) }
    }
    private val methodChannel =
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, METHOD_CHANNEL)
    private val eventChannel =
        EventChannel(flutterEngine.dartExecutor.binaryMessenger, EVENT_CHANNEL)

    init {
        LocalProxyController.init(context)
        methodChannel.setMethodCallHandler { call, result ->
            when (call.method) {
                "status" -> result.success(LocalProxyController.status())
                "start", "stop", "groups", "selectNode", "setMode", "testDelay", "validateConfig" ->
                    worker.execute {
                        try {
                            val value: Any? = when (call.method) {
                                "start" -> LocalProxyController.start(
                                    call.argument<String>("configYaml")
                                        ?: throw CoreCallException(null, "缺少 configYaml"),
                                    call.argument<String>("mode") ?: "rule",
                                )
                                "stop" -> LocalProxyController.stop()
                                "groups" -> LocalProxyController.groups()
                                "selectNode" -> LocalProxyController.selectNode(
                                    call.argument<String>("group")
                                        ?: throw CoreCallException(null, "缺少 group"),
                                    call.argument<String>("name")
                                        ?: throw CoreCallException(null, "缺少 name"),
                                )
                                "setMode" -> LocalProxyController.setMode(
                                    call.argument<String>("mode")
                                        ?: throw CoreCallException(null, "缺少 mode"),
                                )
                                "testDelay" -> LocalProxyController.testDelay(
                                    call.argument<String>("name") ?: "",
                                    call.argument<String>("url") ?: "",
                                    call.argument<Int>("timeoutMs") ?: 0,
                                )
                                "validateConfig" -> LocalProxyController.validateConfig(
                                    call.argument<String>("configYaml") ?: "",
                                )
                                else -> null
                            }
                            mainHandler.post { result.success(value) }
                        } catch (error: CoreCallException) {
                            mainHandler.post {
                                result.error(
                                    error.kind ?: "core_error",
                                    error.message ?: "核心调用失败",
                                    null,
                                )
                            }
                        } catch (error: Exception) {
                            mainHandler.post {
                                result.error("core_error", error.message ?: "核心调用失败", null)
                            }
                        }
                    }
                else -> result.notImplemented()
            }
        }
        eventChannel.setStreamHandler(object : EventChannel.StreamHandler {
            override fun onListen(arguments: Any?, events: EventChannel.EventSink?) {
                eventSink = events
                LocalProxyController.addListener(statusListener)
                events?.success(LocalProxyController.status())
            }

            override fun onCancel(arguments: Any?) {
                LocalProxyController.removeListener(statusListener)
                eventSink = null
            }
        })
    }

    fun dispose() {
        methodChannel.setMethodCallHandler(null)
        eventChannel.setStreamHandler(null)
        LocalProxyController.removeListener(statusListener)
        eventSink = null
        worker.shutdown()
    }

    companion object {
        const val METHOD_CHANNEL = "com.guoapp.app2/vpn"
        const val EVENT_CHANNEL = "com.guoapp.app2/vpn_events"
    }
}
