import 'package:flutter/material.dart';

import '../theme/app_theme.dart';
import '../theme/palette.dart';
import 'paper.dart';

/// A password box with "Show". The keyboard learns nothing from it.
class PasswordField extends StatefulWidget {
  const PasswordField({
    super.key,
    required this.controller,
    required this.label,
    this.enabled = true,
    this.autofocus = false,
    this.wrong = false,
    this.onChanged,
    this.onSubmitted,
  });

  final TextEditingController controller;
  final String label;
  final bool enabled;
  final bool autofocus;

  /// Edged in red. What is wrong is said under it, in a [Mistake].
  final bool wrong;
  final ValueChanged<String>? onChanged;
  final ValueChanged<String>? onSubmitted;

  @override
  State<PasswordField> createState() => _PasswordFieldState();
}

class _PasswordFieldState extends State<PasswordField> {
  var _shown = false;

  @override
  Widget build(BuildContext context) => Stack(
        alignment: Alignment.centerRight,
        children: [
          TextField(
            controller: widget.controller,
            enabled: widget.enabled,
            autofocus: widget.autofocus,
            obscureText: !_shown,
            keyboardType: TextInputType.visiblePassword,
            autocorrect: false,
            enableSuggestions: false,
            enableIMEPersonalizedLearning: false,
            autofillHints: const [],
            onChanged: widget.onChanged,
            onSubmitted: widget.onSubmitted,
            decoration: InputDecoration(
              labelText: widget.label,
              contentPadding: const EdgeInsets.fromLTRB(14, 10, 72, 9),
              enabledBorder: _edge(context),
              focusedBorder: _edge(context),
              floatingLabelStyle: widget.wrong
                  ? Theme.of(context)
                      .inputDecorationTheme
                      .labelStyle
                      ?.copyWith(color: context.palette.danger)
                  : null,
            ),
          ),
          Padding(
            padding: const EdgeInsets.only(right: 14),
            child: Semantics(
              label: '${_shown ? 'Hide' : 'Show'} ${widget.label}',
              excludeSemantics: true,
              button: true,
              onTap: _toggle,
              child: LinkButton(
                _shown ? 'Hide' : 'Show',
                color: context.palette.text,
                onPressed: _toggle,
              ),
            ),
          ),
        ],
      );

  /// Null leaves the edge to the theme.
  InputBorder? _edge(BuildContext context) => widget.wrong
      ? BoxBorderSide(BorderSide(color: context.palette.danger, width: 3))
      : null;

  void _toggle() => setState(() => _shown = !_shown);
}

/// Shown when a password is typed differently the second time.
const passwordsDiffer = 'The two passwords are not the same.';

/// A new password, typed twice, and what forgetting it means.
class NewPassword extends StatelessWidget {
  const NewPassword({
    super.key,
    required this.password,
    required this.again,
    this.autofocus = false,
    this.onSubmitted,
  });

  final TextEditingController password;
  final TextEditingController again;
  final bool autofocus;
  final VoidCallback? onSubmitted;

  /// Whether both hold the same password.
  static bool ready(
    TextEditingController password,
    TextEditingController again,
  ) =>
      password.text.isNotEmpty && password.text == again.text;

  @override
  Widget build(BuildContext context) => ListenableBuilder(
        listenable: Listenable.merge([password, again]),
        builder: (context, _) {
          // Not while the rest of it is still being typed.
          final differ =
              again.text.isNotEmpty && !password.text.startsWith(again.text);
          return Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              JoinedFields(
                children: [
                  PasswordField(
                    controller: password,
                    label: 'Password',
                    autofocus: autofocus,
                  ),
                  PasswordField(
                    controller: again,
                    label: 'Type it again',
                    wrong: differ,
                    onSubmitted: (_) => onSubmitted?.call(),
                  ),
                ],
              ),
              if (differ) const Mistake(passwordsDiffer),
              const Remark(
                'Write it down.',
                'PaperWarden does not keep this password. If you lose it, the '
                    'copy cannot be opened.',
              ),
            ],
          );
        },
      );
}
