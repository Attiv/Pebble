import 'package:cupertino_ui/cupertino_ui.dart';
import 'pebble_secondary.dart';
import 'package:flutter/foundation.dart';

import 'rust_api.dart';

typedef LoadMessageContact = Future<SavedContact?> Function({
  required String accountId,
  String? folderId,
  required String messageId,
  required String address,
  required bool Function() isCurrent,
});

enum ContactDetailAction { edit, favorite, compose }

typedef ContactDetailSelection = ({
  ContactDetailAction action,
  String? address,
});

class MessageContactSheet extends StatefulWidget {
  const MessageContactSheet({
    super.key,
    required this.address,
    required this.current,
    required this.loadContact,
    this.unavailableMessage,
    this.allowEditing = false,
    this.allowCompose = false,
  });

  final String address;
  final ValueListenable<bool> current;
  final Future<SavedContact?> Function() loadContact;
  final String? unavailableMessage;
  final bool allowEditing;
  final bool allowCompose;

  @override
  State<MessageContactSheet> createState() => _MessageContactSheetState();
}

class _MessageContactSheetState extends State<MessageContactSheet> {
  bool _loading = false;
  bool _selected = false;

  void _select(ContactDetailSelection selection) {
    if (_selected ||
        !mounted ||
        !widget.current.value ||
        ModalRoute.of(context)?.isCurrent != true) {
      return;
    }
    _selected = true;
    Navigator.pop(context, selection);
  }

  late Future<SavedContact?> _contact = _load();

  Future<SavedContact?> _load() async {
    if (!widget.current.value) return null;
    _loading = true;
    SavedContact? contact;
    try {
      contact = await widget.loadContact();
    } finally {
      _loading = false;
    }
    if (!mounted || !widget.current.value) return null;
    if (contact != null &&
        !contact.emails.any(
          (email) =>
              email.address.trim().toLowerCase() ==
              widget.address.toLowerCase(),
        )) {
      throw StateError('Contact address does not match');
    }
    return contact;
  }

  @override
  Widget build(BuildContext context) {
    final chinese = Localizations.localeOf(context).languageCode == 'zh';
    return ConstrainedBox(
      constraints: const BoxConstraints(maxWidth: 600),
      child: ValueListenableBuilder<bool>(
        valueListenable: widget.current,
        builder: (context, current, _) => FutureBuilder<SavedContact?>(
          future: _contact,
          builder: (context, snapshot) {
            final contact = current ? snapshot.data : null;
            return CupertinoActionSheet(
              title: PebbleEditorHeading(chinese ? '已保存联系人' : 'Saved contact', icon: CupertinoIcons.person_crop_circle),
              message: DefaultTextStyle.merge(
                style: TextStyle(
                  color: CupertinoColors.label.resolveFrom(context),
                ),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Text(widget.address, textDirection: TextDirection.ltr),
                    const SizedBox(height: 16),
                    if (!current)
                      Text(
                        widget.unavailableMessage ??
                            (chinese
                                ? '原邮件已不可用。'
                                : 'The original message is no longer available.'),
                      )
                    else if (snapshot.connectionState != ConnectionState.done)
                      Semantics(
                        label: chinese ? '正在加载联系人' : 'Loading contact',
                        child: CupertinoActivityIndicator(
                          animating: ModalRoute.isCurrentOf(context) ?? true,
                        ),
                      )
                    else if (snapshot.hasError)
                      Semantics(
                        liveRegion: true,
                        child: Text(
                          chinese
                              ? '无法读取联系人。请重试。'
                              : 'Could not read contact. Please retry.',
                        ),
                      )
                    else if (contact == null)
                      Text(
                        chinese
                            ? '此地址没有已保存的联系人。'
                            : 'No saved contact for this address.',
                      )
                    else ...[
                      Semantics(
                        header: true,
                        child: Text(
                          contact.displayName.trim().isEmpty
                              ? widget.address
                              : contact.displayName,
                          style: const TextStyle(
                            fontSize: 20,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                      ),
                      if (contact.isFavorite)
                        Text(chinese ? '收藏联系人' : 'Favorite contact'),
                      for (final email in contact.emails) ...[
                        const SizedBox(height: 16),
                        Text(
                          [
                            switch (email.label) {
                              'work' => chinese ? '工作' : 'Work',
                              'personal' => chinese ? '个人' : 'Personal',
                              _ => chinese ? '其他' : 'Other',
                            },
                            if (email.isPrimary)
                              chinese ? '主要邮箱' : 'Primary email',
                          ].join(' · '),
                        ),
                        Text(email.address, textDirection: TextDirection.ltr),
                      ],
                      if (contact.notes.trim().isNotEmpty) ...[
                        const SizedBox(height: 16),
                        Text(
                          chinese ? '备注' : 'Notes',
                          style: const TextStyle(fontWeight: FontWeight.w600),
                        ),
                        Text(contact.notes),
                      ],
                    ],
                  ],
                ),
              ),
              actions: [
                if (current && contact != null && widget.allowEditing) ...[
                  CupertinoActionSheetAction(
                    onPressed: () => _select((
                      action: ContactDetailAction.edit,
                      address: null,
                    )),
                    child: Text(chinese ? '编辑联系人' : 'Edit contact'),
                  ),
                  CupertinoActionSheetAction(
                    onPressed: () => _select((
                      action: ContactDetailAction.favorite,
                      address: null,
                    )),
                    child: Text(
                      contact.isFavorite
                          ? (chinese ? '取消收藏' : 'Remove favorite')
                          : (chinese ? '收藏联系人' : 'Add favorite'),
                    ),
                  ),
                ],
                if (current && contact != null && widget.allowCompose)
                  for (final email in contact.emails)
                    CupertinoActionSheetAction(
                      onPressed: () => _select((
                        action: ContactDetailAction.compose,
                        address: email.address,
                      )),
                      child: Text(
                        '${chinese ? '写邮件至' : 'Compose to'}: ${email.address}',
                        textDirection: TextDirection.ltr,
                      ),
                    ),
                if (current && snapshot.hasError)
                  CupertinoActionSheetAction(
                    onPressed: () {
                      if (!mounted ||
                          _loading ||
                          !widget.current.value ||
                          ModalRoute.of(context)?.isCurrent != true) {
                        return;
                      }
                      setState(() {
                        _contact = _load();
                      });
                    },
                    child: Text(chinese ? '重试' : 'Retry'),
                  ),
              ],
              cancelButton: CupertinoActionSheetAction(
                onPressed: () {
                  if (context.mounted &&
                      ModalRoute.of(context)?.isCurrent == true) {
                    Navigator.pop(context);
                  }
                },
                child: Text(chinese ? '完成' : 'Done'),
              ),
            );
          },
        ),
      ),
    );
  }
}
