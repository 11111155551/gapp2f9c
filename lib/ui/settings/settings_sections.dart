import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:url_launcher/url_launcher.dart';

import '../../app_build.dart';
import '../../app_device.dart';
import '../../app_language.dart';
import '../../app_update.dart';
import '../../core_bridge.dart';
import '../../download_preferences.dart';
import '../../local_store.dart';
import '../../media_controls.dart';
import '../../mini_edge_snap.dart';
import '../../models.dart';
import '../../playback_preferences.dart';
import '../../resource_settings.dart';
import '../../resource_settings_editor.dart';
import '../../window_on_top.dart';
import '../app_scope.dart';
import '../player/danmaku_settings.dart';
import '../player/playback_speed_slider.dart';
import '../users/users_view.dart';
import '../widgets/focus_ring.dart';
import '../widgets/form_text_field.dart';
import '../widgets/group_card.dart';
import 'appearance_settings.dart';
import 'backup_actions.dart';
import 'data_card.dart';
import 'diary_view.dart';
import 'settings_rows.dart';
import 'player_bindings_settings.dart';
import 'mihomo_settings.dart';
import 'proxy_agent_card.dart';
import 'storage_view.dart';
import 'webdav_card.dart';
import '../../vpn/vpn_page.dart';
import '../../vpn/vpn_channel.dart';

enum SettingsGroup {
  appearance('外观', Icons.palette_outlined),
  playback('播放', Icons.play_arrow_rounded),
  danmaku('弹幕', Icons.subtitles_outlined),
  bindings('控制', Icons.keyboard_outlined),
  privacy('隐私', Icons.shield_outlined),
  download('下载', Icons.download_rounded),
  network('网络', Icons.language_rounded),
  data('数据', Icons.storage_rounded),
  users('用户', Icons.manage_accounts_outlined),
  about('关于', Icons.info_outline_rounded);

  const SettingsGroup(this._label, this.icon);
  final String _label;
  String get label => tr(_label);
  final IconData icon;

  bool visibleFor({required bool television}) => switch (this) {
    bindings => desktopPlatform && !television,
    _ => true,
  };
}

typedef OpenSubpage = void Function(String title, WidgetBuilder body);

String get adminOnly => tr('需要管理员');
String get _noDownload => tr('当前用户没有下载权限');
Map<String, String> get _proxyModes => {
  'auto': tr('自动'),
  'direct': tr('直连'),
  'manual': tr('手动代理'),
};
Map<String, String> get _sourceProxyModes => {
  'follow': tr('跟随全局'),
  ..._proxyModes,
};

/// 两套可切换的代理内核：糖果自有二改内核（xray/sing-box 回落）与果映 Concord 内核。
const _proxyEngines = {'candy': '糖果内核', 'concord': 'Concord 内核'};
const _counts = {1: '1', 2: '2', 3: '3', 4: '4', 5: '5', 6: '6'};
Map<AndroidPlayerEngine, String> get _androidEngines => {
  AndroidPlayerEngine.exoplayer: tr('ExoPlayer（默认）'),
  AndroidPlayerEngine.mpv: tr('mpv（兼容）'),
};
Map<PlayerEngine, String> get _iosEngines => {
  PlayerEngine.mpv: tr('MPV 全能解码（默认）'),
  PlayerEngine.avplayer: tr('Apple 原生 AVPlayer'),
  PlayerEngine.mdk: tr('MDK（Metal 硬解）'),
};
Map<TelevisionDecoder, String> get _exoDecoders => {
  TelevisionDecoder.optimized: tr('默认（硬解优先）'),
  TelevisionDecoder.software: tr('软解（兼容）'),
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
  [(tr('GitHub · 原作者'), 'https://github.com/fish2018')],
  [(tr('作者 · mnyyds'), 'https://github.com/mnyyds')],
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
              SettingsGroup.privacy => _privacy(context),
              SettingsGroup.download => _download(context),
              SettingsGroup.network => _network(context),
              SettingsGroup.data => _data(context),
              SettingsGroup.users => [UsersView(store: store, open: open)],
              SettingsGroup.about => _about(context),
              SettingsGroup.appearance => const [],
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
            value: preferences.danmaku,
            onChanged: (value) =>
                savePreferences(preferences.copyWith(danmaku: value)),
          ),
        ],
      ),
      SettingsCard(
        children: [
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
      SettingsCard(
        children: [
          if (television)
            ValueTile<double>(
              title: tr('默认倍速'),
              options: {
                for (final speed in playbackSpeedOptions(preferences.speed))
                  speed: '${speed}x',
              },
              value: preferences.speed,
              onChanged: (speed) =>
                  savePreferences(preferences.copyWith(speed: speed)),
            )
          else
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 12, 16, 4),
              child: PlaybackSpeedSlider(
                title: tr('默认倍速'),
                speed: preferences.speed,
                onCommit: (speed) => saveSetting(
                  context,
                  () => store.setPlaybackPreferences(
                    store.playbackPreferences.copyWith(speed: speed),
                  ),
                ),
              ),
            ),
          ValueTile<double>(
            title: tr('长按倍速'),
            subtitle: tr('按住画面或方向键时的临时倍速'),
            options: {for (final speed in boostSpeeds) speed: '${speed}x'},
            value: preferences.boostSpeed,
            onChanged: (speed) =>
                savePreferences(preferences.copyWith(boostSpeed: speed)),
          ),
          ValueTile<int>(
            title: tr('默认清晰度'),
            subtitle: tr('不可用时自动使用源站画质'),
            options: {
              for (final quality in {
                ...DownloadPreferences.qualities,
                preferences.quality,
              }.toList()..sort((a, b) => b - a))
                quality: quality == 0
                    ? tr('自动（优先高清）')
                    : quality == 2160
                    ? '4K'
                    : '${quality}P',
            },
            value: preferences.quality,
            onChanged: (quality) =>
                savePreferences(preferences.copyWith(quality: quality)),
          ),
          ValueTile<VideoFit>(
            title: tr('默认画面比例'),
            options: {for (final fit in VideoFit.values) fit: fit.label},
            value: preferences.videoFit,
            onChanged: (fit) =>
                savePreferences(preferences.copyWith(videoFit: fit)),
          ),
        ],
      ),
      SettingsCard(
        children: [
          if (Platform.isAndroid)
            ValueTile<AndroidPlayerEngine>(
              title: tr('播放内核'),
              subtitle: tr('失败自动回退 mpv，下次播放生效'),
              options: _androidEngines,
              value: preferences.androidEngine,
              onChanged: (engine) =>
                  savePreferences(preferences.copyWith(androidEngine: engine)),
            ),
          if (Platform.isIOS)
            ValueTile<PlayerEngine>(
              title: tr('播放内核'),
              subtitle: tr('MPV 全能解码；AVPlayer 低功耗直通；MDK 兜底，下次播放生效'),
              options: _iosEngines,
              value: preferences.playerEngine,
              onChanged: (engine) =>
                  savePreferences(preferences.copyWith(playerEngine: engine)),
            ),
          ValueTile<TelevisionDecoder>(
            title: tr('解码方式'),
            subtitle: Platform.isIOS
                ? tr('默认和硬解直通支持画中画，下次播放生效')
                : Platform.isAndroid &&
                      preferences.androidEngine == AndroidPlayerEngine.exoplayer
                ? tr('硬解失败自动回退软解，下次播放生效')
                : tr('黑屏或卡顿时可换兼容模式，下次播放生效'),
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
          if (Platform.isAndroid) const _RenderingTile(),
          SwitchTile(
            title: tr('自动播放下一集'),
            subtitle: tr('本集播完后自动连播下一集'),
            value: preferences.autoAdvance,
            onChanged: (value) =>
                savePreferences(preferences.copyWith(autoAdvance: value)),
          ),
          ValueTile<BufferMode>(
            title: tr('播放缓冲'),
            subtitle: tr('大缓冲更抗线路抖动，下次播放生效'),
            options: {
              for (final mode in BufferMode.values) mode: mode.label,
            },
            value: preferences.bufferMode,
            onChanged: (mode) =>
                savePreferences(preferences.copyWith(bufferMode: mode)),
          ),
          SwitchTile(
            title: tr('解析失败自动重试'),
            subtitle: tr('解析失败或持续缓冲时自动重试/换线'),
            value: preferences.resolveRetry,
            onChanged: (value) =>
                savePreferences(preferences.copyWith(resolveRetry: value)),
          ),
          SwitchTile(
            title: tr('预加载下一集'),
            subtitle: tr('播放中提前解析并缓冲下一集'),
            value: preferences.preload,
            onChanged: (value) =>
                savePreferences(preferences.copyWith(preload: value)),
          ),
          if (!Platform.isAndroid ||
              preferences.androidEngine == AndroidPlayerEngine.mpv)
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
            title: tr('过滤 HLS 广告'),
            subtitle: admin ? tr('跳过插播广告切片，缺段时可关闭') : adminOnly,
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
              title: tr('横屏视频竖屏看'),
              subtitle: AppScope.formFactorOf(context) == FormFactor.window
                  ? tr('竖长窗口居中播放，滚轮切集')
                  : tr('竖屏居中播放，上下滑切集'),
              value: preferences.portraitStyleForWide,
              onChanged: (value) => savePreferences(
                preferences.copyWith(portraitStyleForWide: value),
              ),
            ),
          if (!television)
            SwitchTile(
              title: tr('点开剧集直接播放'),
              subtitle: tr('跳过详情页直接播放'),
              value: preferences.directPlay,
              onChanged: (value) =>
                  savePreferences(preferences.copyWith(directPlay: value)),
            ),
        ],
      ),
      if ((Platform.isAndroid || Platform.isIOS) && !television)
        SettingsCard(
          children: [
            SwitchTile(
              title: tr('双击快退/快进'),
              subtitle: tr('左快退右快进，关闭时双击暂停'),
              value: preferences.doubleTapSeek,
              onChanged: (value) =>
                  savePreferences(preferences.copyWith(doubleTapSeek: value)),
            ),
            SwitchTile(
              title: tr('滑动调节亮度/音量'),
              subtitle: tr('左侧亮度，右侧音量'),
              value: preferences.swipeLevels,
              onChanged: (value) =>
                  savePreferences(preferences.copyWith(swipeLevels: value)),
            ),
            SwitchTile(
              title: tr('上下滑动切换剧集'),
              subtitle: preferences.swipeLevels
                  ? tr('需先关闭滑动调节亮度/音量')
                  : tr('横屏全屏时上下滑切集'),
              value: preferences.swipeEpisodes,
              onChanged: preferences.swipeLevels
                  ? null
                  : (value) => savePreferences(
                      preferences.copyWith(swipeEpisodes: value),
                    ),
            ),
            SwitchTile(
              title: tr('竖屏自动隐藏播控'),
              subtitle: tr('播放几秒后自动隐藏，点击恢复'),
              value: preferences.autoHideControls,
              onChanged: (value) => savePreferences(
                preferences.copyWith(autoHideControls: value),
              ),
            ),
            SwitchTile(
              title: tr('状态栏跟随播控隐藏'),
              subtitle: preferences.autoHideControls
                  ? tr('播控隐藏时收起状态栏与导航栏')
                  : tr('需先开启竖屏自动隐藏播控'),
              value: preferences.hideSystemBars,
              onChanged: preferences.autoHideControls
                  ? (value) => savePreferences(
                      preferences.copyWith(hideSystemBars: value),
                    )
                  : null,
            ),
            SwitchTile(
              title: tr('横屏底部进度线'),
              subtitle: tr('全屏隐藏播控后保留细进度条'),
              value: preferences.progressLine,
              onChanged: (value) =>
                  savePreferences(preferences.copyWith(progressLine: value)),
            ),
          ],
        ),
      SettingsCard(
        children: [
          SwitchTile(
            title: tr('全屏显示时间'),
            value: preferences.showClock,
            onChanged: (value) =>
                savePreferences(preferences.copyWith(showClock: value)),
          ),
          SwitchTile(
            title: tr('全屏显示网速'),
            value: preferences.showNetworkSpeed,
            onChanged: (value) =>
                savePreferences(preferences.copyWith(showNetworkSpeed: value)),
          ),
        ],
      ),
      if (MediaControls.backgroundToggleSupported || !television)
        SettingsCard(
          children: [
            if (MediaControls.backgroundToggleSupported)
              SwitchTile(
                title: tr('后台播放'),
                subtitle: Platform.isAndroid || Platform.isIOS
                    ? tr('退回桌面或锁屏后继续播放')
                    : tr('最小化后继续播放'),
                value: preferences.backgroundPlayback,
                onChanged: (value) => savePreferences(
                  preferences.copyWith(backgroundPlayback: value),
                ),
              ),
            if (!television)
              SwitchTile(
                title: tr('退出后继续播放'),
                subtitle: tr('返回主页时在底栏继续播音'),
                value: preferences.keepPlayingOnExit,
                onChanged: (value) => savePreferences(
                  preferences.copyWith(keepPlayingOnExit: value),
                ),
              ),
            _SourceChecklistTile(
              title: tr('后台播放自定义模块'),
              selected: preferences.backgroundPlaybackSources,
              onChanged: (sources) => savePreferences(
                preferences.copyWith(backgroundPlaybackSources: sources),
              ),
            ),
            if (!television)
              _SourceChecklistTile(
                title: tr('退出后继续播放自定义模块'),
                selected: preferences.keepPlayingOnExitSources,
                onChanged: (sources) => savePreferences(
                  preferences.copyWith(keepPlayingOnExitSources: sources),
                ),
              ),
          ],
        ),
      if ((Platform.isAndroid || Platform.isIOS) && !television)
        SettingsCard(
          children: [
            SwitchTile(
              title: tr('自动画中画'),
              subtitle: tr('退回桌面时自动进入小窗'),
              value: preferences.autoPictureInPicture,
              onChanged: (value) => savePreferences(
                preferences.copyWith(autoPictureInPicture: value),
              ),
            ),
          ],
        ),
      if (Platform.isWindows || Platform.isMacOS || Platform.isLinux)
        SettingsCard(
          children: [
            ValueListenableBuilder(
              valueListenable: windowOnTop,
              builder: (context, enabled, _) => SwitchTile(
                title: tr('窗口置顶'),
                subtitle: tr('始终显示在其他窗口上方'),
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
                  subtitle: tr('进入小窗时自动置顶'),
                  value: enabled,
                  onChanged: (value) =>
                      saveSetting(context, () => setMiniWindowOnTop(value)),
                ),
              ),
          ],
        ),
    ];
  }

  List<Widget> _privacy(BuildContext context) {
    final television = AppScope.of(context).television;
    return [
      SettingsCard(
        children: [
          ValueTile<String>(
            title: tr('无痕浏览'),
            subtitle: tr('不记录观看、搜索与缓存，退出后回到原站源'),
            options: incognitoBrowseModes,
            value: store.incognitoBrowse,
            onChanged: (value) =>
                saveSetting(context, () => store.setIncognitoBrowse(value)),
          ),
        ],
      ),
      if (!television)
        SettingsCard(
          children: [
            SwitchTile(
              title: tr('封面模糊按钮'),
              subtitle: tr('在发现页顶栏显示眼睛开关'),
              value: store.blurCoversButton,
              onChanged: (value) =>
                  saveSetting(context, () => store.setBlurCoversButton(value)),
            ),
            SwitchTile(
              title: tr('全局模糊封面'),
              subtitle: store.blurCoversButton
                  ? tr('关闭时仅模糊发现页')
                  : tr('需先开启封面模糊按钮'),
              value: store.blurCoversButton && store.blurAllCovers,
              onChanged: store.blurCoversButton
                  ? (value) => saveSetting(
                      context,
                      () => store.setBlurAllCovers(value),
                    )
                  : null,
            ),
            ValueTile<String>(
              title: tr('开屏自动模糊'),
              subtitle: store.blurCoversButton ? null : tr('需先开启封面模糊按钮'),
              options: coverBlurLaunchModes,
              value: store.blurCoversLaunch,
              onChanged: store.blurCoversButton
                  ? (value) => saveSetting(
                      context,
                      () => store.setBlurCoversLaunch(value),
                    )
                  : null,
            ),
          ],
        ),
      if (Platform.isWindows)
        SettingsCard(
          children: [
            if (Platform.isWindows)
              ValueListenableBuilder(
                valueListenable: miniEdgeSnap,
                builder: (context, enabled, _) => SwitchTile(
                  title: tr('小窗贴边隐藏'),
                  subtitle: tr('小窗拖至屏幕边缘自动收起'),
                  value: enabled,
                  onChanged: (value) =>
                      saveSetting(context, () => setMiniEdgeSnap(value)),
                ),
              ),
            if (Platform.isWindows)
              ListenableBuilder(
                listenable: Listenable.merge([miniEdgeSnap, miniEdgePause]),
                builder: (context, _) => SwitchTile(
                  title: tr('贴边自动暂停'),
                  subtitle: miniEdgeSnap.value
                      ? tr('收起时暂停，展开后继续')
                      : tr('需先开启小窗贴边隐藏'),
                  value: miniEdgePause.value,
                  onChanged: miniEdgeSnap.value
                      ? (value) =>
                            saveSetting(context, () => setMiniEdgePause(value))
                      : null,
                ),
              ),
          ],
        ),
    ];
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
      if (canDownload) StorageView(store: store),
      SettingsCard(
        children: [
          ValueTile<int>(
            title: tr('默认画质'),
            subtitle: canDownload ? tr('不可用时自动使用源站画质') : _noDownload,
            options: {
              for (final quality in DownloadPreferences.qualities)
                quality: quality == 0
                    ? tr('自动（优先高清）')
                    : quality == 2160
                    ? '4K'
                    : '${quality}P',
            },
            value: preferences.quality,
            onChanged: canDownload
                ? (quality) =>
                      savePreferences(preferences.copyWith(quality: quality))
                : null,
          ),
          SwitchTile(
            title: tr('默认包含 VIP 集'),
            subtitle: canDownload ? tr('VIP 集可能仅支持试看') : _noDownload,
            value: preferences.includeVip,
            onChanged: canDownload
                ? (value) =>
                      savePreferences(preferences.copyWith(includeVip: value))
                : null,
          ),
          SwitchTile(
            title: tr('同时缓存弹幕'),
            subtitle: canDownload ? tr('离线播放时优先使用缓存弹幕') : _noDownload,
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
          if (store.proxyEngine == 'concord')
            SettingsTile(
              icon: Icons.lan_outlined,
              title: tr('节点代理'),
              subtitle: tr('Concord 内核 · 订阅节点，按模块勾选走代理，未勾选直连'),
              onTap: () => open(tr('节点代理'), (_) => const VpnView()),
            ),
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
            subtitle: admin ? tr('新任务按站源分子目录保存') : adminOnly,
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
              title: tr('下载后自动导出'),
              subtitle: canDownload ? tr('导出到 Movies/剧名/，卸载后保留') : _noDownload,
              value: store.autoExport,
              onChanged: canDownload
                  ? (value) => _setAutoExport(context, value)
                  : null,
            ),
            SwitchTile(
              title: tr('自动导出后删副本'),
              subtitle: canDownload ? tr('删除后无法在应用内离线播放') : _noDownload,
              value: store.deleteAfterAutoExport,
              onChanged: canDownload
                  ? (value) => saveSetting(
                      context,
                      () => store.setDeleteAfterAutoExport(value),
                    )
                  : null,
            ),
            SwitchTile(
              title: tr('手动导出后删副本'),
              subtitle: canDownload ? tr('手动导出后清理应用内文件') : _noDownload,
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
      if (Platform.isIOS) _Note(tr('iOS 下载需保持前台运行，切到后台会暂停。')),
    ];
  }

  Future<void> _setAutoExport(BuildContext context, bool value) =>
      saveSetting(context, () async {
        if (value && !await AppDevice.requestVideoExport()) {
          throw AppFailure(tr('未获得存储权限，无法自动导出'));
        }
        await store.setAutoExport(value);
      });

  List<Widget> _data(BuildContext context) => [
    WebDavCard(store: store),
    _BackupCard(store: store),
    DataCard(store: store),
    SettingsCard(
      children: [
        SettingsTile(
          icon: Icons.rule_rounded,
          title: tr('导出已学兼容规则'),
          subtitle: tr('复制 App 自动学到的封面兼容规则，可发给维护者写回仓库'),
          onTap: () async {
            final rules = await AppScope.of(
              context,
            ).repository.exportCompatRules();
            await Clipboard.setData(ClipboardData(text: rules));
            if (!context.mounted) return;
            ScaffoldMessenger.of(
              context,
            ).showSnackBar(SnackBar(content: Text(tr('已学兼容规则已复制'))));
          },
        ),
      ],
    ),
  ];

  /// 切换代理内核：先停掉另一套再持久化选择。两套后端任一未就绪/未接通都忽略，
  /// 不阻断 UI；Concord 侧原生桥尚未编译接通时 stop 会抛 VpnCoreUnavailable，吞掉即可。
  Future<void> _switchProxyEngine(BuildContext context, String engine) async {
    if (store.proxyEngine == engine) return;
    final repo = AppScope.of(context).repository;
    try {
      if (engine == 'candy') {
        await VpnChannel.instance.stop();
      } else {
        await repo.proxyAgentEnable(false);
      }
    } catch (_) {
      // 另一套内核未就绪或尚未接通，忽略。
    }
    await store.setProxyEngine(engine);
  }

  List<Widget> _network(BuildContext context) {
    final admin = store.profile.admin;
    final settings = editor.settings;
    final editable = settings != null && !editor.saving;
    final mode = settings?.proxyMode;
    return [
      if (settings != null && settings.warning.isNotEmpty)
        _Note(settings.warning),
      SettingsCard(
        children: [
          ValueTile<String>(
            title: tr('代理内核'),
            subtitle: tr('两套内核并存，切换时自动停掉另一套，避免端口冲突'),
            options: _proxyEngines,
            value: store.proxyEngine,
            onChanged: editable
                ? (value) => _switchProxyEngine(context, value)
                : null,
          ),
          if (store.proxyEngine == 'concord')
            SettingsTile(
              icon: Icons.lan_outlined,
              title: tr('节点代理'),
              subtitle: tr('Concord 内核 · 订阅节点，按模块勾选走代理，未勾选直连'),
              onTap: () => open(tr('节点代理'), (_) => const VpnView()),
            ),
          ?_editorError(),
          ValueTile<String>(
            title: tr('连接方式'),
            subtitle: !admin
                ? adminOnly
                : switch (mode) {
                    'auto' when settings!.systemProxyStatus.isNotEmpty =>
                      settings.systemProxyStatus,
                    'auto' => tr('跟随系统代理，未配置时直连'),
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
            SettingsTile(
              title: tr('代理地址'),
              subtitle: tr('支持 HTTP / HTTPS / SOCKS5，仅存本机'),
              value: settings!.proxyUrl.isEmpty ? tr('未设置') : tr('已设置'),
              enabled: editable,
              onTap: () => _editProxy(context, settings),
            ),
          ValueTile<int>(
            title: tr('目录并发数'),
            subtitle: admin ? tr('同时请求站源目录与更新的连接数') : adminOnly,
            options: _counts,
            value: settings?.catalogConcurrency,
            onChanged: editable
                ? (value) => _saveResource(
                    context,
                    settings.copyWith(catalogConcurrency: value),
                  )
                : null,
          ),
        ],
      ),
      if (store.proxyEngine == 'candy')
        ProxyAgentCard(
          editable: admin && editable,
          note: tr('代理内核在 App 内运行，只接管小果自己的请求，不改变系统网络。已支持 VLESS（含 REALITY）、Trojan、Shadowsocks、Hysteria2；VMess、TUIC、SSR 和 Hysteria2 混淆暂不支持。'),
          store: store,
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
      _Note(tr('可为单个站源指定独立连接方式')),
      SettingsCard(
        children: [
          for (final MapEntry(key: group, value: name) in groups.entries) ...[
            ValueTile<String>(
              title: name,
              options: _sourceProxyModes,
              value: settings.sourceProxies[group]?.mode ?? 'follow',
              onChanged: editable
                  ? (value) => switch (value) {
                      'manual' => _editSourceProxy(context, settings, group),
                      'follow' => _saveResource(
                        context,
                        settings.withSourceProxy(group, null),
                      ),
                      _ => _saveResource(
                        context,
                        settings.withSourceProxy(group, SourceProxy(value)),
                      ),
                    }
                  : null,
            ),
            if (settings.sourceProxies[group]?.mode == 'manual')
              SettingsTile(
                title: tr('{0} · 代理地址', [name]),
                value: tr('已设置'),
                enabled: editable,
                onTap: () => _editSourceProxy(context, settings, group),
              ),
          ],
        ],
      ),
    ];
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
    final address = await showDialog<String>(
      context: context,
      builder: (_) => _ProxyDialog(initial: settings.proxyUrl),
    );
    if (address == null || !context.mounted) return;
    await _saveResource(
      context,
      settings.copyWith(proxyMode: 'manual', proxyUrl: address),
    );
  }

  List<Widget> _about(BuildContext context) {
    final version = formatDisplayVersion(AppScope.of(context).version);
    return [
      SettingsCard(
        children: [
          SettingsTile(
            title: appName,
            value: version.isEmpty ? tr('版本未知') : tr('版本 {0}', [version]),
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
          subtitle: admin ? tr('导出用户、记录、设置与模块清单') : adminOnly,
          enabled: admin && !_busy,
          onTap: () => _run(() => exportBackupFile(context, widget.store)),
        ),
        SettingsTile(
          title: tr('恢复备份'),
          subtitle: admin ? tr('覆盖本地记录与设置，保留视频') : adminOnly,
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
    title: tr('兼容渲染'),
    subtitle: tr('关闭 Impeller 改用 Skia，需重启生效'),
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
        color: Theme.of(context).colorScheme.onSurfaceVariant,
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

/// 逐个勾选模块/动漫/漫画：名单为空 = 全部生效；勾了谁就只有谁生效。
class _SourceChecklistTile extends StatelessWidget {
  const _SourceChecklistTile({
    required this.title,
    required this.selected,
    required this.onChanged,
  });
  final String title;
  final List<String> selected;
  final ValueChanged<List<String>> onChanged;

  static List<(String, String)> get _entries => [
    ('anime', tr('动漫')),
    ('manga', tr('漫画')),
    for (final site in SourceSite.allValues) (site.id, site.name),
  ];

  @override
  Widget build(BuildContext context) => ListTile(
    title: Text(title),
    subtitle: Text(
      selected.isEmpty ? tr('全部模块') : tr('已选 {0} 个', [selected.length]),
    ),
    trailing: const Icon(Icons.chevron_right_rounded),
    onTap: () async {
      var current = [...selected];
      await showDialog<void>(
        context: context,
        builder: (context) => StatefulBuilder(
          builder: (context, setState) => AlertDialog(
            title: Text(title),
            content: SizedBox(
              width: 360,
              child: ListView(
                shrinkWrap: true,
                children: [
                  CheckboxListTile(
                    title: Text(tr('全部模块')),
                    value: current.isEmpty,
                    onChanged: (_) {
                      setState(() => current = []);
                      onChanged(current);
                    },
                  ),
                  const Divider(),
                  for (final (id, name) in _entries)
                    CheckboxListTile(
                      title: Text(name),
                      value: current.contains(id),
                      onChanged: (checked) {
                        setState(() {
                          if (checked == true) {
                            if (!current.contains(id)) current.add(id);
                          } else {
                            current.remove(id);
                          }
                        });
                        onChanged([...current]);
                      },
                    ),
                ],
              ),
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(context),
                child: Text(tr('完成')),
              ),
            ],
          ),
        ),
      );
    },
  );
}
