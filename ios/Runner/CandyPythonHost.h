//
//  CandyPythonHost.h
//  Runner
//
//  iOS 内嵌 CPython 宿主：进程内解释器，直接 import spider_runner，
//  模型对齐安卓 PythonSpiderEngine（不跑 desktop_host.py 的子进程外壳）。
//
//  注意：本文件在 macOS + Xcode 链接 Python.xcframework 后编译；
//  Linux 云主机无法编译验证，相关实现见 .m 内 TODO 标注。
//

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// 错误码，与安卓 SpiderRuntimeException、Dart 侧 PlatformException 对齐。
/// spider_not_found / spider_invalid / spider_method / spider_dependency /
/// spider_timeout / spider_error
typedef NS_ENUM(NSInteger, CandyPythonErrorCode) {
    CandyPythonErrorNotFound = 1,
    CandyPythonErrorInvalid,
    CandyPythonErrorMethod,
    CandyPythonErrorDependency,
    CandyPythonErrorTimeout,
    CandyPythonErrorRuntime,
};

extern NSErrorDomain const CandyPythonErrorDomain;

@interface CandyPythonHost : NSObject

/// 进程级单例；解释器本身不关。
+ (instancetype)shared;

/// 首次调用懒加载初始化解释器；重复调用复用。
- (BOOL)ensureInitialized:(NSError **)error;

/// 对应 spider_runner.validate(script_path)。只加载类 + 查入口，不实例化。
- (BOOL)validateScript:(NSString *)scriptPath error:(NSError **)error;

/// 对应 spider_runner.call(script_path, ext, method, args_json, site_key)，
/// 返回 JSON 字符串；空/None 归一为 `{}`。
- (nullable NSString *)callScript:(NSString *)scriptPath
                               ext:(NSString *)ext
                            method:(NSString *)method
                          argsJson:(NSString *)argsJson
                           siteKey:(NSString *)siteKey
                             error:(NSError **)error;

/// 异步在常驻后台线程执行 validate，completion 回主线程回调，避免阻塞主线程。
- (void)validateScriptAsync:(NSString *)scriptPath
                 completion:(void (^)(BOOL ok, NSError *_Nullable error))completion;

/// 异步在常驻后台线程执行 call，completion 回主线程回调，避免阻塞主线程。
- (void)callScriptAsync:(NSString *)scriptPath
                     ext:(NSString *)ext
                  method:(NSString *)method
                argsJson:(NSString *)argsJson
                siteKey:(NSString *)siteKey
             completion:(void (^)(NSString *_Nullable raw, NSError *_Nullable error))completion;

/// 异步在常驻后台线程释放爬虫实例缓存（不关解释器）。
- (void)disposeAsync;

/// 释放已 init 的爬虫实例缓存并逐个 destroy()（不关解释器）。
- (void)dispose;

@end

NS_ASSUME_NONNULL_END
