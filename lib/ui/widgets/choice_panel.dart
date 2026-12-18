import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../../app_language.dart';
import '../app_scope.dart';
import '../theme/app_skin.dart';
import '../v3/v3_tokens.dart';
import 'bar_button.dart';
import 'focus_ring.dart';
import 'group_card.dart';
import 'pill_button.dart';
import 'translated_text.dart';

class ChoiceOption<T> {
  const ChoiceOption(this.value, this.label, {this.translate, this.group});
  final T value;
  final String label;
  final String? translate;

  /// 文件夹标签分组（如模块/Python/JS）；多组时面板顶部出标签页。
  final String? group;
}

class ChoiceGrid {
  const ChoiceGrid({
    required this.phone,
    required this.wide,
    required this.television,
    required this.wideWidth,
    required this.televisionWidth,
  });
  final int phone;
  final int wide;
  final int television;
  final double wideWidth;
  final double televisionWidth;

  static const sources = ChoiceGrid(
    phone: 3,
    wide: 3,
    television: 2,
    wideWidth: 420,
    televisionWidth: 400,
  );
  static const categories = ChoiceGrid(
    phone: 4,
    wide: 5,
    television: 4,
    wideWidth: 520,
    televisionWidth: 440,
  );
}

typedef ChoiceAction = ({String label, IconData icon, VoidCallback onPressed});

Future<T?> showChoicePanel<T>({
  required BuildContext context,
  required String title,
  required List<ChoiceOption<T>> options,
  required T? selected,
  required ChoiceGrid grid,
  ChoiceAction? action,
  List<ChoiceAction> actions = const [],
  List<String> fixedGroups = const [],
}) {
  final form = AppScope.formFactorOf(context);
  final twoLine = options.any((option) => option.translate != null);
  final columns = switch (form) {
    FormFactor.phone => grid.phone,
    FormFactor.pad || FormFactor.window => grid.wide,
    FormFactor.television => grid.television,
  };
  Widget panel(BuildContext context) => _ChoicePanel<T>(
    form: form,
    title: title,
    options: options,
    selected: selected,
    twoLine: twoLine,
    columns: twoLine ? math.max(2, columns - 1) : columns,
    action: action,
    actions: actions,
    fixedGroups: fixedGroups,
  );
  switch (form) {
    case FormFactor.phone:
      return showModalBottomSheet<T>(
        context: context,
        isScrollControlled: true,
        showDragHandle: true,
        useSafeArea: true,
        constraints: const BoxConstraints(maxHeight: 640),
        backgroundColor: glassDarkOf(context)
            ? V3.bgCard
            : appSkinOf(context).cardStrong,
        builder: panel,
      );
    case FormFactor.pad || FormFactor.window:
      return showAnchoredPanel<T>(
        context: context,
        width: grid.wideWidth,
        builder: panel,
      );
    case FormFactor.television:
      return showGeneralDialog<T>(
        context: context,
        barrierDismissible: true,
        barrierLabel: MaterialLocalizations.of(
          context,
        ).modalBarrierDismissLabel,
        barrierColor: Colors.black54,
        transitionDuration: const Duration(milliseconds: 220),
        pageBuilder: (context, _, _) => Align(
          alignment: Alignment.centerRight,
          child: Material(
            color: glassDarkOf(context)
                ? V3.bgCard
                : appSkinOf(context).cardStrong,
            elevation: 8,
            child: SizedBox(
              width: grid.televisionWidth,
              height: double.infinity,
              child: panel(context),
            ),
          ),
        ),
        transitionBuilder: (_, animation, _, child) => SlideTransition(
          position: Tween(begin: const Offset(1, 0), end: Offset.zero).animate(
            CurvedAnimation(parent: animation, curve: Curves.easeOutCubic),
          ),
          child: child,
        ),
      );
  }
}

Future<T?> showAnchoredPanel<T>({
  required BuildContext context,
  required double width,
  required WidgetBuilder builder,
  ThemeData? theme,
}) {
  final navigator = Navigator.of(context);
  final overlay = navigator.overlay!.context.findRenderObject()! as RenderBox;
  final anchor = context.findRenderObject()! as RenderBox;
  return navigator.push(
    _AnchoredRoute<T>(
      anchor:
          anchor.localToGlobal(Offset.zero, ancestor: overlay) & anchor.size,
      width: width,
      builder: builder,
      theme: theme,
      barrierLabel: MaterialLocalizations.of(context).modalBarrierDismissLabel,
    ),
  );
}

class _ChoicePanel<T> extends StatefulWidget {
  const _ChoicePanel({
    required this.form,
    required this.title,
    required this.options,
    required this.selected,
    required this.twoLine,
    required this.columns,
    required this.action,
    this.actions = const [],
    this.fixedGroups = const [],
  });
  final FormFactor form;
  final String title;
  final List<ChoiceOption<T>> options;
  final T? selected;
  final bool twoLine;
  final int columns;
  final ChoiceAction? action;
  final List<ChoiceAction> actions;

  /// 固定文件夹标签（如模块/Python/JS）：常显，空夹也显示，
  /// 不因当前只有一组站源就整排标签消失。
  final List<String> fixedGroups;

  @override
  State<_ChoicePanel<T>> createState() => _ChoicePanelState<T>();
}

class _ChoicePanelState<T> extends State<_ChoicePanel<T>> {
  String? _group;
  final _controller = ScrollController();
  bool _didScroll = false;

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  double get _spacing =>
      widget.form == FormFactor.television ? V3.chipGapTv : V3.chipGap;

  double get _itemExtent => switch ((widget.form, widget.twoLine)) {
    (FormFactor.phone, false) => 36,
    (FormFactor.phone, true) => 50,
    (FormFactor.pad || FormFactor.window, false) => 34,
    (FormFactor.pad || FormFactor.window, true) => 48,
    (FormFactor.television, false) => 42,
    (FormFactor.television, true) => 56,
  };

  List<ChoiceOption<T>> get _visibleOptions => _group == null
      ? widget.options
      : [for (final option in widget.options) if (option.group == _group) option];

  /// 打开面板（或切换分组）后把列表滚到当前选中项，让它居中可见，
  /// 不用手动翻到末尾去找。
  void _scrollToSelected() {
    if (!_controller.hasClients) return;
    final index = _visibleOptions.indexWhere(
      (option) => option.value == widget.selected,
    );
    if (index < 0) return;
    final row = index ~/ widget.columns;
    final step = _itemExtent + _spacing;
    final viewport = _controller.position.viewportDimension;
    final target = row * step + _itemExtent / 2 - viewport / 2;
    final max = _controller.position.maxScrollExtent;
    _controller.jumpTo(target.clamp(0.0, max));
  }

  @override
  Widget build(BuildContext context) {
    final form = widget.form;
    final title = widget.title;
    final selected = widget.selected;
    final columns = widget.columns;
    final action = widget.action;
    final groups = <String>{
      ...widget.fixedGroups,
      for (final option in widget.options)
        if (option.group != null) option.group!,
    }.toList();
    final options = _visibleOptions;
    final text = Theme.of(context).textTheme;
    final colors = Theme.of(context).colorScheme;
    final television = form == FormFactor.television;
    final spacing = _spacing;
    final header = Row(
      children: [
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                title,
                style: text.titleLarge?.copyWith(
                  fontWeight: FontWeight.w800,
                  fontSize: television ? 25 : 20,
                ),
              ),
              Text(
                tr('{0} 个', [options.length]),
                style: (television ? text.bodyMedium : text.bodySmall)
                    ?.copyWith(color: colors.onSurfaceVariant),
              ),
            ],
          ),
        ),
        if (form == FormFactor.phone)
          BarButton(
            icon: Icons.close_rounded,
            tooltip: tr('关闭'),
            onPressed: () => Navigator.pop(context),
          ),
      ],
    );
    if (!_didScroll) {
      _didScroll = true;
      WidgetsBinding.instance.addPostFrameCallback((_) => _scrollToSelected());
    }
    return Padding(
      padding: switch (form) {
        FormFactor.phone => const EdgeInsets.fromLTRB(16, 0, 4, 20),
        FormFactor.pad ||
        FormFactor.window => const EdgeInsets.fromLTRB(16, 12, 16, 12),
        FormFactor.television => const EdgeInsets.fromLTRB(32, 36, 48, 32),
      },
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          header,
          if (groups.length > 1 || widget.fixedGroups.isNotEmpty) ...[
            SizedBox(height: television ? 16 : 10),
            Wrap(
              spacing: V3.chipGap,
              runSpacing: V3.chipGap,
              children: [
                for (final group in [null, ...groups])
                  FocusRing(
                    radius: 999,
                    child: PillButton(
                      label: group ?? tr('全部'),
                      style: _group == group
                          ? PillStyle.primary
                          : PillStyle.secondary,
                      dense: true,
                      onPressed: () => setState(() {
                        _group = group;
                        _didScroll = false;
                      }),
                    ),
                  ),
              ],
            ),
          ],
          SizedBox(height: television ? 20 : 12),
          Flexible(
            child: Padding(
              padding: EdgeInsets.only(
                right: form == FormFactor.phone ? 12 : 0,
              ),
              child: GridView.builder(
                controller: _controller,
                shrinkWrap: true,
                padding: EdgeInsets.all(television ? 12 : 6),
                itemCount: options.length,
                gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
                  crossAxisCount: columns,
                  mainAxisSpacing: spacing,
                  crossAxisSpacing: spacing,
                  mainAxisExtent: _itemExtent,
                ),
                itemBuilder: (context, index) => _ChoiceCell<T>(
                  option: options[index],
                  selected: options[index].value == selected,
                  form: form,
                ),
              ),
            ),
          ),
          if (options.isEmpty)
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 18),
              child: Text(
                tr('这个文件夹里还没有站源'),
                style: text.bodyMedium?.copyWith(
                  color: colors.onSurfaceVariant,
                ),
              ),
            ),
          if (action != null || widget.actions.isNotEmpty)
            Padding(
              padding: const EdgeInsets.only(top: 8),
              child: Wrap(
                spacing: V3.chipGap,
                runSpacing: V3.chipGap,
                children: [
                  for (final entry in [?action, ...widget.actions])
                    FocusRing(
                      radius: 999,
                      child: PillButton(
                        label: entry.label,
                        icon: entry.icon,
                        style: PillStyle.secondary,
                        dense: true,
                        onPressed: () {
                          Navigator.pop(context);
                          entry.onPressed();
                        },
                      ),
                    ),
                ],
              ),
            ),
        ],
      ),
    );
  }
}

class _ChoiceCell<T> extends StatelessWidget {
  const _ChoiceCell({
    required this.option,
    required this.selected,
    required this.form,
  });
  final ChoiceOption<T> option;
  final bool selected;
  final FormFactor form;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final skin = appSkinOf(context);
    final dark = glassDarkOf(context);
    final radius = switch (form) {
      FormFactor.phone => 12.0,
      FormFactor.pad || FormFactor.window => 10.0,
      FormFactor.television => 14.0,
    };
    return FocusRing(
      radius: radius,
      child: Material(
        color: selected
            ? (dark ? V3.pillWhite : skin.primaryText.withValues(alpha: 0.84))
            : (dark ? V3.glassCard : Colors.transparent),
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(radius),
          side: BorderSide(
            color: dark ? V3.glassCardBorder : colors.outlineVariant,
          ),
        ),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          autofocus: selected,
          focusColor: Colors.transparent,
          onTap: () => Navigator.pop(context, option.value),
          child: Semantics(
            selected: selected,
            child: Center(
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 6),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(
                      option.label,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: form == FormFactor.television ? 14 : 13,
                        fontWeight: selected
                            ? FontWeight.w600
                            : FontWeight.w600,
                        color: selected
                            ? (dark ? V3.onPillWhite : skin.background)
                            : colors.onSurface,
                      ),
                    ),
                    if (option.translate case final source?)
                      TranslatedText(
                        source,
                        maxLines: 1,
                        style: TextStyle(
                          fontSize: form == FormFactor.television ? 13 : 11,
                          color: selected
                              ? (dark ? V3.onPillWhite : skin.background)
                              : colors.onSurfaceVariant,
                        ),
                      ),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _AnchoredRoute<T> extends PopupRoute<T> {
  _AnchoredRoute({
    required this.anchor,
    required this.width,
    required this.builder,
    this.theme,
    required this.barrierLabel,
  });
  final Rect anchor;
  final double width;
  final WidgetBuilder builder;
  final ThemeData? theme;
  @override
  final String barrierLabel;

  @override
  Color? get barrierColor => null;
  @override
  bool get barrierDismissible => true;
  @override
  Duration get transitionDuration => const Duration(milliseconds: 150);

  @override
  Widget buildPage(BuildContext context, _, _) {
    final activeTheme = theme ?? Theme.of(context);
    final colors = activeTheme.colorScheme;
    final dark = activeTheme.brightness == Brightness.dark;
    final panel = Material(
      color: dark ? V3.bgCard : colors.surfaceContainerHigh,
      elevation: 6,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(V3.radiusCard),
        side: BorderSide(
          color: dark ? V3.glassCardBorder : colors.outlineVariant,
        ),
      ),
      clipBehavior: Clip.antiAlias,
      child: Builder(builder: builder),
    );
    return CustomSingleChildLayout(
      delegate: _AnchoredLayout(anchor, width),
      child: theme != null ? Theme(data: activeTheme, child: panel) : panel,
    );
  }

  @override
  Widget buildTransitions(
    BuildContext context,
    Animation<double> animation,
    _,
    Widget child,
  ) => FadeTransition(
    opacity: CurvedAnimation(parent: animation, curve: Curves.easeOut),
    child: child,
  );
}

class _AnchoredLayout extends SingleChildLayoutDelegate {
  const _AnchoredLayout(this.anchor, this.width);
  final Rect anchor;
  final double width;
  static const _margin = 16.0;
  static const _gap = 6.0;

  bool _placeAbove(double maxHeight) {
    final below = maxHeight - anchor.bottom - _gap - _margin;
    final above = anchor.top - _gap - _margin;
    return below < 220 && above > below;
  }

  @override
  BoxConstraints getConstraintsForChild(BoxConstraints constraints) {
    final maxWidth = math.min(width, constraints.maxWidth - _margin * 2);
    final above = _placeAbove(constraints.maxHeight);
    final available = above
        ? anchor.top - _gap - _margin
        : constraints.maxHeight - anchor.bottom - _gap - _margin;
    return BoxConstraints(
      maxWidth: maxWidth,
      minWidth: maxWidth,
      maxHeight: math.max(0, available),
    );
  }

  @override
  Offset getPositionForChild(Size size, Size childSize) {
    final x = (anchor.right - childSize.width).clamp(
      _margin,
      math.max(_margin, size.width - childSize.width - _margin),
    );
    final y = _placeAbove(size.height)
        ? math.max(_margin, anchor.top - _gap - childSize.height)
        : anchor.bottom + _gap;
    return Offset(x.toDouble(), y.toDouble());
  }

  @override
  bool shouldRelayout(_AnchoredLayout oldDelegate) =>
      anchor != oldDelegate.anchor || width != oldDelegate.width;
}
