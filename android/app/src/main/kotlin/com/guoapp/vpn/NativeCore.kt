package com.guoapp.vpn

/**
 * JNI bridge to the Concord core (GPL-3.0-or-later, https://github.com/concord-net/concord).
 *
 * Concord's Android library `libconcord.so` speaks only C: `concord_start`,
 * `concord_open_callback`, `concord_send`, `concord_close` (plus the TUN-only
 * `concord_set_platform_host` / `concord_adopt_fd`, which this app does not use:
 * the proxy is app-local, there is no system VPN/TUN). The C callbacks cannot be
 * bound from Kotlin directly, so a small JNI glue library
 * (`libguo_concord_jni.so`, source in `android/app/src/main/cpp/`) links
 * `libconcord.so`, starts the core in `JNI_OnLoad` with a thread-attach hook,
 * and exposes the session functions below. This mirrors how FlClash
 * (https://github.com/concord-net/FlClash, GPL-3.0) embeds the same core.
 */

/** Receives JSON-RPC frames from the core; called on core threads, must not block. */
interface FrameReceiver {
    /** Returns false once the host is gone, which ends the session. */
    fun onFrame(frame: ByteArray): Boolean

    fun onClosed()
}

object NativeCore {
    @Volatile
    private var loadError: String? = null

    init {
        try {
            System.loadLibrary("guo_concord_jni")
        } catch (error: Throwable) {
            loadError = error.message ?: error.javaClass.simpleName
        }
    }

    /** Why the native libraries could not load, or null when they did. */
    fun loadFailure(): String? = loadError

    /** True when `concord_start` reported the core running (0) at load time. */
    fun coreStarted(): Boolean = loadError == null && nativeCoreStarted()

    /** Opens a JSON-RPC session; 0 when the core is not running. */
    fun openSession(receiver: FrameReceiver): Long {
        check(loadError == null) { "Concord 核心库加载失败: $loadError" }
        return nativeOpenSession(receiver)
    }

    fun sendFrame(session: Long, frame: ByteArray): Boolean =
        loadError == null && nativeSendFrame(session, frame)

    fun closeSession(session: Long) {
        if (loadError == null) nativeCloseSession(session)
    }

    @JvmStatic
    private external fun nativeCoreStarted(): Boolean

    @JvmStatic
    private external fun nativeOpenSession(receiver: FrameReceiver): Long

    @JvmStatic
    private external fun nativeSendFrame(session: Long, frame: ByteArray): Boolean

    @JvmStatic
    private external fun nativeCloseSession(session: Long)
}
