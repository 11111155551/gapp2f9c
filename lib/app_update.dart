const appBuildChannel = String.fromEnvironment('BUILD_CHANNEL');

int baseBuildNumber(String buildNumber) =>
    (int.tryParse(buildNumber) ?? 0) % 1000;

String formatDisplayVersion(
  String version, {
  String channel = appBuildChannel,
}) {
  // 界面只显示版本名（如 2.0.0），构建号不外露。
  final trimmedVersion = version.trim().split('+').first;
  if (trimmedVersion.isEmpty) return '';
  final trimmedChannel = channel.trim();
  if (trimmedChannel.isEmpty) return trimmedVersion;
  return '$trimmedVersion ($trimmedChannel)';
}
