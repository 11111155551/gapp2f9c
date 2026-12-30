import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:url_launcher/url_launcher.dart';

import '../../app_build.dart';
import '../../app_device.dart';
import '../../app_language.dart';
import '../../app_update.dart';
import '../../core_bridge.dart';
import '../../crash_reporter.dart';
import '../../webview_proxy.dart';
import '../../download_preferences.dart';
import '../../follow_notifications.dart';
import '../../boss_key.dart';
import '../../local_store.dart';
import '../../media_controls.dart';
import '../../models.dart';
import '../../playback_preferences.dart';
import '../../playback_skip.dart';
import '../../resource_settings.dart';
import '../../resource_settings_editor.dart';
import '../../window_on_top.dart';
import '../app_scope.dart';
import '../player/custom_speed_slider.dart';
import '../player/danmaku_settings.dart';
import '../player/direct_play_page.dart';
import '../update_prompt.dart';
import '../users/users_view.dart';
import '../widgets/focus_ring.dart';
import '../widgets/form_text_field.dart';
import '../v3/v3_tokens.dart';
import '../widgets/group_card.dart';
import 'appearance_settings.dart';
import 'backup_actions.dart';
import 'diagnostics_view.dart';
import 'diary_view.dart';
import 'login_verify_view.dart';
import 'mihomo_settings.dart';
import 'proxy_agent_card.dart';
import 'settings_rows.dart';
import 'player_bindings_settings.dart';
import 'storage_view.dart';

/// 分组按使用频率排：播放/外观/弹幕/下载在前，备份与站源相关居中，
/// 低频与危险项（代理、控制、用户、重置）收进后面与「高级」。
/// 双主题共用同一套设置，界面风格在外观里切换，两主题不各设一份。
enum SettingsGroup {
  playback('播放', Icons.play_arrow_rounded, Color(0xFFFF375F)),
  appearance('外观', Icons.palette_rounded, Color(0xFFFF9500)),
  danmaku('弹幕', Icons.subtitles_rounded, Color(0xFF64D2FF)),
  download('下载', Icons.download_rounded, Color(0xFF0A84FF)),
  backup('备份', Icons.backup_rounded, Color(0xFFBF5AF2)),
  storage('存储', Icons.folder_rounded, Color(0xFFFFD60A)),
  proxy('网络与代理', Icons.language_rounded, Color(0xFF64D2FF)),
  login('登录与验证', Icons.verified_user_rounded, Color(0xFF34C759)),
  bindings('控制', Icons.keyboard_rounded, Color(0xFF5E5CE6)),
  users('用户', Icons.manage_accounts_rounded, Color(0xFFFF6482)),
  advanced('高级', Icons.tune_rounded, Color(0xFF8E8E93)),
  about('关于', Icons.info_rounded, Color(0xFF8E8E93));

  const SettingsGroup(this._label, this.icon, this.color);
  final String _label;
  String get label => tr(_label);
  final IconData icon;

  /// 分组彩色圆图标色（手机列表与分栏左栏共用）。
  final Color color;

  bool visibleFor({required bool television}) => switch (this) {
    bindings => desktopPlatform && !television,
    _ => true,
  };
}

/// 设置搜索索引：标题 + 常用别名 -> 所在分组。点结果直达分组，
/// 解决「设置错了不知道在哪改」。新增设置项时在这里补一行。
typedef SettingsSearchEntry = ({
  String title,
  String keywords,
  SettingsGroup group,
});

List<SettingsSearchEntry> get settingsSearchIndex => [
  (title: tr('默认倍速'), keywords: '倍速 速度 speed', group: SettingsGroup.playback),
  (title: tr('默认画质'), keywords: '画质 清晰度 分辨率', group: SettingsGroup.playback),
  (title: tr('播放失败时'), keywords: '换线 换站 失败 自动', group: SettingsGroup.playback),
  (title: tr('自动播放下一集'), keywords: '连播 下一集', group: SettingsGroup.playback),
  (title: tr('看完自动推荐'), keywords: '推荐 无限流 看完', group: SettingsGroup.playback),
  (title: tr('预加载下一集'), keywords: '预载 缓冲 卡顿', group: SettingsGroup.playback),
  (title: tr('片头跳过'), keywords: '片头 片尾 跳过', group: SettingsGroup.playback),
  (
    title: tr('播放内核'),
    keywords: '内核 exoplayer mpv 解码 黑屏 没画面',
    group: SettingsGroup.playback,
  ),
  (title: tr('解码方式'), keywords: '解码 硬解 软解 黑屏', group: SettingsGroup.playback),
  (
    title: tr('后台播放'),
    keywords: '后台 听剧 锁屏 小窗 画中画',
    group: SettingsGroup.playback,
  ),
  (
    title: tr('点开剧集直接播放（不进入详情页）'),
    keywords: '详情页 全季 相关季 直接播放 跳过详情 directPlay',
    group: SettingsGroup.playback,
  ),
  (
    title: tr('界面风格'),
    keywords: '主题 短剧之家 原版 风格 双主题',
    group: SettingsGroup.appearance,
  ),
  (title: tr('主题模式'), keywords: '深色 浅色 夜间 黑暗', group: SettingsGroup.appearance),
  (
    title: tr('语言'),
    keywords: '语言 中文 英文 language',
    group: SettingsGroup.appearance,
  ),
  (
    title: tr('界面模式'),
    keywords: '电视 手机 平板 窗口 模式',
    group: SettingsGroup.appearance,
  ),
  (title: tr('模糊封面'), keywords: '模糊 封面 眼睛 隐私', group: SettingsGroup.appearance),
  (
    title: tr('TMDB 每周趋势'),
    keywords: 'tmdb 趋势 评分 key',
    group: SettingsGroup.appearance,
  ),
  (
    title: tr('显示弹幕'),
    keywords: '弹幕 字号 颜色 屏蔽词 透明度',
    group: SettingsGroup.danmaku,
  ),
  (
    title: tr('同时下载数量'),
    keywords: '下载 并发 数量 导出 vip',
    group: SettingsGroup.download,
  ),
  (
    title: tr('清理缓存'),
    keywords: '缓存 存储 目录 删除全部数据 空间',
    group: SettingsGroup.storage,
  ),
  (title: tr('代理地址'), keywords: '代理 proxy 连接方式 网络', group: SettingsGroup.proxy),
  (
    title: tr('代理内核 mihomo'),
    keywords: 'mihomo clash 内核 订阅 节点 测速 代理 proxy',
    group: SettingsGroup.proxy,
  ),
  (
    title: tr('登录与验证'),
    keywords: '登录 login 验证 captcha 人机验证 cloudflare cf_clearance cookie 浏览器',
    group: SettingsGroup.login,
  ),
  (
    title: tr('老板键'),
    keywords: '老板键 键位 快捷键 小窗贴边',
    group: SettingsGroup.bindings,
  ),
  (title: tr('追剧更新提醒'), keywords: '通知 提醒 追剧 新集 新季', group: SettingsGroup.about),
  (
    title: tr('诊断'),
    keywords: '诊断 日志 崩溃 闪退 播放诊断 diagnostic log crash',
    group: SettingsGroup.about,
  ),
  (
    title: tr('导出与恢复备份'),
    keywords: '备份 导出 恢复 导入 还原',
    group: SettingsGroup.backup,
  ),
  (
    title: tr('下载目录'),
    keywords: '下载目录 存储位置 迁移目录 空间',
    group: SettingsGroup.storage,
  ),
  (
    title: tr('删除全部数据'),
    keywords: '删除全部 清空 抹掉 注销数据',
    group: SettingsGroup.storage,
  ),
  (
    title: tr('用户与密码'),
    keywords: '用户 账号 密码 管理员 访客 权限 锁定',
    group: SettingsGroup.users,
  ),
  (
    title: tr('翻译站源内容'),
    keywords: '翻译 语言模型 字幕',
    group: SettingsGroup.appearance,
  ),
  (
    title: tr('重置设置'),
    keywords: '重置 恢复默认 还原 设置错了',
    group: SettingsGroup.advanced,
  ),
  // 以下与各分组实际设置项一一对应，新增设置项时同步补索引，
  // 避免搜得到分组却找不到项、或项在却搜不到。
  (title: tr('长按倍速'), keywords: '长按 倍速 按住', group: SettingsGroup.playback),
  (title: tr('音量增强'), keywords: '音量 声音 200% 破音', group: SettingsGroup.playback),
  (title: tr('片尾跳过'), keywords: '片尾 跳过 自动下一集', group: SettingsGroup.playback),
  (
    title: tr('本地 / 网址播放'),
    keywords: '本地文件 网址直链 m3u8 mp4',
    group: SettingsGroup.playback,
  ),
  (title: tr('预开下一集'), keywords: '预开 预载 下一集', group: SettingsGroup.playback),
  (
    title: tr('过滤 HLS 插播广告'),
    keywords: '广告 hls 插播 过滤',
    group: SettingsGroup.playback,
  ),
  (
    title: tr('横屏视频也使用竖屏样式'),
    keywords: '横屏 竖屏 样式',
    group: SettingsGroup.playback,
  ),
  (
    title: tr('双击快退/快进'),
    keywords: '双击 快退 快进 手势',
    group: SettingsGroup.playback,
  ),
  (
    title: tr('滑动调节亮度/音量'),
    keywords: '滑动 亮度 音量 手势',
    group: SettingsGroup.playback,
  ),
  (
    title: tr('上下滑动切换剧集'),
    keywords: '滑动 切换剧集 手势',
    group: SettingsGroup.playback,
  ),
  (title: tr('全屏显示时间'), keywords: '全屏 时间 时钟', group: SettingsGroup.playback),
  (title: tr('全屏显示网速'), keywords: '全屏 网速 速度', group: SettingsGroup.playback),
  (title: tr('窗口置顶'), keywords: '置顶 窗口 小窗', group: SettingsGroup.playback),
  (
    title: tr('纯黑深色模式'),
    keywords: '纯黑 深色 oled',
    group: SettingsGroup.appearance,
  ),
  (
    title: tr('跟随系统取色'),
    keywords: '取色 系统颜色 主题色',
    group: SettingsGroup.appearance,
  ),
  (
    title: tr('发现页显示横幅卡片'),
    keywords: '发现页 横幅 hero',
    group: SettingsGroup.appearance,
  ),
  (
    title: tr('在主页导航显示历史'),
    keywords: '主页 导航 历史 观看记录',
    group: SettingsGroup.appearance,
  ),
  (
    title: tr('搜索用字母键盘'),
    keywords: '键盘 拼音 字母 搜索',
    group: SettingsGroup.appearance,
  ),
  (
    title: tr('默认包含 VIP 集'),
    keywords: 'vip 下载 会员集',
    group: SettingsGroup.download,
  ),
  (title: tr('下载时同时缓存弹幕'), keywords: '下载 弹幕 缓存', group: SettingsGroup.download),
  (
    title: tr('按站源分类保存'),
    keywords: '下载 分类 站源 目录',
    group: SettingsGroup.download,
  ),
  (title: tr('下载完成后自动导出'), keywords: '下载 导出 自动', group: SettingsGroup.download),
  (title: tr('连接方式'), keywords: '连接 代理 直连 自动 网络', group: SettingsGroup.proxy),
  (title: tr('检查更新'), keywords: '更新 版本 升级', group: SettingsGroup.about),
  (title: tr('启动时检查更新'), keywords: '更新 启动 提示 版本', group: SettingsGroup.about),
  (title: tr('红果模块自动更新'), keywords: '红果 模块 更新 热更新', group: SettingsGroup.about),
  (title: tr('匿名使用统计'), keywords: '统计 匿名 隐私 使用人数', group: SettingsGroup.about),
  (title: tr('崩溃上报'), keywords: '崩溃 上报 闪退 堆栈', group: SettingsGroup.about),
  (
    title: tr('兼容渲染模式'),
    keywords: '渲染 impeller skia 没画面 黑屏',
    group: SettingsGroup.playback,
  ),
  (
    title: tr('在主页显示模糊封面按钮'),
    keywords: '模糊封面 眼睛 按钮 主页',
    group: SettingsGroup.appearance,
  ),
  (
    title: tr('模糊所有界面的封面'),
    keywords: '模糊封面 全部界面 隐私',
    group: SettingsGroup.appearance,
  ),
  (
    title: tr('开屏自动模糊封面'),
    keywords: '开屏 自动 模糊封面',
    group: SettingsGroup.appearance,
  ),
  (title: tr('启用老板键'), keywords: '老板键 开关 快捷键', group: SettingsGroup.bindings),
  (title: tr('小窗贴边隐藏'), keywords: '小窗 贴边 隐藏 边缘', group: SettingsGroup.bindings),
  (title: tr('贴边自动暂停'), keywords: '贴边 自动暂停 小窗', group: SettingsGroup.bindings),
  (
    title: tr('字号'),
    keywords: '弹幕 字号 大小 透明度 描边 阴影 滚动速度',
    group: SettingsGroup.danmaku,
  ),
  (title: tr('链接诊断'), keywords: '链接诊断 坏链 仓库 接口 测速', group: SettingsGroup.about),
  (title: tr('崩溃记录'), keywords: '崩溃 闪退 记录 日志', group: SettingsGroup.about),
  (
    title: tr('竖屏自动隐藏播控'),
    keywords: '竖屏 播控 自动隐藏 状态栏',
    group: SettingsGroup.playback,
  ),
  (
    title: tr('状态栏跟随播控隐藏'),
    keywords: '状态栏 播控 隐藏',
    group: SettingsGroup.playback,
  ),
  (title: tr('横屏底部进度线'), keywords: '横屏 进度线 底部', group: SettingsGroup.playback),
  (
    title: tr('退出播放页后继续播放'),
    keywords: '退出播放 后台 继续播放',
    group: SettingsGroup.playback,
  ),
  (
    title: tr('离开应用时自动小窗'),
    keywords: '离开应用 自动小窗 画中画',
    group: SettingsGroup.playback,
  ),
  (title: tr('小窗置顶'), keywords: '小窗 置顶', group: SettingsGroup.playback),
  (
    title: tr('自动导出后删除 App 内副本'),
    keywords: '下载 导出 删除副本 自动',
    group: SettingsGroup.download,
  ),
  (
    title: tr('手动导出后删除 App 内副本'),
    keywords: '下载 导出 删除副本 手动',
    group: SettingsGroup.download,
  ),
  (title: tr('无痕浏览'), keywords: '无痕 隐私 不记录', group: SettingsGroup.users),
  (title: tr('启动时需要登录'), keywords: '启动 登录 密码 用户', group: SettingsGroup.users),
  (title: tr('锁定当前用户'), keywords: '锁定 用户 密码', group: SettingsGroup.users),
];

typedef OpenSubpage = void Function(String title, WidgetBuilder body);

String get adminOnly => tr('需要管理员');
String get _noDownload => tr('当前用户没有下载权限');
Map<String, String> get _proxyModes => {
  'auto': tr('自动'),
  'direct': tr('直连'),
  'manual': tr('手动代理'),
  'mihomo': tr('mihomo 内核'),
};
Map<String, String> get _sourceProxyModes => {
  'follow': tr('跟随全局'),
  ..._proxyModes,
};
const _counts = {1: '1', 2: '2', 3: '3', 4: '4', 5: '5', 6: '6'};
Map<int, String> _skipOptions(int current) => {
  for (final seconds in {...skipPresetSeconds, current}.toList()..sort())
    seconds: seconds == 0 ? tr('关闭') : tr('{0} 秒', [seconds]),
};
Map<AndroidPlayerEngine, String> get _androidEngines => {
  AndroidPlayerEngine.exoplayer: tr('ExoPlayer（默认）'),
  AndroidPlayerEngine.mpv: tr('mpv（兼容）'),
};
Map<PlayerEngine, String> get _iosEngines => {
  PlayerEngine.mpv: tr('mpv（默认）'),
  PlayerEngine.avplayer: tr('系统播放器（兼容）'),
};
Map<TelevisionDecoder, String> get _exoDecoders => {
  TelevisionDecoder.optimized: tr('默认（硬解优先）'),
  TelevisionDecoder.software: tr('软解（兼容）'),
};
Map<BufferMode, String> get _bufferModes => {
  BufferMode.large: tr('大缓冲（最稳）'),
  BufferMode.balanced: tr('自动'),
  BufferMode.lowLatency: tr('低延迟'),
};

Map<TelevisionDecoder, String> get _decoders => {
  TelevisionDecoder.optimized: tr('默认'),
  TelevisionDecoder.hardware: tr('硬解（兼容）'),
  TelevisionDecoder.software: tr('软解（兼容）'),
};
Map<TelevisionDecoder, String> get _iosDecoders => {
  ..._decoders,
  TelevisionDecoder.hardwareDirect: tr('硬解（直通）'),
};
Map<TelevisionDecoder, String> get _androidDecoders => {
  ..._decoders,
  TelevisionDecoder.hardwareDirect: tr('硬解（直通）'),
};
List<List<(String, String)>> get _links => [
  [
    (tr('GitHub · 重建版'), const String.fromEnvironment('PROJECT_URL')),
    (tr('GitHub · 原作者'), 'https://github.com/fish2018'),
  ],
  [
    (tr('Telegram · 交流群组'), const String.fromEnvironment('TELEGRAM_GROUP_URL')),
    (
      tr('Telegram · 更新频道'),
      const String.fromEnvironment('TELEGRAM_CHANNEL_URL'),
    ),
  ],
  [(tr('感谢赞助 · mnyyds'), 'https://github.com/mnyyds')],
];

class SettingsSection extends StatelessWidget {
  const SettingsSection({
    super.key,
    required this.group,
    required this.store,
    required this.editor,
    required this.open,
  });
  final SettingsGroup group;
  final LocalStore store;
  final ResourceSettingsEditor editor;
  final OpenSubpage open;

  Future<void> _saveResource(BuildContext context, ResourceSettings settings) =>
      saveSetting(context, () => editor.save(settings));

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: Listenable.merge([store, editor]),
    builder: (context, _) => group == SettingsGroup.appearance
        ? AppearanceSettings(store: store)
        : Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            spacing: 12,
            children: switch (group) {
              SettingsGroup.playback => _playback(context),
              SettingsGroup.danmaku => _danmaku(context),
              SettingsGroup.bindings => [PlayerBindingsSettings(store: store)],
              SettingsGroup.download => _download(context),
              SettingsGroup.storage => _storage(),
              SettingsGroup.backup => _backup(),
              SettingsGroup.proxy => _proxy(context),
              SettingsGroup.login => _loginVerify(),
              SettingsGroup.users => [UsersView(store: store, open: open)],
              SettingsGroup.advanced => _advanced(context),
              SettingsGroup.about => _about(context),
              _ => const [],
            },
          ),
  );

  Widget? _editorError() => switch (editor.error) {
    final error? => SettingsTile(
      title: tr('无法读取网络与下载设置'),
      subtitle: error,
      trailing: const Icon(Icons.refresh_rounded),
      onTap: editor.load,
    ),
    null => null,
  };

  List<Widget> _danmaku(BuildContext context) {
    final preferences = store.playbackPreferences;
    void savePreferences(PlaybackPreferences next) =>
        saveSetting(context, () => store.setPlaybackPreferences(next));
    return [
      SettingsCard(
        children: [
          SwitchTile(
            title: tr('显示弹幕'),
            subtitle: tr('与播放页的弹幕开关同步'),
            value: preferences.danmaku,
            onChanged: (value) =>
                savePreferences(preferences.copyWith(danmaku: value)),
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 4, 16, 12),
            child: DanmakuSettings(
              preferences: preferences,
              save: savePreferences,
            ),
          ),
        ],
      ),
    ];
  }

  List<Widget> _playback(BuildContext context) {
    final preferences = store.playbackPreferences;
    final television = AppScope.of(context).television;
    final admin = store.profile.admin;
    final resource = editor.settings;
    final editable = resource != null && !editor.saving;
    void savePreferences(PlaybackPreferences next) =>
        saveSetting(context, () => store.setPlaybackPreferences(next));
    return [
      _speedCard(preferences, savePreferences),
      _qualityCard(preferences, savePreferences),
      SettingsCard(
        children: [
          ValueTile<PlaybackFailureMode>(
            title: tr('播放失败时'),
            subtitle: tr('自动先换本剧其他线路，仍失败再换其他站点的同名剧同集续播；也可只换线、只换站或关闭'),
            options: {
              for (final mode in PlaybackFailureMode.values) mode: mode.label,
            },
            value: preferences.failureMode,
            onChanged: (mode) =>
                savePreferences(preferences.copyWith(failureMode: mode)),
          ),
        ],
      ),
      SettingsCard(
        children: [
          ValueTile<double>(
            title: tr('长按倍速'),
            subtitle: tr('按住画面或方向键时临时使用的倍速'),
            options: {for (final speed in boostSpeeds) speed: '${speed}x'},
            value: preferences.boostSpeed,
            onChanged: (speed) =>
                savePreferences(preferences.copyWith(boostSpeed: speed)),
          ),
          SwitchTile(
            title: tr('音量增强'),
            subtitle: tr('音量可调到 200%（约 +6dB），适合片源声音偏小的视频；过大可能破音'),
            value: preferences.volumeBoost,
            onChanged: (value) =>
                savePreferences(preferences.copyWith(volumeBoost: value)),
          ),
          ValueTile<int>(
            title: tr('片头跳过'),
            subtitle: tr('全局默认；播放页里可按剧单独调整并记忆'),
            options: _skipOptions(preferences.skipIntroSeconds),
            value: preferences.skipIntroSeconds,
            onChanged: (seconds) => savePreferences(
              preferences.copyWith(skipIntroSeconds: seconds),
            ),
          ),
          ValueTile<int>(
            title: tr('片尾跳过'),
            subtitle: tr('剩余时长到设定秒数时自动下一集，无下一集则结束'),
            options: _skipOptions(preferences.skipOutroSeconds),
            value: preferences.skipOutroSeconds,
            onChanged: (seconds) => savePreferences(
              preferences.copyWith(skipOutroSeconds: seconds),
            ),
          ),
        ],
      ),
      SettingsCard(
        children: [
          SettingsTile(
            title: tr('本地 / 网址播放'),
            subtitle: tr('播放本地文件或输入 m3u8、mp4 等网址直链'),
            icon: Icons.folder_open_rounded,
            onTap: () =>
                open(tr('本地 / 网址播放'), (_) => DirectPlayView(store: store)),
          ),
        ],
      ),
      SectionHeader(
        title: tr('播放与内核'),
        padding: const EdgeInsets.fromLTRB(14, 7, 0, 2),
      ),
      SettingsCard(
        children: [
          if (Platform.isAndroid)
            ValueTile<AndroidPlayerEngine>(
              title: tr('播放内核'),
              subtitle: tr(
                'ExoPlayer 占用更低、支持单实例无感连播；播放失败会自动改用 mpv，也可手动切换，下次打开视频时生效',
              ),
              options: _androidEngines,
              value: preferences.androidEngine,
              onChanged: (engine) =>
                  savePreferences(preferences.copyWith(androidEngine: engine)),
            ),
          if (Platform.isIOS)
            ValueTile<PlayerEngine>(
              title: tr('播放内核'),
              subtitle: tr(
                'mpv 为默认；系统 AVPlayer 为备选兼容内核，部分加密流与连播能力可能降级；切到系统播放器后，可在控制中心选 AirPlay 投到投影仪。下次打开视频时生效',
              ),
              options: _iosEngines,
              value: preferences.playerEngine,
              onChanged: (engine) =>
                  savePreferences(preferences.copyWith(playerEngine: engine)),
            ),
          ValueTile<TelevisionDecoder>(
            title: tr('解码方式'),
            subtitle: Platform.isIOS
                ? tr('默认和硬解直通支持画中画，遇到播放问题可切换兼容模式。下次打开视频时生效')
                : Platform.isAndroid &&
                      preferences.androidEngine == AndroidPlayerEngine.exoplayer
                ? tr('硬解失败会自动回退系统软解，画面异常时可手动切换软解。下次打开视频时生效')
                : tr('有声音没画面或卡顿时可换兼容方式，下次打开视频时生效'),
            options: Platform.isAndroid
                ? (preferences.androidEngine == AndroidPlayerEngine.exoplayer
                      ? _exoDecoders
                      : _androidDecoders)
                : Platform.isIOS
                ? _iosDecoders
                : _decoders,
            value:
                Platform.isAndroid &&
                    preferences.androidEngine ==
                        AndroidPlayerEngine.exoplayer &&
                    preferences.televisionDecoder != TelevisionDecoder.software
                ? TelevisionDecoder.optimized
                : preferences.televisionDecoder,
            onChanged: (decoder) => savePreferences(
              preferences.copyWith(televisionDecoder: decoder),
            ),
          ),
          ValueTile<BufferMode>(
            title: tr('缓冲策略'),
            subtitle: tr(
              '大缓冲预读两分钟、内存上限 512MiB，源站抖动也能顶过去；'
              '低延迟拖动和换集响应快但抗抖动差；直播流始终走低延迟。下次打开视频时生效',
            ),
            options: _bufferModes,
            value: preferences.bufferMode,
            onChanged: (mode) =>
                savePreferences(preferences.copyWith(bufferMode: mode)),
          ),
          if (Platform.isAndroid) const _RenderingTile(),
          SwitchTile(
            title: tr('自动播放下一集'),
            subtitle: tr('本集播完后自动连播下一集'),
            value: preferences.autoAdvance,
            onChanged: (value) =>
                savePreferences(preferences.copyWith(autoAdvance: value)),
          ),
          SwitchTile(
            title: tr('看完自动推荐'),
            subtitle: preferences.autoAdvance
                ? tr('整部或整季看完后直接接着播同类同风格的剧，无限连播；关闭后看完就停')
                : tr('需同时开启自动播放下一集；关闭后看完就停，不自动推荐'),
            value: preferences.reserveRecommend,
            onChanged: (value) =>
                savePreferences(preferences.copyWith(reserveRecommend: value)),
          ),
          SwitchTile(
            title: tr('预加载下一集'),
            subtitle: tr('播放中提前解析并缓冲下一集'),
            value: preferences.preload,
            onChanged: (value) =>
                savePreferences(preferences.copyWith(preload: value)),
          ),
          // iOS 的 standby 播放器恒为 null（playback_handle），
          // 预开开关在 iOS 上拨了也不生效，直接不显示。
          if (!Platform.isIOS &&
              (!Platform.isAndroid ||
                  preferences.androidEngine == AndroidPlayerEngine.mpv))
            SwitchTile(
              title: tr('预开下一集'),
              subtitle: preferences.preload
                  ? tr('提前就绪下一集，切集更快')
                  : tr('需先开启预加载下一集'),
              value:
                  preferences.preload &&
                  preferences.preopens(television: television),
              onChanged: preferences.preload
                  ? (value) =>
                        savePreferences(preferences.copyWith(preopen: value))
                  : null,
            ),
          ?_editorError(),
          SwitchTile(
            title: tr('过滤 HLS 插播广告'),
            subtitle: admin
                ? tr('播放和下载时跳过 m3u8 中的插播广告切片；如个别视频缺段可关闭，下次打开或新建下载时生效')
                : adminOnly,
            value: resource?.filterHlsAds ?? true,
            onChanged: editable
                ? (value) => _saveResource(
                    context,
                    resource.copyWith(filterHlsAds: value),
                  )
                : null,
          ),
          if (!television)
            SwitchTile(
              title: tr('横屏视频也使用竖屏样式'),
              subtitle: Platform.isAndroid || Platform.isIOS
                  ? tr('竖屏观看横屏视频时画面居中，上下滑动切集，点选集右边的按钮进入全屏')
                  : tr('窗口竖长时横屏视频画面居中，滚轮切集，点选集右边的按钮进入全屏'),
              value: preferences.portraitStyleForWide,
              onChanged: (value) => savePreferences(
                preferences.copyWith(portraitStyleForWide: value),
              ),
            ),
          if (!television)
            SwitchTile(
              title: tr('点开剧集直接播放（不进入详情页）'),
              subtitle: tr('跳过详情页直接进入播放，返回时回到列表；全季/相关季在播放页选集面板顶部切换'),
              value: preferences.directPlay,
              onChanged: (value) =>
                  savePreferences(preferences.copyWith(directPlay: value)),
            ),
        ],
      ),
      if ((Platform.isAndroid || Platform.isIOS) && !television) ...[
        SectionHeader(
          title: tr('手势与操作'),
          padding: const EdgeInsets.fromLTRB(14, 7, 0, 2),
        ),
        SettingsCard(
          children: [
            SwitchTile(
              title: tr('双击快退/快进'),
              subtitle: tr('左侧双击快退，右侧双击快进，关闭时均为暂停'),
              value: preferences.doubleTapSeek,
              onChanged: (value) =>
                  savePreferences(preferences.copyWith(doubleTapSeek: value)),
            ),
            SwitchTile(
              title: tr('滑动调节亮度/音量'),
              subtitle: tr('横屏全屏时左侧上下滑动调整亮度，右侧上下滑动调整音量'),
              value: preferences.swipeLevels,
              onChanged: (value) =>
                  savePreferences(preferences.copyWith(swipeLevels: value)),
            ),
            SwitchTile(
              title: tr('上下滑动切换剧集'),
              subtitle: preferences.swipeLevels
                  ? tr('横屏全屏时在画面中间上滑下一集、下滑上一集，左右两侧仍调亮度/音量；滑够距离松手才切换，防误触')
                  : tr('横屏全屏时上滑下一集、下滑上一集；滑够距离松手才切换，防误触'),
              value: preferences.swipeEpisodes,
              onChanged: (value) =>
                  savePreferences(preferences.copyWith(swipeEpisodes: value)),
            ),
            SwitchTile(
              title: tr('竖屏自动隐藏播控'),
              subtitle: tr('竖屏播放几秒后隐藏标题、进度条和选集，单击暂停时重新显示'),
              value: preferences.autoHideControls,
              onChanged: (value) => savePreferences(
                preferences.copyWith(autoHideControls: value),
              ),
            ),
            SwitchTile(
              title: tr('状态栏跟随播控隐藏'),
              subtitle: preferences.autoHideControls
                  ? tr('播控隐藏时一起收起系统状态栏和导航栏')
                  : tr('需先打开竖屏自动隐藏播控'),
              // 显示有效值：门控关时即使存的是开，也显示关
              // （与预开/模糊封面等门控开关一致，存值不丢）。
              value: preferences.autoHideControls && preferences.hideSystemBars,
              onChanged: preferences.autoHideControls
                  ? (value) => savePreferences(
                      preferences.copyWith(hideSystemBars: value),
                    )
                  : null,
            ),
            SwitchTile(
              title: tr('横屏底部进度线'),
              subtitle: tr('横屏全屏播控隐藏后，在画面底边保留一条细进度线'),
              value: preferences.progressLine,
              onChanged: (value) =>
                  savePreferences(preferences.copyWith(progressLine: value)),
            ),
          ],
        ),
      ],
      SectionHeader(
        title: tr('全屏显示'),
        padding: const EdgeInsets.fromLTRB(14, 7, 0, 2),
      ),
      SettingsCard(
        children: [
          SwitchTile(
            title: tr('全屏显示时间'),
            subtitle: tr('全屏播放时在画面顶部显示当前时间'),
            value: preferences.showClock,
            onChanged: (value) =>
                savePreferences(preferences.copyWith(showClock: value)),
          ),
          SwitchTile(
            title: tr('全屏显示网速'),
            subtitle: tr('全屏播放时在画面顶部显示当前下载速度'),
            value: preferences.showNetworkSpeed,
            onChanged: (value) =>
                savePreferences(preferences.copyWith(showNetworkSpeed: value)),
          ),
        ],
      ),
      if (MediaControls.backgroundToggleSupported || !television) ...[
        SectionHeader(
          title: tr('听剧与后台'),
          padding: const EdgeInsets.fromLTRB(14, 7, 0, 2),
        ),
        SettingsCard(
          children: [
            if (MediaControls.backgroundToggleSupported)
              SwitchTile(
                title: tr('后台播放'),
                subtitle: Platform.isAndroid || Platform.isIOS
                    ? tr('离开应用或锁屏后继续播放，可在通知栏、锁屏和耳机上控制')
                    : tr('最小化后继续播放，可用键盘媒体键和系统媒体控件控制'),
                value: preferences.backgroundPlayback,
                onChanged: (value) => savePreferences(
                  preferences.copyWith(backgroundPlayback: value),
                ),
              ),
            if (!television)
              SwitchTile(
                title: tr('退出播放页后继续播放'),
                subtitle: tr('播放中返回主界面时保持音频播放，在底部显示控制条'),
                value: preferences.keepPlayingOnExit,
                onChanged: (value) => savePreferences(
                  preferences.copyWith(keepPlayingOnExit: value),
                ),
              ),
          ],
        ),
      ],
      if (Platform.isWindows || Platform.isMacOS || Platform.isLinux)
        SettingsCard(
          children: [
            ValueListenableBuilder(
              valueListenable: windowOnTop,
              builder: (context, enabled, _) => SwitchTile(
                title: tr('窗口置顶'),
                subtitle: tr('窗口始终显示在其他窗口上方，重启应用后仍然生效'),
                value: enabled,
                onChanged: (value) =>
                    saveSetting(context, () => setWindowOnTop(value)),
              ),
            ),
            if (Platform.isWindows)
              ValueListenableBuilder(
                valueListenable: miniWindowOnTop,
                builder: (context, enabled, _) => SwitchTile(
                  title: tr('小窗置顶'),
                  subtitle: tr('进入小窗播放时自动置顶窗口，关闭后小窗不再强制置顶'),
                  value: enabled,
                  onChanged: (value) =>
                      saveSetting(context, () => setMiniWindowOnTop(value)),
                ),
              ),
          ],
        ),
    ];
  }

  // ---- 播放偏好卡（倍速/画质 chips 选中白底）----
  String _speedLabel(double speed) =>
      '${speed == speed.roundToDouble() ? speed.toInt() : speed}×';

  String _qualityLabel(int quality) =>
      quality == 0 ? tr('自动画质') : '${quality}P';

  Widget _speedCard(
    PlaybackPreferences preferences,
    void Function(PlaybackPreferences) save,
  ) => GroupCard(
    padding: const EdgeInsets.all(14),
    children: [
      Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        spacing: 14,
        children: [
          _PrefHeader(
            icon: Icons.speed_rounded,
            color: const Color(0xFF0A84FF),
            title: tr('默认倍速'),
            subtitle: tr('新打开的视频按这个倍速起播；播放页修改后成为新的默认倍速'),
            value: _speedLabel(preferences.speed),
          ),
          _PrefChips<double>(
            options: {
              for (final speed in playbackSpeeds) speed: _speedLabel(speed),
            },
            value: preferences.speed,
            onChanged: (speed) => save(preferences.copyWith(speed: speed)),
          ),
          CustomSpeedSlider(
            speed: preferences.speed,
            onSelected: (speed) async =>
                save(preferences.copyWith(speed: speed)),
          ),
        ],
      ),
    ],
  );

  Widget _qualityCard(
    PlaybackPreferences preferences,
    void Function(PlaybackPreferences) save,
  ) {
    final qualities = <int>{
      0,
      480,
      720,
      1080,
      1440,
      2160,
      preferences.quality,
    }.toList()..sort();
    return GroupCard(
      padding: const EdgeInsets.all(14),
      children: [
        Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          spacing: 14,
          children: [
            _PrefHeader(
              icon: Icons.high_quality_rounded,
              color: const Color(0xFFBF5AF2),
              title: tr('默认画质'),
              subtitle: tr('自动优先选高清；源站无该档位时自动回退至可用清晰度'),
              value: _qualityLabel(preferences.quality),
            ),
            _PrefChips<int>(
              options: {
                for (final quality in qualities)
                  quality: quality == 0 ? tr('自动') : '${quality}P',
              },
              value: preferences.quality,
              onChanged: (quality) =>
                  save(preferences.copyWith(quality: quality)),
            ),
          ],
        ),
      ],
    );
  }

  List<Widget> _download(BuildContext context) {
    final canDownload = store.canDownload;
    final admin = store.profile.admin;
    final preferences = store.downloadPreferences;
    final settings = editor.settings;
    final editable = settings != null && !editor.saving;
    void savePreferences(DownloadPreferences next) =>
        saveSetting(context, () => store.setDownloadPreferences(next));
    return [
      SettingsCard(
        children: [
          ValueTile<int>(
            title: tr('默认画质'),
            subtitle: canDownload ? tr('指定画质不可用时，使用源站可用画质') : _noDownload,
            options: {
              for (final quality in DownloadPreferences.qualities)
                quality: quality == 0 ? tr('自动（优先高清）') : '${quality}P',
            },
            value: preferences.quality,
            onChanged: canDownload
                ? (quality) =>
                      savePreferences(preferences.copyWith(quality: quality))
                : null,
          ),
          SwitchTile(
            title: tr('默认包含 VIP 集'),
            subtitle: canDownload
                ? tr('VIP 集可能仅提供试看内容，下载前仍可调整选择')
                : _noDownload,
            value: preferences.includeVip,
            onChanged: canDownload
                ? (value) =>
                      savePreferences(preferences.copyWith(includeVip: value))
                : null,
          ),
          SwitchTile(
            title: tr('下载时同时缓存弹幕'),
            subtitle: canDownload
                ? tr('支持弹幕的站源在视频下载完成后自动缓存弹幕，离线播放时优先使用')
                : _noDownload,
            value: preferences.downloadDanmaku,
            onChanged: canDownload
                ? (value) => savePreferences(
                    preferences.copyWith(downloadDanmaku: value),
                  )
                : null,
          ),
        ],
      ),
      SettingsCard(
        children: [
          ?_editorError(),
          ValueTile<int>(
            title: tr('同时下载数量'),
            subtitle: admin ? null : adminOnly,
            options: _counts,
            value: settings?.downloadConcurrency,
            onChanged: editable
                ? (value) => _saveResource(
                    context,
                    settings.copyWith(downloadConcurrency: value),
                  )
                : null,
          ),
          SwitchTile(
            title: tr('按站源分类保存'),
            subtitle: admin ? tr('新任务放入各站源的子目录，已有下载继续使用原位置') : adminOnly,
            value: settings?.downloadBySource ?? false,
            onChanged: editable
                ? (value) => _saveResource(
                    context,
                    settings.copyWith(downloadBySource: value),
                  )
                : null,
          ),
        ],
      ),
      if (Platform.isAndroid)
        SettingsCard(
          children: [
            SwitchTile(
              title: tr('下载完成后自动导出'),
              subtitle: canDownload
                  ? tr('导出到 Movies/剧名/，相册和文件管理器可见，卸载后保留')
                  : _noDownload,
              value: store.autoExport,
              onChanged: canDownload
                  ? (value) => _setAutoExport(context, value)
                  : null,
            ),
            SwitchTile(
              title: tr('自动导出后删除 App 内副本'),
              subtitle: !canDownload
                  ? _noDownload
                  : store.autoExport
                  ? tr('删除后 App 内不能再离线播放')
                  : tr('需先打开下载完成后自动导出'),
              value: store.autoExport && store.deleteAfterAutoExport,
              onChanged: canDownload && store.autoExport
                  ? (value) => saveSetting(
                      context,
                      () => store.setDeleteAfterAutoExport(value),
                    )
                  : null,
            ),
            SwitchTile(
              title: tr('手动导出后删除 App 内副本'),
              subtitle: canDownload ? tr('在已下载剧页「编辑」里点「导出」后删除') : _noDownload,
              value: store.deleteAfterManualExport,
              onChanged: canDownload
                  ? (value) => saveSetting(
                      context,
                      () => store.setDeleteAfterManualExport(value),
                    )
                  : null,
            ),
          ],
        ),
      if (Platform.isIOS) _Note(tr('iOS 下载和媒体处理需要保持应用在前台；切到后台会暂停，回到前台后可继续。')),
    ];
  }

  Future<void> _setAutoExport(BuildContext context, bool value) =>
      saveSetting(context, () async {
        if (value && !await AppDevice.requestVideoExport()) {
          throw AppFailure(tr('未获得存储权限，无法自动导出'));
        }
        await store.setAutoExport(value);
      });

  List<Widget> _storage() => [
    if (!store.canDownload) _Note(_noDownload),
    StorageView(store: store),
  ];

  List<Widget> _backup() => [_BackupCard(store: store)];

  List<Widget> _proxy(BuildContext context) {
    final admin = store.profile.admin;
    final settings = editor.settings;
    final editable = settings != null && !editor.saving;
    final mode = settings?.proxyMode;
    return [
      if (settings != null && settings.warning.isNotEmpty)
        _Note(settings.warning),
      ProxyAgentCard(
        editable: admin && editable,
        note: tr('代理内核在 App 内运行，只接管小果自己的请求，不改变系统网络。已支持 VLESS（含 REALITY）、Trojan、Shadowsocks、Hysteria2；VMess、TUIC、SSR 和 Hysteria2 混淆暂不支持。'),
        store: store,
      ),
      SettingsCard(
        children: [
          ?_editorError(),
          ValueTile<String>(
            title: tr('连接方式'),
            subtitle: !admin
                ? adminOnly
                : switch (mode) {
                    'auto' when settings!.systemProxyStatus.isNotEmpty =>
                      settings.systemProxyStatus,
                    'auto' => tr('使用系统静态代理；未配置时使用环境变量或直连'),
                    'mihomo' => tr('全部请求走 mihomo 内核；内核未开启时请求会失败'),
                    _ => null,
                  },
            options: _proxyModes,
            value: mode,
            onChanged: editable
                ? (value) => value == 'manual'
                      ? _editProxy(context, settings)
                      : _saveResource(
                          context,
                          settings.copyWith(proxyMode: value),
                        )
                : null,
          ),
          if (mode == 'manual')
            _ProxyAddressTile(
              settings: settings!,
              enabled: editable,
              onTap: () => _editProxy(context, settings),
            ),
        ],
      ),
      SettingsCard(
        children: [
          SettingsTile(
            title: tr('代理内核 mihomo'),
            subtitle: tr('下载内核、订阅、选节点、测速；开启后选了「mihomo 内核」的站源与模块走内核'),
            icon: Icons.hub_rounded,
            onTap: () => open(
              tr('代理内核 mihomo'),
              (_) => MihomoSettingsView(store: store, editor: editor),
            ),
          ),
        ],
      ),
      if (settings != null) ..._sourceProxies(context, settings, editable),
    ];
  }

  // 三个入口原来都跳同一页，看着像三个功能其实是同一个，这里只留一个。
  List<Widget> _loginVerify() => [
    SettingsCard(
      children: [
        SettingsTile(
          title: tr('登录与验证'),
          subtitle: tr('模块登录、浏览器验证与 Cookie 管理，都在这一页里'),
          onTap: () => open(tr('登录与验证'), (_) => const LoginVerifyView()),
        ),
      ],
    ),
  ];

  List<Widget> _sourceProxies(
    BuildContext context,
    ResourceSettings settings,
    bool editable,
  ) {
    final groups = <String, String>{
      for (final site in SourceSite.allValues) site.groupId: site.groupName,
    };
    if (groups.isEmpty) return const [];
    return [
      _Note(tr('站源单独设置后，该站源的请求、播放与下载优先使用这里的方式')),
      // 站点多时一站一行要划很久：改紧凑胶囊网格，点胶囊选方式，
      // 已单独设置的白底并标出方式，跟随全局的保持玻璃底。
      SiteCapsuleCard(
        summary: tr('已单独设置 {0} / {1} 个站源，点胶囊选择连接方式', [
          groups.keys.where(settings.sourceProxies.containsKey).length,
          groups.length,
        ]),
        children: [
          for (final MapEntry(key: group, value: name) in groups.entries)
            SiteCapsule(
              label: name,
              detail: switch (settings.sourceProxies[group]?.mode) {
                null || 'follow' => null,
                final mode => _sourceProxyModes[mode],
              },
              selected:
                  settings.sourceProxies[group] != null &&
                  settings.sourceProxies[group]?.mode != 'follow',
              onTap: editable
                  ? () => _chooseSourceProxy(context, settings, group, name)
                  : null,
            ),
        ],
      ),
    ];
  }

  Future<void> _chooseSourceProxy(
    BuildContext context,
    ResourceSettings settings,
    String group,
    String name,
  ) async {
    final current = settings.sourceProxies[group]?.mode ?? 'follow';
    final selection = await showOptionDialog<String>(
      context,
      title: name,
      options: _sourceProxyModes,
      selected: current,
    );
    if (selection == null || !context.mounted) return;
    // 手动代理即使选的是当前项也打开地址框，方便改地址
    // （原来单独一行「代理地址」已并入胶囊点按）。
    if (selection == 'manual') {
      await _editSourceProxy(context, settings, group);
    } else if (selection != current) {
      await _saveResource(
        context,
        settings.withSourceProxy(
          group,
          selection == 'follow' ? null : SourceProxy(selection),
        ),
      );
    }
  }

  Future<void> _editSourceProxy(
    BuildContext context,
    ResourceSettings settings,
    String group,
  ) async {
    final address = await showDialog<String>(
      context: context,
      builder: (_) =>
          _ProxyDialog(initial: settings.sourceProxies[group]?.url ?? ''),
    );
    if (address == null || !context.mounted) return;
    await _saveResource(
      context,
      settings.withSourceProxy(group, SourceProxy('manual', address)),
    );
  }

  Future<void> _editProxy(
    BuildContext context,
    ResourceSettings settings,
  ) async {
    // 地址框默认填系统代理：手机里装了代理工具的话，填这个就能让 App
    // 所有请求跟它走系统代理，不用自己翻端口号。
    var initial = settings.proxyUrl;
    if (initial.isEmpty) {
      final systemProxy = await readSystemProxy();
      initial = systemProxyUpstream(systemProxy) ?? '';
    }
    if (!context.mounted) return;
    final address = await showDialog<String>(
      context: context,
      builder: (_) => _ProxyDialog(initial: initial),
    );
    if (address == null || !context.mounted) return;
    await _saveResource(
      context,
      settings.copyWith(proxyMode: 'manual', proxyUrl: address),
    );
  }

  List<Widget> _advanced(BuildContext context) => [
    SettingsCard(
      children: [
        SettingsTile(
          title: tr('重置播放设置'),
          subtitle: tr('倍速、画质、弹幕、手势、内核与解码恢复默认；历史、收藏、追剧不动'),
          onTap: () => _confirmReset(context, playbackOnly: true),
        ),
        SettingsTile(
          title: tr('重置全部设置'),
          subtitle: tr('外观、播放、下载、通知等偏好全部恢复默认；历史、收藏、追剧、接口、模块保留'),
          onTap: () => _confirmReset(context, playbackOnly: false),
        ),
      ],
    ),
    _Note(tr('设置错了找不到时，先在设置页顶部搜索；还找不到就重置对应一档，不会删观看记录。')),
  ];

  Future<void> _confirmReset(
    BuildContext context, {
    required bool playbackOnly,
  }) async {
    final accepted = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: Text(playbackOnly ? tr('重置播放设置？') : tr('重置全部设置？')),
        content: Text(
          playbackOnly
              ? tr(
                  '只重置当前用户的倍速、画质、弹幕、手势、播放内核与解码方式，其他用户不受影响。\n历史、收藏、追剧、接口和模块不受影响。',
                )
              : tr(
                  '外观、语言、播放、弹幕、下载、通知、更新等偏好恢复默认，代理与下载并发、在线模块仓库地址也恢复默认，老板键会被清除。\n保留：历史、收藏、追剧、搜索记录、影视接口、已安装模块、用户、TMDB 密钥、隐私浏览开关、站源开关与顺序。',
                ),
        ),
        actions: [
          FocusRing(
            radius: 20,
            child: TextButton(
              autofocus: true,
              onPressed: () => Navigator.pop(dialogContext, false),
              child: Text(tr('取消')),
            ),
          ),
          FocusRing(
            radius: 20,
            child: FilledButton(
              onPressed: () => Navigator.pop(dialogContext, true),
              child: Text(tr('重置')),
            ),
          ),
        ],
      ),
    );
    if (accepted != true || !context.mounted) return;
    // 分步记进度：中途失败要说清已重置到哪一步，不能只报
    // 错误让人以为一点没动（或已全部成功）。
    var completed = 0;
    Future<void> step(Future<void> Function() run) async {
      await run();
      completed++;
    }

    try {
      if (playbackOnly) {
        await step(store.resetPlaybackSettings);
      } else {
        // 代理/并发在资源设置里：读不到（非管理员或读取失败）时
        // 先停下，不要只重置一半还报全部成功。
        await editor.load();
        if (editor.settings == null) {
          throw StateError(tr('无法读取网络与下载设置'));
        }
        await step(store.resetAllSettings);
        await step(() => setBossKey(null));
        await step(() => editor.save(const ResourceSettings()));
        await step(() => setWindowOnTop(false));
        await step(() => setMiniWindowOnTop(true));
      }
    } catch (failure) {
      if (context.mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(
              completed == 0
                  ? tr('重置未执行：{0}', [failure])
                  : tr('已重置部分设置，后续步骤失败，请再点一次重置补齐：{0}', [failure]),
            ),
          ),
        );
      }
      return;
    }
    if (context.mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            playbackOnly ? tr('播放设置已重置为默认') : tr('全部设置已重置为默认，记录与接口已保留'),
          ),
        ),
      );
    }
  }

  List<Widget> _about(BuildContext context) {
    final version = formatDisplayVersion(AppScope.of(context).version);
    return [
      SectionHeader(
        title: tr('版本与更新'),
        padding: const EdgeInsets.fromLTRB(14, 7, 0, 2),
      ),
      SettingsCard(
        children: [
          SettingsTile(
            title: appName,
            subtitle: appTagline,
            value: version.isEmpty ? tr('版本未知') : tr('版本 {0}', [version]),
          ),
          const _UpdateCheckTile(),
          SwitchTile(
            title: tr('启动时检查更新'),
            subtitle: tr('应用或已安装站源有新版本时启动提示，可忽略指定版本'),
            value: store.checkUpdates,
            onChanged: (value) =>
                saveSetting(context, () => store.setCheckUpdates(value)),
          ),
          SwitchTile(
            title: tr('后台自动更新模块'),
            subtitle: tr('开启后启动时自动检查模块新版并静默覆盖；关闭则只能手动点「云端一键更新」'),
            value: store.moduleAutoUpdate,
            onChanged: (value) =>
                saveSetting(context, () => store.setModuleAutoUpdate(value)),
          ),
          SwitchTile(
            title: tr('红果模块自动更新'),
            subtitle: tr('启动时和每 6 小时检查内置红果站源新版，静默热更新，失败保留旧版'),
            value: store.hongguoAutoUpdate,
            onChanged: (value) =>
                saveSetting(context, () => store.setHongguoAutoUpdate(value)),
          ),
          const _HongguoUpdateTile(),
        ],
      ),
      SectionHeader(
        title: tr('通知与隐私'),
        padding: const EdgeInsets.fromLTRB(14, 7, 0, 2),
      ),
      SettingsCard(
        children: [
          SwitchTile(
            title: tr('匿名使用统计'),
            subtitle: tr('启动时发送随机编号、版本号、平台和所属版本，用于统计使用人数'),
            value: store.shareUsage,
            onChanged: (value) =>
                saveSetting(context, () => store.setShareUsage(value)),
          ),
          SwitchTile(
            title: tr('追剧更新提醒'),
            subtitle: tr('追的剧更新新集或上线新季时发系统通知提醒，同一集只提醒一次'),
            value: store.followNotifications,
            // 开关立即对齐系统定时提醒：关时清掉已排的预约闹钟
            // （不等下一轮追剧检查，免得关了还弹），开时重排并申请权限。
            onChanged: (value) => saveSetting(context, () async {
              await store.setFollowNotifications(value);
              await FollowNotifier.syncReservations(
                store,
                requestPermission: value,
              );
            }),
          ),
          SwitchTile(
            title: tr('崩溃上报'),
            subtitle: tr('应用崩溃时下次启动静默上报版本、平台与脱敏堆栈，不含账号和观看记录'),
            value: store.crashReports,
            // 关时立即停记并清掉待报记录，免得关闭期间的崩溃
            // 在日后重新打开时被补报出去。
            onChanged: (value) => saveSetting(context, () async {
              await store.setCrashReports(value);
              CrashReporter.setEnabled(value);
            }),
          ),
        ],
      ),
      SectionHeader(
        title: tr('诊断与链接'),
        padding: const EdgeInsets.fromLTRB(14, 7, 0, 2),
      ),
      SettingsCard(
        children: [
          SettingsTile(
            title: tr('诊断'),
            subtitle: tr('版本、平台、日志导出、播放诊断、引擎状态与崩溃记录'),
            onTap: () => open(tr('诊断'), (_) => DiagnosticsView(store: store)),
          ),
          SwitchTile(
            title: tr('记录诊断日志'),
            subtitle: tr('关闭后不再写运行、播放与代理诊断日志，减少存储占用；排查问题时建议打开'),
            value: store.playbackPreferences.diagnosticLogging,
            onChanged: (value) => saveSetting(
              context,
              () => store.setPlaybackPreferences(
                store.playbackPreferences.copyWith(diagnosticLogging: value),
              ),
            ),
          ),
        ],
      ),
      SettingsCard(
        children: [
          SettingsTile(
            title: tr('播放调试日记'),
            subtitle: tr('查看并复制运行与播放日志'),
            onTap: () => open(tr('播放调试日记'), (_) => const DiaryView()),
          ),
        ],
      ),
      for (final links in _links)
        if (links.any((link) => link.$2.isNotEmpty))
          SettingsCard(
            children: [
              for (final (title, url) in links)
                if (url.isNotEmpty)
                  SettingsTile(
                    title: title,
                    subtitle: url.replaceFirst('https://', ''),
                    onTap: () => _openLink(context, url),
                  ),
            ],
          ),
    ];
  }

  Future<void> _openLink(BuildContext context, String url) async {
    final opened = await launchUrl(
      Uri.parse(url),
      mode: LaunchMode.externalApplication,
    ).catchError((_) => false);
    if (opened) return;
    await Clipboard.setData(ClipboardData(text: url));
    if (context.mounted) {
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text(tr('无法打开浏览器，链接已复制'))));
    }
  }
}

class _UpdateCheckTile extends StatefulWidget {
  const _UpdateCheckTile();

  @override
  State<_UpdateCheckTile> createState() => _UpdateCheckTileState();
}

class _UpdateCheckTileState extends State<_UpdateCheckTile> {
  var _busy = false;

  Future<void> _check() async {
    setState(() => _busy = true);
    try {
      await checkUpdateManually(context);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) => SettingsTile(
    title: tr('检查更新'),
    value: _busy ? tr('检查中') : null,
    enabled: !_busy,
    onTap: _check,
  );
}

class _HongguoUpdateTile extends StatefulWidget {
  const _HongguoUpdateTile();

  @override
  State<_HongguoUpdateTile> createState() => _HongguoUpdateTileState();
}

class _HongguoUpdateTileState extends State<_HongguoUpdateTile> {
  var _busy = false;

  Future<void> _check() async {
    setState(() => _busy = true);
    String message;
    try {
      final version = await AppScope.of(
        context,
      ).repository.updateBundledModules();
      message = version.isEmpty
          ? tr('红果模块已是最新，或检查失败已保留当前版本')
          : tr('红果模块已更新到 {0}', [version]);
    } catch (failure) {
      message = tr('红果模块检查失败：{0}', [failure]);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
    if (mounted) {
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text(message)));
    }
  }

  @override
  Widget build(BuildContext context) => SettingsTile(
    title: tr('检查红果模块更新'),
    value: _busy ? tr('检查中') : null,
    enabled: !_busy,
    onTap: _check,
  );
}

class _BackupCard extends StatefulWidget {
  const _BackupCard({required this.store});
  final LocalStore store;

  @override
  State<_BackupCard> createState() => _BackupCardState();
}

class _BackupCardState extends State<_BackupCard> {
  var _busy = false;

  Future<void> _run(Future<String?> Function() task) async {
    setState(() => _busy = true);
    String? message;
    try {
      message = await task();
    } catch (failure) {
      message = '$failure';
    } finally {
      if (mounted) setState(() => _busy = false);
    }
    if (message != null && mounted) {
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text(message)));
    }
  }

  @override
  Widget build(BuildContext context) {
    final admin = widget.store.profile.admin;
    return SettingsCard(
      children: [
        SettingsTile(
          title: tr('导出备份'),
          subtitle: admin
              ? tr('包含本地用户、追剧、观看记录、设置、站源开关和已安装模块，不含视频文件')
              : adminOnly,
          enabled: admin && !_busy,
          onTap: () => _run(() => exportBackupFile(context, widget.store)),
        ),
        SettingsTile(
          title: tr('恢复备份'),
          subtitle: admin
              ? tr('替换本机的用户、追剧、观看记录、设置和站源开关，已下载视频保留，完成后可安装备份里的模块')
              : adminOnly,
          enabled: admin && !_busy,
          onTap: () => _run(() => restoreBackupFile(context, widget.store)),
        ),
      ],
    );
  }
}

class _RenderingTile extends StatefulWidget {
  const _RenderingTile();

  @override
  State<_RenderingTile> createState() => _RenderingTileState();
}

class _RenderingTileState extends State<_RenderingTile> {
  bool? _compatible;

  @override
  void initState() {
    super.initState();
    AppDevice.compatibleRendering().then((value) {
      if (mounted) setState(() => _compatible = value);
    });
  }

  Future<void> _switch(bool enabled) async {
    final accepted = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: Text(enabled ? tr('开启兼容渲染模式？') : tr('关闭兼容渲染模式？')),
        content: Text(tr('需要重启应用才能生效，正在进行的下载会中断。')),
        actions: [
          FocusRing(
            radius: 20,
            child: TextButton(
              autofocus: true,
              onPressed: () => Navigator.pop(dialogContext, false),
              child: Text(tr('取消')),
            ),
          ),
          FocusRing(
            radius: 20,
            child: FilledButton(
              onPressed: () => Navigator.pop(dialogContext, true),
              child: Text(tr('立即重启')),
            ),
          ),
        ],
      ),
    );
    if (accepted != true || !mounted) return;
    if (!await AppDevice.setCompatibleRendering(enabled) && mounted) {
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text(tr('兼容渲染模式未能保存，请重试'))));
    }
  }

  @override
  Widget build(BuildContext context) => SwitchTile(
    title: tr('兼容渲染模式'),
    subtitle: tr('改用 Skia 渲染（关闭 Impeller），用于换了解码方式仍没有画面的设备'),
    value: _compatible ?? false,
    onChanged: _compatible == null ? null : _switch,
  );
}

class _Note extends StatelessWidget {
  const _Note(this.text);
  final String text;

  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.symmetric(horizontal: 16),
    child: Text(
      text,
      style: Theme.of(context).textTheme.bodyMedium?.copyWith(
        color: glassDarkOf(context)
            ? V3.textTertiary
            : Theme.of(context).colorScheme.onSurfaceVariant,
      ),
    ),
  );
}

class _ProxyDialog extends StatefulWidget {
  const _ProxyDialog({required this.initial});
  final String initial;

  @override
  State<_ProxyDialog> createState() => _ProxyDialogState();
}

class _ProxyDialogState extends State<_ProxyDialog> {
  late final _address = TextEditingController(text: widget.initial);

  @override
  void dispose() {
    _address.dispose();
    super.dispose();
  }

  void _submit() {
    final address = _address.text.trim();
    if (address.isNotEmpty) Navigator.pop(context, address);
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
    title: Text(tr('代理地址')),
    content: SizedBox(
      width: 420,
      child: FormTextField(
        controller: _address,
        autofocus: true,
        url: true,
        onSubmitted: (_) => _submit(),
        decoration: InputDecoration(
          hintText: 'http://127.0.0.1:7890',
          helperText: tr('支持 HTTP、HTTPS、SOCKS5'),
        ),
      ),
    ),
    actions: [
      FocusRing(
        radius: 20,
        child: TextButton(
          onPressed: () => Navigator.pop(context),
          child: Text(tr('取消')),
        ),
      ),
      FocusRing(
        radius: 20,
        child: FilledButton(onPressed: _submit, child: Text(tr('保存'))),
      ),
    ],
  );
}

/// 播放偏好卡头：38 方圆角彩色图标 + 17 粗标题 + 13 灰副题 + 右值灰胶囊。
class _PrefHeader extends StatelessWidget {
  const _PrefHeader({
    required this.icon,
    required this.color,
    required this.title,
    required this.subtitle,
    this.value,
  });
  final IconData icon;
  final Color color;
  final String title;
  final String subtitle;
  final String? value;

  @override
  Widget build(BuildContext context) {
    final dark = glassDarkOf(context);
    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      spacing: 12,
      children: [
        Container(
          width: 38,
          height: 38,
          decoration: BoxDecoration(
            color: color.withValues(alpha: dark ? 0.22 : 0.14),
            borderRadius: BorderRadius.circular(11),
          ),
          child: Icon(icon, size: 20, color: color),
        ),
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            spacing: 3,
            children: [
              Text(
                title,
                style: const TextStyle(
                  fontSize: 17,
                  fontWeight: FontWeight.w700,
                ),
              ),
              Text(
                subtitle,
                style: TextStyle(
                  fontSize: 13,
                  height: 1.4,
                  color: dark ? V3.textTertiary : null,
                ),
              ),
            ],
          ),
        ),
        if (value case final value?)
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 5),
            decoration: BoxDecoration(
              color: dark ? V3.glassCard : null,
              borderRadius: BorderRadius.circular(999),
            ),
            child: Text(
              value,
              style: const TextStyle(fontSize: 14, fontWeight: FontWeight.w700),
            ),
          ),
      ],
    );
  }
}

/// 播放偏好 chips：与全站胶囊同档（高 30 / 字 12）；选中白底黑字。
class _PrefChips<T> extends StatelessWidget {
  const _PrefChips({
    required this.options,
    required this.value,
    required this.onChanged,
  });
  final Map<T, String> options;
  final T value;
  final ValueChanged<T> onChanged;

  @override
  Widget build(BuildContext context) {
    final dark = glassDarkOf(context);
    return Wrap(
      spacing: V3.chipGap,
      runSpacing: V3.chipGap,
      children: [
        for (final option in options.entries)
          FocusRing(
            radius: 999,
            child: Material(
              color: option.key == value
                  ? V3.pillWhite
                  : dark
                  ? V3.glassCard
                  : Colors.black.withValues(alpha: 0.05),
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(999),
                side: BorderSide(
                  color: option.key == value
                      ? Colors.transparent
                      : dark
                      ? V3.glassCardBorder
                      : Colors.black.withValues(alpha: 0.08),
                ),
              ),
              clipBehavior: Clip.antiAlias,
              child: InkWell(
                onTap: () => onChanged(option.key),
                child: Container(
                  height: V3.chipHeight,
                  padding: const EdgeInsets.symmetric(
                    horizontal: V3.chipPaddingH,
                  ),
                  alignment: Alignment.center,
                  child: Text(
                    option.value,
                    style: TextStyle(
                      fontSize: V3.fontChip,
                      fontWeight: FontWeight.w600,
                      color: option.key == value
                          ? V3.onPillWhite
                          : dark
                          ? V3.textPrimary
                          : null,
                    ),
                  ),
                ),
              ),
            ),
          ),
      ],
    );
  }
}

/// 「代理地址」一行。
///
/// 内置内核跑起来后会强制把请求路由到 `socks5://127.0.0.1:<实际端口>`，
/// 而实际端口在首选端口被占用时会临时让位（31600 → 31602 …）。以前内核
/// 把这个新端口回写进「代理地址」，用户看到的是地址自己变了、随后又连不上。
/// 这里改成：内核在跑就只读显示内核真正使用的端口，关掉代理后才允许手填。
class _ProxyAddressTile extends StatefulWidget {
  const _ProxyAddressTile({
    required this.settings,
    required this.enabled,
    required this.onTap,
  });

  final ResourceSettings settings;
  final bool enabled;
  final VoidCallback onTap;

  @override
  State<_ProxyAddressTile> createState() => _ProxyAddressTileState();
}

class _ProxyAddressTileState extends State<_ProxyAddressTile> {
  bool _running = false;
  int _port = 0;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) => _load());
  }

  Future<void> _load() async {
    try {
      final state = await AppScope.of(context).repository.proxyAgentStatus();
      if (!mounted) return;
      setState(() {
        _running = state.enabled && state.running;
        _port = state.port;
      });
    } catch (_) {
      // 内核状态取不到就按「未运行」处理，保持原来的手填入口可用。
    }
  }

  @override
  Widget build(BuildContext context) {
    if (_running && _port > 0) {
      return SettingsTile(
        title: tr('代理地址'),
        subtitle: tr('内核运行中，端口由内核自动接管；关掉代理后才能手填'),
        value: 'socks5://127.0.0.1:$_port',
        enabled: false,
      );
    }
    return SettingsTile(
      title: tr('代理地址'),
      subtitle: tr('支持 HTTP、HTTPS、SOCKS5；仅保存在本机，不进入配置备份'),
      value: widget.settings.proxyUrl.isEmpty ? tr('未设置') : tr('已设置'),
      enabled: widget.enabled,
      onTap: widget.onTap,
    );
  }
}
