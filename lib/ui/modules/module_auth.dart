import 'package:flutter/material.dart';

import '../../app_flavor.dart';
import '../../app_language.dart';
import '../../local_store.dart';
import '../users/password_dialog.dart';
import '../widgets/focus_ring.dart';
import '../widgets/form_text_field.dart';

/// 安装/更新模块前的门禁：仅安卓 TV 版要求模块密码，手机/iOS 直接放行。
/// 返回 true 表示通过，可以继续后续动作；false 表示取消或密码错误。
Future<bool> requireModuleAuth(BuildContext context, LocalStore store) async {
  if (!isTelevisionFlavor) return true;
  if (!store.modulePasswordProtected) return true;
  return showPasswordDialog(
    context,
    title: tr('模块密码'),
    helper: tr('安装或更新模块需要输入模块密码'),
    onSubmit: (pin) async {
      final ok = await store.verifyModulePassword(pin);
      if (!ok) throw StateError(tr('密码不正确'));
    },
  );
}

/// 设置/修改/清除模块密码。已设密码时先验旧密码，再填新密码。
Future<void> openModulePasswordDialog(
  BuildContext context,
  LocalStore store,
) async {
  if (!isTelevisionFlavor) return;
  if (store.modulePasswordProtected) {
    final verified = await showPasswordDialog(
      context,
      title: tr('验证模块密码'),
      helper: tr('修改模块密码需要先输入当前密码'),
      onSubmit: (pin) async {
        final ok = await store.verifyModulePassword(pin);
        if (!ok) throw StateError(tr('密码不正确'));
      },
    );
    if (!verified || !context.mounted) return;
  }
  if (!context.mounted) return;
  await showDialog<void>(
    context: context,
    builder: (_) => _ModulePasswordDialog(store: store),
  );
}

class _ModulePasswordDialog extends StatefulWidget {
  const _ModulePasswordDialog({required this.store});
  final LocalStore store;

  @override
  State<_ModulePasswordDialog> createState() => _ModulePasswordDialogState();
}

class _ModulePasswordDialogState extends State<_ModulePasswordDialog> {
  final _first = TextEditingController();
  final _second = TextEditingController();
  var _busy = false;
  String? _error;

  @override
  void dispose() {
    _first.dispose();
    _second.dispose();
    super.dispose();
  }

  Future<void> _submit() async {
    if (_busy) return;
    final first = _first.text;
    final second = _second.text;
    if (first.isEmpty) {
      setState(() => _error = tr('请输入模块密码'));
      return;
    }
    if (first != second) {
      setState(() => _error = tr('两次输入的密码不一致'));
      return;
    }
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      await widget.store.setModulePassword(first);
      if (mounted) Navigator.of(context).pop();
    } catch (failure) {
      if (mounted) {
        setState(() {
          _busy = false;
          _error = failure is StateError ? failure.message : '$failure';
        });
      }
    }
  }

  Future<void> _clear() async {
    if (_busy) return;
    setState(() => _busy = true);
    try {
      await widget.store.setModulePassword(null);
      if (mounted) Navigator.of(context).pop();
    } catch (failure) {
      if (mounted) {
        setState(() {
          _busy = false;
          _error = failure is StateError ? failure.message : '$failure';
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
    title: Text(tr('设置模块密码')),
    content: SizedBox(
      width: 352,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        spacing: 12,
        children: [
          FormTextField(
            controller: _first,
            autofocus: true,
            obscure: true,
            enabled: !_busy,
            onSubmitted: (_) => _submit(),
            decoration: InputDecoration(
              labelText: tr('新密码'),
              helperText: tr('6 至 128 个字符'),
            ),
          ),
          FormTextField(
            controller: _second,
            obscure: true,
            enabled: !_busy,
            onSubmitted: (_) => _submit(),
            decoration: InputDecoration(
              labelText: tr('确认密码'),
              errorText: _error,
            ),
          ),
        ],
      ),
    ),
    actions: [
      if (widget.store.modulePasswordProtected)
        FocusRing(
          radius: 20,
          child: TextButton(
            onPressed: _busy ? null : _clear,
            child: Text(tr('清除密码')),
          ),
        ),
      FocusRing(
        radius: 20,
        child: TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: Text(tr('取消')),
        ),
      ),
      FocusRing(
        radius: 20,
        child: FilledButton(
          onPressed: _busy ? null : _submit,
          child: Text(_busy ? tr('保存中…') : tr('保存')),
        ),
      ),
    ],
  );
}
