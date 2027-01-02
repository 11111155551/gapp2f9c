import 'package:flutter/material.dart';
import 'package:qr_flutter/qr_flutter.dart';

import '../../app_language.dart';
import '../../lan_share_server.dart';
import '../widgets/focus_ring.dart';

/// TV 局域网传输弹窗：把盒子的访问地址生成二维码，手机扫码直接打开，
/// 省去在遥控器/浏览器里手输长地址。多网卡时可切换地址，二维码跟随切换。
Future<void> openLanShareDialog(
  BuildContext context,
  LanShareServer server,
) async {
  await showDialog<void>(
    context: context,
    builder: (_) => _LanShareDialog(server: server),
  );
}

class _LanShareDialog extends StatefulWidget {
  const _LanShareDialog({required this.server});

  final LanShareServer server;

  @override
  State<_LanShareDialog> createState() => _LanShareDialogState();
}

class _LanShareDialogState extends State<_LanShareDialog> {
  int _selected = 0;

  List<String> get _urls => [
    for (final ip in widget.server.addresses)
      'http://$ip:${widget.server.port}/?token=${widget.server.token}',
  ];

  @override
  Widget build(BuildContext context) {
    final urls = _urls;
    if (_selected >= urls.length) _selected = 0;
    final current = urls.isEmpty ? '' : urls[_selected];
    final scheme = Theme.of(context).colorScheme;

    return AlertDialog(
      title: Text(tr('局域网传输')),
      content: SizedBox(
        width: 360,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          spacing: 14,
          children: [
            Container(
              padding: const EdgeInsets.all(16),
              decoration: BoxDecoration(
                color: Colors.white,
                borderRadius: BorderRadius.circular(16),
              ),
              child: QrImageView(
                data: current,
                version: QrVersions.auto,
                size: 220,
                eyeStyle: const QrEyeStyle(
                  eyeShape: QrEyeShape.square,
                  color: Colors.black,
                ),
                dataModuleStyle: const QrDataModuleStyle(
                  dataModuleShape: QrDataModuleShape.square,
                  color: Colors.black,
                ),
              ),
            ),
            Text(
              tr('手机与盒子连同一 Wi-Fi，扫码打开'),
              textAlign: TextAlign.center,
              style: TextStyle(fontSize: 14, color: scheme.onSurfaceVariant),
            ),
            if (urls.length > 1)
              Wrap(
                spacing: 8,
                runSpacing: 8,
                alignment: WrapAlignment.center,
                children: [
                  for (var index = 0; index < urls.length; index++)
                    ChoiceChip(
                      label: Text(widget.server.addresses[index]),
                      selected: _selected == index,
                      onSelected: (_) =>
                          setState(() => _selected = index),
                    ),
                ],
              ),
            Text(
              current,
              textAlign: TextAlign.center,
              style: const TextStyle(fontSize: 12, letterSpacing: 0.3),
            ),
          ],
        ),
      ),
      actions: [
        FocusRing(
          radius: 20,
          child: TextButton(
            onPressed: () async {
              await widget.server.stop();
              if (mounted) Navigator.of(context).pop();
            },
            child: Text(tr('停止服务')),
          ),
        ),
        FocusRing(
          radius: 20,
          child: FilledButton(
            onPressed: () => Navigator.of(context).pop(),
            child: Text(tr('关闭')),
          ),
        ),
      ],
    );
  }
}
