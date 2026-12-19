import 'dart:async';
import 'dart:convert';
import 'dart:ffi';
import 'dart:io';

import 'app_language.dart';

/// PC Python 爬虫子进程宿主。
///
/// PC（Windows/macOS/Linux）：内置离线 Python 包随 App 分发
/// （scripts/build_python_runtime.py 生成，Windows/Linux 为
/// python-runtime/，macOS universal 包双架构各一份
/// python-runtime-arm64/ 与 python-runtime-x64/，含解释器、
/// bs4/Crypto/pyquery/lxml/requests/json5 依赖与 host/ 共享源码），
/// Dart 起子进程跑 desktop_host.py，stdin/stdout JSON-lines 通信，
/// 与安卓 Chaquopy 同一份 spider_runner/base.spider 协议。
/// iOS/iPad 走内嵌 CPython 宿主（同名 MethodChannel `com.guoapp/spider`），
/// 与安卓/PC 同一份 spider_runner/base.spider 协议。
///
/// 安全：.py 是任意代码，PC 子进程以当前用户权限运行。

class PythonSpiderHostFailure implements Exception {
  const PythonSpiderHostFailure(this.message);
  final String message;
  @override
  String toString() => message;
}

/// 内置运行时定位结果：解释器 + 宿主脚本。
class PythonRuntimeLocation {
  const PythonRuntimeLocation(this.executable, this.hostScript, this.bundled);
  final String executable;
  final String hostScript;

  /// true=随包内置离线运行时；false=系统 Python（开发兜底）。
  final bool bundled;
}

bool get isDesktopPlatform =>
    Platform.isWindows || Platform.isMacOS || Platform.isLinux;

/// macOS 进程架构对应的运行时目录后缀：universal 包双架构各带
/// 一份运行时，按当前进程实际运行的切片选（Rosetta 下跑 x64
/// 切片就选 x64）；非 macOS 返回 null，走无后缀 python-runtime。
String? pythonRuntimeArchSuffix(Abi abi) => switch (abi) {
  Abi.macosArm64 => 'arm64',
  Abi.macosX64 => 'x64',
  _ => null,
};

/// 候选运行时根目录：环境变量覆盖（开发）→ 本架构目录
/// （macOS：python-runtime-arm64/x64，可执行文件旁与 .app
/// Resources 各一）→ 无后缀 python-runtime（Windows/Linux
/// 正式包与旧 macOS 包兜底）。运行时随包内置，不再单独下载/后装。
List<String> pythonRuntimeCandidates({String? exeDir, Abi? abi}) {
  final dir = exeDir ?? File(Platform.resolvedExecutable).parent.path;
  final suffix = pythonRuntimeArchSuffix(abi ?? Abi.current());
  return [
    if ((Platform.environment['CANDY_PYTHON_RUNTIME'] ?? '').isNotEmpty)
      Platform.environment['CANDY_PYTHON_RUNTIME']!,
    if (suffix != null) ...[
      '$dir/python-runtime-$suffix',
      '$dir/../Resources/python-runtime-$suffix',
    ],
    '$dir/python-runtime',
    '$dir/../Resources/python-runtime',
  ];
}

PythonRuntimeLocation? locatePythonRuntime({List<String>? candidates}) {
  for (final root in candidates ?? pythonRuntimeCandidates()) {
    final host = File('$root/host/desktop_host.py');
    if (!host.existsSync()) continue;
    for (final exe in [
      '$root/python.exe',
      '$root/bin/python3',
      '$root/python3',
      '$root/python',
    ]) {
      if (File(exe).existsSync()) {
        return PythonRuntimeLocation(exe, host.path, true);
      }
    }
  }
  // 开发兜底：系统 Python + 仓库共享源码（CANDY_PYTHON_HOST 指定
  // desktop_host.py 路径）。正式包不应走到这里，缺内置运行时
  // 应明确报错重装，而不是悄悄用系统环境（依赖版本不可控）。
  final devHost = Platform.environment['CANDY_PYTHON_HOST'] ?? '';
  if (devHost.isNotEmpty && File(devHost).existsSync()) {
    return PythonRuntimeLocation(
      Platform.isWindows ? 'python' : 'python3',
      devHost,
      false,
    );
  }
  return null;
}

/// PC 子进程宿主客户端：单进程复用、请求 id 配对、崩溃自动重启
/// 一次、单次调用超时杀进程（爬虫死循环不能拖住 App）。
class DesktopPythonSpiderHost {
  DesktopPythonSpiderHost({PythonRuntimeLocation? location})
    : _location = location;

  PythonRuntimeLocation? _location;
  Process? _process;
  StreamSubscription<String>? _stdoutSub;
  final _pending = <int, Completer<Object?>>{};
  var _nextId = 1;
  Future<void>? _starting;

  bool get available => (_location ??= locatePythonRuntime()) != null;
  bool get bundled => _location?.bundled ?? false;

  Future<void> _ensureStarted() {
    if (_process != null) return Future.value();
    return _starting ??= _start().whenComplete(() => _starting = null);
  }

  Future<void> _start() async {
    final location = _location ??= locatePythonRuntime();
    if (location == null) {
      throw PythonSpiderHostFailure(
        tr('本机缺少内置 Python 运行时，请重装应用后重试'),
      );
    }
    final Process process;
    try {
      process = await Process.start(
        location.executable,
        ['-u', location.hostScript],
        environment: {
          ...Platform.environment,
          'PYTHONUTF8': '1',
          'PYTHONDONTWRITEBYTECODE': '1',
        },
      );
    } catch (_) {
      throw PythonSpiderHostFailure(tr('内置 Python 运行时启动失败，请重装应用后重试'));
    }
    _process = process;
    final ready = Completer<void>();
    _stdoutSub = process.stdout
        .transform(utf8.decoder)
        .transform(const LineSplitter())
        .listen(
          (line) {
            final decoded = _tryJson(line);
            if (decoded is! Map) return;
            final id = decoded['id'];
            if (id == 0) {
              if (!ready.isCompleted) ready.complete();
              return;
            }
            final completer = _pending.remove(id);
            if (completer == null || completer.isCompleted) return;
            if (decoded['ok'] == true) {
              completer.complete(decoded['result']);
            } else {
              completer.completeError(
                PythonSpiderHostFailure(
                  decoded['error']?.toString() ?? tr('Python 爬虫执行失败'),
                ),
              );
            }
          },
          onDone: () => _onProcessGone(process),
          onError: (_) => _onProcessGone(process),
        );
    // 爬虫 print 与堆栈走 stderr，只留最近输出供排查，不进 UI。
    process.stderr.transform(utf8.decoder).listen((_) {}, onError: (_) {});
    unawaited(process.exitCode.then((_) => _onProcessGone(process)));
    await ready.future.timeout(
      const Duration(seconds: 20),
      onTimeout: () {
        _kill(process);
        throw PythonSpiderHostFailure(tr('内置 Python 运行时启动超时，请重装应用后重试'));
      },
    );
  }

  void _onProcessGone(Process process) {
    if (!identical(_process, process)) return;
    _process = null;
    unawaited(_stdoutSub?.cancel());
    _stdoutSub = null;
    final pending = _pending.values.toList();
    _pending.clear();
    for (final completer in pending) {
      if (!completer.isCompleted) {
        completer.completeError(
          PythonSpiderHostFailure(tr('Python 运行时已退出，请重试')),
        );
      }
    }
  }

  void _kill(Process process) {
    try {
      process.kill(ProcessSignal.sigkill);
    } catch (_) {}
    _onProcessGone(process);
  }

  Future<Object?> request(
    String op, {
    String scriptPath = '',
    String ext = '',
    String method = '',
    List<Object?> args = const [],
    String siteKey = '',
    Duration timeout = const Duration(seconds: 60),
  }) async {
    await _ensureStarted();
    final process = _process;
    if (process == null) {
      throw PythonSpiderHostFailure(tr('Python 运行时已退出，请重试'));
    }
    final id = _nextId++;
    final completer = Completer<Object?>();
    _pending[id] = completer;
    process.stdin.writeln(
      jsonEncode({
        'id': id,
        'op': op,
        'scriptPath': scriptPath,
        'ext': ext,
        'method': method,
        'args': args,
        'siteKey': siteKey,
      }),
    );
    try {
      await process.stdin.flush();
    } catch (_) {
      _pending.remove(id);
      _kill(process);
      throw PythonSpiderHostFailure(tr('Python 运行时已退出，请重试'));
    }
    return completer.future.timeout(
      timeout,
      onTimeout: () {
        _pending.remove(id);
        // 超时多半是爬虫死循环/长网络等待：杀进程，下次调用重启，
        // 不让一个站拖死整个 Python 通道。
        _kill(process);
        throw PythonSpiderHostFailure(tr('Python 爬虫执行超时，已跳过该站点'));
      },
    );
  }

  Future<void> validate(String scriptPath) async {
    await request('validate', scriptPath: scriptPath);
  }

  /// 返回爬虫原始 JSON 字符串（与安卓通道 call 同契约）。
  Future<String> call(
    String scriptPath, {
    required String ext,
    required String method,
    required List<Object?> args,
    String siteKey = '',
  }) async {
    final result = await request(
      'call',
      scriptPath: scriptPath,
      ext: ext,
      method: method,
      args: args,
      siteKey: siteKey,
    );
    return result?.toString() ?? '';
  }

  Future<void> dispose() async {
    final process = _process;
    if (process == null) return;
    try {
      await request('dispose', timeout: const Duration(seconds: 5));
    } catch (_) {}
    _kill(process);
  }
}

Object? _tryJson(String text) {
  try {
    return jsonDecode(text);
  } catch (_) {
    return null;
  }
}
