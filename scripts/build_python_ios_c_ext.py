#!/usr/bin/env python3
"""iOS arm64 C 扩展交叉编译（P2，#100）。

⚠️ 只能在 macOS + Xcode CI runner 上运行；Linux 仓库侧无法编译/验证。

产出：编出的 `.so` 与纯 Python `.py` 落到 `app_packages/site-packages`，
由 Xcode Run Script 的官方 `process_dylibs` 递归扫描，转独立 framework
（`.fwork` 占位 + `.origin` 回指）并签名——本脚本不负责打包/签名。

开关：`build_python_ios_runtime.py` 在环境变量 `IOS_BUILD_C_EXT=1` 时调用本脚本；
默认关闭，不影响现有 P1 纯 Python 包出包。

阶段：
  - pycryptodome：自包含 C 代码，无系统库依赖（优先）。
  - lxml：硬依赖 libxml2/libxslt，需先交叉编这两个静态库，暂未实现（TODO）。

未决（需 macOS 编译日志校准，本机 Linux 无法预判）：
  - runner Python 3.12 跑 setuptools、编译 3.15 头、链接 3.15 libpython 的 ABI 兼容；
  - setuptools 交叉编译的平台标签、.so 后缀、framework `-F` 路径、架构源选择；
  - pycryptodome `compiler_opt` 的 CPU 特性探测按本机编译设计，交叉场景需适配。
"""

import argparse
import json
import os
import shutil
import subprocess
import sys
import tarfile
import tempfile
import urllib.request

REPO = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))

# 对齐接入的官方 Python.xcframework 版本（fetch_python_ios_framework.py）。
PY_VERSION = "3.15"
PY_SHORT = "3.15"
# 部署目标对齐框架 sysconfig 实测基线 13.0（官方 lib-dynload 同基线）；
# 低版本构建的 .so 可在更高版本系统运行。
DEPLOYMENT_TARGET = "13.0"

# 固定版本，避免 CI 拉到不兼容的新版。版本号随安卓/PC 清单对齐后更新。
# 注：4.8.0 的 sdist 在 PyPI CDN 上 404（Incorrect project bucket），暂用 4.7.0。
PYCRYPTODOME_VERSION = "4.7.0"
PYCRYPTODOME_PROJECT = "pycryptodome"

# lxml 及其依赖静态库版本（libxml2/libxslt 版本对齐 lxml 自带 patch 表）。
LXML_VERSION = "6.2.1"
LXML_PROJECT = "lxml"
LIBXML2_VERSION = "2.15.4"
LIBXSLT_VERSION = "1.1.43"

# iOS 内嵌解释器识别的扩展后缀（对齐官方 lib-dynload / importlib 后缀表）。
# 交叉编译产物默认带构建机 Python 版本后缀（如 .cpython-312-darwin.so），
# 不在真机 loader 后缀表内，需统一改名对齐到本后缀。
IOS_EXT_SUFFIX = f".cpython-{PY_SHORT.replace('.', '')}-iphoneos.so"


def _align_ext_suffix(root: str) -> int:
    """把目录内所有 .so 统一改名为 IOS_EXT_SUFFIX，返回改名数量。"""
    renamed = 0
    for dirpath, _dirnames, files in os.walk(root):
        for name in files:
            if not name.endswith(".so"):
                continue
            stem = name[:-3]
            # 去掉已有的 cpython/abi3/darwin 等版本标签，保留模块名。
            for tag in (".cpython", ".abi3", ".abi3t"):
                if tag in stem:
                    stem = stem[: stem.index(tag)]
            new_name = stem + IOS_EXT_SUFFIX
            old_path = os.path.join(dirpath, name)
            new_path = os.path.join(dirpath, new_name)
            if old_path != new_path:
                os.rename(old_path, new_path)
                renamed += 1
    return renamed


def resolve_sdist_url(project: str, version: str) -> str:
    """从 PyPI JSON API 取指定版本的 sdist 下载地址（避免硬编码 CDN hash 失效）。"""
    api = f"https://pypi.org/pypi/{project}/{version}/json"
    with urllib.request.urlopen(api, timeout=30) as resp:
        meta = json.load(resp)
    for item in meta.get("urls", []):
        if item.get("packagetype") == "sdist":
            return item["url"]
    raise SystemExit(f"PyPI 未找到 {project} {version} 的 sdist")


def _run(cmd, cwd=None, env=None, check=True):
    print("$ " + " ".join(cmd), flush=True)
    proc = subprocess.run(cmd, cwd=cwd, env=env, capture_output=True, text=True)
    if proc.stdout:
        print(proc.stdout, flush=True)
    if proc.stderr:
        print(proc.stderr, flush=True)
    if check and proc.returncode != 0:
        raise SystemExit(f"命令失败（{proc.returncode}）：{cmd}")
    return proc


def resolve_framework(framework_dir: str, slice_name: str) -> dict:
    """定位框架内交叉编译所需的头/库/stub/框架目录。"""
    slice_dir = os.path.join(framework_dir, slice_name)
    if not os.path.isdir(slice_dir):
        raise SystemExit(f"框架切片目录不存在：{slice_dir}")

    include_candidates = [
        os.path.join(slice_dir, "include", f"python{PY_SHORT}"),
        os.path.join(slice_dir, "Python.framework", "Headers"),
    ]
    include_dir = next((p for p in include_candidates if os.path.isdir(p)), None)
    if not include_dir:
        raise SystemExit("找不到 Python 头文件目录（include/python3.15 或 Headers）")

    return {
        "slice_dir": slice_dir,
        "stub_bin": os.path.join(slice_dir, "bin"),
        "include_dir": include_dir,
        "libpython": os.path.join(slice_dir, "lib-arm64", "libpython3.15.dylib"),
        # Python.framework 本体；链接时 -F 指向其父目录 slice_dir（见 framework_parent）。
        "framework_dir": os.path.join(slice_dir, "Python.framework"),
        # clang `-framework Python` 要求 -F 指向 framework 所在目录（父目录），
        # 即 .../ios-arm64/，这样才会解析到 .../ios-arm64/Python.framework/Python。
        # 之前误把 -F 指到 framework 内部，导致链接报 `framework 'Python' not found`。
        "framework_parent": slice_dir,
    }


def cross_env(fw: dict) -> dict:
    """构造交叉编译环境变量（取值对齐官方框架 sysconfigdata 实测）。

    框架 stub 包装脚本：`xcrun --sdk iphoneos${IOS_SDK_VERSION} clang
    -target arm64-apple-ios${IPHONEOS_DEPLOYMENT_TARGET} "$@"`。
    -target / -isysroot 由 stub + xcrun 自带，这里不再重复注入，避免双 sdk 冲突。
    """
    env = os.environ.copy()
    # 1. stub 工具链优先进 PATH（官方文档 7.1.5：避免 xcrun 路径含空格被切分）。
    env["PATH"] = fw["stub_bin"] + os.pathsep + env["PATH"]

    common = [
        f"-I {fw['include_dir']}",
        "-fPIC",
        f"-mios-version-min={DEPLOYMENT_TARGET}",
    ]
    env["CC"] = "arm64-apple-ios-clang"
    env["CFLAGS"] = " ".join(common)
    env["CPPFLAGS"] = f"-I {fw['include_dir']}"
    # 链接动态库：-F 指向 Python.framework 父目录（framework_parent），-framework Python；
    # LIBPYTHON=''（嵌入式不链 libpython 进模块），MODLIBS=-lm 补数学库。
    shared = (
        f"arm64-apple-ios-clang -dynamiclib "
        f"-F {fw['framework_parent']} -framework Python "
        f"-lm -mios-version-min={DEPLOYMENT_TARGET}"
    )
    env["LDSHARED"] = shared
    env["BLDSHARED"] = shared
    env["LDFLAGS"] = f"-mios-version-min={DEPLOYMENT_TARGET} -F {fw['framework_parent']} -lm"
    env["EXT_SUFFIX"] = f".cpython-{PY_SHORT.replace('.', '')}-iphoneos.so"
    env["IPHONEOS_DEPLOYMENT_TARGET"] = DEPLOYMENT_TARGET
    # 交叉编译不跑构建机原生探测；关闭 setuptools 构建隔离以复用本环境。
    env["PYTHONNOUSERSITE"] = "1"
    return env


def _strip_pycache(root: str) -> None:
    for dirpath, dirnames, _files in os.walk(root):
        for name in list(dirnames):
            if name == "__pycache__":
                shutil.rmtree(os.path.join(dirpath, name))
                dirnames.remove(name)


def _strip_compile_sources(root: str) -> int:
    """剔除 Cython/编译中间产物源码（.c/.pyx/.pxi/.pxd）。

    真机运行时只加载纯 Python 层（.py）与已交叉编译好的扩展（.so/.fwork），
    这些 sdist 自带的 C 源码与接口定义文件不参与加载，可直接从包内删除。
    """
    src_ext = (".c", ".pyx", ".pxi", ".pxd", ".pxi.in")
    removed = 0
    for dirpath, _dirnames, files in os.walk(root):
        for name in list(files):
            if name.endswith(src_ext):
                os.remove(os.path.join(dirpath, name))
                removed += 1
    print(f"编译源码剔除：{removed} 个", flush=True)
    return removed


def build_pycryptodome(site_packages: str, env: dict, work: str) -> None:
    """下载 sdist → 交叉编译扩展 → 纯 Python 与 .so 落入 site-packages。"""
    src_dir = os.path.join(work, "pycryptodome")
    os.makedirs(src_dir, exist_ok=True)

    tar_path = os.path.join(work, "pycryptodome.tar.gz")
    sdist_url = resolve_sdist_url(PYCRYPTODOME_PROJECT, PYCRYPTODOME_VERSION)
    print("下载 pycryptodome sdist：", sdist_url, flush=True)
    urllib.request.urlretrieve(sdist_url, tar_path)
    with tarfile.open(tar_path, "r:gz") as archive:
        archive.extractall(src_dir)
    unpacked = next(
        name for name in os.listdir(src_dir) if os.path.isdir(os.path.join(src_dir, name))
    )
    src_root = os.path.join(src_dir, unpacked)

    # CI 构建 Python（3.12）未预装 setuptools/wheel，setup.py 直接
    # ModuleNotFoundError；编译前先补齐构建工具链。
    _run(
        [sys.executable, "-m", "pip", "install", "--no-cache-dir",
         "--disable-pip-version-check", "setuptools", "wheel"],
        env=env,
    )

    # 交叉环境下编译扩展（inplace：.so 落到 lib/Crypto/...）。
    # 注：setuptools 能否完整采用上面注入的 LDSHARED/EXT_SUFFIX，需 macOS 编译日志校准。
    _run(
        [sys.executable, "setup.py", "build_ext", "--inplace", "--plat-name", "ios-arm64"],
        cwd=src_root,
        env=env,
    )

    # 纯 Python 包目录为 lib/Crypto（setup.py: package_dir={"": "lib"}）。
    lib_crypto = os.path.join(src_root, "lib", "Crypto")
    if not os.path.isdir(lib_crypto):
        raise SystemExit(f"未找到 pycryptodome 纯 Python 目录：{lib_crypto}")

    dst_crypto = os.path.join(site_packages, "Crypto")
    if os.path.exists(dst_crypto):
        shutil.rmtree(dst_crypto)
    shutil.copytree(lib_crypto, dst_crypto)

    # 去掉自测模块（嵌入包不携带测试密钥/证书）与字节码缓存。
    selftest = os.path.join(dst_crypto, "SelfTest")
    if os.path.isdir(selftest):
        shutil.rmtree(selftest)
    _strip_pycache(dst_crypto)

    so_count = sum(1 for _r, _d, fs in os.walk(dst_crypto) for f in fs if f.endswith(".so"))
    print(f"pycryptodome 落包完成：Crypto/ 下 {so_count} 个 .so", flush=True)


def _sdk_path() -> str:
    """iPhoneOS SDK 路径（CMake 交叉编译 sysroot）。"""
    proc = subprocess.run(
        ["xcrun", "--sdk", "iphoneos", "--show-sdk-path"],
        capture_output=True, text=True, check=True)
    return proc.stdout.strip()


def _download_extract(url: str, work: str, name: str) -> str:
    """下载 tar.gz 并解包到 work/name，返回源码根目录。"""
    src_dir = os.path.join(work, name)
    os.makedirs(src_dir, exist_ok=True)
    archive = os.path.join(work, name + ".tar.gz")
    print("下载源码：", url, flush=True)
    urllib.request.urlretrieve(url, archive)
    with tarfile.open(archive, "r:gz") as archive_obj:
        archive_obj.extractall(src_dir)
    unpacked = next(
        n for n in os.listdir(src_dir) if os.path.isdir(os.path.join(src_dir, n)))
    return os.path.join(src_dir, unpacked)


def _cmake_build(src: str, prefix: str, opts: list, env: dict) -> None:
    """CMake 配置 + 编译一个 iOS arm64 静态库，安装到 prefix。"""
    build = os.path.join(prefix, "build")
    os.makedirs(build, exist_ok=True)
    sdk = _sdk_path()
    base = [
        "cmake", "-S", src, "-B", build,
        "-DCMAKE_BUILD_TYPE=Release",
        "-DCMAKE_SYSTEM_NAME=iOS",
        "-DCMAKE_OSX_ARCHITECTURES=arm64",
        f"-DCMAKE_OSX_SYSROOT={sdk}",
        f"-DCMAKE_OSX_DEPLOYMENT_TARGET={DEPLOYMENT_TARGET}",
        "-DCMAKE_C_COMPILER=arm64-apple-ios-clang",
        "-DCMAKE_CXX_COMPILER=arm64-apple-ios-clang++",
        f"-DCMAKE_INSTALL_PREFIX={prefix}",
        "-DBUILD_SHARED_LIBS=OFF",
    ]
    _run(base + opts, env=env)
    _run(["cmake", "--build", build, "--parallel"], env=env)
    _run(["cmake", "--install", build], env=env)


def _write_libxml2_cmake_config(xml2_prefix: str) -> None:
    """手写 LibXml2Config.cmake 供 libxslt ``find_package(LibXml2 CONFIG)``。

    libxml2 2.15 的 CMake 只 ``install(TARGETS ... EXPORT)``，没有
    ``install(EXPORT)``，不产出自带 config 包；libxslt 强制
    ``find_package(LibXml2 CONFIG REQUIRED)`` 会找不到，故在此按
    自编静态库路径生成一份导入 target 的 config。
    """
    import_cmake_dir = os.path.join(xml2_prefix, "lib", "cmake", "LibXml2")
    os.makedirs(import_cmake_dir, exist_ok=True)
    xml2_a = os.path.join(xml2_prefix, "lib", "libxml2.a")
    xml2_inc = os.path.join(xml2_prefix, "include", "libxml2")
    config = (
        "# Auto-generated by build_python_ios_c_ext.py.\n"
        "# libxml2 CMake does not install an EXPORT package config; this\n"
        "# hand-written config lets libxslt find_package(LibXml2 CONFIG).\n"
        "add_library(LibXml2::LibXml2 STATIC IMPORTED)\n"
        "set_target_properties(LibXml2::LibXml2 PROPERTIES\n"
        f"    IMPORTED_LOCATION \"{xml2_a}\"\n"
        f"    INTERFACE_INCLUDE_DIRECTORIES \"{xml2_inc}\"\n"
        "    INTERFACE_LINK_LIBRARIES \"iconv;pthread;dl\")\n"
    )
    with open(os.path.join(import_cmake_dir, "LibXml2Config.cmake"), "w") as fh:
        fh.write(config)


def build_dep_static_libs(env: dict, work: str) -> tuple:
    """交叉编 libxml2 / libxslt / libexslt 静态库（arm64-apple-ios）。

    返回 ``(include_dirs, library_dirs, binaries)``：
      - include_dirs：xml2 / xslt 头文件搜索目录
      - library_dirs：静态库目录
      - binaries：需 extra_objects 链入的 ``.a`` 全路径（xml2 / xslt / exslt）

    链路（lxml 静态模式 extra_objects 全走 .a，系统 -lxml2 不进链接）：
      1. libxml2 2.15.4 静态库：关 Python/programs/tests/docs/zlib/icu，
         iconv 链 iOS 系统 libiconv，线程走 pthread。
      2. libxslt 1.1.43 + libexslt 静态库：CMAKE_PREFIX_PATH 指 libxml2
         前缀找其 CMake config；关 crypto/modules/python/programs/
         tests/debugger/profiler。

    ⚠️ 本机 Linux 无 SDK/CMake iOS 工具链，以下命令需在 macos runner 按
    首轮日志迭代：FindIconv 在 iOS 上的定位、libxml2 config 被 libxslt
    找到、静态库符号导出/链接。
    """
    dep = os.path.join(work, "dep")
    xml2_prefix = os.path.join(dep, "xml2")
    xslt_prefix = os.path.join(dep, "xslt")

    # 1. libxml2 静态库。
    xml2_url = (
        "https://github.com/GNOME/libxml2/archive/refs/tags/"
        f"v{LIBXML2_VERSION}.tar.gz")
    xml2_src = _download_extract(xml2_url, dep, "libxml2")
    xml2_opts = [
        "-DLIBXML2_WITH_PYTHON=OFF",
        "-DLIBXML2_WITH_PROGRAMS=OFF",
        "-DLIBXML2_WITH_TESTS=OFF",
        "-DLIBXML2_WITH_DOCS=OFF",
        "-DLIBXML2_WITH_ZLIB=OFF",
        "-DLIBXML2_WITH_ICU=OFF",
        "-DLIBXML2_WITH_MODULES=OFF",
        "-DLIBXML2_WITH_ICONV=ON",
        "-DLIBXML2_WITH_THREADS=ON",
    ]
    _cmake_build(xml2_src, xml2_prefix, xml2_opts, env)
    # libxml2 不导出自带 config，手写一份供 libxslt find_package(LibXml2 CONFIG)。
    _write_libxml2_cmake_config(xml2_prefix)

    # 2. libxslt/libexslt 静态库（链上一步的 libxml2）。
    xslt_url = (
        "https://github.com/GNOME/libxslt/archive/refs/tags/"
        f"v{LIBXSLT_VERSION}.tar.gz")
    xslt_src = _download_extract(xslt_url, dep, "libxslt")
    xslt_opts = [
        f"-DCMAKE_PREFIX_PATH={xml2_prefix}",
        # 显式指到手写 LibXml2Config.cmake 目录，绕过 prefix 标准子目录搜索
        # （首轮 find_package(LibXml2 CONFIG) 未命中 lib/cmake/LibXml2）。
        f"-DLibXml2_DIR={xml2_prefix}/lib/cmake/LibXml2",
        "-DLIBXSLT_WITH_PYTHON=OFF",
        "-DLIBXSLT_WITH_PROGRAMS=OFF",
        "-DLIBXSLT_WITH_TESTS=OFF",
        "-DLIBXSLT_WITH_CRYPTO=OFF",
        "-DLIBXSLT_WITH_MODULES=OFF",
        "-DLIBXSLT_WITH_DEBUGGER=OFF",
        # profiler 必须开：lxml etree.c 无条件引用 xsltGetProfileInformation
        # （xsltutils.h 内 #ifdef WITH_PROFILER 守卫）；关 profiler 会让该
        # 声明被排除，编译报 implicit-function-declaration。
        "-DLIBXSLT_WITH_PROFILER=ON",
        "-DLIBXSLT_WITH_THREADS=ON",
    ]
    _cmake_build(xslt_src, xslt_prefix, xslt_opts, env)

    # 3. 收集头与静态库。
    include_dirs = [
        os.path.join(xml2_prefix, "include", "libxml2"),
        os.path.join(xslt_prefix, "include"),
        os.path.join(xslt_prefix, "include", "libxslt"),
        os.path.join(xslt_prefix, "include", "libexslt"),
    ]
    library_dirs = [
        os.path.join(xml2_prefix, "lib"),
        os.path.join(xslt_prefix, "lib"),
    ]
    binaries = [
        os.path.join(xml2_prefix, "lib", "libxml2.a"),
        os.path.join(xslt_prefix, "lib", "libxslt.a"),
        os.path.join(xslt_prefix, "lib", "libexslt.a"),
    ]
    for archive in binaries:
        if not os.path.isfile(archive):
            raise SystemExit(f"dep 静态库未产出：{archive}")
    return include_dirs, library_dirs, binaries


def _patch_lxml_setupinfo(src_root: str) -> None:
    """去掉 lxml 链接阶段追加的 host macOS SDK ``-isysroot``。

    setupinfo.py 124 行：``_ldflags = ['-isysroot', get_xcode_isysroot()] if
    sys.platform == 'darwin' else None``。交叉编译时 stub 自带 iPhoneOS
    sysroot，再追加 host macOS SDK 会让 libSystem/libz 取 Catalyst SDK，
    链接报平台不符。改为 ``_ldflags = None``。
    """
    info_path = os.path.join(src_root, "setupinfo.py")
    with open(info_path, "r", encoding="utf-8") as fh:
        text = fh.read()
    old = "_ldflags = ['-isysroot', get_xcode_isysroot()] if sys.platform == 'darwin' else None"
    new = "_ldflags = ['-liconv']  # iOS 交叉编译：补 iconv（libxml2.a 引用）；不追加 host macOS sysroot"
    if old in text:
        text = text.replace(old, new)
        with open(info_path, "w", encoding="utf-8") as fh:
            fh.write(text)
        print("patch: lxml setupinfo 关闭 host macOS -isysroot，补 -liconv", flush=True)


def build_lxml(site_packages: str, env: dict, work: str) -> None:
    """编 lxml C 扩展并落包到 site-packages。

    lxml sdist 自带 Cython 生成的 ``src/lxml/*.c``（无需 Cython），走 ``--static``
    外部静态库模式：不调 lxml 自带的 macOS 编库（``--static-deps``/STATICBUILD），
    改用 ``build_dep_static_libs`` 交叉编好的 libxml2/libxslt 静态库，经
    ``LXML_STATIC_BINARIES`` 以 extra_objects 链入。

    命令方向（macos/CI 校准）::

        python setup.py build_ext --inplace --static --without-cython \
            --plat-name ios-arm64

    环境变量：
      - LXML_STATIC_INCLUDE_DIRS / LXML_STATIC_LIBRARY_DIRS / LXML_STATIC_BINARIES
      - WITHOUT_CYTHON=1（用预生成 .c，避免 CI 缺 Cython）
    """
    # 1. 依赖静态库（未就绪会在此抛 NotImplementedError）。
    inc_dirs, lib_dirs, binaries = build_dep_static_libs(env, work)

    # 2. 下载解包 lxml sdist。
    src_dir = os.path.join(work, "lxml")
    os.makedirs(src_dir, exist_ok=True)
    tar_path = os.path.join(work, "lxml.tar.gz")
    sdist_url = resolve_sdist_url(LXML_PROJECT, LXML_VERSION)
    print("下载 lxml sdist：", sdist_url, flush=True)
    urllib.request.urlretrieve(sdist_url, tar_path)
    with tarfile.open(tar_path, "r:gz") as archive:
        archive.extractall(src_dir)
    unpacked = next(
        name for name in os.listdir(src_dir) if os.path.isdir(os.path.join(src_dir, name))
    )
    src_root = os.path.join(src_dir, unpacked)

    # 交叉编译 patch：lxml setupinfo 默认给链接命令追加 host macOS SDK 的
    # `-isysroot $(xcrun --show-sdk-path)`，会把 libSystem/libz 解析到 macOS
    # Catalyst SDK，与 iOS 目标冲突（ld: building for 'iOS', but linking in
    # dylib built for macOS）。iOS stub 已自带 iPhoneOS sysroot，这里把该
    # host sysroot 追加关掉，`_ldflags=None`。
    _patch_lxml_setupinfo(src_root)

    # 3. 静态模式环境变量（外部提供 libxml2/libxslt，不触发自带编库）。
    lxml_env = dict(env)
    lxml_env["LXML_STATIC_INCLUDE_DIRS"] = os.pathsep.join(inc_dirs)
    lxml_env["LXML_STATIC_LIBRARY_DIRS"] = os.pathsep.join(lib_dirs)
    lxml_env["LXML_STATIC_BINARIES"] = os.pathsep.join(binaries)
    lxml_env["WITHOUT_CYTHON"] = "1"

    _run(
        [sys.executable, "setup.py", "build_ext", "--inplace",
         "--static", "--without-cython", "--plat-name", "ios-arm64"],
        cwd=src_root,
        env=lxml_env,
    )

    # 4. 落包：src/lxml -> site-packages/lxml。
    src_lxml = os.path.join(src_root, "src", "lxml")
    if not os.path.isdir(src_lxml):
        raise SystemExit(f"未找到 lxml 源码目录：{src_lxml}")
    dst_lxml = os.path.join(site_packages, "lxml")
    if os.path.exists(dst_lxml):
        shutil.rmtree(dst_lxml)
    shutil.copytree(src_lxml, dst_lxml)

    # 对齐扩展后缀到真机 loader 表（产物默认 .cpython-312-darwin.so）。
    renamed = _align_ext_suffix(dst_lxml)
    print(f"lxml 扩展后缀对齐：改名 {renamed} 个 .so", flush=True)

    # 去掉测试模块与字节码缓存。
    tests = os.path.join(dst_lxml, "tests")
    if os.path.isdir(tests):
        shutil.rmtree(tests)
    _strip_pycache(dst_lxml)
    _strip_compile_sources(dst_lxml)

    so_count = sum(1 for _r, _d, fs in os.walk(dst_lxml) for f in fs if f.endswith(".so"))
    print(f"lxml 落包完成：lxml/ 下 {so_count} 个 .so", flush=True)


BUILDERS = {
    "pycryptodome": build_pycryptodome,
    "lxml": build_lxml,
}


def main() -> None:
    parser = argparse.ArgumentParser(description="iOS arm64 C 扩展交叉编译")
    parser.add_argument("--framework", default=os.path.join(REPO, "ios", "PythonRuntime", "Python.xcframework"))
    parser.add_argument("--out", required=True, help="site-packages 输出目录")
    parser.add_argument("--slice", default="ios-arm64")
    parser.add_argument("--packages", default="pycryptodome",
                        help="逗号分隔：pycryptodome,lxml")
    args = parser.parse_args()

    if platform_is_linux():
        raise SystemExit("iOS C 扩展只能在 macOS + Xcode 上交叉编译；当前为 Linux。")

    fw = resolve_framework(args.framework, args.slice)
    env = cross_env(fw)

    os.makedirs(args.out, exist_ok=True)
    with tempfile.TemporaryDirectory(prefix="ios-cext-") as work:
        for pkg in [p.strip() for p in args.packages.split(",") if p.strip()]:
            builder = BUILDERS.get(pkg)
            if builder is None:
                raise SystemExit(f"未知 C 扩展：{pkg}")
            builder(args.out, env, work)

    manifest = {
        "python": PY_VERSION,
        "platform": "ios-arm64",
        "built_extensions": [p.strip() for p in args.packages.split(",") if p.strip()],
    }
    with open(os.path.join(args.out, "c-extensions-manifest.json"), "w") as fh:
        json.dump(manifest, fh, ensure_ascii=False, indent=2)
    print("done", args.out)


def platform_is_linux() -> bool:
    return sys.platform.startswith("linux")


if __name__ == "__main__":
    main()
