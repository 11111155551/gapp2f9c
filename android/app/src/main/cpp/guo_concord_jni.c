/*
 * JNI glue between com.guoapp.vpn.NativeCore and Concord's C ABI
 * (libconcord.so, GPL-3.0-or-later, https://github.com/concord-net/concord).
 *
 * The core speaks only C and calls back through function pointers, so this
 * small library links it, starts it in JNI_OnLoad with a hook that attaches
 * core runtime threads to the JVM, and forwards session frames to the Kotlin
 * FrameReceiver. Only the session functions are bound; the TUN-only
 * concord_set_platform_host / concord_adopt_fd are unused (app-local proxy,
 * no system VPN). Approach follows FlClash's Android core glue
 * (https://github.com/concord-net/FlClash, GPL-3.0), reimplemented in C.
 */
#include <jni.h>
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#include <android/log.h>

#define LOG_TAG "GuoConcord"
#define LOGE(...) __android_log_print(ANDROID_LOG_ERROR, LOG_TAG, __VA_ARGS__)
#define LOGW(...) __android_log_print(ANDROID_LOG_WARN, LOG_TAG, __VA_ARGS__)

/* Concord C ABI (crates/ffi + bins/android of the concord repository). */
typedef bool (*concord_deliver_fn)(void *context, const uint8_t *data, size_t len);
typedef void (*concord_release_fn)(void *context);
typedef void (*concord_thread_hook_fn)(void *context);

extern int concord_start(concord_thread_hook_fn on_thread_start, void *context);
extern uint64_t concord_open_callback(concord_deliver_fn deliver, void *context,
                                      concord_release_fn release);
extern int concord_send(uint64_t session, const uint8_t *data, size_t len);
extern void concord_close(uint64_t session);

static JavaVM *g_vm = NULL;
static jclass g_receiver_class = NULL;
static jmethodID g_on_frame = NULL;
static jmethodID g_on_closed = NULL;
static int g_start_answer = -1; /* 0 = core running */

static JNIEnv *attach_thread(void) {
    JNIEnv *env = NULL;
    if (g_vm == NULL) return NULL;
    jint status = (*g_vm)->GetEnv(g_vm, (void **)&env, JNI_VERSION_1_6);
    if (status == JNI_OK) return env;
    if (status == JNI_EDETACHED) {
        JavaVMAttachArgs args = {JNI_VERSION_1_6, "concord-core", NULL};
        if ((*g_vm)->AttachCurrentThread(g_vm, &env, &args) == JNI_OK) return env;
    }
    return NULL;
}

static void on_core_thread_start(void *context) {
    (void)context;
    attach_thread();
}

static bool deliver_frame(void *context, const uint8_t *data, size_t len) {
    jobject receiver = (jobject)context;
    JNIEnv *env = attach_thread();
    if (env == NULL || g_on_frame == NULL) return false;
    jbyteArray frame = (*env)->NewByteArray(env, (jsize)len);
    if (frame == NULL) {
        if ((*env)->ExceptionCheck(env)) (*env)->ExceptionClear(env);
        return false;
    }
    (*env)->SetByteArrayRegion(env, frame, 0, (jsize)len, (const jbyte *)data);
    jboolean keep = (*env)->CallBooleanMethod(env, receiver, g_on_frame, frame);
    if ((*env)->ExceptionCheck(env)) {
        (*env)->ExceptionClear(env);
        LOGW("FrameReceiver.onFrame threw");
        keep = JNI_FALSE;
    }
    (*env)->DeleteLocalRef(env, frame);
    return keep == JNI_TRUE;
}

static void release_receiver(void *context) {
    jobject receiver = (jobject)context;
    JNIEnv *env = attach_thread();
    if (env != NULL) {
        if (g_on_closed != NULL) {
            (*env)->CallVoidMethod(env, receiver, g_on_closed);
            if ((*env)->ExceptionCheck(env)) (*env)->ExceptionClear(env);
        }
        (*env)->DeleteGlobalRef(env, receiver);
    }
}

JNIEXPORT jint JNICALL JNI_OnLoad(JavaVM *vm, void *reserved) {
    (void)reserved;
    g_vm = vm;
    JNIEnv *env = NULL;
    if ((*vm)->GetEnv(vm, (void **)&env, JNI_VERSION_1_6) != JNI_OK) {
        return JNI_ERR;
    }
    /* Cache the receiver class/methods now, on a thread with the app class
     * loader; core threads attach with the system loader and could not find
     * app classes later. */
    jclass local = (*env)->FindClass(env, "com/guoapp/vpn/FrameReceiver");
    if (local == NULL) {
        if ((*env)->ExceptionCheck(env)) (*env)->ExceptionClear(env);
        LOGE("FrameReceiver class not found");
        return JNI_ERR;
    }
    g_receiver_class = (jclass)(*env)->NewGlobalRef(env, local);
    (*env)->DeleteLocalRef(env, local);
    g_on_frame = (*env)->GetMethodID(env, g_receiver_class, "onFrame", "([B)Z");
    g_on_closed = (*env)->GetMethodID(env, g_receiver_class, "onClosed", "()V");
    if (g_on_frame == NULL || g_on_closed == NULL) {
        if ((*env)->ExceptionCheck(env)) (*env)->ExceptionClear(env);
        LOGE("FrameReceiver methods not found");
        return JNI_ERR;
    }
    g_start_answer = concord_start(on_core_thread_start, NULL);
    if (g_start_answer != 0) {
        LOGE("concord_start failed: %d", g_start_answer);
    }
    return JNI_VERSION_1_6;
}

JNIEXPORT jboolean JNICALL
Java_com_guoapp_vpn_NativeCore_nativeCoreStarted(JNIEnv *env, jclass clazz) {
    (void)env;
    (void)clazz;
    return g_start_answer == 0 ? JNI_TRUE : JNI_FALSE;
}

JNIEXPORT jlong JNICALL
Java_com_guoapp_vpn_NativeCore_nativeOpenSession(JNIEnv *env, jclass clazz, jobject receiver) {
    (void)clazz;
    if (receiver == NULL) return 0;
    jobject global = (*env)->NewGlobalRef(env, receiver);
    if (global == NULL) return 0;
    uint64_t session = concord_open_callback(deliver_frame, global, release_receiver);
    if (session == 0) {
        /* The core releases the context itself when it refuses the session;
         * if it did not start, release_receiver may already have run, so do
         * not touch `global` here. */
        return 0;
    }
    return (jlong)session;
}

JNIEXPORT jboolean JNICALL
Java_com_guoapp_vpn_NativeCore_nativeSendFrame(JNIEnv *env, jclass clazz, jlong session,
                                               jbyteArray frame) {
    (void)clazz;
    if (frame == NULL) return JNI_FALSE;
    jsize len = (*env)->GetArrayLength(env, frame);
    jbyte *bytes = (*env)->GetByteArrayElements(env, frame, NULL);
    if (bytes == NULL) return JNI_FALSE;
    int ok = concord_send((uint64_t)session, (const uint8_t *)bytes, (size_t)len);
    (*env)->ReleaseByteArrayElements(env, frame, bytes, JNI_ABORT);
    return ok != 0 ? JNI_TRUE : JNI_FALSE;
}

JNIEXPORT void JNICALL
Java_com_guoapp_vpn_NativeCore_nativeCloseSession(JNIEnv *env, jclass clazz, jlong session) {
    (void)env;
    (void)clazz;
    concord_close((uint64_t)session);
}
