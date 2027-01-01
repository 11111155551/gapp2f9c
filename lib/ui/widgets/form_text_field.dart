import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../native_text_input.dart';
import '../app_scope.dart';
import 'group_card.dart';

class FormTextField extends StatelessWidget {
  const FormTextField({
    super.key,
    required this.controller,
    required this.decoration,
    this.focusNode,
    this.obscure = false,
    this.url = false,
    this.multiline = false,
    this.enabled = true,
    this.autofocus = false,
    this.maxLength,
    this.onSubmitted,
    this.onChanged,
  });
  final TextEditingController controller;
  final InputDecoration decoration;
  final FocusNode? focusNode;
  final bool obscure;
  final bool url;
  final bool multiline;
  final bool enabled;
  final bool autofocus;
  final int? maxLength;
  final ValueChanged<String>? onSubmitted;
  final ValueChanged<String>? onChanged;

  /// 调用方只给 label/hint 时补玻璃输入框样式（填充/描边/圆角 16）；
  /// 调用方已写 border/filled 的保持原样。
  InputDecoration _styled(BuildContext context) {
    if (decoration.border != null || decoration.filled != null) {
      return decoration;
    }
    final theme = glassOverlayTheme(context).inputDecorationTheme;
    return decoration.copyWith(
      filled: theme.filled,
      fillColor: theme.fillColor,
      hintStyle: decoration.hintStyle ?? theme.hintStyle,
      labelStyle: decoration.labelStyle ?? theme.labelStyle,
      floatingLabelStyle:
          decoration.floatingLabelStyle ?? theme.floatingLabelStyle,
      helperStyle: decoration.helperStyle ?? theme.helperStyle,
      contentPadding: decoration.contentPadding ?? theme.contentPadding,
      border: theme.border,
      enabledBorder: theme.enabledBorder,
      focusedBorder: theme.focusedBorder,
      disabledBorder: theme.disabledBorder,
    );
  }

  @override
  Widget build(BuildContext context) =>
      AppScope.of(context).television &&
          defaultTargetPlatform == TargetPlatform.android
      ? _TelevisionTextField(field: this)
      : TextField(
          controller: controller,
          focusNode: focusNode,
          enabled: enabled,
          autofocus: autofocus,
          obscureText: obscure,
          minLines: !obscure && multiline ? 2 : 1,
          maxLines: !obscure && multiline ? 4 : 1,
          keyboardType: !obscure && multiline
              ? TextInputType.multiline
              : url
              ? TextInputType.url
              : null,
          enableSuggestions: !obscure && !url && !multiline,
          autocorrect: !obscure && !url && !multiline,
          inputFormatters: [
            if (maxLength != null) LengthLimitingTextInputFormatter(maxLength),
          ],
          onSubmitted: onSubmitted,
          onChanged: onChanged,
          decoration: _styled(context),
        );
}

class _TelevisionTextField extends StatefulWidget {
  const _TelevisionTextField({required this.field});
  final FormTextField field;

  @override
  State<_TelevisionTextField> createState() => _TelevisionTextFieldState();
}

class _TelevisionTextFieldState extends State<_TelevisionTextField> {
  final _focus = FocusNode();
  var _editing = false;

  FormTextField get _field => widget.field;
  FocusNode get _focusNode => _field.focusNode ?? _focus;

  @override
  void didUpdateWidget(_TelevisionTextField oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (_editing && !_field.enabled) NativeTextInput.stop();
  }

  @override
  void dispose() {
    if (_editing) NativeTextInput.stop();
    _focus.dispose();
    super.dispose();
  }

  void _edit() {
    setState(() => _editing = true);
    NativeTextInput.start(
      _field.controller.text,
      search: false,
      password: _field.obscure,
      url: _field.url,
      multiline: !_field.obscure && _field.multiline,
      maxLength: _field.maxLength,
      onChanged: (text) {
        if (mounted) _field.controller.text = text;
        _field.onChanged?.call(text);
      },
      onDone: (text, submit) {
        if (!mounted) return;
        setState(() => _editing = false);
        _field.controller.text = text;
        if (submit) _field.onSubmitted?.call(text);
      },
    );
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: Listenable.merge([_field.controller, _focusNode]),
    builder: (context, _) {
      final text = _field.controller.text;
      return InkWell(
        focusNode: _focusNode,
        autofocus: _field.autofocus,
        canRequestFocus: _field.enabled,
        focusColor: Colors.transparent,
        borderRadius: BorderRadius.circular(16),
        onTap: _field.enabled ? _edit : null,
        child: InputDecorator(
          decoration: _field._styled(context).copyWith(enabled: _field.enabled),
          isFocused: _focusNode.hasFocus,
          isEmpty: text.isEmpty,
          child: Text.rich(
            TextSpan(
              text: _field.obscure ? '•' * text.length : text,
              children: [
                if (_editing)
                  WidgetSpan(
                    alignment: PlaceholderAlignment.middle,
                    child: Container(
                      width: 2,
                      height: 18,
                      margin: const EdgeInsets.only(left: 1),
                      color: Theme.of(context).colorScheme.onSurface,
                    ),
                  ),
              ],
            ),
            maxLines: !_field.obscure && _field.multiline ? 4 : 1,
            overflow: TextOverflow.ellipsis,
            style: Theme.of(context).textTheme.bodyLarge,
          ),
        ),
      );
    },
  );
}
