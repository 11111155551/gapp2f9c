import 'package:flutter/material.dart';

import '../../app_language.dart';
import '../../module_category.dart';

/// 模块页顶部的分类筛选横条：可左右滑动，点某个分类只看该类，点「全部」复位。
///
/// 纯展示组件：条数由调用方按当前列表统计传入，组件本身不碰模块数据。
class CategoryFilterBar extends StatelessWidget {
  const CategoryFilterBar({
    super.key,
    required this.selected,
    required this.counts,
    required this.onSelect,
  });

  /// 当前选中的分类；null 表示「全部」。
  final String? selected;

  /// 各分类当前条数（按当前栏/当前列表统计）。
  final Map<String, int> counts;

  /// 选择回调；传 null 回到全部。
  final ValueChanged<String?> onSelect;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final total = counts.values.fold<int>(0, (sum, n) => sum + n);

    final chips = <Widget>[
      _chip(
        theme,
        tr('全部'),
        total,
        selected == null,
        () => onSelect(null),
      ),
    ];
    for (final category in moduleCategories) {
      final n = counts[category] ?? 0;
      if (n == 0) continue;
      chips.add(
        _chip(
          theme,
          category,
          n,
          selected == category,
          () => onSelect(category),
        ),
      );
    }

    return SizedBox(
      height: 42,
      child: ListView(
        scrollDirection: Axis.horizontal,
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 7),
        children: chips,
      ),
    );
  }

  Widget _chip(
    ThemeData theme,
    String label,
    int count,
    bool active,
    VoidCallback onTap,
  ) {
    return Padding(
      padding: const EdgeInsets.only(right: 8),
      child: ChoiceChip(
        label: Text(tr('{0}（{1}）', [label, '$count'])),
        selected: active,
        showCheckmark: false,
        onSelected: (_) => onTap(),
      ),
    );
  }
}
