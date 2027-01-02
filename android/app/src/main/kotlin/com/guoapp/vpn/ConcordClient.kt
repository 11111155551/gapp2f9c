package com.guoapp.vpn

import android.util.Log
import org.json.JSONArray
import org.json.JSONObject
import java.util.concurrent.CompletableFuture
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.ExecutionException
import java.util.concurrent.Executors
import java.util.concurrent.ScheduledExecutorService
import java.util.concurrent.TimeUnit
import java.util.concurrent.TimeoutException
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicLong
import java.util.concurrent.atomic.AtomicReference

/** An error answer from the core; [kind] is the stable `error.data.kind`. */
class CoreCallException(
    val kind: String?,
    message: String,
    cause: Throwable? = null,
) : Exception(message, cause) {
    companion object {
        const val NOT_RUNNING = "not_running"
    }
}

private const val TAG = "GuoConcord"
private const val PROTOCOL_VERSION = 1
private const val INITIAL_CREDIT = 4

private val timeouts: ScheduledExecutorService =
    Executors.newScheduledThreadPool(1) { task ->
        Thread(task, "concord-client-timeout").apply { isDaemon = true }
    }

/**
 * One JSON-RPC 2.0 session with the in-process Concord core, opened lazily on
 * first use and kept for the process (the core itself is one per process).
 *
 * Wire shape, verified against concord `schema/api.json` and FlClash's
 * Android `CoreClient`: requests are `{jsonrpc,id,method,params}` frames sent
 * with `concord_send`; answers carry the same `id`; stream methods answer
 * `{sub, snapshot}` first and then push `{method:"$/event", params:{sub,data}}`
 * batches, paced by `$/credit` notifications; `$/cancel` ends a request/stream.
 * Callbacks run on core threads and must not block.
 */
class ConcordClient(
    private val clientName: String = "guoapp",
    private val timeoutMillis: Long = 30_000,
) {
    private class Pending(
        val result: CompletableFuture<Any?>,
        val onResult: ((Session, Long, JSONObject) -> Unit)? = null,
    )

    private class Call(val id: Long, val session: Session?, val result: CompletableFuture<Any?>)

    private class Watch(val callId: Long, val onBatch: (Any?) -> Unit)

    private class Session {
        @Volatile var handle = 0L
        @Volatile var maxMessage = 0L
        val ended = AtomicBoolean()
        val pending = ConcurrentHashMap<Long, Pending>()
        val watches = ConcurrentHashMap<Long, Watch>()
        val endings = ConcurrentHashMap<Long, () -> Unit>()
    }

    private val lock = Any()
    private val ids = AtomicLong()
    private val session = AtomicReference<Session?>()

    /** Blocking call; throws [CoreCallException] on a core error or timeout. */
    fun call(method: String, params: JSONObject? = null, timeoutMillis: Long = this.timeoutMillis): Any? {
        val call = begin(method, params)
        try {
            return call.result.get(timeoutMillis, TimeUnit.MILLISECONDS)
        } catch (error: ExecutionException) {
            throw error.cause as? CoreCallException
                ?: CoreCallException(null, error.message.orEmpty(), error)
        } catch (error: TimeoutException) {
            if (call.result.cancel(true)) cancel(call)
            throw CoreCallException("timeout", "$method 未在 ${timeoutMillis}ms 内应答", error)
        }
    }

    fun callObject(method: String, params: JSONObject? = null, timeoutMillis: Long = this.timeoutMillis): JSONObject =
        call(method, params, timeoutMillis) as? JSONObject
            ?: throw CoreCallException(null, "$method 应答不是对象")

    /** Fire-and-forget; returns false when no session could be opened. */
    fun send(method: String, params: JSONObject? = null): Boolean {
        val call = begin(method, params)
        val expiry = timeouts.schedule(
            {
                if (call.result.completeExceptionally(
                        CoreCallException("timeout", "$method 未在 ${timeoutMillis}ms 内应答"),
                    )
                ) {
                    cancel(call)
                }
            },
            timeoutMillis,
            TimeUnit.MILLISECONDS,
        )
        call.result.whenComplete { _, error ->
            expiry.cancel(false)
            if (error != null) Log.w(TAG, "$method failed: ${error.cause?.message ?: error.message}")
        }
        return call.session != null
    }

    /**
     * Subscribes to a stream method (`traffic.watch`, ...). [onSnapshot] gets
     * the opening snapshot, [onEvent] each element of each batch; credit is
     * returned as batches are handled. Closing unsubscribes. [onLost] runs
     * once if the stream cannot open or the session ends under it.
     */
    fun watch(
        method: String,
        params: JSONObject,
        onLost: () -> Unit = {},
        onSnapshot: (Any?) -> Unit = {},
        onEvent: (Any?) -> Unit,
    ): AutoCloseable {
        val sub = AtomicLong(-1)
        val closed = AtomicBoolean()
        val lose = { if (!closed.getAndSet(true)) onLost() }
        val streamParams = JSONObject(params.toString()).put("credit", INITIAL_CREDIT)
        val call = begin(method, streamParams, onLost = lose) { live, callId, opened ->
            val id = opened.getLong("sub")
            if (closed.get()) return@begin
            if (opened.has("snapshot") && !opened.isNull("snapshot")) {
                onSnapshot(opened.get("snapshot"))
            }
            live.watches[id] = Watch(callId) { batch ->
                val elements = if (batch is JSONArray) {
                    List(batch.length()) { batch.get(it) }
                } else {
                    listOf(batch)
                }
                elements.forEach(onEvent)
                notify(live, "\$/credit", JSONObject().put("sub", id).put("n", 1))
            }
            sub.set(id)
            if (closed.get()) live.watches.remove(id)
        }
        call.result.whenComplete { _, error ->
            if (error != null) {
                Log.w(TAG, "$method failed: ${error.cause?.message ?: error.message}")
                lose()
                call.session?.let {
                    it.endings.remove(call.id)
                    it.watches.remove(sub.get())
                }
            }
        }
        return AutoCloseable {
            if (closed.getAndSet(true)) return@AutoCloseable
            call.result.complete(null)
            val live = call.session ?: return@AutoCloseable
            live.endings.remove(call.id)
            live.watches.remove(sub.get())
            cancel(call)
        }
    }

    fun close() {
        session.getAndSet(null)?.let {
            end(it, CoreCallException("unavailable", "会话已关闭"))
        }
    }

    private fun begin(
        method: String,
        params: JSONObject?,
        onLost: (() -> Unit)? = null,
        onResult: ((Session, Long, JSONObject) -> Unit)? = null,
    ): Call {
        val id = ids.incrementAndGet()
        val future = CompletableFuture<Any?>()
        val live = try {
            ensureReady()
        } catch (error: CoreCallException) {
            future.completeExceptionally(error)
            return Call(id, null, future)
        }
        val frame = envelope(id, method, params)
        if (live.maxMessage > 0 && frame.size > live.maxMessage) {
            future.completeExceptionally(
                CoreCallException(
                    "payload_too_large",
                    "$method 请求 ${frame.size} 字节，超过核心上限 ${live.maxMessage}",
                ),
            )
            return Call(id, null, future)
        }
        live.pending[id] = Pending(future, onResult)
        onLost?.let { live.endings[id] = it }
        future.whenComplete { _, _ -> live.pending.remove(id) }
        if (live.ended.get() || !NativeCore.sendFrame(live.handle, frame)) {
            lost(live)
            return Call(id, null, future)
        }
        return Call(id, live, future)
    }

    private fun notify(live: Session, method: String, params: JSONObject) {
        if (live.ended.get()) return
        val message = JSONObject()
            .put("jsonrpc", "2.0")
            .put("method", method)
            .put("params", params)
        if (!NativeCore.sendFrame(live.handle, message.toString().toByteArray(Charsets.UTF_8))) {
            lost(live)
        }
    }

    private fun cancel(call: Call) {
        call.session?.let { notify(it, "\$/cancel", JSONObject().put("id", call.id)) }
    }

    private fun envelope(id: Long, method: String, params: JSONObject?): ByteArray {
        val message = JSONObject()
            .put("jsonrpc", "2.0")
            .put("id", id)
            .put("method", method)
        if (params != null) message.put("params", params)
        return message.toString().toByteArray(Charsets.UTF_8)
    }

    private fun ensureReady(): Session {
        session.get()?.let { return it }
        synchronized(lock) {
            session.get()?.let { return it }
            NativeCore.loadFailure()?.let {
                throw CoreCallException(CoreCallException.NOT_RUNNING, "Concord 核心库加载失败: $it")
            }
            if (!NativeCore.coreStarted()) {
                throw CoreCallException(CoreCallException.NOT_RUNNING, "Concord 核心未启动")
            }
            val opening = Session()
            val opened = try {
                NativeCore.openSession(object : FrameReceiver {
                    override fun onFrame(frame: ByteArray): Boolean = this@ConcordClient.onFrame(opening, frame)

                    override fun onClosed() {
                        if (!opening.ended.getAndSet(true)) lost(opening)
                    }
                })
            } catch (error: Exception) {
                throw CoreCallException("unavailable", "核心会话打开失败: ${error.message}", error)
            }
            if (opened == 0L) {
                throw CoreCallException(CoreCallException.NOT_RUNNING, "Concord 核心未运行")
            }
            opening.handle = opened
            val id = ids.incrementAndGet()
            val hello = CompletableFuture<Any?>()
            opening.pending[id] = Pending(hello)
            val greeting = JSONObject()
                .put(
                    "protocol",
                    JSONObject().put("min", PROTOCOL_VERSION).put("max", PROTOCOL_VERSION),
                )
                .put("client", JSONObject().put("name", clientName).put("version", ""))
            try {
                check(!opening.ended.get() && NativeCore.sendFrame(opened, envelope(id, "core.hello", greeting))) {
                    "核心拒绝了会话"
                }
                val greeted = hello.get(timeoutMillis, TimeUnit.MILLISECONDS) as? JSONObject
                opening.maxMessage = greeted?.optJSONObject("limits")?.optLong("maxMessage", 0L) ?: 0L
                check(opening.maxMessage > 0) { "core.hello 未给出消息上限" }
            } catch (error: Exception) {
                val failure = CoreCallException("unavailable", "核心握手失败: ${error.message}", error)
                end(opening, failure)
                throw failure
            }
            session.set(opening)
            return opening
        }
    }

    private fun lost(live: Session) {
        session.compareAndSet(live, null)
        end(live, CoreCallException("unavailable", "核心会话已断开"))
    }

    private fun end(live: Session, error: CoreCallException) {
        if (live.ended.compareAndSet(false, true)) NativeCore.closeSession(live.handle)
        live.pending.values.toList().forEach { it.result.completeExceptionally(error) }
        live.watches.clear()
        live.endings.keys.toList().forEach { live.endings.remove(it)?.invoke() }
    }

    private fun onFrame(live: Session, bytes: ByteArray): Boolean {
        val message = try {
            JSONObject(String(bytes, Charsets.UTF_8))
        } catch (error: Exception) {
            Log.w(TAG, "核心发来无法解析的消息: ${error.message}")
            return true
        }
        when {
            message.has("id") && !message.isNull("id") -> answer(live, message.optLong("id"), message)
            message.optString("method") == "\$/event" ->
                message.optJSONObject("params")?.let { event(live, it) }
            message.optJSONObject("error") != null ->
                Log.w(TAG, "核心拒绝了一条无法对应请求的消息: ${failure(message.getJSONObject("error")).message}")
        }
        return true
    }

    private fun answer(live: Session, id: Long, message: JSONObject) {
        val entry = live.pending[id] ?: return
        val error = message.optJSONObject("error")
        if (error != null) {
            entry.result.completeExceptionally(failure(error))
            return
        }
        val result = if (message.has("result") && !message.isNull("result")) message.get("result") else null
        try {
            if (result is JSONObject) entry.onResult?.invoke(live, id, result)
            entry.result.complete(result)
        } catch (e: Exception) {
            entry.result.completeExceptionally(CoreCallException(null, e.message.orEmpty(), e))
        }
    }

    private fun event(live: Session, params: JSONObject) {
        val sub = params.optLong("sub", -1)
        if (params.optBoolean("resync")) {
            live.watches.remove(sub)?.let { live.endings.remove(it.callId)?.invoke() }
            return
        }
        if (!params.has("data")) return
        live.watches[sub]?.onBatch?.invoke(params.get("data"))
    }

    private fun failure(error: JSONObject): CoreCallException {
        val data = error.optJSONObject("data")
        val kind = data?.optString("kind")?.takeIf { it.isNotEmpty() }
        val issue = data?.optJSONArray("issues")?.optJSONObject(0)?.optString("message")
        return CoreCallException(kind, issue?.takeIf { it.isNotEmpty() } ?: error.optString("message"))
    }
}
