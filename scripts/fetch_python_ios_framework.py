#!/usr/bin/env python3
"""下载并解包官方 CPython iOS XCFramework 到 ios/PythonRuntime/。

iOS 嵌入式解释器使用官方发布的现成框架（不自己从源码编译 CPython）。
框架内含：动态 Python.framework（真机 arm64 + 模拟器胖二进制）、完整
Headers、标准库 lib/python3.15、lib-dynload 扩展模块（含 _ssl、_ctypes）。

产物：
  ios/PythonRuntime/Python.xcframework/
  ios/PythonRuntime/PythonRuntime.podspec   （入库，引用上面的框架）

运行环境：macos CI runner（tar / curl / python3）。
产物 Python.xcframework 体积大且可重新下载，不入库（见 .gitignore）。
"""

import os
import shutil
import subprocess
import sys
import tarfile
import tempfile
import urllib.request

REPO = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
RUNTIME_DIR = os.path.join(REPO, "ios", "PythonRuntime")
FRAMEWORK_DIR = os.path.join(RUNTIME_DIR, "Python.xcframework")

PY_VERSION = "3.15.2"
ARCHIVE = f"python-{PY_VERSION}-iOS-XCframework.tar.gz"

# 先国内镜像（GitHub/python.org 直连在 CI 国外机上通常也通，这里双保险）。
SOURCES = [
    f"https://registry.npmmirror.com/-/binary/python/{PY_VERSION}/{ARCHIVE}",
    f"https://www.python.org/ftp/python/{PY_VERSION}/{ARCHIVE}",
]


def already_present() -> bool:
    binary = os.path.join(FRAMEWORK_DIR, "ios-arm64",
                           "Python.framework", "Python")
    return os.path.isfile(binary)


def download(target_tar: str) -> str:
    last_error: Exception | None = None
    for url in SOURCES:
        try:
            print(f"下载 Python iOS 框架：{url}")
            urllib.request.urlretrieve(url, target_tar)
            if os.path.getsize(target_tar) > 10_000_000:
                return target_tar
            last_error = RuntimeError("下载产物过小，疑似错误页")
        except Exception as exc:  # noqa: BLE001 - 多源兜底
            last_error = exc
            print(f"  来源失败：{exc}")
    raise SystemExit(f"所有来源均下载失败：{last_error}")


def unpack(tar_path: str) -> None:
    if os.path.exists(FRAMEWORK_DIR):
        shutil.rmtree(FRAMEWORK_DIR)
    os.makedirs(RUNTIME_DIR, exist_ok=True)
    with tarfile.open(tar_path, "r:gz") as archive:
        archive.extractall(RUNTIME_DIR)
    if not os.path.isdir(FRAMEWORK_DIR):
        raise SystemExit("解包后未找到 Python.xcframework 目录")


def main() -> None:
    if already_present():
        print("Python.xcframework 已存在，跳过下载。")
        return
    os.makedirs(RUNTIME_DIR, exist_ok=True)
    with tempfile.NamedTemporaryFile(suffix=".tar.gz", delete=False) as tmp:
        tar_path = tmp.name
    try:
        download(tar_path)
        unpack(tar_path)
    finally:
        os.unlink(tar_path)
    print("done", FRAMEWORK_DIR)


if __name__ == "__main__":
    main()
