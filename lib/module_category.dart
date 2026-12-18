/// 模块分类口径：主目录索引页与整包挑选页共用同一套类目与关键词规则，
/// 避免两边归类不一致。
library module_category;

/// 固定类目顺序，界面按这个顺序分组展示。
const List<String> moduleCategories = [
  '影视点播',
  'AI 短剧',
  '日系AV',
  '欧美综合',
  '国产成人',
  '动漫番剧',
  '综合成人',
  '其他',
];

/// 按模块名称 + 描述 + 成人标记归类；命中顺序靠前者优先，都不中落「其他」。
String moduleCategoryOf({
  required String name,
  required String description,
  required bool adult,
}) {
  final text = '$name $description'.toLowerCase();
  bool has(List<String> kws) => kws.any(text.contains);

  if (has(['动漫', '番剧', 'hanime', '动画', '漫画'])) return '动漫番剧';
  if (has(['2048', 'ai', '智能'])) return 'AI 短剧';
  if (has([
    '日系', '日本', 'jable', 'missav', 'abjav', '321', '591', '素人',
    '女优', '无码', 'jav', '免验证日系', '无码日系',
  ])) return '日系AV';
  if (has(['欧美', 'onlyfans', '白种', '拉丁', '黑人', '西语'])) {
    return '欧美综合';
  }
  if (has([
    '国产', '中文', '少妇', '91', '6chua', '肉视频', '熟女', '大妈',
    '台湾', '香港', '国产成人',
  ])) return '国产成人';
  if (has([
    '短剧', '影视', '影院', '点播', '4k', '花都', '黄果', '红果', '绿果',
    '芽果', '橙果', '爱果', '果', 'tv', '电影',
  ])) return '影视点播';
  if (adult) return '综合成人';
  return '其他';
}
