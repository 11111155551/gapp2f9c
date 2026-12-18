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

// 英文短词 ai 用边界匹配，避免子串误命中（email/air/wait/said 等）。
final RegExp _aiRegex =
    RegExp(r'(?<![a-z])ai(?![a-z])|人工智能|智能|生成式|一键生成');

/// 按模块名称 + 描述 + 成人标记归类；命中顺序靠前者优先，都不中落「其他」。
///
/// 口径：先在「站名」上匹配强品牌/强信号；站名没命中再退回描述里的具体
/// 品牌词。描述里罗列的“国产/日韩/欧美/动漫”是站内分类、不是站属性，
/// 不作为分类依据，避免综合站被罗列词带走。
String moduleCategoryOf({
  required String name,
  required String description,
  required bool adult,
}) {
  final n = name.toLowerCase();
  final t = '$name $description'.toLowerCase();
  bool has(List<String> kws, String text) => kws.any(text.contains);

  // 1. 站名强品牌：欧美大站域名/品牌。
  if (has([
    'xvideos', 'xvideo', 'xnxx', 'pornhub', 'xhamster', 'redtube',
    'stripchat', 'chaturbate', 'onlyfans', 'brazzers', 'realitykings',
    'tubesafari', 'eporner', 'porner', 'porntube',
  ], n)) return '欧美综合';

  // 2. 站名强品牌：日系。
  if (has([
    'jable', 'missav', 'abjav', 'jav', 'heyzo', 'carib', '1pondo',
    'fanza', 'javmap', 'tokyo', 'go2av', 'javbus', '10musume',
  ], n)) return '日系AV';

  // 3. 站名强品牌：国产。
  if (has([
    '麻豆', '蜜桃', '果冻', '天美', '精东', '国产', '少妇', '熟女', '大妈',
    '黑料', '吃瓜', '爆料', '网曝', '今日看料', '不打烊', '911', '91',
    '6chua', '肉视频',
  ], n)) return '国产成人';

  // 4. 站名强信号：动漫（先于影视，避免 hanime/hentai/里番被 tv/短剧带走）。
  if (has([
    '动漫', '番剧', 'hanime', 'hentai', '动画', '漫画', '禁漫', '里番', 'cg',
  ], n)) return '动漫番剧';

  // 5. AI 生成短剧（先于影视，避免“AI短剧”被“短剧”带到影视点播）。
  if (_aiRegex.hasMatch(n)) return 'AI 短剧';

  // 6. 站名强信号：影视。
  if (has([
    '短剧', '影视', '影院', '点播', '电影', '剧场', '剧迷', '爱剧',
    '黄果', '红果', '绿果', '芽果', '橙果', '爱果', '花都', 'tv',
  ], n)) return '影视点播';

  // 7. 站名没命中，退回描述里的具体品牌词；描述罗列的地域/分类词不可靠。
  if (has([
    'xvideos', 'xnxx', 'pornhub', 'xhamster', 'redtube', 'onlyfans',
    'eporner', 'porner',
  ], t)) return '欧美综合';
  if (has(['jable', 'missav', 'abjav', 'jav', '女优', '无码', 'heyzo'], t)) {
    return '日系AV';
  }
  if (has(['麻豆', '黑料', '吃瓜', '爆料', '蜜桃', '果冻', '天美', '精东'], t)) {
    return '国产成人';
  }
  if (_aiRegex.hasMatch(t)) return 'AI 短剧';
  if (has(['动漫', '番剧', 'hanime', 'hentai', '动画', '漫画'], t)) {
    return '动漫番剧';
  }
  if (has(['短剧', '影视', '影院', '点播', '电影'], t)) return '影视点播';

  if (adult) return '综合成人';
  return '其他';
}
