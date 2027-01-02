//
//  concord_ios.h
//  Runner
//
//  手写 FFI 声明：Concord Rust 静态库（third_party/concord, bins/ios）不生成
//  C 头文件，这里按上游 crates/ffi/src/abi.rs 与 bins/ios/src/abi.rs 的 C ABI
//  原样声明，供 Swift 经 bridging header 调用。符号在链接期由 libconcord_ios.a 解析。
//
//  会话符号 concord_open_callback / concord_send / concord_close 来自 concord-ffi；
//  concord_start / concord_memory_pressure 来自 concord-ios。
//  仅做 App 内本地代理（127.0.0.1 mixed 监听，无系统 VPN/TUN），TUN-only 的
//  concord_adopt_fd / concord_open 不使用。
//
//  ⚠️ 需在 macOS + Xcode 链接静态库后编译验证；Linux 云主机无 Rust/iOS 工具链。
//

#ifndef concord_ios_h
#define concord_ios_h

#include <stdint.h>
#include <stddef.h>
#include <stdbool.h>

/// 运行期选项；零字段保留内核默认值。
typedef struct {
    /// 运行期 worker 线程数；0 用内核默认（2）。
    uint32_t worker_threads;
    /// 内存上限（字节）；0 不设限。
    uint64_t memory_limit;
    /// 低于 memory_limit 多少字节触发内存告警；0 用内核默认。
    uint64_t memory_safety_margin;
} ConcordIosOptions;

/// 核心线程把一帧 JSON-RPC 消息交回宿主。返回 false 表示宿主已退出，结束会话。
/// 字节在调用期间有效；回调在核心线程上执行，不得阻塞。
typedef bool (*ConcordDeliverCallback)(void* _Nullable context,
                                       const uint8_t* _Nonnull data,
                                       size_t len);

/// 会话被内核释放后回调一次；context 此后不再使用。
typedef void (*ConcordReleaseCallback)(void* _Nullable context);

/// 启动进程内核心，每进程一次；重复调用只报告是否在运行。
/// 返回 0 运行，-1 启动失败。
int concord_start(const ConcordIosOptions* _Nullable options);

/// 上报系统内存压力：0 无，1 警告，2 及以上严重。
void concord_memory_pressure(int level);

/// 打开一个 JSON-RPC 会话；核心未运行时返回 0。
/// release 可为 NULL（无释放回调）。
uint64_t concord_open_callback(ConcordDeliverCallback _Nonnull deliver,
                               void* _Nullable context,
                               ConcordReleaseCallback _Nullable release);

/// 向会话写入一帧；会话不存在或过长返回 0。
int concord_send(uint64_t session, const uint8_t* _Nonnull data, size_t len);

/// 关闭会话。
void concord_close(uint64_t session);

#endif /* concord_ios_h */
