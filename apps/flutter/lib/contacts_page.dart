import 'dart:async';

import 'package:cupertino_ui/cupertino_ui.dart';

import 'message_contact_sheet.dart';
import 'pebble_empty_state.dart';
import 'pebble_touch.dart';
import 'pebble_tokens.dart';
import 'contact_editor.dart';
import 'contact_files_page.dart';
import 'mail_actions.dart';
import 'rust_api.dart';

typedef LoadContacts = Future<SavedContactPage> Function({
  String? query,
  required bool favoriteOnly,
  required int offset,
});

class ContactsController extends ChangeNotifier {
  ContactsController(this._loadContacts);

  LoadContacts _loadContacts;
  Timer? _search;
  bool _started = false;
  bool _disposed = false;
  int _offset = 0;
  int revision = 0;
  String query = '';
  bool favoriteOnly = false;
  bool loading = false;
  bool hasError = false;
  bool hasMore = false;
  List<SavedContact> contacts = const [];

  void sourceChanged() {
    if (_started) refresh();
  }

  void ensureLoaded() {
    if (!_started) refresh();
  }

  void updateLoader(LoadContacts loader) {
    if (identical(_loadContacts, loader)) return;
    _loadContacts = loader;
    if (_started) refresh();
  }

  void search(String value) {
    final changed = query.trim() != value.trim();
    query = value;
    if (changed) _reset(debounce: true);
  }

  void filterFavorites(bool value) {
    if (favoriteOnly == value) return;
    favoriteOnly = value;
    refresh();
  }

  void refresh() => _reset();

  void _reset({bool debounce = false}) {
    if (_disposed) return;
    _started = true;
    _search?.cancel();
    final request = ++revision;
    contacts = const [];
    _offset = 0;
    hasMore = false;
    hasError = false;
    loading = true;
    notifyListeners();
    if (debounce) {
      _search = Timer(const Duration(milliseconds: 250), () => _fetch(request));
    } else {
      unawaited(_fetch(request));
    }
  }

  void loadMore() {
    if (_disposed || loading || (!hasMore && !hasError)) return;
    loading = true;
    hasError = false;
    notifyListeners();
    unawaited(_fetch(revision));
  }

  Future<void> _fetch(int request) async {
    try {
      final page = await _loadContacts(
        query: query.trim().isEmpty ? null : query.trim(),
        favoriteOnly: favoriteOnly,
        offset: _offset,
      );
      if (_disposed || revision != request) return;
      final ids = contacts.map((contact) => contact.id).toSet();
      contacts = List.unmodifiable([
        ...contacts,
        ...page.contacts.where((contact) => ids.add(contact.id)),
      ]);
      _offset += page.contacts.length;
      hasMore = page.hasMore;
    } catch (_) {
      if (_disposed || revision != request) return;
      hasError = true;
    }
    loading = false;
    notifyListeners();
  }

  @override
  void dispose() {
    _disposed = true;
    _search?.cancel();
    revision++;
    super.dispose();
  }
}

class ContactsPage extends StatefulWidget {
  const ContactsPage({
    super.key,
    required this.controller,
    this.profileDirectory,
    this.actions,
    this.onCompose,
  });

  final ContactsController controller;
  final String? profileDirectory;
  final ProfileMailActions? actions;
  final Future<void> Function(String address, bool Function() isCurrent)?
  onCompose;

  @override
  State<ContactsPage> createState() => _ContactsPageState();
}

class _ContactsPageState extends State<ContactsPage> {
  late final _query = TextEditingController(text: widget.controller.query);
  ValueNotifier<bool>? _detailsCurrent;
  int? _detailsRevision;
  ValueNotifier<bool>? _editorCurrent;
  int? _editorRevision;
  int _scope = 0;
  bool _working = false;
  bool _writeError = false;
  bool get _canEdit =>
      widget.profileDirectory != null && widget.actions != null;

  @override
  void initState() {
    super.initState();
    widget.controller.ensureLoaded();
    widget.controller.addListener(_controllerChanged);
  }

  @override
  void didUpdateWidget(ContactsPage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.profileDirectory != widget.profileDirectory ||
        oldWidget.actions != widget.actions ||
        oldWidget.controller != widget.controller) {
      _scope++;
      _invalidateDetails();
      _invalidateEditor();
      _writeError = false;
    }
    if (oldWidget.controller != widget.controller) {
      oldWidget.controller.removeListener(_controllerChanged);
      _query.text = widget.controller.query;
      widget.controller.ensureLoaded();
      widget.controller.addListener(_controllerChanged);
    }
  }

  void _controllerChanged() {
    if (_detailsRevision != widget.controller.revision) {
      _invalidateDetails();
    }
    if (_editorRevision != widget.controller.revision) {
      _invalidateEditor();
    }
  }

  void _invalidateEditor() {
    final current = _editorCurrent;
    if (current == null) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (identical(current, _editorCurrent)) current.value = false;
    });
  }

  void _invalidateDetails() {
    final current = _detailsCurrent;
    if (current == null) return;
    // The root modal is outside this page's build/dispose subtree.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (identical(_detailsCurrent, current)) current.value = false;
    });
  }

  @override
  void dispose() {
    widget.controller.removeListener(_controllerChanged);
    _scope++;
    _invalidateDetails();
    _invalidateEditor();
    _query.dispose();
    super.dispose();
  }

  Future<void> _openContact(SavedContact contact, int revision) async {
    if (!mounted ||
        _working ||
        _detailsCurrent != null ||
        revision != widget.controller.revision ||
        !widget.controller.contacts.any((value) => identical(value, contact)) ||
        contact.emails.isEmpty) {
      return;
    }
    final current = ValueNotifier(true);
    _detailsCurrent = current;
    _detailsRevision = widget.controller.revision;
    final chinese = Localizations.localeOf(context).languageCode == 'zh';
    try {
      final scope = _scope;
      final selection = await showCupertinoModalPopup<ContactDetailSelection>(
        context: context,
        barrierColor: CupertinoColors.systemBackground.resolveFrom(context),
        builder: (context) => MessageContactSheet(
          address: _primaryEmail(contact),
          current: current,
          loadContact: () async => contact,
          allowEditing: _canEdit,
          allowCompose: widget.onCompose != null,
          unavailableMessage: chinese
              ? '联系人列表已更新。请关闭后重新选择。'
              : 'The contact list has changed. Close and select again.',
        ),
      );
      bool currentScope() =>
          mounted &&
          current.value &&
          scope == _scope &&
          revision == widget.controller.revision;
      if (selection == null || !currentScope()) return;
      switch (selection.action) {
        case ContactDetailAction.edit:
          await _editContact(contact.id);
        case ContactDetailAction.favorite:
          await _toggleFavorite(contact);
        case ContactDetailAction.compose:
          final compose = widget.onCompose;
          if (compose != null && selection.address != null) {
            setState(() => _working = true);
            try {
              await compose(selection.address!, currentScope);
            } finally {
              if (mounted) setState(() => _working = false);
            }
          }
      }
    } finally {
      current.value = false;
      if (identical(_detailsCurrent, current)) _detailsCurrent = null;
      current.dispose();
    }
  }

  Future<bool> _authorize(
    String directory,
    ProfileMailActions actions,
    bool Function() current,
  ) async {
    if (!actions.authorized) {
      final zh = Localizations.localeOf(context).languageCode == 'zh';
      final allow = await showCupertinoDialog<bool>(
        context: context,
        builder: (context) => CupertinoAlertDialog(
          title: Text(zh ? '允许编辑此资料库？' : 'Allow editing this profile?'),
          content: Text(
            zh ? '请先关闭使用同一资料库的原客户端。联系人更改只保存到本地，启用编辑也会重试已有邮件更改。' : 'Close the other client using this profile first. Contact changes stay local. Enabling editing also retries saved mail changes.',
          ),
          actions: [
            CupertinoDialogAction(
              onPressed: () => Navigator.pop(context, false),
              child: Text(zh ? '取消' : 'Cancel'),
            ),
            CupertinoDialogAction(
              onPressed: () => Navigator.pop(context, true),
              child: Text(zh ? '允许编辑' : 'Allow editing'),
            ),
          ],
        ),
      );
      if (allow != true || !current()) return false;
    }
    return current() &&
        await actions.authorize(expectedDirectory: directory) &&
        current();
  }

  Future<void> _editContact([String? id]) async {
    final directory = widget.profileDirectory;
    final actions = widget.actions;
    if (!_canEdit || _working || directory == null || actions == null) return;
    final scope = _scope;
    final revision = widget.controller.revision;
    final current = ValueNotifier(true);
    _editorCurrent = current;
    _editorRevision = revision;
    bool currentScope() =>
        mounted &&
        current.value &&
        scope == _scope &&
        revision == widget.controller.revision;
    setState(() {
      _working = true;
      _writeError = false;
    });
    try {
      if (!await _authorize(directory, actions, currentScope)) return;
      final snapshot = id == null
          ? null
          : await actions.contactForEditing(
              directory: directory,
              contactId: id,
              isCurrent: currentScope,
            );
      if (!mounted || !currentScope()) return;
      final changed = await Navigator.of(context, rootNavigator: true)
          .push<bool>(
            CupertinoPageRoute(
              builder: (_) => ContactEditor(
                directory: directory,
                actions: actions,
                current: current,
                isCurrent: currentScope,
                initial: snapshot,
              ),
            ),
          );
      if (changed == true && currentScope()) widget.controller.refresh();
    } catch (_) {
      if (currentScope()) setState(() => _writeError = true);
    } finally {
      _editorCurrent = null;
      _editorRevision = null;
      current.value = false;
      current.dispose();
      if (mounted) setState(() => _working = false);
    }
  }

  Future<void> _toggleFavorite(SavedContact contact) async {
    final directory = widget.profileDirectory;
    final actions = widget.actions;
    if (directory == null || actions == null || _working) return;
    final scope = _scope;
    final revision = widget.controller.revision;
    bool current() =>
        mounted && scope == _scope && revision == widget.controller.revision;
    setState(() {
      _working = true;
      _writeError = false;
    });
    try {
      if (!await _authorize(directory, actions, current)) return;
      final snapshot = await actions.contactForEditing(
        directory: directory,
        contactId: contact.id,
        isCurrent: current,
      );
      if (!current() || snapshot.isFavorite != contact.isFavorite) {
        throw StateError('Contact changed');
      }
      await actions.setContactFavorite(
        directory: directory,
        expected: snapshot,
        isFavorite: !snapshot.isFavorite,
        isCurrent: current,
      );
      if (current()) widget.controller.refresh();
    } catch (_) {
      if (current()) setState(() => _writeError = true);
    } finally {
      if (mounted) setState(() => _working = false);
    }
  }

  Future<void> _contactFiles() async {
    final directory = widget.profileDirectory;
    final actions = widget.actions;
    if (_working || directory == null || actions == null) return;
    final scope = _scope;
    final revision = widget.controller.revision;
    final current = ValueNotifier(true);
    _editorCurrent = current;
    _editorRevision = revision;
    bool isCurrent() =>
        mounted &&
        current.value &&
        scope == _scope &&
        revision == widget.controller.revision;
    setState(() {
      _working = true;
      _writeError = false;
    });
    try {
      if (!await _authorize(directory, actions, isCurrent) ||
          !mounted ||
          !isCurrent()) {
        return;
      }
      await Navigator.of(context, rootNavigator: true).push<void>(
        CupertinoPageRoute(
          builder: (_) => ContactFilesPage(
            directory: directory,
            actions: actions,
            current: current,
            isCurrent: isCurrent,
          ),
        ),
      );
      if (isCurrent()) widget.controller.refresh();
    } catch (_) {
      if (isCurrent()) setState(() => _writeError = true);
    } finally {
      _editorCurrent = null;
      _editorRevision = null;
      current.value = false;
      current.dispose();
      if (mounted) setState(() => _working = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final chinese = Localizations.localeOf(context).languageCode == 'zh';
    final state = widget.controller;
    final touch = PebbleTouch.enabled;
    final secondaryInk = CupertinoColors.label
        .resolveFrom(context)
        .withValues(alpha: 0.72);
    return ListenableBuilder(
      listenable: state,
      builder: (context, _) => CupertinoPageScaffold(
        key: const ValueKey('contacts-page'),
        child: LayoutBuilder(
          builder: (context, constraints) {
            final inset = constraints.maxWidth > 840
                ? (constraints.maxWidth - 800) / 2
                : 20.0;
            return CustomScrollView(
              slivers: [
                CupertinoSliverNavigationBar(
                  largeTitle: Text(chinese ? '联系人' : 'Contacts'),
                  trailing: CupertinoButton(
                    key: const ValueKey('refresh-contacts'),
                    padding: EdgeInsets.zero,
                    minimumSize: const Size(44, 44),
                    onPressed: state.loading ? null : state.refresh,
                    child: Icon(
                      CupertinoIcons.refresh,
                      semanticLabel: chinese ? '刷新联系人' : 'Refresh contacts',
                    ),
                  ),
                ),
                SliverPadding(
                  padding: EdgeInsets.fromLTRB(inset, 16, inset, 12),
                  sliver: SliverToBoxAdapter(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        if (_canEdit)
                          Wrap(
                            spacing: 8,
                            runSpacing: 8,
                            children: [
                              CupertinoButton(
                                key: const ValueKey('new-contact'),
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 14,
                                  vertical: 7,
                                ),
                                minimumSize: touch ? const Size(48, 48) : const Size(0, 32),
                                borderRadius: BorderRadius.circular(
                                  PebbleRadius.pill,
                                ),
                                color: PebbleColors.hover.resolveFrom(context),
                                onPressed: _working
                                    ? null
                                    : () => _editContact(),
                                child: Row(
                                  mainAxisSize: MainAxisSize.min,
                                  children: [
                                    Icon(
                                      CupertinoIcons.add,
                                      size: 14,
                                      color: PebbleColors.text.resolveFrom(
                                        context,
                                      ),
                                    ),
                                    const SizedBox(width: 5),
                                    Text(
                                      chinese ? '新建联系人' : 'New contact',
                                      style: TextStyle(
                                        fontSize: PebbleType.body,
                                        color: PebbleColors.text.resolveFrom(
                                          context,
                                        ),
                                      ),
                                    ),
                                  ],
                                ),
                              ),
                              CupertinoButton(
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 10,
                                  vertical: 5,
                                ),
                                minimumSize: touch ? const Size(48, 48) : const Size(0, 30),
                                borderRadius: BorderRadius.circular(
                                  PebbleRadius.pill,
                                ),
                                color: PebbleColors.hover.resolveFrom(context),
                                onPressed: _working ? null : _contactFiles,
                                child: Text(
                                  chinese
                                      ? '导入与导出联系人'
                                      : 'Import and export contacts',
                                  style: TextStyle(
                                    fontSize: PebbleType.body,
                                    color: PebbleColors.text.resolveFrom(
                                      context,
                                    ),
                                  ),
                                ),
                              ),
                            ],
                          ),
                        if (_working)
                          const Center(child: CupertinoActivityIndicator()),
                        if (_writeError)
                          Semantics(
                            liveRegion: true,
                            child: Text(
                              chinese ? '联系人操作失败，原记录已保留。请刷新后重试。' : 'The contact action failed. The original record is retained. Refresh and retry.',
                            ),
                          ),
                        Align(
                          alignment: AlignmentDirectional.centerStart,
                          child: ConstrainedBox(
                            constraints: const BoxConstraints(maxWidth: 800),
                            child: CupertinoSearchTextField(
                              key: const ValueKey('contact-search'),
                              backgroundColor: PebbleColors.sunken.resolveFrom(context),
                              borderRadius: BorderRadius.circular(PebbleRadius.control),
                              controller: _query,
                              placeholder: chinese
                                  ? '搜索姓名或邮箱'
                                  : 'Search name or email',
                              padding: EdgeInsets.symmetric(
                                horizontal: 10,
                                vertical: touch ? 13 : 8,
                              ),
                              style: CupertinoTheme.of(context)
                                  .textTheme
                                  .textStyle
                                  .copyWith(fontSize: touch ? 16 : PebbleType.body),
                              placeholderStyle: CupertinoTheme.of(context)
                                  .textTheme
                                  .textStyle
                                  .copyWith(color: secondaryInk),
                              itemColor: secondaryInk,
                              onChanged: state.search,
                            ),
                          ),
                        ),
                        const SizedBox(height: 12),
                        Row(
                          children: [
                            Expanded(
                              child: Text(
                                chinese ? '仅收藏联系人' : 'Favorites only',
                              ),
                            ),
                            Semantics(
                              label: chinese ? '仅收藏联系人' : 'Favorites only',
                              child: SizedBox(
                                height: 44,
                                child: CupertinoSwitch(
                                  key: const ValueKey('favorite-contacts'),
                                  value: state.favoriteOnly,
                                  onChanged: state.filterFavorites,
                                ),
                              ),
                            ),
                          ],
                        ),
                      ],
                    ),
                  ),
                ),
                SliverPadding(
                  padding: EdgeInsets.symmetric(horizontal: inset),
                  sliver: SliverList.builder(
                    itemCount: state.contacts.length,
                    itemBuilder: (context, index) {
                      final contact = state.contacts[index];
                      final revision = state.revision;
                      final address = _primaryEmail(contact);
                      // Legacy contact row: 32px initial avatar, 13/600
                      // name over an 11px address, 14px favorite star,
                      // padding 9px 10px (UI_PARITY_AUDIT.md §2.7).
                      final nameShown = contact.displayName.trim().isEmpty
                          ? address
                          : contact.displayName;
                      final initial = nameShown.trim().isEmpty
                          ? '?'
                          : nameShown.trim().characters.first.toUpperCase();
                      final entry=CupertinoButton(
                        key: ValueKey('contact-${contact.id}'),
                        padding: EdgeInsets.symmetric(
                          horizontal: 10,
                          vertical: touch ? 12 : 9,
                        ),
                        minimumSize: const Size(44, 44),
                        alignment: AlignmentDirectional.centerStart,
                        onPressed: _working || contact.emails.isEmpty
                            ? null
                            : () => _openContact(contact, revision),
                        child: Row(
                          children: [
                            Container(
                              width: touch ? 40 : 34,
                              height: touch ? 40 : 34,
                              alignment: Alignment.center,
                              decoration: BoxDecoration(
                                shape: BoxShape.circle,
                                color: PebbleTouch.wash(context,PebbleColors.accent.resolveFrom(context),.09),
                              ),
                              child: Text(
                                initial,
                                style: TextStyle(
                                  fontSize: touch ? 16 : 14,
                                  fontWeight: FontWeight.w700,
                                  color: touch ? PebbleTouch.ink(PebbleColors.accent.resolveFrom(context), PebbleTouch.wash(context, PebbleColors.accent.resolveFrom(context))) : PebbleColors.accent,
                                ),
                              ),
                            ),
                            const SizedBox(width: 10),
                            Expanded(
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.stretch,
                                children: [
                                  Text(
                                    nameShown,
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: TextStyle(
                                      fontSize: touch ? 16 : PebbleType.body,
                                      fontWeight: FontWeight.w600,
                                      color: PebbleColors.text.resolveFrom(
                                        context,
                                      ),
                                    ),
                                  ),
                                  if (contact.displayName.trim().isNotEmpty)
                                    Text(
                                      address,
                                      textDirection: TextDirection.ltr,
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: TextStyle(
                                        fontSize: touch ? 14 : PebbleType.caption,
                                        color: PebbleColors.textSecondary
                                            .resolveFrom(context),
                                      ),
                                    ),
                                ],
                              ),
                            ),
                            if (contact.isFavorite)
                              Padding(
                                padding: const EdgeInsetsDirectional.only(
                                  start: 10,
                                ),
                                child: Icon(
                                  CupertinoIcons.star_fill,
                                  size: 14,
                                  color: PebbleColors.star,
                                  semanticLabel: chinese
                                      ? '收藏联系人'
                                      : 'Favorite contact',
                                ),
                              ),
                          ],
                        ),
                      );

                      return DecoratedBox(decoration:BoxDecoration(border:Border(bottom:BorderSide(
                        color:PebbleColors.border.resolveFrom(context),width:.5))),child:entry);
                    },
                  ),
                ),
                SliverToBoxAdapter(
                  child: SafeArea(
                    top: false,
                    child: Padding(
                      padding: EdgeInsets.fromLTRB(inset, 24, inset, 24),
                      child: Column(
                        children: [
                          if (state.loading)
                            Semantics(
                              label: chinese ? '正在加载联系人' : 'Loading contacts',
                              child: CupertinoActivityIndicator(
                                animating:
                                    ModalRoute.isCurrentOf(context) ?? true,
                              ),
                            )
                          else if (state.hasError) ...[
                            Semantics(
                              liveRegion: true,
                              child: Text(
                                chinese
                                    ? '无法读取联系人。请重试。'
                                    : 'Could not read contacts. Please retry.',
                                textAlign: TextAlign.center,
                              ),
                            ),
                            CupertinoButton(
                              onPressed: state.loadMore,
                              child: Text(chinese ? '重试' : 'Retry'),
                            ),
                          ] else if (state.contacts.isEmpty)
                            PebbleEmptyState(
                              icon:
                                  state.query.trim().isNotEmpty ||
                                      state.favoriteOnly
                                  ? CupertinoIcons.search
                                  : CupertinoIcons.person_crop_circle,
                              title:
                                  state.query.trim().isNotEmpty ||
                                      state.favoriteOnly
                                  ? (chinese
                                        ? '没有符合条件的联系人'
                                        : 'No matching contacts')
                                  : (chinese
                                        ? '此资料库没有已保存的联系人'
                                        : 'No saved contacts in this profile'),
                            )
                          else if (state.hasMore)
                            CupertinoButton(
                              onPressed: state.loadMore,
                              child: Text(chinese ? '加载更多' : 'Load more'),
                            ),
                        ],
                      ),
                    ),
                  ),
                ),
              ],
            );
          },
        ),
      ),
    );
  }
}

String _primaryEmail(SavedContact contact) => contact.emails.isEmpty
    ? ''
    : contact.emails
          .firstWhere(
            (email) => email.isPrimary,
            orElse: () => contact.emails.first,
          )
          .address
          .trim();
