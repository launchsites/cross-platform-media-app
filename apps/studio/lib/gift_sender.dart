import 'dart:math' as math;

import 'package:material_ui/material_ui.dart';
import 'package:studio_telegram/studio_telegram.dart';

import 'gift_tag.dart';

Future<GiftTag?> chooseGiftRecipient(
  BuildContext context,
  TelegramAccount account,
) => showDialog<GiftTag>(
  context: context,
  builder: (_) => _GiftRecipientDialog(account),
);

class _GiftRecipientDialog extends StatefulWidget {
  const _GiftRecipientDialog(this.account);
  final TelegramAccount account;

  @override
  State<_GiftRecipientDialog> createState() => _GiftRecipientDialogState();
}

typedef _Contact = ({int id, String name});

class _GiftRecipientDialogState extends State<_GiftRecipientDialog> {
  final _id = TextEditingController();
  final _year = TextEditingController(text: DateTime.now().year.toString());
  final _form = GlobalKey<FormState>();
  List<int>? _ids;
  int _next = 0;
  final _contacts = <_Contact>[];
  _Contact? _chosen;
  bool _loading = false;
  String? _notice;

  @override
  void dispose() {
    _id.dispose();
    _year.dispose();
    super.dispose();
  }

  Future<_Contact?> _contact(int id) async {
    final user = await widget.account.request('getUser', {'user_id': id});
    final type = user['type'];
    if (user['@type'] != 'user' ||
        user['id'] != id ||
        type is! Map ||
        type['@type'] != 'userTypeRegular' ||
        user['is_contact'] == false) {
      return null;
    }
    final name = [
      user['first_name'],
      user['last_name'],
    ].whereType<String>().join(' ').trim();
    return (id: id, name: name.isEmpty ? 'Telegram contact' : name);
  }

  Future<void> _load() async {
    if (_loading) return;
    setState(() {
      _loading = true;
      _notice = null;
    });
    try {
      if (_ids == null) {
        final result = await widget.account.request('getContacts');
        if (!mounted) return;
        final ids = result['user_ids'];
        if (result['@type'] != 'users' || ids is! List) {
          throw const FormatException();
        }
        _ids = ids
            .whereType<int>()
            .where(GiftTag.validRecipient)
            .toSet()
            .toList();
      }
      // Resolve only the requested page and keep native request concurrency low.
      final ids = _ids!;
      final end = math.min(_next + 20, ids.length);
      while (_next < end &&
          mounted &&
          ModalRoute.of(context)?.isCurrent == true) {
        final limit = math.min(_next + 4, end);
        final batch = await Future.wait(
          ids.sublist(_next, limit).map(_contact),
        );
        if (!mounted) return;
        _contacts.addAll(batch.whereType<_Contact>());
        _next = limit;
      }
      if (_contacts.isEmpty) {
        _notice = 'No contacts to show yet. You can enter a user ID.';
      }
    } catch (_) {
      _notice = 'Couldn’t load contacts. Try again or enter a user ID.';
    } finally {
      if (mounted) setState(() => _loading = false);
    }
  }

  void _confirm() {
    if (!_form.currentState!.validate()) return;
    Navigator.of(context).pop(
      GiftTag.forRecipient(
        telegramUserId: int.parse(_id.text.trim()),
        year: int.parse(_year.text.trim()),
      ),
    );
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
    scrollable: true,
    title: const Text('Christmas gift'),
    content: SizedBox(
      width: 420,
      child: Form(
        key: _form,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          mainAxisSize: MainAxisSize.min,
          children: [
            const Text(
              'Everyone in the shared channel can watch this video. The tag gives one person a Christmas greeting in Studio. It sends no direct message.',
            ),
            const SizedBox(height: 20),
            TextFormField(
              controller: _id,
              keyboardType: TextInputType.number,
              decoration: InputDecoration(
                labelText: 'Telegram user ID',
                helperText: _chosen?.name ?? 'A phone number won’t work here.',
              ),
              onChanged: (_) {
                if (_chosen != null) setState(() => _chosen = null);
              },
              validator: (value) {
                final text = value?.trim() ?? '';
                return RegExp(r'^[1-9][0-9]{0,12}$').hasMatch(text) &&
                        GiftTag.validRecipient(int.parse(text))
                    ? null
                    : 'Enter a valid numeric Telegram user ID.';
              },
            ),
            if (_ids == null || _next < _ids!.length)
              TextButton(
                onPressed: _loading ? null : _load,
                child: Text(
                  _loading
                      ? 'Loading contacts…'
                      : _next == 0
                      ? 'Choose from Telegram contacts'
                      : 'Load more contacts',
                ),
              ),
            if (_notice != null) Text(_notice!),
            if (_contacts.isNotEmpty)
              SizedBox(
                height: math.min(200.0, _contacts.length * 80.0),
                child: ListView.builder(
                  primary: false,

                  itemCount: _contacts.length,
                  itemBuilder: (context, i) {
                    final contact = _contacts[i];
                    return ListTile(
                      title: Text(
                        contact.name,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                      subtitle: Text('ID ${contact.id}'),
                      selected: _chosen == contact,
                      onTap: () => setState(() {
                        _chosen = contact;
                        _id.text = contact.id.toString();
                      }),
                    );
                  },
                ),
              ),
            const SizedBox(height: 12),
            TextFormField(
              controller: _year,
              keyboardType: TextInputType.number,
              decoration: const InputDecoration(labelText: 'Christmas year'),
              validator: (value) {
                final text = value?.trim() ?? '';
                return RegExp(r'^[0-9]{4}$').hasMatch(text) &&
                        GiftTag.validYear(int.parse(text))
                    ? null
                    : 'Enter a year from 2000 to 9999.';
              },
            ),
          ],
        ),
      ),
    ),
    actions: [
      TextButton(
        onPressed: () => Navigator.of(context).pop(),
        child: const Text('Cancel'),
      ),
      FilledButton(onPressed: _confirm, child: const Text('Add gift tag')),
    ],
  );
}
