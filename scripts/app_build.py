import json
import os
import re
import shutil
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
BUNDLED_DIRECTORY = ROOT / 'native' / 'core' / 'bundled'
MODULE_FILES = ('manifest.json', 'main.js')
ENVIRONMENT_DEFINES = [
    'PROJECT_URL',
    'TELEGRAM_GROUP_URL',
    'TELEGRAM_CHANNEL_URL',
    'BUILD_CHANNEL',
]


class AppBuild:
    slug = 'guoapp'
    display_name = '糖果'

    @property
    def bundle_identifier(self):
        return os.environ.get('PACKAGE_NAME', '').strip() or 'com.guoapp.app'

    @property
    def package_version_suffix(self):
        return os.environ.get('PACKAGE_VERSION_SUFFIX', '').strip()

    @property
    def base_build_number(self):
        # pubspec 的 +构建号显式注入 Dart（GUOAPP_BASE_BUILD），更新比较
        # 与展示直接用它，不再从各平台 buildNumber 反推编码——Android 旧
        # split 前缀、iOS 预发布 base*1000+日序在构建号过 1000 后都会
        # 回绕/歧义。解析不到明确失败，不静默注入 0。
        text = (ROOT / 'pubspec.yaml').read_text(encoding='utf-8')
        match = re.search(r'^version:\s*[\w.-]+\+(\d+)\s*$', text, re.MULTILINE)
        if not match:
            raise SystemExit('pubspec.yaml 的 version 缺少数字构建号（如 2.4.0+188）。')
        return int(match.group(1))

    @property
    def flutter_arguments(self):
        arguments = [f'--dart-define=GUOAPP_BASE_BUILD={self.base_build_number}']
        for name in ENVIRONMENT_DEFINES:
            value = os.environ.get(name, '').strip()
            if value:
                arguments.append(f'--dart-define={name}={value}')
        return arguments

    @property
    def go_arguments(self):
        # with_utls：sing-box 的 Reality/VLESS uTLS 指纹实现只在该 tag 下编入，
        # 不带 tag 会退化成空 stub，Reality 握手直接失败。
        return ['-tags=with_utls', '-ldflags=' + self.linker_flags]

    @property
    def linker_flags(self):
        flags = '-s -w'
        update_server = os.environ.get('UPDATE_SERVER_URL', '').strip()
        if update_server:
            flags += ' -X duanjuapp/native/core.nativeUpdateServer=' + update_server
        module_update_server = os.environ.get('MODULE_UPDATE_URL', '').strip()
        if module_update_server:
            flags += ' -X duanjuapp/native/core.nativeModuleUpdateServer=' + module_update_server
        module_public_key = os.environ.get('MODULE_UPDATE_PUBLIC_KEY', '').strip()
        if module_public_key:
            flags += ' -X duanjuapp/native/core.nativeModuleUpdatePublicKey=' + module_public_key
        project = os.environ.get('PROJECT_URL', '').strip()
        if project:
            flags += ' -X duanjuapp/native/core.nativeProjectURL=' + project
        flavor = os.environ.get('GUOAPP_FLAVOR', '').strip()
        if flavor == 'tv':
            flags += ' -X duanjuapp/native/core.nativeAppSlug=guoapp-tv'
        return flags


app = AppBuild()


def prepare_bundled_modules(extra=()):
    BUNDLED_DIRECTORY.mkdir(parents=True, exist_ok=True)
    for child in BUNDLED_DIRECTORY.iterdir():
        if child.name != '.gitkeep':
            if child.is_dir():
                shutil.rmtree(child)
            else:
                child.unlink()
    selected = []
    # 默认内置 bundled-modules/ 目录下全部模块（带 manifest.json 即纳入）；
    # 环境变量 BUNDLED_MODULES 与 extra 作为额外追加，保持向后兼容。
    default_dir = ROOT / 'bundled-modules'
    if default_dir.is_dir():
        for child in sorted(default_dir.iterdir()):
            if child.is_dir() and (child / 'manifest.json').is_file():
                selected.append(str(child))
    for item in [*os.environ.get('BUNDLED_MODULES', '').split(','), *extra]:
        if item.strip():
            selected.append(item.strip())
    # 按路径去重，避免环境变量重复列出默认模块时拷两遍（归一化绝对路径再比对）。
    seen = set()
    for item in selected:
        item = item.strip()
        if not item:
            continue
        source = Path(item)
        if not source.is_absolute():
            source = ROOT / source
        key = str(source.resolve())
        if key in seen:
            continue
        seen.add(key)
        missing = [name for name in MODULE_FILES if not (source / name).is_file()]
        if missing:
            raise SystemExit(f'内置模块 {source} 缺少 {"、".join(missing)}')
        manifest = json.loads((source / 'manifest.json').read_text(encoding='utf-8'))
        target = BUNDLED_DIRECTORY / manifest['id']
        target.mkdir(exist_ok=True)
        for name in MODULE_FILES:
            shutil.copy2(source / name, target / name)
        print(f'内置模块：{manifest["id"]} {manifest.get("version", "")}', flush=True)
