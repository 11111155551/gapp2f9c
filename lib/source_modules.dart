import 'app_language.dart';

class DynamicHostPolicy {
  const DynamicHostPolicy({
    required this.mode,
    this.sources = const [],
    this.max = 4,
    this.httpsOnly = true,
    this.includeSubdomains = false,
    this.active = const [],
  });
  factory DynamicHostPolicy.fromJson(Map<String, dynamic> json) =>
      DynamicHostPolicy(
        mode: json['mode'] as String? ?? '',
        sources: (json['sources'] as List? ?? const [])
            .whereType<String>()
            .toList(),
        max: json['max'] as int? ?? 4,
        httpsOnly: json['httpsOnly'] != false,
        includeSubdomains: json['includeSubdomains'] == true,
        active: (json['active'] as List? ?? const [])
            .whereType<String>()
            .toList(),
      );
  final String mode;
  final List<String> sources;
  final int max;
  final bool httpsOnly;
  final bool includeSubdomains;
  final List<String> active;

  bool get isScript => mode == 'script';
  bool get isDiscovered => mode == 'discovered';
}

class SourceModule {
  const SourceModule({
    required this.id,
    required this.name,
    this.version = '',
    this.description = '',
    this.api = 1,
    this.hosts = const [],
    this.dynamicHosts,
    this.capabilities = const [],
    this.adult = false,
    this.installed = false,
    this.previous = '',
    this.token = '',
    this.error = '',
  });
  factory SourceModule.fromJson(Map<String, dynamic> json) => SourceModule(
    id: json['id'] as String? ?? '',
    name: json['name'] as String? ?? '',
    version: json['version'] as String? ?? '',
    description: json['description'] as String? ?? '',
    api: json['api'] as int? ?? 1,
    hosts: (json['hosts'] as List? ?? const []).whereType<String>().toList(),
    dynamicHosts: json['dynamicHosts'] is Map<String, dynamic>
        ? DynamicHostPolicy.fromJson(
            json['dynamicHosts'] as Map<String, dynamic>,
          )
        : null,
    capabilities: (json['capabilities'] as List? ?? const [])
        .whereType<String>()
        .toList(),
    adult: json['adult'] == true,
    installed: json['installed'] == true,
    previous: json['previous'] as String? ?? '',
    token: json['token'] as String? ?? '',
    error: json['error'] as String? ?? '',
  );
  final String id;
  final String name;
  final String version;
  final String description;
  final int api;
  final List<String> hosts;
  final DynamicHostPolicy? dynamicHosts;
  final List<String> capabilities;
  final bool adult;
  final bool installed;
  final String previous;
  final String token;
  final String error;
}

String describeDynamicHostPolicy(SourceModule module) {
  final policy = module.dynamicHosts;
  if (policy == null) return '';
  final protocol = policy.httpsOnly ? 'HTTPS' : 'HTTP / HTTPS';
  final summary = policy.isScript
      ? (policy.includeSubdomains
            ? tr('模块可自行注册任意 {0} 公网域名及子域名（最多 {1} 个），请仅安装信任来源的模块', [
                protocol,
                policy.max,
              ])
            : tr('模块可自行注册任意 {0} 公网域名（最多 {1} 个），请仅安装信任来源的模块', [
                protocol,
                policy.max,
              ]))
      : (policy.includeSubdomains
            ? tr('由 {0} 动态发现的 {1} 公网域名及子域名（最多 {2} 个）', [
                policy.sources.join(tr('、')),
                protocol,
                policy.max,
              ])
            : tr('由 {0} 动态发现的 {1} 公网域名（最多 {2} 个）', [
                policy.sources.join(tr('、')),
                protocol,
                policy.max,
              ]));
  if (!module.capabilities.contains('account')) return summary;
  return '$summary\n${tr('注意：该模块支持账号登录，账号凭证可能发往动态域名')}';
}

bool isDynamicHostWarning(SourceModule module) {
  final policy = module.dynamicHosts;
  if (policy == null) return false;
  return policy.isScript ||
      !policy.httpsOnly ||
      module.capabilities.contains('account');
}

class ModuleIndexEntry {
  const ModuleIndexEntry({
    required this.id,
    required this.name,
    required this.version,
    this.description = '',
    this.repo = '',
    this.owner = '',
    this.downloadUrl = '',
    this.adult = false,
    this.bundled = false,
  });
  factory ModuleIndexEntry.fromJson(Map<String, dynamic> json) =>
      ModuleIndexEntry(
        id: json['id'] as String? ?? '',
        name: json['name'] as String? ?? '',
        version: json['version'] as String? ?? '',
        description: json['description'] as String? ?? '',
        repo: json['repo'] as String? ?? '',
        owner: json['owner'] as String? ?? '',
        downloadUrl: json['downloadUrl'] as String? ?? '',
        adult: json['adult'] == true,
        bundled: json['bundled'] == true,
      );
  Map<String, Object?> toJson() => {
    'id': id,
    'name': name,
    'version': version,
    'description': description,
    'repo': repo,
    'owner': owner,
    'downloadUrl': downloadUrl,
    'adult': adult,
    'bundled': bundled,
  };
  final String id;
  final String name;
  final String version;
  final String description;
  final String repo;
  // '' = 原仓库 guoapp-modules；'Mnyyds' = 用户自己的仓库。
  final String owner;
  final String downloadUrl;
  final bool adult;
  final bool bundled;
}

class ModuleStore {
  const ModuleStore(this.entries, {this.warning = ''});
  final List<ModuleIndexEntry> entries;
  final String warning;
}

/// 模块 id 归一：仓库 zip 名常带 -guoapp 后缀（如 hentaigasm-guoapp），
/// 装进 APP 后 manifest id 是 hentaigasm；判定已装/更新时按归一 id 对齐，
/// 同版本不再误报安装/更新。
String canonicalModuleId(String id) =>
    id.trim().toLowerCase().replaceFirst(RegExp(r'[-_](guoapp|module)$'), '');

bool isNewerModuleVersion(String latest, String installed) {
  // 处理 v 前缀与 -DQ 等后缀：数字段逐段比，后缀不参与主版本判定。
  // 例：v1.0.18-DQ > 1.0.14-DQ；1.0.18-DQ 与 1.0.18 同版不显示更新。
  (List<int>, String)? parse(String version) {
    final clean = version.trim().replaceFirst(RegExp(r'^[vV]'), '');
    final match = RegExp(r'^(\d+(?:\.\d+)*)(.*)$').firstMatch(clean);
    if (match == null) return null;
    return (
      match.group(1)!.split('.').map(int.parse).toList(),
      match.group(2)!.trim(),
    );
  }

  final next = parse(latest);
  final current = parse(installed);
  if (next == null) return false;
  if (current == null) return latest.trim() != installed.trim();
  final length = next.$1.length > current.$1.length
      ? next.$1.length
      : current.$1.length;
  for (var index = 0; index < length; index++) {
    final a = index < next.$1.length ? next.$1[index] : 0;
    final b = index < current.$1.length ? current.$1[index] : 0;
    if (a != b) return a > b;
  }
  // 数字段相同：后缀里带数字时比后缀数字（beta2 > beta1），
  // 纯渠道后缀（-DQ）或无后缀视为同版。
  List<int> suffixNumbers(String suffix) => [
    for (final m in RegExp(r'\d+').allMatches(suffix))
      int.parse(m.group(0)!),
  ];
  final a = suffixNumbers(next.$2);
  final b = suffixNumbers(current.$2);
  for (var index = 0; index < a.length && index < b.length; index++) {
    if (a[index] != b[index]) return a[index] > b[index];
  }
  return a.length > b.length && b.isNotEmpty;
}

Map<String, String> get moduleCapabilityNames => {
  'search': tr('搜索'),
  'account': tr('账号登录'),
  'suggestions': tr('搜索联想'),
  'recommendations': tr('推荐'),
  'danmaku': tr('弹幕'),
  'devices': tr('设备注册'),
  'rankings': tr('榜单'),
  'seasons': tr('分季'),
  'cover': tr('封面'),
  'metadata': tr('补充信息'),
  'catalogState': tr('目录状态'),
};

String? missingSourceHint(Map<String, int> counts, String unit) {
  final total = counts.values.fold(0, (sum, count) => sum + count);
  return total == 0
      ? null
      : tr('有 {0} {1}来自未安装的站源，在 我的 › 模块 安装后恢复显示', [total, unit]);
}
