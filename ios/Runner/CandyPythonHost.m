//
//  CandyPythonHost.m
//  Runner
//
//  iOS 内嵌 CPython 实现：进程内解释器，直接 import spider_runner，
//  模型对齐安卓 PythonSpiderEngine（不跑 desktop_host.py 的子进程外壳）。
//
//  ⚠️ 必须在 macOS + 完整 Xcode 链接 Python.xcframework 后编译核对；
//  ⚠️ 本机为 Linux 云主机，无 Python.h 与框架，C API 调用需在 macOS 复核。
//
//  运行时目录约定（随包打进 bundle，见 docs/python-ios-embed.md）：
//    <bundle>/python/lib/python3.15/     标准库 + lib-dynload（官方 Run Script 安装）
//    <bundle>/app_packages/              共享源码 spider_runner.py / base/ 等
//    <bundle>/app_packages/site-packages/ 纯 Python wheel（requests/bs4/json5）
//

#import "CandyPythonHost.h"

#import <dispatch/dispatch.h>

// 链接 Python.xcframework 后，头文件来自框架 Headers；
// Header Search Paths 在 Build Settings 指向 $(BUILT_PRODUCTS_DIR)/Python.framework/Headers。
#import <Python.h>

NSErrorDomain const CandyPythonErrorDomain = @"CandyPythonError";

@interface CandyPythonHost () {
    NSLock *_lock;
    BOOL _initialized;
    /// 缓存 spider_runner 模块引用，避免每次调用重复 import。
    PyObject *_runnerModule;

    /// 常驻后台 Python 线程：所有 CPython 调用串行在这里跑，避免占用主线程。
    /// 用固定 NSThread（非 GCD 队列）：线程不销毁、不跳转，GIL/线程状态和
    /// 脚本内 threading.local()/requests session 都稳定附着在这一条线程。
    NSThread *_pyThread;
    NSMutableArray *_taskQueue;
    NSCondition *_taskCond;
    BOOL _pyAlive;
    BOOL _threadStarted;
}
@end

@implementation CandyPythonHost

+ (instancetype)shared {
    static CandyPythonHost *instance;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        instance = [[CandyPythonHost alloc] init];
    });
    return instance;
}

- (instancetype)init {
    self = [super init];
    if (self) {
        _lock = [[NSLock alloc] init];
        _initialized = NO;
        _runnerModule = NULL;
        _taskQueue = [[NSMutableArray alloc] init];
        _taskCond = [[NSCondition alloc] init];
        _pyAlive = NO;
    }
    return self;
}

#pragma mark - 常驻后台线程

- (void)ensurePyThread {
    [_taskCond lock];
    if (_pyThread == nil) {
        _pyAlive = YES;
        _pyThread = [[NSThread alloc] initWithTarget:self
                                            selector:@selector(pyThreadMain)
                                              object:nil];
        _pyThread.name = @"com.guoapp.python-host";
    }
    BOOL start = !_threadStarted;
    if (start) _threadStarted = YES;
    [_taskCond unlock];
    if (start) {
        [_pyThread start];
    }
}

- (void)pyThreadMain {
    [_taskCond lock];
    while (_pyAlive) {
        while (_taskQueue.count == 0 && _pyAlive) {
            [_taskCond wait];
        }
        if (!_pyAlive) break;
        NSArray *tasks = [_taskQueue copy];
        [_taskQueue removeAllObjects];
        [_taskCond unlock];
        for (dispatch_block_t task in tasks) {
            task();
        }
        [_taskCond lock];
    }
    [_taskCond unlock];
}

- (void)enqueueTask:(dispatch_block_t)task {
    if (task == nil) return;
    [self ensurePyThread];
    [_taskCond lock];
    [_taskQueue addObject:[task copy]];
    [_taskCond signal];
    [_taskCond unlock];
}

#pragma mark - 路径

/// App bundle 资源目录（Runner.app 内根）。
- (NSString *)bundleRoot {
    return [[NSBundle mainBundle] resourcePath];
}

/// CPython home：标准库在 <bundle>/python/lib/python3.15（官方 install_stdlib 落点）。
- (NSString *)pythonHome {
    return [self.bundleRoot stringByAppendingPathComponent:@"python"];
}

/// 共享爬虫源码目录（spider_runner.py、base/、jsonpath.py 等）。
- (NSString *)appPackagesDir {
    return [self.bundleRoot stringByAppendingPathComponent:@"app_packages"];
}

/// 纯 Python wheel 目录（requests/bs4/json5 及其传递依赖）。
- (NSString *)sitePackagesDir {
    return [self.appPackagesDir stringByAppendingPathComponent:@"site-packages"];
}

#pragma mark - 初始化

- (BOOL)ensureInitialized:(NSError **)error {
    [_lock lock];
    if (_initialized) {
        [_lock unlock];
        return YES;
    }

    NSString *pythonHome = [self pythonHome];
    NSString *appPackages = [self appPackagesDir];
    NSString *sitePackages = [self sitePackagesDir];

    PyConfig config;
    PyConfig_InitPythonConfig(&config);

    // 对齐官方 iOS 嵌入推荐：UTF-8、关 buffered stdio、关 bytecode、信号处理开、系统日志开。
    config.isolated = 1;
    config.use_environment = 0;
    config.buffered_stdio = 0;
    config.write_bytecode = 0;
    config.install_signal_handlers = 1;
    config.use_system_logger = 1;

    // home 指向 bundle 内 python/；标准库在 python/lib/python3.15。
    // PyConfig_SetBytesString 返回 PyStatus，必须用 PyStatus_Exception 判断，不能 < 0。
    PyStatus homeStatus = PyConfig_SetBytesString(&config, &config.home, [pythonHome UTF8String]);
    if (PyStatus_Exception(homeStatus)) {
        PyConfig_Clear(&config);
        [self setError:error code:CandyPythonErrorRuntime
              message:@"Python home 路径配置失败"];
        [_lock unlock];
        return NO;
    }

    // 共享源码目录与 site-packages 加入模块搜索路径。
    for (NSString *dir in @[ appPackages, sitePackages ]) {
        wchar_t *wide = Py_DecodeLocale([dir UTF8String], NULL);
        if (wide) {
            PyWideStringList_Append(&config.module_search_paths, wide);
            PyMem_RawFree(wide);
        }
    }

    PyStatus status = Py_InitializeFromConfig(&config);
    PyConfig_Clear(&config);
    if (PyStatus_Exception(status)) {
        [self setError:error code:CandyPythonErrorRuntime
              message:[NSString stringWithFormat:@"Python 解释器初始化失败：%s", status.err_msg ? status.err_msg : "未知错误"]];
        [_lock unlock];
        return NO;
    }

    PyGILState_STATE gstate = PyGILState_Ensure();
    // 显式把 app_packages / site-packages 追加进 sys.path，不依赖
    // config.module_search_paths 在嵌入式配置下的填充语义（真机实测
    // 仅靠 module_search_paths 会找不到 app_packages）。
    [self appendSysPath:appPackages];
    [self appendSysPath:sitePackages];

    // 校验解释器可被调用：import 共享源码入口并缓存模块引用。
    PyObject *runner = PyImport_ImportModule("spider_runner");
    if (!runner) {
        NSError *importErr = nil;
        [self capturePythonError:&importErr];
        PyGILState_Release(gstate);
        [self setError:error code:CandyPythonErrorRuntime
              message:[NSString stringWithFormat:@"Python 运行时初始化失败：无法加载 spider_runner（%@）",
                       importErr.localizedDescription ?: @"未知错误"]];
        [_lock unlock];
        return NO;
    }
    PyGILState_Release(gstate);
    _runnerModule = runner;  // 移交引用，生命周期随宿主单例。

    _initialized = YES;
    [_lock unlock];
    return YES;
}

/// 把目录追加进 sys.path（已在持有 GIL 时调用）。
- (void)appendSysPath:(NSString *)dir {
    if (dir.length == 0) return;
    PyObject *sysPath = PySys_GetObject("path");  // borrowed 引用
    if (sysPath == NULL || !PyList_Check(sysPath)) return;
    PyObject *entry = PyUnicode_FromString(dir.UTF8String);
    if (entry == NULL) { PyErr_Clear(); return; }
    if (PySequence_Contains(sysPath, entry) == 0) {
        PyList_Append(sysPath, entry);
    }
    Py_DECREF(entry);
}

#pragma mark - 对外接口

- (BOOL)validateScript:(NSString *)scriptPath error:(NSError **)error {
    if (![self ensureInitialized:error]) return NO;

    PyGILState_STATE gstate = PyGILState_Ensure();
    PyObject *result = [self callRunnerFunction:@"validate"
                                        args:@[ scriptPath ]
                                       error:error];
    PyGILState_Release(gstate);
    if (!result) return NO;
    Py_DECREF(result);
    return YES;
}

- (nullable NSString *)callScript:(NSString *)scriptPath
                               ext:(NSString *)ext
                            method:(NSString *)method
                          argsJson:(NSString *)argsJson
                           siteKey:(NSString *)siteKey
                             error:(NSError **)error {
    if (![self ensureInitialized:error]) return nil;

    if (method.length == 0) {
        [self setError:error code:CandyPythonErrorMethod message:@"Python 爬虫方法为空"];
        return nil;
    }
    // 对齐安卓：argsJson 原样传给 runner 解析，空 -> "[]"；ext 空 -> ""；siteKey 空 -> ""。
    NSString *safeExt = ext.length ? ext : @"";
    NSString *safeArgs = argsJson.length ? argsJson : @"[]";
    NSString *safeSite = siteKey.length ? siteKey : @"";

    PyGILState_STATE gstate = PyGILState_Ensure();
    PyObject *result = [self callRunnerFunction:@"call"
                                        args:@[ scriptPath, safeExt, method, safeArgs, safeSite ]
                                       error:error];
    PyGILState_Release(gstate);
    if (!result) return nil;

    NSString *raw = [self stringFromPyObject:result];
    Py_DECREF(result);
    if (raw == nil || raw.length == 0) return @"{}";
    return raw;
}

- (void)dispose {
    if (Py_IsInitialized() == 0) return;
    [_lock lock];
    PyGILState_STATE gstate = PyGILState_Ensure();
    PyObject *result = [self callRunnerFunction:@"dispose" args:@[] error:nil];
    PyGILState_Release(gstate);
    if (result) Py_DECREF(result);
    [_lock unlock];
    // dispose 失败不影响宿主退出/重建（对齐安卓）。
}

#pragma mark - 异步入口（常驻后台线程）

- (void)validateScriptAsync:(NSString *)scriptPath
                 completion:(void (^)(BOOL ok, NSError *_Nullable error))completion {
    [self enqueueTask:^{
        NSError *error = nil;
        BOOL ok = [self validateScript:scriptPath error:&error];
        dispatch_async(dispatch_get_main_queue(), ^{
            if (completion) completion(ok, error);
        });
    }];
}

- (void)callScriptAsync:(NSString *)scriptPath
                     ext:(NSString *)ext
                  method:(NSString *)method
                argsJson:(NSString *)argsJson
                siteKey:(NSString *)siteKey
             completion:(void (^)(NSString *_Nullable raw, NSError *_Nullable error))completion {
    [self enqueueTask:^{
        NSError *error = nil;
        NSString *raw = [self callScript:scriptPath
                                     ext:ext
                                  method:method
                                argsJson:argsJson
                                 siteKey:siteKey
                                   error:&error];
        dispatch_async(dispatch_get_main_queue(), ^{
            if (completion) completion(raw, error);
        });
    }];
}

- (void)disposeAsync {
    [self enqueueTask:^{ [self dispose]; }];
}

#pragma mark - Python 调用辅助

/// 调用缓存的 spider_runner 模块函数；返回新引用 PyObject*，失败返回 NULL 并填 error。
/// 调用方负责 Py_DECREF 返回值。
- (nullable PyObject *)callRunnerFunction:(NSString *)fnName
                                      args:(NSArray<NSString *> *)args
                                     error:(NSError **)error {
    PyObject *module = _runnerModule ? _runnerModule : PyImport_ImportModule("spider_runner");
    if (!module) {
        [self capturePythonError:error];
        return NULL;
    }
    PyObject *func = PyObject_GetAttrString(module, fnName.UTF8String);
    if (!func) {
        if (!_runnerModule) Py_DECREF(module);
        [self capturePythonError:error];
        return NULL;
    }

    // 构造参数元组（对齐安卓 callAttr 顺序）。
    PyObject *tuple = PyTuple_New(args.count);
    for (NSUInteger i = 0; i < args.count; i++) {
        PyObject *arg = PyUnicode_FromString(args[i].UTF8String);
        if (!arg) {
            Py_DECREF(tuple); Py_DECREF(func);
            if (!_runnerModule) Py_DECREF(module);
            [self setError:error code:CandyPythonErrorRuntime
                  message:@"Python 参数构造失败"];
            return NULL;
        }
        PyTuple_SetItem(tuple, i, arg);  // 移交引用
    }

    PyObject *result = PyObject_Call(func, tuple, NULL);
    Py_DECREF(tuple);
    Py_DECREF(func);
    if (!_runnerModule) Py_DECREF(module);

    if (!result) {
        [self capturePythonError:error];
        return NULL;
    }
    return result;
}

/// PyObject -> NSString；不接管返回值引用。
- (nullable NSString *)stringFromPyObject:(PyObject *)object {
    if (object == NULL) return nil;
    PyObject *str = PyObject_Str(object);
    if (!str) { PyErr_Clear(); return nil; }
    const char *utf8 = PyUnicode_AsUTF8(str);
    NSString *out = utf8 ? [NSString stringWithUTF8String:utf8] : nil;
    Py_DECREF(str);
    return out;
}

/// 取 Python 异常并收敛成 NSError，错误码按消息关键词映射（对齐安卓 codeFor）。
- (void)capturePythonError:(NSError **)error {
    if (!PyErr_Occurred()) {
        [self setError:error code:CandyPythonErrorRuntime message:@"Python 爬虫执行失败"];
        return;
    }
    PyObject *type = NULL;
    PyObject *value = NULL;
    PyObject *trace = NULL;
    PyErr_Fetch(&type, &value, &trace);

    NSString *detail = [self stringFromPyObject:value] ?: [self stringFromPyObject:type];
    NSString *tbText = [self formatTraceback:type value:value trace:trace];
    Py_XDECREF(type); Py_XDECREF(value); Py_XDECREF(trace);
    PyErr_Restore(NULL, NULL, NULL);

    // 保留堆栈末尾几行（文件/行号/异常类型），便于真机日志定位；
    // 仅消息文本看不出是脚本哪一行报错。
    if (tbText.length > 0) {
        NSArray<NSString *> *tbLines = [tbText componentsSeparatedByString:@"\n"];
        NSUInteger tailCount = MIN((NSUInteger)4, tbLines.count);
        NSString *tailText = [[tbLines subarrayWithRange:NSMakeRange(tbLines.count - tailCount, tailCount)]
                              componentsJoinedByString:@" | "];
        if (detail.length == 0) detail = tailText;
        else detail = [NSString stringWithFormat:@"%@ || %@", detail, tailText];
    }

    detail = detail ?: @"Python 爬虫执行失败";
    // 截 400 字，不把完整堆栈泄给 UI。
    if (detail.length > 400) detail = [detail substringToIndex:400];

    CandyPythonErrorCode code = [self codeForDetail:detail];
    [self setError:error code:code message:detail];
}

/// 用 traceback.format_exception 把 (type, value, trace) 格式化成可读文本；
/// 调用方须已持有 GIL。失败返回 nil。
- (nullable NSString *)formatTraceback:(PyObject *)type
                                value:(PyObject *)value
                                trace:(PyObject *)trace {
    PyObject *tbModule = PyImport_ImportModule("traceback");
    if (!tbModule) { PyErr_Clear(); return nil; }
    PyObject *func = PyObject_GetAttrString(tbModule, "format_exception");
    Py_DECREF(tbModule);
    if (!func) { PyErr_Clear(); return nil; }

    PyObject *list = PyObject_CallFunction(
        func, "OOO",
        type ? type : Py_None, value ? value : Py_None, trace ? trace : Py_None);
    Py_DECREF(func);
    if (!list) { PyErr_Clear(); return nil; }

    PyObject *seq = PySequence_Fast(list, "traceback not sequence");
    Py_DECREF(list);
    if (!seq) { PyErr_Clear(); return nil; }

    NSMutableArray<NSString *> *lines = [NSMutableArray array];
    Py_ssize_t n = PySequence_Fast_GET_SIZE(seq);
    for (Py_ssize_t i = 0; i < n; i++) {
        NSString *line = [self stringFromPyObject:PySequence_Fast_GET_ITEM(seq, i)];
        if (line) [lines addObject:line];
    }
    Py_DECREF(seq);
    return lines.count ? [lines componentsJoinedByString:@""] : nil;
}

- (CandyPythonErrorCode)codeForDetail:(NSString *)detail {
    if ([detail containsString:@"脚本不存在"]) return CandyPythonErrorNotFound;
    if ([detail containsString:@"语法错误"] || [detail containsString:@"未找到 Spider"]
        || [detail containsString:@"未实现入口"]) return CandyPythonErrorInvalid;
    if ([detail containsString:@"未实现方法"] || [detail containsString:@"不支持的爬虫方法"])
        return CandyPythonErrorMethod;
    if ([detail containsString:@"ModuleNotFoundError"] || [detail containsString:@"ImportError"]
        || [detail containsString:@"No module named"]) return CandyPythonErrorDependency;
    return CandyPythonErrorRuntime;
}

- (void)setError:(NSError **)error code:(CandyPythonErrorCode)code message:(NSString *)message {
    if (error == NULL) return;
    NSDictionary *userInfo = @{ NSLocalizedDescriptionKey: message ?: @"Python 爬虫失败" };
    *error = [NSError errorWithDomain:CandyPythonErrorDomain code:code userInfo:userInfo];
}

@end
