package com.guoapp.vpn

import android.content.Context
import android.net.ConnectivityManager
import android.net.LinkProperties
import android.net.Network
import android.os.Build
import android.util.Log
import org.json.JSONArray
import org.json.JSONObject
import java.io.File
import java.net.InetAddress
import java.net.InetSocketAddress
import java.net.ServerSocket
import java.net.Socket
import java.util.concurrent.CopyOnWriteArraySet
import java.util.concurrent.Executors

/**
 * App-local proxy lifecycle on top of the in-process Concord core.
 *
 * No system VPN, no TUN, no VpnService: the core only listens on
 * 127.0.0.1:<ephemeral mixed port> inside this app's process, so only this
 * app's own traffic (pointed at that port by the Dart side) is proxied,
 * other apps are untouched, and stopping / process exit leaves nothing
 * behind. The core itself is one-per-process (`concord_start` in the JNI
 * glue); start/stop here map to `config.apply` + `config.patch` +
 * `engine.start` / `engine.stop`.
 *
 * Config injection: the subscription YAML is written verbatim to
 * `<home>/profile.yaml`; a Concord "recipe" (`recipe.yaml`, documented in
 * concord `docs/usage.md`) wraps it with `inbounds: false` + `system: false`
 * so the subscription cannot open its own ports/listeners/TUN, then patches
 * in our `mixed-port`, `allow-lan: false`, `bind-address: 127.0.0.1`,
 * `tun.enable: false` and the mode. A `config.patch` with the same values
 * is applied again before `engine.start` as a second guard.
 */
object LocalProxyController {
    private const val TAG = "GuoConcord"
    private const val PROFILE_FILE = "profile.yaml"
    private const val RECIPE_FILE = "recipe.yaml"
    private const val VALIDATE_FILE = "validate.yaml"
    private const val KEEPALIVE_PREFS = "guo_vpn_keepalive"
    private const val KEY_DESIRED = "desired_running"
    private const val KEY_MODE = "mode"
    private const val KEY_SELECTIONS = "selections"

    /**
     * 随包内置的 geodata（assets/geo/，源自 FlClash 仓库 assets/data，
     * GEOIP.metadb 9.6MB + GEOSITE.dat 4.4MB）→ 核心 home 内的文件名。
     * 核心对 GEOIP/GEOSITE 规则缺文件时会在 config.apply 里同步下载
     * （默认 GitHub 源，国内常失败/超时导致配置被拒），故启动前先就位；
     * 已有文件（核心自更新过等）不覆盖。ASN.mmdb 缺失时核心后台拉取、
     * 规则暂不命中，不阻断 apply，无需内置。
     */
    private val GEO_ASSETS = listOf(
        "geo/GEOIP.metadb" to "geoip.metadb",
        "geo/GEOSITE.dat" to "GeoSite.dat",
    )

    private val client = ConcordClient()
    private val worker = Executors.newSingleThreadExecutor { task ->
        Thread(task, "concord-controller").apply { isDaemon = true }
    }
    private val listeners = CopyOnWriteArraySet<(Map<String, Any?>) -> Unit>()

    @Volatile private var appContext: Context? = null
    @Volatile private var running = false
    @Volatile private var applied = false
    @Volatile private var mode = "rule"
    @Volatile private var port = 0
    @Volatile private var currentNode: String? = null
    @Volatile private var upTotal = 0L
    @Volatile private var downTotal = 0L
    @Volatile private var upSpeed = 0L
    @Volatile private var downSpeed = 0L
    @Volatile private var trafficWatch: AutoCloseable? = null
    @Volatile private var trafficGeneration = 0
    @Volatile private var networkCallback: ConnectivityManager.NetworkCallback? = null
    @Volatile private var lastDns: List<String> = emptyList()
    @Volatile private var lastNetwork: Network? = null

    fun init(context: Context) {
        if (appContext == null) appContext = context.applicationContext
    }

    /** 期望状态：用户手动打开后为 true，直到手动关闭。进程被杀/重启
     * 后据此自动恢复；手动关闭后绝不自动重启。 */
    fun isDesired(context: Context): Boolean =
        context.getSharedPreferences(KEEPALIVE_PREFS, Context.MODE_PRIVATE)
            .getBoolean(KEY_DESIRED, false)

    private fun setDesired(context: Context, desired: Boolean, mode: String? = null) {
        val editor = context
            .getSharedPreferences(KEEPALIVE_PREFS, Context.MODE_PRIVATE)
            .edit()
            .putBoolean(KEY_DESIRED, desired)
        if (mode != null) editor.putString(KEY_MODE, mode)
        editor.apply()
    }

    private fun savedMode(context: Context): String =
        context.getSharedPreferences(KEEPALIVE_PREFS, Context.MODE_PRIVATE)
            .getString(KEY_MODE, "rule") ?: "rule"

    /** 用户选择链（根分组→目标节点逐级 select 的步骤）持久化：
     * 保活服务/开机在 Dart 未启动时恢复核心，也要把流量指回用户
     * 选的节点，而不是订阅默认的「自动选择」。Dart 侧另有一份
     * selectedGroup/selectedNode 为准，启动后会再校正一遍。 */
    private fun saveSelection(context: Context, group: String, name: String) {
        val prefs = context.getSharedPreferences(KEEPALIVE_PREFS, Context.MODE_PRIVATE)
        val existing = runCatching {
            JSONArray(prefs.getString(KEY_SELECTIONS, "[]"))
        }.getOrDefault(JSONArray())
        val kept = JSONArray()
        for (i in 0 until existing.length()) {
            val entry = existing.optString(i)
            if (!entry.startsWith("$group\u0000")) kept.put(entry)
        }
        kept.put("$group\u0000$name")
        prefs.edit().putString(KEY_SELECTIONS, kept.toString()).apply()
    }

    private fun applySavedSelections(context: Context) {
        val prefs = context.getSharedPreferences(KEEPALIVE_PREFS, Context.MODE_PRIVATE)
        val saved = runCatching {
            JSONArray(prefs.getString(KEY_SELECTIONS, "[]"))
        }.getOrDefault(JSONArray())
        for (i in 0 until saved.length()) {
            val parts = saved.optString(i).split("\u0000", limit = 2)
            if (parts.size != 2) continue
            // 节点已不在订阅里时核心报错，忽略；Dart 启动后做回退提示。
            runCatching {
                client.callObject(
                    "proxy.select",
                    JSONObject().put("group", parts[0]).put("proxy", parts[1]),
                )
            }.onFailure {
                Log.w(TAG, "restore selection ${parts[0]} failed: ${it.message}")
            }
        }
    }

    /** 服务/开机恢复入口：期望开启且核心未运行时，用已保存的
     * profile.yaml 重新拉起核心（端口可变，Dart 下次启动时按新端口
     * 重写分流；app 关闭期间无本 app 流量，不残留死端口问题）。 */
    fun restoreIfDesired(context: Context) {
        init(context)
        if (!isDesired(context) || running) return
        worker.execute {
            if (!isDesired(context) || running) return@execute
            val home = homeDir(context)
            val profile = File(home, PROFILE_FILE)
            if (!profile.exists()) {
                Log.w(TAG, "desired running but no saved profile; skip restore")
                return@execute
            }
            runCatching { start(profile.readText(Charsets.UTF_8), savedMode(context)) }
                .onFailure { Log.w(TAG, "restore core failed: ${it.message}") }
        }
    }

    fun addListener(listener: (Map<String, Any?>) -> Unit) {
        listeners.add(listener)
    }

    fun removeListener(listener: (Map<String, Any?>) -> Unit) {
        listeners.remove(listener)
    }

    fun status(): Map<String, Any?> = mapOf(
        "running" to running,
        "mode" to mode,
        "port" to if (running) port else 0,
        "currentNode" to currentNode,
        "up" to upTotal,
        "down" to downTotal,
        "upSpeed" to upSpeed,
        "downSpeed" to downSpeed,
    )

    private fun emit() {
        val snapshot = status()
        listeners.forEach { runCatching { it(snapshot) } }
    }

    /**
     * Applies [configYaml] and starts the local mixed listener.
     * Returns the full status map (same shape as [status] / the event
     * channel), with `port` the actual 127.0.0.1 mixed port.
     * Throws [CoreCallException] with a readable message on failure.
     */
    fun start(configYaml: String, requestedMode: String): Map<String, Any?> {
        val context = requireContext()
        val normalizedMode = normalizeMode(requestedMode)
        if (configYaml.isBlank()) throw CoreCallException(null, "配置为空")
        synchronized(this) {
            ensureCoreInit(context)
            val home = homeDir(context)
            File(home, PROFILE_FILE).writeText(configYaml, Charsets.UTF_8)
            var lastError: Exception? = null
            // Port probe-then-bind has an inherent race; retry on a fresh
            // ephemeral port if the core cannot take the probed one.
            repeat(3) {
                val candidate = probeFreePort()
                try {
                    File(home, RECIPE_FILE).writeText(recipeYaml(home, candidate, normalizedMode), Charsets.UTF_8)
                    applyRecipe(home)
                    patchLocalOnly(candidate, normalizedMode)
                    client.call("engine.start")
                    verifyListening(candidate)
                    running = true
                    applied = true
                    mode = normalizedMode
                    port = candidate
                    // 核心刚应用配置时各分组 now 是订阅默认成员
                    // （通常自动选择），先把用户选择链指回去。
                    applySavedSelections(context)
                    refreshCurrentNode()
                    startTrafficWatch()
                    startNetworkWatch(context)
                    setDesired(context, true, normalizedMode)
                    ProxyKeepAliveService.start(context)
                    emit()
                    return status()
                } catch (error: Exception) {
                    lastError = error
                    runCatching { client.call("engine.stop", timeoutMillis = 5_000) }
                    Log.w(TAG, "start on port $candidate failed: ${error.message}")
                }
            }
            running = false
            port = 0
            emit()
            throw lastError as? CoreCallException
                ?: CoreCallException(null, lastError?.message ?: "代理启动失败", lastError)
        }
    }

    fun stop(): Boolean {
        // 手动关闭：清期望状态并停保活服务，之后绝不自动重启。
        appContext?.let { context ->
            setDesired(context, false)
            ProxyKeepAliveService.stop(context)
        }
        synchronized(this) {
            trafficGeneration++
            trafficWatch?.let { runCatching { it.close() } }
            trafficWatch = null
            stopNetworkWatch()
            val wasRunning = running
            running = false
            port = 0
            upSpeed = 0
            downSpeed = 0
            if (applied) {
                runCatching { client.call("engine.stop", timeoutMillis = 10_000) }
                    .onFailure { Log.w(TAG, "engine.stop failed: ${it.message}") }
            }
            emit()
            return wasRunning || applied
        }
    }

    /** `proxy.groups` result as a JSON string. Throws when nothing was applied yet. */
    fun groups(): String {
        ensureApplied()
        return client.callObject("proxy.groups").toString()
    }

    fun selectNode(group: String, name: String): Boolean {
        ensureApplied()
        val result = client.callObject(
            "proxy.select",
            JSONObject().put("group", group).put("proxy", name),
        )
        appContext?.let { saveSelection(it, group, name) }
        refreshCurrentNode()
        emit()
        return result.optBoolean("changed", true)
    }

    fun setMode(requestedMode: String): Boolean {
        val normalized = normalizeMode(requestedMode)
        ensureApplied()
        client.callObject("config.patch", JSONObject().put("mode", normalized))
        mode = normalized
        // 持久化模式：保活/开机恢复时用新模式，不回退到旧模式。
        appContext?.let { context ->
            if (isDesired(context)) setDesired(context, true, normalized)
        }
        emit()
        return true
    }

    /**
     * Real delay through the named node: the core issues an HTTP request via
     * that outbound (`delay.test`) and reports elapsed ms (>0), -1 on
     * timeout, -2 on failure. The core result carries no error text, so a
     * `log.watch` subscription runs during the probe and the last core log
     * line naming this node is returned as `error` for the UI to show —
     * otherwise a whole batch of nodes can fail with no visible reason.
     */
    // 测速期间共享一份 log.watch（引用计数）：以前每个探针各订阅
    // 一份，32 并发就是 32 份日志流在核心与 JNI 间复制过滤，
    // 白抢 CPU；FlClash 测速不订阅日志。共享后只一份，失败原因
    // 按节点名从环形缓冲里取最近一条。
    private val delayLogLock = Any()
    private var delayLogWatch: AutoCloseable? = null
    private var delayLogUsers = 0
    private val delayLogLines = ArrayDeque<String>()

    private fun acquireDelayLog() {
        synchronized(delayLogLock) {
            delayLogUsers++
            if (delayLogWatch != null) return
            delayLogWatch = runCatching {
                client.watch(
                    "log.watch",
                    JSONObject().put("level", "warning"),
                    onEvent = { data ->
                        val entry = data as? JSONObject ?: return@watch
                        val text = entry.optString("text")
                        if (text.isEmpty()) return@watch
                        synchronized(delayLogLock) {
                            delayLogLines.addLast(text)
                            while (delayLogLines.size > 200) delayLogLines.removeFirst()
                        }
                    },
                )
            }.getOrNull()
        }
    }

    private fun releaseDelayLog() {
        synchronized(delayLogLock) {
            delayLogUsers--
            if (delayLogUsers <= 0) {
                delayLogUsers = 0
                delayLogWatch?.let { runCatching { it.close() } }
                delayLogWatch = null
                delayLogLines.clear()
            }
        }
    }

    private fun delayLogFor(name: String): String = synchronized(delayLogLock) {
        delayLogLines.lastOrNull { it.contains(name) }.orEmpty()
    }

    fun testDelay(name: String, url: String, timeoutMs: Int): Map<String, Any?> {
        if (!applied) return mapOf("value" to -2, "error" to "代理尚未启动")
        val params = JSONObject().put("proxy", name)
        if (url.isNotBlank()) params.put("url", url)
        if (timeoutMs > 0) params.put("timeout", timeoutMs)
        acquireDelayLog()
        return try {
            val value = client.callObject(
                "delay.test",
                params,
                timeoutMillis = (if (timeoutMs > 0) timeoutMs else 10_000) + 5_000L,
            ).optInt("value", -2)
            // 日志事件可能比 delay.test 结果晚到一拍，失败时稍等再取。
            if (value <= 0) Thread.sleep(300)
            mapOf(
                "value" to if (value > 0 || value == -1) value else -2,
                "error" to if (value > 0) "" else delayLogFor(name),
            )
        } catch (error: Exception) {
            Log.w(TAG, "delay.test $name failed: ${error.message}")
            mapOf(
                "value" to -2,
                "error" to (error.message ?: delayLogFor(name)),
            )
        } finally {
            releaseDelayLog()
        }
    }

    /** Null when the profile loads, otherwise a readable error. */
    fun validateConfig(configYaml: String): String? {
        if (configYaml.isBlank()) return "配置为空"
        val context = appContext ?: return "代理控制器未初始化"
        return try {
            ensureCoreInit(context)
            val home = homeDir(context)
            val validateFile = File(home, VALIDATE_FILE)
            validateFile.writeText(configYaml, Charsets.UTF_8)
            // 必须传绝对路径：app 进程非特权时核心对调用方路径按进程
            // 工作目录直接 File::open（read_scoped 普通读），相对名
            // "validate.yaml" 在真机上找不到（2.2.0 真机报错）；绝对
            // 路径在 home 内普通读/elevated 限制读均可（核心测试
            // an_elevated_scoped_read_stays_inside_the_home 佐证）。
            val result = client.callObject(
                "config.validate",
                JSONObject().put("profile", JSONObject().put("path", validateFile.absolutePath)),
            )
            val issues = result.optJSONArray("issues") ?: JSONArray()
            val errors = mutableListOf<String>()
            for (i in 0 until issues.length()) {
                val issue = issues.optJSONObject(i) ?: continue
                val message = issue.optString("message")
                if (message.isNotEmpty()) errors.add(message)
            }
            if (errors.isEmpty()) null else errors.joinToString("\n")
        } catch (error: Exception) {
            error.message ?: "配置校验失败"
        }
    }

    // -- internals ----------------------------------------------------------

    private fun requireContext(): Context =
        appContext ?: throw CoreCallException(null, "代理控制器未初始化")

    private fun homeDir(context: Context): File =
        File(context.filesDir, "concord").apply { mkdirs() }

    @Volatile private var coreInitialized = false

    private fun ensureCoreInit(context: Context) {
        if (coreInitialized) return
        synchronized(this) {
            if (coreInitialized) return
            ensureGeoData(context)
            client.call(
                "core.init",
                JSONObject()
                    .put("home", homeDir(context).absolutePath)
                    .put("sdkInt", Build.VERSION.SDK_INT),
            )
            coreInitialized = true
        }
    }

    /**
     * 把随包 geodata 复制到核心 home（缺失或空文件时），须在 core.init /
     * 首次 config.apply 之前。复制失败只记日志：配置若含 GEOIP/GEOSITE
     * 规则，核心会尝试自行下载，失败原因会经 apply 错误如实上报。
     */
    private fun ensureGeoData(context: Context) {
        val home = homeDir(context)
        for ((asset, fileName) in GEO_ASSETS) {
            val target = File(home, fileName)
            if (target.isFile && target.length() > 0) continue
            try {
                val tmp = File(home, "$fileName.tmp")
                context.assets.open(asset).use { input ->
                    tmp.outputStream().use { output -> input.copyTo(output) }
                }
                if (!tmp.renameTo(target)) {
                    tmp.copyTo(target, overwrite = true)
                    tmp.delete()
                }
                Log.i(TAG, "geodata ready: $fileName (${target.length()} bytes)")
            } catch (error: Exception) {
                Log.w(TAG, "geodata copy $asset failed: ${error.message}")
            }
        }
    }

    private fun ensureApplied() {
        if (!applied) throw CoreCallException(CoreCallException.NOT_RUNNING, "代理尚未启动，无可用配置")
    }

    private fun normalizeMode(value: String): String = when (value.lowercase()) {
        "rule", "global", "direct" -> value.lowercase()
        else -> throw CoreCallException(null, "未知模式: $value（应为 rule/global/direct）")
    }

    private fun probeFreePort(): Int =
        ServerSocket(0, 1, InetAddress.getByName("127.0.0.1")).use { it.localPort }

    private fun recipeYaml(home: File, mixedPort: Int, mode: String): String = """
        compose:
          source:
            path: "${File(home, PROFILE_FILE).absolutePath}"
            inbounds: false
            system: false
          patch:
            - { op: replace, path: /mixed-port, value: $mixedPort }
            - { op: replace, path: /allow-lan, value: false }
            - { op: replace, path: /bind-address, value: "127.0.0.1" }
            - { op: replace, path: /mode, value: $mode }
            - { op: replace, path: /unified-delay, value: true }
            - { op: replace, path: /tcp-concurrent, value: true }
            - { op: replace, path: /ipv6, value: false }
            - { op: merge, path: /tun, value: { enable: false } }
            - op: replace
              path: /dns
              value: { enable: true, enhanced-mode: fake-ip, fake-ip-range: 198.18.0.1/16, nameserver: ["https://doh.pub/dns-query", "https://dns.alidns.com/dns-query"] }
              if: { path: /dns/enable, is-not: true }
        """.trimIndent() + "\n"

    private fun applyRecipe(home: File) {
        val result = client.callObject(
            "config.apply",
            JSONObject().put(
                "source",
                JSONObject().put(
                    "whole",
                    JSONObject()
                        // 同 validate：绝对路径，相对名按进程工作目录找会挂。
                        .put("path", File(home, RECIPE_FILE).absolutePath)
                        .put("selection", JSONObject())
                        .put(
                            "options",
                            JSONObject()
                                .put("testUrl", "https://www.gstatic.com/generate_204")
                                .put("skipCertVerify", false)
                                .put("delayTestTimeout", 0)
                                .put("mitmCapture", false),
                        ),
                ),
            ),
            timeoutMillis = 60_000,
        )
        val warnings = result.optJSONArray("warnings")
        if (warnings != null) {
            for (i in 0 until warnings.length()) {
                val warning = warnings.optJSONObject(i) ?: continue
                if (warning.optString("level") == "warning") {
                    Log.w(TAG, "config warning: ${warning.optString("message")}")
                }
            }
        }
        // A rejected apply leaves the built-in empty fallback in force; treat
        // that as a start failure instead of silently proxying nothing.
        val general = client.callObject("config.general")
        if (general.optBoolean("fellBack")) {
            throw CoreCallException(null, "配置被核心拒绝，已回退到空配置（请检查订阅内容）")
        }
    }

    private fun patchLocalOnly(mixedPort: Int, mode: String) {
        client.callObject(
            "config.patch",
            JSONObject()
                .put("tun", JSONObject().put("enable", false))
                .put("allowLan", false)
                .put("bindAddress", "127.0.0.1")
                .put("mixedPort", mixedPort)
                .put("mode", mode)
                // 与 FlClash 默认口径对齐：unified-delay 测同连接
                // 第二个请求（不含建连握手），tcp-concurrent 开，
                // ipv6 关。Dart 注入头已写这三项，recipe+patch 再
                // 强制一遍，防保存的旧 profile/订阅值漏过。
                .put("unifiedDelay", true)
                .put("tcpConcurrent", true)
                .put("ipv6", false)
                .put("externalController", "")
                .put("authentication", JSONArray()),
        )
        // 自检 unified-delay 是否真在核心生效：若 apply/recipe 覆盖
        // 导致它为 false，测速会把建连握手算进去，数值系统性高
        // 一截（新加坡节点 FlClash <200ms、我方 300-400ms 的嫌疑
        // 之一）。读回 general，不对就再 patch 一次并记日志。
        runCatching {
            val general = client.callObject("config.general")
            val unified = when {
                general.has("unifiedDelay") -> general.optBoolean("unifiedDelay")
                general.has("unified-delay") -> general.optBoolean("unified-delay")
                else -> null
            }
            Log.i(TAG, "config.general unifiedDelay=$unified tcpConcurrent=" +
                general.optBoolean("tcpConcurrent"))
            if (unified == false) {
                client.callObject(
                    "config.patch",
                    JSONObject().put("unifiedDelay", true).put("tcpConcurrent", true),
                )
                Log.w(TAG, "unifiedDelay was off after apply; re-patched")
            }
        }.onFailure { Log.w(TAG, "config.general check failed: ${it.message}") }
    }

    private fun verifyListening(mixedPort: Int) {
        val deadline = System.currentTimeMillis() + 5_000
        var lastError: Exception? = null
        while (System.currentTimeMillis() < deadline) {
            try {
                Socket().use { socket ->
                    socket.connect(InetSocketAddress("127.0.0.1", mixedPort), 500)
                }
                return
            } catch (error: Exception) {
                lastError = error
                Thread.sleep(100)
            }
        }
        throw CoreCallException(null, "本地代理端口 $mixedPort 未监听: ${lastError?.message}")
    }

    private fun refreshCurrentNode() {
        currentNode = try {
            val groups = client.callObject("proxy.groups")
            val list = groups.optJSONArray("groups") ?: JSONArray()
            var first: String? = null
            var global: String? = null
            for (i in 0 until list.length()) {
                val group = list.optJSONObject(i) ?: continue
                val now = group.optString("now").takeIf { it.isNotEmpty() } ?: continue
                if (first == null) first = now
                if (group.optString("name") == "GLOBAL") global = now
            }
            global ?: first
        } catch (error: Exception) {
            Log.w(TAG, "proxy.groups failed: ${error.message}")
            currentNode
        }
    }

    private fun startTrafficWatch() {
        val generation = ++trafficGeneration
        trafficWatch?.let { runCatching { it.close() } }
        trafficWatch = client.watch(
            "traffic.watch",
            JSONObject().put("intervalMs", 1000).put("onlyProxy", true),
            onLost = {
                // 核心会话意外断开（崩溃/被杀）：标记停止并通知 Dart，
                // Dart 恢复原连接设置并报错，绝不让勾选模块静默直连。
                // 代次不符说明是已被 stop/重启取代的旧监听，忽略。
                if (generation == trafficGeneration) onCoreLost()
            },
            onSnapshot = { onTraffic(it) },
            onEvent = { onTraffic(it) },
        )
    }

    private fun onCoreLost() {
        synchronized(this) {
            if (!running) return
            Log.w(TAG, "core session lost while running; marking stopped")
            running = false
            port = 0
            upSpeed = 0
            downSpeed = 0
            trafficWatch = null
            stopNetworkWatch()
            emit()
        }
        // 期望开启时核心异常退出：限次退避自动重启，不静默改直连；
        // 手动关闭（desired=false）时绝不重启。
        val context = appContext ?: return
        if (isDesired(context)) {
            worker.execute {
                for (delayMs in longArrayOf(2_000, 5_000, 15_000)) {
                    Thread.sleep(delayMs)
                    if (!isDesired(context) || running) return@execute
                    val profile = File(homeDir(context), PROFILE_FILE)
                    if (!profile.exists()) return@execute
                    val ok = runCatching {
                        start(profile.readText(Charsets.UTF_8), savedMode(context))
                    }.isSuccess
                    if (ok) return@execute
                }
                Log.w(TAG, "core auto-restart exhausted; waiting for user")
            }
        }
    }

    private fun onTraffic(data: Any?) {
        if (!running) return
        val traffic = data as? JSONObject ?: return
        // Traffic {up, down} are bytes/sec rates; totals count from reset.
        upSpeed = traffic.optLong("up")
        downSpeed = traffic.optLong("down")
        upTotal = traffic.optLong("totalUp")
        downTotal = traffic.optLong("totalDown")
        emit()
    }

    /**
     * Keeps the core's `system://` DNS and connection pool in step with the
     * device network (`network.update`), as FlClash's NetworkObserver does.
     * No VPN involved: this only observes the default network.
     */
    private fun startNetworkWatch(context: Context) {
        if (networkCallback != null) return
        val connectivity = context.getSystemService(ConnectivityManager::class.java) ?: return
        val callback = object : ConnectivityManager.NetworkCallback() {
            override fun onAvailable(network: Network) = publish(connectivity, network)

            override fun onLinkPropertiesChanged(network: Network, linkProperties: LinkProperties) =
                publish(connectivity, network)

            override fun onLost(network: Network) {
                if (lastNetwork == network) lastNetwork = null
            }
        }
        runCatching { connectivity.registerDefaultNetworkCallback(callback) }
            .onSuccess { networkCallback = callback }
            .onFailure { Log.w(TAG, "network watch failed: ${it.message}") }
    }

    private fun publish(connectivity: ConnectivityManager, network: Network) {
        worker.execute {
            val dns = connectivity.getLinkProperties(network)?.dnsServers.orEmpty().map { server ->
                val host = server.hostAddress ?: return@map ""
                if (host.contains(':')) "[$host]:53" else "$host:53"
            }.filter { it.isNotEmpty() }.distinct()
            val changed = lastNetwork != null && lastNetwork != network
            if (dns != lastDns || changed) {
                val params = JSONObject().put("interfaceChanged", changed)
                if (dns != lastDns) params.put("dnsServers", JSONArray(dns))
                if (client.send("network.update", params)) lastDns = dns
            }
            lastNetwork = network
        }
    }

    private fun stopNetworkWatch() {
        val callback = networkCallback ?: return
        networkCallback = null
        val context = appContext ?: return
        runCatching {
            context.getSystemService(ConnectivityManager::class.java)
                ?.unregisterNetworkCallback(callback)
        }
    }
}
