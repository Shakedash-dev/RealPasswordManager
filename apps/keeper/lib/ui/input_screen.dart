import 'package:material_ui/material_ui.dart';
import 'package:rps_core/rps_core.dart';

import 'nav.dart';

/// Secret typed on the phone (never touches the host).
class InputSecretScreen extends StatefulWidget {
  final Prompt prompt;
  const InputSecretScreen({super.key, required this.prompt});

  @override
  State<InputSecretScreen> createState() => _InputSecretScreenState();
}

class _InputSecretScreenState extends State<InputSecretScreen> {
  final _c = TextEditingController();
  bool _obscure = true;

  @override
  void dispose() {
    _c.clear();
    _c.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final p = widget.prompt;
    final multiline =
        p.type == SecretType.note || p.type == SecretType.seedPhrase;
    return Scaffold(
      appBar: AppBar(
        title: Text(p.title),
        leading: IconButton(
          icon: const Icon(Icons.close),
          onPressed: () => popSelf(context),
        ),
      ),
      body: SafeArea(
        child: Padding(
          padding: const EdgeInsets.all(16),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text('Requested by ${p.hostName}'),
              const SizedBox(height: 16),
              TextField(
                key: const Key('secret-input'),
                controller: _c,
                autofocus: true,
                obscureText: _obscure && !multiline,
                enableSuggestions: false,
                autocorrect: false,
                keyboardType: multiline
                    ? TextInputType.multiline
                    : TextInputType.visiblePassword,
                maxLines: multiline ? 6 : 1,
                decoration: InputDecoration(
                  border: const OutlineInputBorder(),
                  labelText: 'Secret',
                  suffixIcon: multiline
                      ? null
                      : IconButton(
                          icon: Icon(
                            _obscure ? Icons.visibility : Icons.visibility_off,
                          ),
                          onPressed: () => setState(() => _obscure = !_obscure),
                        ),
                ),
              ),
              const Spacer(),
              SizedBox(
                width: double.infinity,
                child: FilledButton(
                  key: const Key('save'),
                  onPressed: () {
                    if (_c.text.isEmpty) return;
                    popSelf(context, _c.text);
                  },
                  child: const Text('Save'),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
