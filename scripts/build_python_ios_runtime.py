#!/usr/bin/env python3
"""组装 iOS 内嵌 CPython 的 **app_packages** 目录（bundle 内纯 Python 内容）。

⚠️ 与 build_python_runtime.py（PC 独立解释器 + 子进程）不同：
iOS 沙箱不能 fork/exec 子进程，解释器来自下载接入的官方 Python.xcframework
（见 scripts/fetch_python_ios_framework.py），本脚本只组装标准库旁的纯 Python
内容：共享爬虫源码 + 纯 Python 依赖 wheel。

产物 `<out>/app_packages/`：
  spider_runner.py            爬虫运行器（与安卓/桌面同一份）
  base/                       Spider 基类 / htmlParser
  jsonpath.py cachetools.py ujson.py
  site-packages/              pip --target 纯 Python wheel（py3-none-any）
  runtime-manifest.json

运行环境：macos CI runner（需 Python 3 与 pip）。Linux 云主机无法跑 iOS 构建。

C 扩展（pycryptodome / lxml）默认开启编译；`IOS_BUILD_C_EXT=0` 可关。
`build_python_ios_c_ext.py` 在 macos 交叉编 .so 入 site-packages，再由官方
Run Script `process_dylibs` 转独立 framework 并签名。编译失败降级为纯 P1，
不阻断主出包。
"""

import argparse
import json
import os
import shutil
import subprocess
import sys

REPO = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
SHARED = os.path.join(REPO, "android", "shared", "python-spider")

# 嵌入解释器版本（对齐接入的官方 Python.xcframework 3.15.2）。
# 仅用于 pip --python-version 约束与 manifest；纯 Python wheel 不绑小版本。
PY_VERSION = "3.15"

# P1 纯 Python 包：wheel 标签 py3-none-any，可 --target 直接装进 iOS，无 C 编译。
# requests 的传递依赖（urllib3/certifi/idna/charset-normalizer）由 pip 自动解析。
# 清单与安卓 build.gradle.kts / build_python_runtime.py 对齐，剔除其中的 C 扩展。
PURE_PYTHON_DEPS = [
    "requests",
    "beautifulsoup4",
    "json5",
]

# P2 第三方 C 扩展：必须在 macos 上按 arm64-apple-ios 交叉编译成 .so，
# 再经官方 process_dylibs 转 framework 签名。默认编译 pycryptodome；
# ``IOS_BUILD_C_EXT=0`` 关闭，``IOS_C_EXT_PACKAGES`` 覆盖清单。
# 顺序：pycryptodome（自包含，先）→ lxml（连带 pyquery/cssselect/cssutils，
# 需先编 libxml2/libxslt，后置，脚本仍 NotImplemented，不要加入清单）。
# lxml 就绪前 HTML 解析用 bs4 + 正则兜底。

# 随包拷贝的共享源码（desktop_host.py 是 PC 子进程外壳，iOS 不用）。
SHARED_FILES = ["spider_runner.py", "jsonpath.py", "cachetools.py", "ujson.py"]
SHARED_DIRS = ["base"]


def copy_shared(app_packages: str) -> None:
    for name in SHARED_FILES:
        shutil.copy2(os.path.join(SHARED, name), os.path.join(app_packages, name))
    for dirname in SHARED_DIRS:
        src = os.path.join(SHARED, dirname)
        dst = os.path.join(app_packages, dirname)
        if os.path.exists(dst):
            shutil.rmtree(dst)
        shutil.copytree(src, dst)


def install_pure_python(site_packages: str) -> None:
    """纯 Python 包只下 py3-none-any wheel，不编译。

    嵌入解释器 ABI 与构建机不同，不能跑目标解释器 pip；
    用 --target + --platform py3-none-any 跨平台取 wheel。
    """
    os.makedirs(site_packages, exist_ok=True)
    subprocess.run(
        [sys.executable, "-m", "pip", "install", "--no-cache-dir",
         "--disable-pip-version-check", "--upgrade",
         "--target", site_packages,
         "--platform", "py3-none-any",
         "--implementation", "py",
         "--abi", "none",
         "--python-version", PY_VERSION,
         "--only-binary=:all:", *PURE_PYTHON_DEPS],
        check=True,
    )
    # iOS 无 shell 入口：删掉 pip 落的 bin/ 脚本与 __pycache__（不落地 .pyc）。
    for junk in ["bin"]:
        path = os.path.join(site_packages, junk)
        if os.path.isdir(path):
            shutil.rmtree(path)
    for root, dirs, _files in os.walk(site_packages):
        for dirname in list(dirs):
            if dirname == "__pycache__":
                shutil.rmtree(os.path.join(root, dirname))
                dirs.remove(dirname)


def install_c_ext(site_packages: str) -> dict:
    """交叉编译 C 扩展进 site-packages（P2，#100）。

    默认开启；``IOS_BUILD_C_EXT=0`` 显式关闭。该脚本只能在 macOS + Xcode
    上跑，Linux 仓库侧会直接报错。清单可经 ``IOS_C_EXT_PACKAGES`` 覆盖
    （默认 pycryptodome；lxml 尚未实现，不要加入）。

    容错降级：C 扩展编译失败只记录到 manifest，不抛断主出包流程，
    保证 P1 纯 Python 包仍能产出。
    """
    if os.environ.get("IOS_BUILD_C_EXT", "1") == "0":
        return {"built": [], "failed": [], "skipped": "IOS_BUILD_C_EXT=0"}

    packages = os.environ.get("IOS_C_EXT_PACKAGES", "pycryptodome")
    pkg_list = [p.strip() for p in packages.split(",") if p.strip()]
    script = os.path.join(REPO, "scripts", "build_python_ios_c_ext.py")
    framework = os.path.join(REPO, "ios", "PythonRuntime", "Python.xcframework")
    try:
        subprocess.run(
            [sys.executable, script, "--framework", framework,
             "--out", site_packages, "--packages", packages],
            check=True,
        )
        return {"built": pkg_list, "failed": []}
    except (Exception, SystemExit) as exc:  # 降级为纯 P1，不阻断出包
        print(f"[warn] C 扩展编译失败，降级为纯 P1 包：{exc}", flush=True)
        return {"built": [], "failed": pkg_list, "error": str(exc)}


def _patch_pycryptodome_raw_api(site_packages: str) -> None:
    """适配 iOS framework 打包：原生库目录里只剩 .fwork 占位。

    pycryptodome 默认按 .so 后缀 ``os.path.isfile`` 直查目录再 CDLL/dlopen；
    ``process_dylibs`` 把 .so 转成 framework 后，目录内无 .so，isfile 失败。
    改写 ``load_pycryptodome_raw_lib``：把 .so 后缀替换为 .fwork 找占位，
    读占位文本取 framework 二进制相对 bundle 根路径，拼绝对路径加载。
    """
    raw_api = os.path.join(site_packages, "Crypto", "Util", "_raw_api.py")
    if not os.path.isfile(raw_api):
        return
    with open(raw_api, "r", encoding="utf-8") as fh:
        lines = fh.readlines()

    start = next(
        (i for i, ln in enumerate(lines)
         if ln.startswith("def load_pycryptodome_raw_lib(")),
        None,
    )
    if start is None:
        print("[warn] 未找到 load_pycryptodome_raw_lib，跳过 fwork 适配 patch", flush=True)
        return
    end = next(
        (i for i in range(start + 1, len(lines))
         if lines[i].startswith("def ")),
        len(lines),
    )

    new_func = (
        'def load_pycryptodome_raw_lib(name: str, cdecl: str) -> Any:\n'
        '    """Load a shared library and return a handle to it.\n'
        '\n'
        '    iOS: 原生库被打包成独立 framework，包目录内只留 .fwork 占位（占位\n'
        '    文本指向 Frameworks 下的 framework 二进制）。除常规 .so 后缀外，\n'
        '    把 .so 后缀替换为 .fwork 再找占位；命中后解析 framework 二进制\n'
        '    绝对路径加载。\n'
        '    """\n'
        '\n'
        '    split = name.split(".")\n'
        '    dir_comps, basename = split[:-1], split[-1]\n'
        '    attempts = []\n'
        '    candidates = [basename + ext for ext in extension_suffixes]\n'
        '    candidates += [c.replace(".so", ".fwork") for c in candidates]\n'
        '    for filename in candidates:\n'
        '        try:\n'
        '            full_name = pycryptodome_filename(dir_comps, filename)\n'
        '            if not os.path.isfile(full_name):\n'
        '                attempts.append("Not found \'%s\'" % filename)\n'
        '                continue\n'
        '            if filename.endswith(".fwork"):\n'
        '                with open(full_name, "r", encoding="utf-8") as fh:\n'
        '                    framework_binary = fh.read().strip()\n'
        '                bundle_root = os.path.dirname(sys.executable)\n'
        '                full_name = os.path.join(bundle_root, framework_binary)\n'
        '            return load_lib(full_name, cdecl)\n'
        '        except OSError as exp:\n'
        '            attempts.append("Cannot load \'%s\': %s" % (filename, str(exp)))\n'
        '    raise OSError("Cannot load native module \'%s\': %s" % (name, ", ".join(attempts)))\n'
    )
    lines[start:end] = [new_func]

    with open(raw_api, "w", encoding="utf-8") as fh:
        fh.writelines(lines)
    print("patch: pycryptodome _raw_api 适配 iOS .fwork 占位", flush=True)


def build(out_dir: str) -> str:
    app_packages = os.path.join(out_dir, "app_packages")
    if os.path.exists(app_packages):
        shutil.rmtree(app_packages)
    site_packages = os.path.join(app_packages, "site-packages")
    os.makedirs(site_packages, exist_ok=True)

    copy_shared(app_packages)
    install_pure_python(site_packages)
    c_extensions = install_c_ext(site_packages)
    _patch_pycryptodome_raw_api(site_packages)

    manifest = {
        "python": PY_VERSION,
        "platform": "ios-arm64",
        "pure_python": PURE_PYTHON_DEPS,
        "c_extensions": c_extensions,
        "note": "解释器来自 Python.xcframework；C 扩展由 build_python_ios_c_ext.py 交叉编译。",
    }
    with open(os.path.join(app_packages, "runtime-manifest.json"), "w") as fh:
        json.dump(manifest, fh, ensure_ascii=False, indent=2)
    print("done", app_packages)
    return app_packages


def main() -> None:
    parser = argparse.ArgumentParser()
    parser.add_argument("--out", required=True, help="产物父目录")
    args = parser.parse_args()
    os.makedirs(args.out, exist_ok=True)
    build(args.out)


if __name__ == "__main__":
    main()
