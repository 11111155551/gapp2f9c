import argparse
import os
import platform
import re
import shlex
import shutil
import subprocess
import sys
import zipfile
from pathlib import Path

from app_build import app, prepare_bundled_modules

root = Path(__file__).resolve().parents[1]


def run(arguments, **kwargs):
    subprocess.run(arguments, cwd=kwargs.pop('cwd', root), check=True, **kwargs)


def validate_unsigned_application(application):
    executable = application / 'Runner'
    if not executable.is_file() or not os.access(executable, os.X_OK):
        raise SystemExit('iOS 包缺少可执行的 Runner。')
    run(['xcrun', 'lipo', str(executable), '-verify_arch', 'arm64'])
    if (application / 'embedded.mobileprovision').exists():
        raise SystemExit('未签名 iOS 包不应包含 provisioning profile。')
    signature = subprocess.run(['codesign', '-d', str(application)],
                               capture_output=True, text=True)
    if signature.returncode == 0 or 'not signed at all' not in signature.stderr:
        raise SystemExit('Runner.app 未通过无签名检查：' + signature.stderr)


def validate_package(package, prefix):
    with zipfile.ZipFile(package) as archive:
        for name in [prefix + '/Runner', prefix + '/Info.plist']:
            if name not in archive.namelist() or archive.getinfo(name).file_size == 0:
                raise SystemExit('iOS 压缩包缺少必要文件：' + name)
        mpv_path = prefix + '/Frameworks/Mpv.framework/Mpv'
        if mpv_path not in archive.namelist() or b'guoapp-ios-pixelbuffer' not in archive.read(mpv_path):
            raise SystemExit('iOS 压缩包缺少 VideoToolbox 原始帧后端。')
        corrupt = archive.testzip()
        if corrupt:
            raise SystemExit('iOS 压缩包损坏：' + corrupt)


def prepare_python_runtime():
    """pod install 前准备内嵌 CPython 运行时：

    1. 下载解包官方 Python.xcframework 到 ios/PythonRuntime/（podspec 引用）；
    2. 组装 app_packages（共享源码 + 纯 Python wheel）到 native/build/ios/python/。

    标准库与 lib-dynload 扩展模块由官方 Run Script 在 Xcode 构建时处理；
    app_packages 的拷贝落点见 docs/python-ios-embed.md。
    """
    run([sys.executable, str(root / 'scripts' / 'fetch_python_ios_framework.py')])
    run([sys.executable, str(root / 'scripts' / 'build_python_ios_runtime.py'),
         '--out', str(root / 'native' / 'build' / 'ios' / 'python')])


def copy_app_packages(application):
    """把组装好的 app_packages（共享爬虫源码 + 纯 Python wheel）拷进 Runner.app。

    标准库与 lib-dynload 由 Xcode 的「Process Python libraries」阶段安装到
    bundle python/lib/python3.15；这里只补纯 Python 内容（无 .so）。
    产物来自 prepare_python_runtime() 组装的 native/build/ios/python/app_packages。
    """
    source = root / 'native' / 'build' / 'ios' / 'python' / 'app_packages'
    if not source.is_dir():
        raise SystemExit('iOS 内嵌 Python 的 app_packages 产物不存在：' + str(source))
    target = application / 'app_packages'
    if target.exists():
        shutil.rmtree(target)
    shutil.copytree(source, target)


# 标准库内真机运行时用不到、且纯 Python 爬虫层不依赖的目录（首版只删零风险项）。
# test 为标准库测试套件；__pycache__ 为字节码缓存（运行时按需内存编译，不落地）；
# idlelib 为 IDLE 编辑器 GUI。其余 GUI/CLI 模块（tkinter/ensurepip/pydoc_data 等）
# 待真机验证无碍后再扩。
_PY_TRIM_DIRS = ("test", "idlelib")


def trim_python_bundle(application):
    """打包前剔除内嵌 Python 运行时里真机用不到的部分，压缩包体积。"""
    py = application / 'python' / 'lib' / 'python3.15'
    if not py.is_dir():
        return
    removed = 0
    for name in _PY_TRIM_DIRS:
        target = py / name
        if target.is_dir():
            shutil.rmtree(target)
            removed += 1
    for cache in py.rglob('__pycache__'):
        if cache.is_dir():
            shutil.rmtree(cache)
            removed += 1
    print(f'python bundle 裁剪：移除 {removed} 个测试/缓存/IDLE 目录', flush=True)


def process_app_package_dylibs(application):
    """把 app_packages 内三方 C 扩展 .so 转成独立 framework 并 adhoc 签名。

    背景：Xcode Run Script 的 install_python/process_dylibs 在编译期执行，
    而 app_packages 是编译结束后由 copy_app_packages 才拷进 bundle 的，
    那时标准库 .so 已被转换，三方 .so 却扫不到、留在裸 .so 状态。iOS 只允许
    加载 Frameworks 目录下签名的动态库，裸 .so 真机 dlopen 会被拒，故在此补跑
    官方 utils.sh 的 process_dylibs，复用同一套 framework/.fwork/.origin 规则。
    框架未下载（纯 P1、无 C 扩展）时直接跳过。
    """
    framework_rel = "PythonRuntime/Python.xcframework"
    utils = root / 'ios' / framework_rel / 'build' / 'utils.sh'
    if not utils.is_file():
        return
    env = os.environ.copy()
    env.update({
        "PROJECT_DIR": str(root / 'ios'),
        "CODESIGNING_FOLDER_PATH": str(application),
        "PLATFORM_FAMILY_NAME": "iOS",
        # 未签包构建 identity 为空，兜底 adhoc（-），与 Xcode Run Script 一致。
        "EXPANDED_CODE_SIGN_IDENTITY": "-",
        "EXPANDED_CODE_SIGN_IDENTITY_NAME": "adhoc",
        "PRODUCT_BUNDLE_IDENTIFIER": app.bundle_identifier,
        "OTHER_CODE_SIGN_FLAGS": "",
    })
    script = (
        f'source "{utils}"\n'
        f'process_dylibs "{framework_rel}" app_packages\n'
    )
    subprocess.run(["/bin/sh", "-c", script], env=env, check=True)


def write_app_config():
    display = app.display_name
    config = root / 'ios' / 'Flutter' / 'AppVariant.xcconfig'
    config.write_text(f'PRODUCT_BUNDLE_IDENTIFIER = {app.bundle_identifier}\n'
                      f'APP_DISPLAY_NAME = {display}\n', encoding='utf-8')


def build_core(simulator=False, bundles=()):
    if platform.system() != 'Darwin':
        raise SystemExit('iOS 构建需要 macOS 和完整 Xcode。')
    prepare_bundled_modules(bundles)
    go = shutil.which('go')
    if not go:
        raise SystemExit('请安装 Go 1.24.1 或更新版本。')
    environment = os.environ.copy()
    environment.setdefault('GOPROXY', 'https://goproxy.cn,direct')
    environment.setdefault('GOSUMDB', 'off')
    environment['CGO_ENABLED'] = '1'
    environment['GOTOOLCHAIN'] = os.environ.get('GOTOOLCHAIN', 'auto')
    slices = [('iphoneos', 'arm64', 'arm64-apple-ios15.5')]
    if simulator:
        slices.extend([
            ('iphonesimulator', 'arm64', 'arm64-apple-ios15.5-simulator'),
            ('iphonesimulator', 'amd64', 'x86_64-apple-ios15.5-simulator'),
        ])
    libraries = []
    for sdk, architecture, triple in slices:
        sdk_path = subprocess.check_output(['xcrun', '--sdk', sdk, '--show-sdk-path'], text=True).strip()
        compiler = subprocess.check_output(['xcrun', '--sdk', sdk, '--find', 'clang'], text=True).strip()
        directory = root / 'native' / 'build' / 'ios' / f'{sdk}-{architecture}'
        headers = directory / 'Headers'
        headers.mkdir(parents=True, exist_ok=True)
        output = directory / 'libDuanjuCore.a'
        flags = shlex.join(['-isysroot', sdk_path, '-target', triple])
        build_env = environment | {
            'GOOS': 'ios', 'GOARCH': architecture, 'CC': compiler,
            'CGO_CFLAGS': flags, 'CGO_LDFLAGS': flags,
        }
        run([go, 'build', '-trimpath', '-buildmode=c-archive', *app.go_arguments,
             '-o', str(output), './bridge'], cwd=root / 'native', env=build_env)
        shutil.copy2(output.with_suffix('.h'), headers / 'DuanjuCore.h')
        libraries.append((sdk, output, headers))
    arguments = ['xcodebuild', '-create-xcframework']
    device = libraries[0]
    arguments.extend(['-library', str(device[1]), '-headers', str(device[2])])
    if simulator:
        universal = root / 'native' / 'build' / 'ios' / 'simulator-universal'
        universal.mkdir(parents=True, exist_ok=True)
        archive = universal / 'libDuanjuCore.a'
        run(['xcrun', 'lipo', '-create', str(libraries[1][1]), str(libraries[2][1]), '-output', str(archive)])
        arguments.extend(['-library', str(archive), '-headers', str(libraries[1][2])])
    framework = root / 'ios' / 'DuanjuCore' / 'DuanjuCore.xcframework'
    if framework.exists():
        shutil.rmtree(framework)
    run(arguments + ['-output', str(framework)])


def main():
    parser = argparse.ArgumentParser(description='构建 iOS 核心和应用')
    parser.add_argument('--core-only', action='store_true')
    parser.add_argument('--simulator', action='store_true', help='额外生成模拟器核心；不启动模拟器')
    parser.add_argument('--export-options', type=Path, help='使用自己的 Xcode 签名配置导出 IPA')
    parser.add_argument('--bundle', action='append', default=[], help='内置模块目录，可多次指定；也可用逗号分隔写在环境变量 BUNDLED_MODULES 里')
    options = parser.parse_args()
    write_app_config()
    build_core(options.simulator, options.bundle)
    if options.core_only:
        return
    flutter = shutil.which('flutter')
    if not flutter or not shutil.which('pod'):
        raise SystemExit('请安装 Flutter 和 CocoaPods。')
    run([flutter, 'pub', 'get'])
    run([sys.executable, str(root / 'native/darwin_mpv/build.py'), '--platform', 'ios'])
    prepare_python_runtime()
    if options.simulator:
        run([sys.executable, str(root / 'native/darwin_mpv/build.py'),
             '--platform', 'iossimulator', '--arch', 'universal'])
    run(['pod', 'install'], cwd=root / 'ios')
    output = root / 'dist' / 'ios'
    output.mkdir(parents=True, exist_ok=True)
    version = re.search(r'^version:\s*(\S+)', (root / 'pubspec.yaml').read_text(), re.MULTILINE).group(1)
    package_version = version + app.package_version_suffix
    flutter_arguments = list(app.flutter_arguments)
    build_number = os.environ.get('PACKAGE_BUILD_NUMBER', '').strip()
    if build_number:
        if not build_number.isdigit():
            raise SystemExit('PACKAGE_BUILD_NUMBER 必须是数字。')
        flutter_arguments.append('--build-number=' + build_number)
    artifacts = []
    if options.export_options:
        config = options.export_options.expanduser().resolve()
        if not config.is_file():
            raise SystemExit('ExportOptions.plist 不存在。')
        run([flutter, 'build', 'ipa', '--release', '--no-pub', '--export-options-plist', str(config), *flutter_arguments])
        for package in (root / 'build' / 'ios' / 'ipa').glob('*.ipa'):
            destination = output / f'{app.slug}-{package_version}-ios.ipa'
            validate_package(package, 'Payload/Runner.app')
            shutil.copy2(package, destination)
            artifacts.append(destination)
    else:
        # 快路径：老镜像上 --no-codesign 能直接出包。新镜像会补一刀
        # 「需要 Development Team」的校验并判失败，但那时 Xcode 其实已经
        # 编译完了，产物就躺在 build/ios/iphoneos 下。产物在就直接用，
        # 不在（或压根没编译）才交给 xcodebuild 重编一遍，签名整套关掉。
        application = root / 'build' / 'ios' / 'iphoneos' / 'Runner.app'
        fallback = False
        try:
            run([flutter, 'build', 'ios', '--release', '--no-codesign', '--no-pub', *flutter_arguments])
        except subprocess.CalledProcessError:
            print('flutter build ios 未通过，改用 xcodebuild 直接编译。')
            fallback = True
        if fallback or not (application / 'Runner').is_file():
            # 不再回退 flutter --config-only：新镜像上它同样会踩签名校验并
            # 判失败，直接由 xcodebuild 整套关闭签名编译。
            derived = root / 'build' / 'ios_dd'
            run(['xcodebuild',
                 '-workspace', 'Runner.xcworkspace',
                 '-scheme', 'Runner',
                 '-configuration', 'Release',
                 '-sdk', 'iphoneos',
                 '-destination', 'generic/platform=iOS',
                 '-derivedDataPath', str(derived),
                 'CODE_SIGN_STYLE=Manual',
                 'CODE_SIGNING_ALLOWED=NO',
                 'CODE_SIGNING_REQUIRED=NO',
                 'CODE_SIGN_IDENTITY=',
                 'EXPANDED_CODE_SIGN_IDENTITY=',
                 'build'], cwd=root / 'ios')
            application = derived / 'Build' / 'Products' / 'Release-iphoneos' / 'Runner.app'
        copy_app_packages(application)
        process_app_package_dylibs(application)
        trim_python_bundle(application)
        validate_unsigned_application(application)
        symbols = subprocess.check_output(['xcrun', 'nm', '-gU', str(application / 'Runner')], text=True)
        for symbol in ['_DuanjuRequest', '_DuanjuFree']:
            if symbol not in symbols:
                raise SystemExit('iOS 包缺少 FFI 入口：' + symbol)
        payload = output / 'Payload'
        if payload.exists():
            shutil.rmtree(payload)
        payload.mkdir(parents=True)
        shutil.copytree(application, payload / application.name, symlinks=True)
        ipa = output / f'{app.slug}-{package_version}-ios-unsigned.ipa'
        if ipa.exists():
            ipa.unlink()
        run(['ditto', '-c', '-k', '--sequesterRsrc', '--keepParent', str(payload), str(ipa)])
        validate_package(ipa, 'Payload/Runner.app')
        shutil.rmtree(payload)
        artifacts.append(ipa)
    if not artifacts:
        raise SystemExit('未生成 iOS 安装包。')
    for artifact in artifacts:
        print(artifact)


if __name__ == '__main__':
    main()
