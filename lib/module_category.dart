/// 模块分类口径：主目录索引页与整包挑选页共用同一套类目与关键词规则，
/// 避免两边归类不一致。
///
/// 对齐 Hope 模块页口径，分三类：正常影视 / 限制级 / 漫画。
library module_category;

/// 固定类目顺序，界面按这个顺序分组展示。
const List<String> moduleCategories = [
  '正常影视',
  '限制级',
  '漫画',
];

/// 漫画 / 动漫 / 番剧信号词（命中即归入漫画，优先于限制级）。
final RegExp _comicRegex = RegExp(
  r'漫画|动漫|番剧|动画|里番|禁漫|本子|hanime|hentai|anime|comic|cg图集|禁漫',
  caseSensitive: false,
);

/// 限制级（成人）品牌站域名 / 品牌词 / 信号词。
final RegExp _adultRegex = RegExp(
  r'女优|无码|有码|色情|成人|麻豆|蜜桃|果冻|天美|精东|黑料|吃瓜|爆料|少妇|熟女|大妈|xvideos|xvideo|xnxx|pornhub|xhamster|redtube|stripchat|chaturbate|onlyfans|brazzers|jable|missav|abjav|javbus|heyzo|carib|fanza|tubesafari|eporner|porner|porntube|realitykings|1024|911|91chua',
  caseSensitive: false,
);

/// 按模块名称 + 描述 + 成人标记归类：
/// 1. 命中漫画/动漫信号 → 漫画；
/// 2. 成人标记为真，或命中成人品牌/信号词 → 限制级；
/// 3. 其余 → 正常影视。
String moduleCategoryOf({
  required String name,
  required String description,
  required bool adult,
}) {
  final text = '$name $description'.toLowerCase();

  if (_comicRegex.hasMatch(text)) return '漫画';
  if (adult || _adultRegex.hasMatch(text)) return '限制级';
  return '正常影视';
}
