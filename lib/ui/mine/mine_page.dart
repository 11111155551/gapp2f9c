import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../app_language.dart';
import '../../download_converter.dart';
import '../../merge_queue.dart';
import '../../download_overview.dart';
import '../../local_store.dart';
import '../../models.dart';
import '../app_scope.dart';
import '../theme/app_theme.dart';
import '../detail/detail_page.dart';
import '../downloads/downloads_page.dart';
import '../history/history_page.dart';
import '../modules/modules_page.dart';
import '../music/music_page.dart';
import '../sections/section_page.dart';
import '../shell/app_shell.dart';
import '../settings/settings_page.dart';
import '../widgets/drama_tile.dart';
import '../widgets/focus_ring.dart';
import '../widgets/page_header.dart';
import '../widgets/group_card.dart';
import '../../vpn/vpn_page.dart';

class MinePage extends StatelessWidget {
  const MinePage({
    super.key,
    required this.store,
    required this.downloads,
    required this.converter,
    required this.merges,
    required this.entryFocus,
    required this.onExitUp,
    this.section = 0,
  });
  final int section; // 0短剧 1漫画 2动漫，最近观看各区独立
  final LocalStore store;
  final DownloadOverview downloads;
  final DownloadConverter converter;
  final MergeQueue merges;
  final FocusNode entryFocus;
  final VoidCallback onExitUp;

  @override
  Widget build(BuildContext context) => Scaffold(
    body: SafeArea(
      top: false,
      bottom: false,
      child: ListenableBuilder(
        listenable: store,
        builder: (context, _) => switch (AppScope.formFactorOf(context)) {
          FormFactor.phone => _phone(context),
          FormFactor.pad || FormFactor.window => _wide(context),
          FormFactor.television => _television(context),
        },
      ),
    ),
  );

  void _openHistory(BuildContext context) =>
      openPage<void>(context, (_) => HistoryPage(store: store));

  void _openDownloads(BuildContext context) => openPage<void>(
    context,
    (_) => DownloadsPage(
      store: store,
      downloads: downloads,
      converter: converter,
      merges: merges,
    ),
  );

  Widget _userCard(BuildContext context) =>
      _UserCard(store: store, onTap: () => openUsers(context, store));

  void _openModules(BuildContext context) =>
      openPage<void>(context, (_) => ModulesPage(store: store));

  void _openSettings(BuildContext context) => openSettings(context, store);

  void _openMusic(BuildContext context) =>
      openPage<void>(context, (_) => MusicPage(store: store));

  // 入口说具体事：下载带实时数量，不再是光秃秃三个名字排排站。
  Widget _entries(BuildContext context) => ListenableBuilder(
    listenable: downloads,
    builder: (context, _) => GroupCard(
      children: [
        if (store.canDownload)
          SettingsTile(
            icon: Icons.download_rounded,
            title: tr('下载'),
            subtitle: downloads.active > 0
                ? tr('正在下载 {0} 个 · 已完成 {1} 个', [
                    downloads.active,
                    downloads.completed,
                  ])
                : downloads.completed > 0
                ? tr('已完成 {0} 个', [downloads.completed])
                : tr('下载好的剧在这里看'),
            onTap: () => _openDownloads(context),
          ),
        if (store.profile.admin)
          SettingsTile(
            icon: Icons.extension_outlined,
            title: tr('模块'),
            subtitle: tr('站源模块的安装与开关'),
            onTap: () => _openModules(context),
          ),
        SettingsTile(
          icon: Icons.lan_outlined,
          title: tr('节点代理'),
          subtitle: tr('订阅节点 · 按模块勾选走代理'),
          onTap: () => openVpnPage(context),
        ),
        SettingsTile(
          icon: Icons.music_note_outlined,
          title: tr('听歌'),
          subtitle: tr('内置音乐与播放器'),
          onTap: () => _openMusic(context),
        ),
        SettingsTile(
          icon: Icons.settings_outlined,
          title: tr('设置'),
          subtitle: tr('外观、播放、隐私与数据'),
          onTap: () => _openSettings(context),
        ),
      ],
    ),
  );

  Widget _poster(
    BuildContext context,
    WatchEntry entry,
    double? width, {
    FocusNode? focusNode,
  }) {
    final drama = entry.drama;
    final total = drama.episodes;
    return ProgressPoster(
      drama: drama,
      width: width,
      focusNode: focusNode,
      progress: total > 0 ? entry.episode / total : 0,
      caption: total > 0 && entry.episode >= total && entry.finished
          ? tr('已看完')
          : tr('看到第 {0} 集', [entry.episode]),
      tag: SourceSite.byId(drama.source).name,
      onTap: () => openDramaDetail(context, store, drama),
    );
  }

  Widget _phone(BuildContext context) {
    const width = 100.0;
    final history = store.history.take(20).toList();
    return ListView(
      dragStartBehavior: AppScope.dragStartOf(context),
      padding: EdgeInsets.only(
        bottom: MediaQuery.paddingOf(context).bottom + 96,
      ),
      children: [
        PageHeader(title: tr('我的'), frosted: false),
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 16),
          child: _userCard(context),
        ),
        SectionHeader(
          title: tr('最近观看'),
          action: section == 0 ? tr('全部') : null,
          onAction: section == 0 ? () => _openHistory(context) : null,
        ),
        const SizedBox(height: 2),
        if (section != 0)
          SectionRecentRow(store: store, anime: section == 2)
        else if (history.isEmpty)
          const Padding(
            padding: EdgeInsets.symmetric(horizontal: 16),
            child: _EmptyHistory(height: 150),
          )
        else
          SizedBox(
            height: ProgressPoster.extentFor(context, width),
            child: ListView.separated(
              scrollDirection: Axis.horizontal,
              padding: const EdgeInsets.symmetric(horizontal: 16),
              itemCount: history.length,
              separatorBuilder: (_, _) => const SizedBox(width: 10),
              itemBuilder: (context, index) =>
                  _poster(context, history[index], width),
            ),
          ),
        const SizedBox(height: 10),
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 16),
          child: _entries(context),
        ),
      ],
    );
  }

  Widget _wide(BuildContext context) {
    final desktop = AppScope.formFactorOf(context) == FormFactor.window;
    final side = desktop ? 360.0 : 340.0;
    final gap = desktop ? 32.0 : 28.0;
    final minimum = desktop ? 140.0 : 120.0;
    final columnGap = desktop ? 18.0 : 16.0;
    final body = _MineWideBody(
      page: this,
      desktop: desktop,
      side: side,
      gap: gap,
    );
    return LayoutBuilder(
      builder: (context, constraints) {
        final width = constraints.maxWidth - 48;
        final split = width >= side + gap + 400;
        final gridWidth = split ? width - side - gap : width;
        final columns = ((gridWidth + columnGap) / (minimum + columnGap))
            .floor()
            .clamp(1, 99);
        return _MineLayoutScope(split: split, columns: columns, child: body);
      },
    );
  }

  Widget _television(BuildContext context) {
    const columns = 7;
    const gap = 20.0;
    const padding = EdgeInsets.fromLTRB(
      televisionInset,
      14,
      televisionInset,
      27,
    );
    final history = store.history;
    final recent = history.take(columns - 1).toList();
    return LayoutBuilder(
      builder: (context, constraints) {
        final tile =
            (constraints.maxWidth - padding.horizontal - gap * (columns - 1)) /
            columns;
        final page = SingleChildScrollView(
          padding: padding,
          child: ConstrainedBox(
            constraints: BoxConstraints(
              minHeight: constraints.maxHeight - padding.vertical,
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              mainAxisAlignment: MainAxisAlignment.spaceBetween,
              spacing: 22,
              children: [
                Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  spacing: 14,
                  children: [
                    Semantics(
                      header: true,
                      child: Text(
                        tr('最近观看'),
                        style: TextStyle(
                          fontSize: 24,
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                    ),
                    if (recent.isEmpty)
                      const _EmptyHistory(height: 200)
                    else
                      Row(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        spacing: gap,
                        children: [
                          for (final (index, entry) in recent.indexed)
                            _poster(
                              context,
                              entry,
                              tile,
                              focusNode: index == 0 ? entryFocus : null,
                            ),
                          SizedBox(
                            width: tile,
                            child: _AllHistoryTile(
                              count: history.length,
                              onTap: () => _openHistory(context),
                            ),
                          ),
                        ],
                      ),
                  ],
                ),
                Row(
                  spacing: 20,
                  children: [
                    Expanded(
                      child: _TelevisionEntry(
                        icon: Icons.person_rounded,
                        primary: true,
                        focusNode: recent.isEmpty ? entryFocus : null,
                        title: store.profile.name,
                        subtitle: tr('{0} · 切换用户', [
                          store.profile.admin ? tr('管理员') : tr('普通用户'),
                        ]),
                        onTap: () => openUsers(context, store),
                      ),
                    ),
                    if (store.profile.admin)
                      Expanded(
                        child: _TelevisionEntry(
                          icon: Icons.extension_outlined,
                          title: tr('模块'),
                          subtitle: tr('安装与管理站源模块'),
                          onTap: () => _openModules(context),
                        ),
                      ),
                    Expanded(
                      child: _TelevisionEntry(
                        icon: Icons.settings_outlined,
                        title: tr('设置'),
                        subtitle: tr('外观、播放、隐私与数据'),
                        onTap: () => _openSettings(context),
                      ),
                    ),
                  ],
                ),
              ],
            ),
          ),
        );
        return Focus(
          canRequestFocus: false,
          skipTraversal: true,
          onKeyEvent: (_, event) {
            if (event is KeyUpEvent ||
                event.logicalKey != LogicalKeyboardKey.arrowUp) {
              return KeyEventResult.ignored;
            }
            final moved = FocusManager.instance.primaryFocus?.focusInDirection(
              TraversalDirection.up,
            );
            if (moved != true) onExitUp();
            return KeyEventResult.handled;
          },
          child: page,
        );
      },
    );
  }

  Widget _historyGrid(
    BuildContext context,
    int columns, {
    required bool desktop,
  }) {
    final columnGap = desktop ? 18.0 : 16.0;
    final rowGap = desktop ? 22.0 : 20.0;
    final history = store.history.take(columns * 2).toList();
    if (history.isEmpty) return const _EmptyHistory(height: 240);
    return Column(
      spacing: rowGap,
      children: [
        for (var start = 0; start < history.length; start += columns)
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            spacing: columnGap,
            children: [
              for (var index = start; index < start + columns; index++)
                Expanded(
                  child: index < history.length
                      ? _poster(context, history[index], null)
                      : const SizedBox.shrink(),
                ),
            ],
          ),
      ],
    );
  }
}

class _MineLayoutScope extends InheritedWidget {
  const _MineLayoutScope({
    required this.split,
    required this.columns,
    required super.child,
  });
  final bool split;
  final int columns;

  static _MineLayoutScope of(BuildContext context) =>
      context.dependOnInheritedWidgetOfExactType<_MineLayoutScope>()!;

  @override
  bool updateShouldNotify(_MineLayoutScope oldWidget) =>
      split != oldWidget.split || columns != oldWidget.columns;
}

class _MineWideBody extends StatelessWidget {
  const _MineWideBody({
    required this.page,
    required this.desktop,
    required this.side,
    required this.gap,
  });
  final MinePage page;
  final bool desktop;
  final double side;
  final double gap;

  @override
  Widget build(BuildContext context) {
    final layout = _MineLayoutScope.of(context);
    final split = layout.split;
    const sectionPadding = EdgeInsets.fromLTRB(4, 12, 0, 0);
    final summary = Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        page._userCard(context),
        const SizedBox(height: 16),
        page._entries(context),
      ],
    );
    final recent = Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        SectionHeader(
          title: tr('最近观看'),
          action: tr('全部'),
          onAction: () => page._openHistory(context),
          padding: split ? const EdgeInsets.only(left: 4) : sectionPadding,
        ),
        const SizedBox(height: 10),
        page._historyGrid(context, layout.columns, desktop: desktop),
      ],
    );
    return ListView(
      padding: const EdgeInsets.only(bottom: 32),
      children: [
        PageHeader(title: tr('我的'), frosted: false),
        Padding(
          padding: const EdgeInsets.fromLTRB(32, 8, 32, 0),
          child: split
              ? Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  spacing: gap,
                  children: [
                    SizedBox(width: side, child: summary),
                    Expanded(child: recent),
                  ],
                )
              : Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  spacing: 12,
                  children: [summary, recent],
                ),
        ),
      ],
    );
  }
}

class _UserCard extends StatelessWidget {
  const _UserCard({required this.store, required this.onTap});
  final LocalStore store;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final profile = store.profile;
    final fallback = Text(
      profile.name.characters.firstOrNull ?? '?',
      style: TextStyle(
        fontSize: 40,
        fontWeight: FontWeight.w700,
        color: colors.primary,
      ),
    );
    return Semantics(
      button: true,
      label: tr('{0} · 点按登录或切换账号', [profile.name]),
      child: FocusRing(
        radius: 24,
        child: Material(
          color: Colors.transparent,
          shape: smoothShape(24),
          clipBehavior: Clip.antiAlias,
          child: InkWell(
            onTap: onTap,
            child: Padding(
              padding: const EdgeInsets.fromLTRB(16, 0, 16, 6),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Container(
                    width: 104,
                    height: 104,
                    alignment: Alignment.center,
                    clipBehavior: Clip.antiAlias,
                    decoration: BoxDecoration(
                      color: colors.surfaceContainer.withValues(
                        alpha: capsuleAlpha,
                      ),
                      shape: BoxShape.circle,
                      boxShadow: [
                        BoxShadow(
                          color: colors.shadow.withValues(alpha: .12),
                          blurRadius: 18,
                          offset: const Offset(0, 6),
                        ),
                      ],
                    ),
                    child: profile.avatar.isNotEmpty
                        ? Image.file(
                            File(profile.avatar),
                            width: 108,
                            height: 108,
                            fit: BoxFit.cover,
                            cacheWidth: 312,
                            errorBuilder: (_, _, _) => fallback,
                          )
                        : fallback,
                  ),
                  const SizedBox(height: 6),
                  Text(
                    profile.name,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    textAlign: TextAlign.center,
                    style: const TextStyle(
                      fontSize: 24,
                      fontWeight: FontWeight.w800,
                    ),
                  ),
                  const SizedBox(height: 2),
                  Text(
                    tr('{0} · 点按登录或切换账号', [
                      profile.admin ? tr('管理员') : tr('普通用户'),
                    ]),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    textAlign: TextAlign.center,
                    style: TextStyle(
                      fontSize: 13,
                      color: colors.onSurfaceVariant,
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _AllHistoryTile extends StatelessWidget {
  const _AllHistoryTile({required this.count, required this.onTap});
  final int count;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    return FocusRing(
      radius: 12,
      child: Material(
        color: colors.surfaceContainer.withValues(alpha: capsuleAlpha),
        shape: smoothShape(AppRadius.item),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          onTap: onTap,
          child: AspectRatio(
            aspectRatio: 2 / 3,
            child: Column(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                Container(
                  width: 44,
                  height: 44,
                  decoration: BoxDecoration(
                    color: colors.secondaryContainer,
                    shape: BoxShape.circle,
                  ),
                  child: Icon(
                    Icons.chevron_right_rounded,
                    color: colors.onSecondaryContainer,
                  ),
                ),
                const SizedBox(height: 10),
                Text(
                  tr('全部'),
                  style: TextStyle(fontSize: 15, fontWeight: FontWeight.w600),
                ),
                const SizedBox(height: 2),
                Text(
                  tr('{0} 部', [count]),
                  style: TextStyle(
                    fontSize: 13,
                    color: colors.onSurfaceVariant,
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _TelevisionEntry extends StatelessWidget {
  const _TelevisionEntry({
    required this.icon,
    required this.title,
    required this.subtitle,
    required this.onTap,
    this.primary = false,
    this.focusNode,
  });
  final IconData icon;
  final String title;
  final String subtitle;
  final VoidCallback onTap;
  final bool primary;
  final FocusNode? focusNode;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    return FocusRing(
      radius: 20,
      scale: 1,
      child: Material(
        color: colors.surfaceContainer.withValues(alpha: capsuleAlpha),
        shape: smoothShape(AppRadius.card),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          focusNode: focusNode,
          focusColor: Colors.transparent,
          onTap: onTap,
          child: SizedBox(
            height: 84,
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 20),
              child: Row(
                spacing: 16,
                children: [
                  Container(
                    width: 48,
                    height: 48,
                    decoration: BoxDecoration(
                      color: primary
                          ? colors.primaryContainer
                          : colors.secondaryContainer,
                      shape: BoxShape.circle,
                    ),
                    child: Icon(
                      icon,
                      size: primary ? 26 : 24,
                      color: primary
                          ? colors.onPrimaryContainer
                          : colors.onSecondaryContainer,
                    ),
                  ),
                  Expanded(
                    child: Column(
                      mainAxisAlignment: MainAxisAlignment.center,
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      spacing: 2,
                      children: [
                        Text(
                          title,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(
                            fontSize: 17,
                            fontWeight: FontWeight.w700,
                          ),
                        ),
                        Text(
                          subtitle,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: 14,
                            color: colors.onSurfaceVariant,
                          ),
                        ),
                      ],
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _EmptyHistory extends StatelessWidget {
  const _EmptyHistory({required this.height});
  final double height;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    // 空状态裸图标+一句话，不套大胶囊盒子。
    return SizedBox(
      height: height,
      child: Column(
        mainAxisAlignment: MainAxisAlignment.center,
        spacing: 8,
        children: [
          Icon(Icons.history_rounded, size: 28, color: colors.onSurfaceVariant),
          Text(
            tr('还没有观看记录'),
            style: TextStyle(fontSize: 14, color: colors.onSurfaceVariant),
          ),
          Text(
            tr('看过的剧会出现在这里，接着上次继续看'),
            style: TextStyle(fontSize: 12, color: colors.onSurfaceVariant),
          ),
        ],
      ),
    );
  }
}
