# iOS 内嵌 CPython 跑 .py 爬虫（B1）实施方案

> 状态：仓库侧备料完成；**原生桥编译、工程接入、真机链路必须在 macOS + Xcode / CI macos runner 上验证**。
> 当前开发环境是 Linux 云主机，无 Flutter/Dart SDK、无 CocoaPods、无 Xcode，不能编 iOS、不能出真机包。

## 1. 目标

让 iOS/iPad 上也能直接导入并运行现有 `.py` 爬虫（FongMi/TVBox 老面），与安卓 Chaquopy、桌面子进程同一套 `spider_runner` / `base.spider` 源码，协议不漂移。

## 2. 现状对照

| 平台 | 执行方式 | 状态 |
|---|---|---|
| 安卓 | Chaquopy 内嵌 Python 3.11，MethodChannel `com.guoapp/spider` | 已有 |
| Windows/macOS/Linux | 内置离线 Python 包 + 子进程宿主（stdin/stdout JSON-lines） | 已有 |
| iOS/iPad | 无 Python 运行时，导入 .py 标注跳过 | **本方案落地目标** |

## 3. 总体架构

```
Dart (lib/android_spiders.dart)
  ├─ _android → MethodChannel com.guoapp/spider → 安卓 Chaquopy
  ├─ _desktop → DesktopPythonSpiderHost（子进程）
  └─ _ios     → MethodChannel com.guoapp/spider → iOS 原生桥（本方案新增）
                                                  │
                                  CPython 进程内嵌入（Py_InitializeFromConfig / PyConfig）
                                                  │
                                  import spider_runner（与安卓/桌面同一份）
                                                  │
                                  call(scriptPath, ext, method, argsJson, siteKey)
```

- iOS 沙箱**不能 fork/exec 子进程**，只能进程内嵌入解释器；不再跑 `desktop_host.py` 外壳，原生桥直接在 CPython 里 `import spider_runner`（模型与安卓 `PythonSpiderEngine.java` 一致）。
- 通道复用现有 MethodChannel 名 `com.guoapp/spider`，方法 `validate` / `call` / `dispose`。arguments 结构不变：`kind/siteId/siteKey/scriptPath/ext/method/args(List)`。

## 4. 解释器来源（关键：不从源码编译 CPython）

使用 Python 官方发布的现成 iOS XCFramework（**3.15.2**），CI 下载解包：

- 下载脚本：`scripts/fetch_python_ios_framework.py`
  - 源：npmmirror 镜像 → python.org 兜底；产物 `ios/PythonRuntime/Python.xcframework/`（**不入库**，见 .gitignore）。
- 框架已实测包含：
  - `Python.framework`：真机 `ios-arm64` + 模拟器 `ios-arm64_x86_64-simulator` 胖二进制；
  - 完整 `Headers/`（Python.h + cpython/）；
  - 标准库 `lib/python3.15/`；
  - `lib-dynload/` 70 个扩展模块，**含 `_ssl`（https 可用）、`_ctypes`（LibFFI 已带）**，各带 `.xcprivacy`。
- 本地 pod 引入：`ios/PythonRuntime/PythonRuntime.podspec`，`vendored_frameworks = 'Python.xcframework'`；Podfile 已加 `pod 'PythonRuntime', :path => 'PythonRuntime'`。
  - 仿现有 `DuanjuCore` 本地 pod 模式，pod install 自动处理链接与 Embed & Sign，避开手工改 pbxproj 框架段。

## 5. 目录与文件落点

| 落点 | 说明 |
|---|---|
| `android/shared/python-spider/` | 共享 Python 源码（spider_runner.py、base/、jsonpath.py、cachetools.py、ujson.py）。打进 bundle `app_packages/`，加入 `sys.path`。**不需要 desktop_host.py。** |
| `ios/Runner/PythonSpiderBridge.swift` | MethodChannel 注册与 handler；把调用派发给 ObjC 宿主；异常收敛成 FlutterError。 |
| `ios/Runner/CandyPythonHost.{h,m}` | CPython 初始化/释放；Python C API 调用；GIL 串行；PyObject 引用计数与字符串/异常转换。Swift 经 bridging header 调它。 |
| `ios/PythonRuntime/Python.xcframework` | 官方框架（CI 下载，不入库）。 |
| bundle `app_packages/` | 共享源码 + 纯 Python wheel（`site-packages/`）。 |
| bundle `python/lib/python3.15/` | 标准库 + lib-dynload，由官方 Run Script `install_stdlib` 从框架拷入。 |
| `scripts/build_python_ios_runtime.py` | 组装 `app_packages/`（CI macos 跑）。 |
| `scripts/fetch_python_ios_framework.py` | 下载解包官方框架（CI macos 跑）。 |

## 6. 依赖打包清单

### 6.1 纯 Python（进 app_packages/site-packages，无 C 编译）
`requests`、`beautifulsoup4`、`json5`（传递依赖 urllib3/certifi/idna/charset-normalizer 由 pip 自动解析）；本地源码 jsonpath/cachetools/ujson/spider_runner/base。
> `pyquery` 本体纯 Python，但硬依赖 lxml（C 扩展）；lxml 未就绪前**不装 pyquery**，HTML 解析用 beautifulsoup4 + 正则兜底。

### 6.2 C 扩展（P2，iOS arm64 交叉编译 + 转 framework）
| 包 | 用途 | C 依赖 | 难度 |
|---|---|---|---|
| pycryptodome | Crypto 加解密 | 自带 C 代码，无系统库 | 中 |
| pyquery / lxml | XPath 解析 | 先编 libxml2、libxslt | 高 |

编出的 `.so` 放 `app_packages/`（含 site-packages），由官方 `process_dylibs` 递归扫描并转独立 framework（`.fwork` 占位 + `.origin` 回指）并签名——**无需额外打包动作**。

默认开启编译（`IOS_BUILD_C_EXT=0` 可关，`IOS_C_EXT_PACKAGES` 覆盖清单，默认 pycryptodome）；编译失败降级为纯 P1 包，不阻断主出包，结果记录在 `runtime-manifest.json` 的 `c_extensions`。

**交叉编译权威配置（从官方框架 `_sysconfigdata__ios_arm64-iphoneos.py` 实测）**：
- 工具链 stub：`ios-arm64/bin/`（`arm64-apple-ios-clang` 等），交叉编译前加入 `PATH`。
- 头文件：`ios-arm64/include/python3.15/`（或 `Python.framework/Headers`）。
- 动态库：`ios-arm64/lib-arm64/libpython3.15.dylib`；framework 目录 `ios-arm64/Python.framework`（链接 `-F <dir> -framework Python`）。
- 链接命令：`arm64-apple-ios-clang -dynamiclib -F <frameworkdir> -framework Python -mios-version-min=13.0`（部署目标对齐框架基线 13.0）。
- 扩展后缀：`.cpython-315-iphoneos.so`；嵌入式不把 libpython 链进可执行（`BLDLIBRARY=''`）。

**可行性与顺序**：
- 官方明确 Linux/Windows 不能编 iOS，交叉编译只能在 macOS runner；本机仓库侧只能备脚本。
- CI runner 为 Python 3.12、框架为 3.15，跨小版本跑 setuptools 编译 3.15 头/链 3.15 libpython 的 ABI 兼容性需 CI 实测。
- pycryptodome 的 CPU 特性探测（`compiler_opt`）按本机编译设计，交叉场景下 `get_platform` 与架构源选择需人工校准；核心加密依赖 C 扩展，纯 Python 回退很弱。
- 建议顺序：先 P0 真机通跑纯 Python → 再 pycryptodome（自包含）→ 最后 lxml（含 libxml2/libxslt）。

### 6.3 标准库
json/ssl/urllib/http.server/hashlib/base64/re/tempfile/threading/importlib/hmac 等，框架自带。

## 7. 构建流程（CI macos 待执行/验证）

`scripts/build_ios.py` 已接入 `prepare_python_runtime()`（在 `pod install` 前）：
1. `fetch_python_ios_framework.py`：下载解包官方框架；
2. `build_python_ios_runtime.py --out native/build/ios/python`：组装 `app_packages/`。

**仓库侧已落地（本机 Linux 无法编译校验，以下归 CI macos 首跑核对）：**

3. **工程接入（已登记 pbxproj）**：
   - `CandyPythonHost.h/.m`、`PythonSpiderBridge.swift` 已进 Runner 目标 Sources（PBXBuildFile / PBXFileReference / group children / Sources phase 四段）；AppDelegate 已实例化 `PythonSpiderBridge`。
   - Search Paths 已写入 `ios/Flutter/Debug.xcconfig`、`Release.xcconfig`：Framework Search Paths `$(inherited) $(PROJECT_DIR)`；Header Search Paths `$(inherited) "$(BUILT_PRODUCTS_DIR)/Python.framework/Headers"`。
   - 待 CI 核对：Python.xcframework（动态 dylib）经 podspec 引入后 Link Binary + Embed & Sign 是否生效；`Python.h` 能否被 .m 找到。
4. **Run Script 阶段**「Process Python libraries」（已挂在 Resources 之后、Embed Frameworks 之前）：
   ```sh
   source "$PROJECT_DIR/PythonRuntime/Python.xcframework/build/utils.sh"
   install_python PythonRuntime/Python.xcframework app_packages
   ```
   负责：拷标准库到 `bundle/python/lib/`；把 lib-dynload 与 app_packages 里 `.so` 转独立 framework 并 `codesign` 签名。待 CI 核对无签名路径下 codesign 是否失败。
5. **app_packages 入包（已接打包阶段拷贝）**：`build_ios.py` 的 `copy_app_packages()` 在无签名校验前，把 `native/build/ios/python/app_packages` 拷进 `Runner.app/app_packages`；桥接初始化把 `app_packages`、`app_packages/site-packages` 加入模块搜索路径。注意：`flutter build ipa` 的 export_options 路径尚未接 app_packages 落包（当前主出包走 `--no-codesign` 快路径）。
6. **嵌入初始化**（CandyPythonHost.m 已写）：UTF-8 模式开、buffered stdio 关、`write_bytecode` 关、信号处理开、system logger 开；`config.home`=bundle `python/`；module search path 含 `app_packages` 与 `site-packages`。待 CI 核对 PyConfig C API 字段名与编译。
7. **打包**：`build_ios.py` 现有 `--no-codesign`/xcodebuild 路径出未签 IPA；Python 资源与框架随包校验。

## 8. 原生桥接口设计

- **初始化（懒加载、进程级单例）**：首次 `validate`/`call` 才 `PyConfig` 初始化；重复调用复用。
- **GIL 串行**：MethodChannel handler 可能在后台线程；每个 Python 调用前后 `PyGILState_Ensure` / `Release`；爬虫实例非线程安全，同一实例加锁。
- **方法映射**（与 `spider_runner.call` 对齐）：
  - `validate(scriptPath)` → `runner.validate(script_path)`
  - `call(siteId, scriptPath, ext, method, argsJson, siteKey)` → `runner.call(script_path, ext, method, argsJson, site_key)`
  - `dispose()` → `runner.dispose()`（只清爬虫实例缓存，不关解释器）
- **返回**：`call` 返回 JSON 字符串；空/None 归一为 `{}`。
- **异常收敛**：摘异常行，截 300 字，映射错误码（spider_not_found/spider_invalid/spider_method/spider_dependency/spider_timeout/spider_error），不把 Python 堆栈泄给 UI。
- **超时**：原生侧 60s（对齐安卓 `TIMEOUT_SECONDS`）；iOS 线程不可强杀，超时先回错，滞留线程不影响后续调用。

## 9. 分阶段验收

- **P0 标准库通跑**：嵌入框架，跑通一个仅用标准库的极简 .py（返回固定 JSON），验证 初始化→validate→call→返回 链路。
- **P1 纯 Python 包**：接入 requests/bs4/json5；HTML 解析用 bs4 + 正则兜底（pyquery 随 lxml 就绪后再上）。
- **P2 C 扩展**：交叉编译 pycryptodome、lxml；完整复用现有社区 .py。

## 10. 风险与阻塞

- **pbxproj 登记与 Run Script 时序**：本机无 xcodebuild 校验，最易翻车；首跑 CI 大概率报错，按日志迭代。
- **lxml 交叉编译是最大风险点**：libxml2/libxslt 先编 iOS 静态库再编 lxml；多数站点可绕开 lxml 时延后 P2。
- **包体积**：框架 + 标准库 + 依赖，参考安卓每 ABI +12~18MB；iOS 单架构需实测瘦身。
- **标准库部分 iOS 不可用**：见官方 API availability guide；`http.server` 本地代理在 iOS 行为需核实。
- **App Store 合规**：二进制扩展模块必须转 framework；第三方库补隐私清单（框架已带 `.xcprivacy`）。
- **环境**：所有 iOS 编译/真机验证必须在 macOS + Xcode；Linux 仓库侧无法替代。
