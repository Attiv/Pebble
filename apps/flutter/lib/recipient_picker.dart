import 'dart:async';

import 'package:cupertino_ui/cupertino_ui.dart';

import 'pebble_secondary.dart';
import 'mail_actions.dart';
import 'pebble_form.dart';
import 'pebble_tokens.dart';
import 'rust_api.dart';

class RecipientPicker extends StatefulWidget {
  const RecipientPicker({
    super.key,
    required this.directory,
    required this.accountId,
    required this.actions,
  });
  final String directory;
  final String accountId;
  final ProfileMailActions actions;
  @override
  State<RecipientPicker> createState() => _RecipientPickerState();
}

class _RecipientPickerState extends State<RecipientPicker> {
  final _query = TextEditingController();
  List<RecipientSuggestion> _suggestions = [];
  Timer? _timer;
  var _revision = 0;
  var _loading = false;
  var _failed = false;
  var _hiding = false;
  var _closed = false;
  var _invalid = false;
  bool get _current =>
      mounted && !_closed && !_invalid && widget.actions.authorized;
  bool get _zh => Localizations.localeOf(context).languageCode == 'zh';

  @override
  void initState() {
    super.initState();
    widget.actions.addListener(_sessionChanged);
    _load(++_revision);
  }

  void _sessionChanged() {
    if (_invalid || widget.actions.authorized) return;
    setState(() {
      _invalid = true;
      _revision++;
      _query.clear();
      _suggestions = [];
    });
    _timer?.cancel();
  }

  @override
  void dispose() {
    _closed = true;
    _timer?.cancel();
    widget.actions.removeListener(_sessionChanged);
    _query.dispose();
    super.dispose();
  }

  void _search(String query) {
    _timer?.cancel();
    final revision = ++_revision;
    setState(() {
      _suggestions = [];
      _loading = true;
      _failed = false;
    });
    _timer = Timer(const Duration(milliseconds: 250), () => _load(revision));
  }

  Future<void> _load(int revision) async {
    if (!_current || revision != _revision) return;
    setState(() {
      _loading = true;
      _failed = false;
    });
    try {
      final list = await widget.actions.searchContactSuggestions(
        directory: widget.directory,
        accountId: widget.accountId,
        query: _query.text,
        isCurrent: () => _current && revision == _revision,
      );
      if (_current && revision == _revision) {
        setState(() => _suggestions = List.unmodifiable(list));
      }
    } catch (_) {
      if (_current && revision == _revision) setState(() => _failed = true);
    } finally {
      if (mounted && revision == _revision) setState(() => _loading = false);
    }
  }

  Future<void> _hide(RecipientSuggestion suggestion) async {
    if (!_current || _hiding || _loading || suggestion.isSaved) return;
    final revision = _revision;
    setState(() => _hiding = true);
    try {
      final allow = await showCupertinoDialog<bool>(
        context: context,
        builder: (context) => CupertinoAlertDialog(
          title: Text(
            _zh ? '隐藏此地址的近期建议？' : 'Hide recent suggestions for this address?',
          ),
          content: Text(suggestion.address, textDirection: TextDirection.ltr),
          actions: [
            CupertinoDialogAction(
              onPressed: () => Navigator.pop(context, false),
              child: Text(_zh ? '取消' : 'Cancel'),
            ),
            CupertinoDialogAction(
              onPressed: () => Navigator.pop(context, true),
              child: Text(_zh ? '隐藏' : 'Hide'),
            ),
          ],
        ),
      );
      if (allow != true || !_current || revision != _revision) return;
      await widget.actions.suppressContactSuggestion(
        directory: widget.directory,
        accountId: widget.accountId,
        address: suggestion.address,
        isCurrent: () => _current && revision == _revision,
      );
      if (_current && revision == _revision) await _load(++_revision);
    } catch (_) {
      if (_current) setState(() => _failed = true);
    } finally {
      if (mounted) setState(() => _hiding = false);
    }
  }

  void _choose(RecipientSuggestion suggestion) {
    if (!_current ||
        _loading ||
        _hiding ||
        !_suggestions.contains(suggestion)) {
      return;
    }
    _closed = true;
    Navigator.pop(context, suggestion.address);
  }

  @override
  Widget build(BuildContext context) {
    final ink = PebbleColors.text.resolveFrom(context);
    final secondary = PebbleColors.textSecondary.resolveFrom(context);
    final tertiary = PebbleColors.textTertiary.resolveFrom(context);
    final busy = _loading || _hiding;
    return PebbleWorkspacePage(
      area: PebbleArea.contacts,
      navigationBar: CupertinoNavigationBar(
        middle: Text(_zh ? '选择收件人' : 'Choose recipient'),
      ),
      child: PebbleFormBody(
        children: [
              const PebbleRouteIntro('查找并选择收件地址。', 'Find and select a recipient address.', inset: false),
          CupertinoSearchTextField(
            key: const ValueKey('recipient-query'),
            controller: _query,
            onChanged: _search,
            enabled: _current && !_hiding,
            placeholder: _zh
                ? '搜索联系人或近期地址'
                : 'Search contacts or recent addresses',
            backgroundColor: PebbleColors.sunken.resolveFrom(context),
            borderRadius: BorderRadius.circular(PebbleRadius.control),
            itemColor: secondary,
            placeholderStyle: TextStyle(fontSize: 15, color: tertiary),
            style: TextStyle(fontSize: 15, color: ink),
          ),
          if (_invalid)
            PebbleFormStatus(
              _zh
                  ? '编辑权限已失效，请返回后重试。'
                  : 'Editing access ended. Go back and retry.',
              error: true,
            )
          else if (busy)
            const Padding(
              padding: EdgeInsets.symmetric(vertical: 24),
              child: Center(child: CupertinoActivityIndicator()),
            ),
          if (_failed && !_invalid) ...[
            PebbleFormStatus(
              _zh
                  ? '无法加载或更新建议，请重试。'
                  : 'Suggestions could not be loaded or updated. Retry.',
              error: true,
            ),
            const SizedBox(height: 12),
            PebbleFormButton(
              label: _zh ? '重试' : 'Retry',
              onPressed: busy ? null : () => _load(++_revision),
            ),
          ],
          if (!_loading && !_failed && !_invalid && _suggestions.isEmpty)
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 40),
              child: Column(
                children: [
                  Icon(CupertinoIcons.person_crop_circle, size: 36, color: tertiary),
                  const SizedBox(height: 10),
                  Text(
                    _zh
                        ? '暂无匹配地址，可返回手动输入。'
                        : 'No matching addresses. Go back to enter one manually.',
                    textAlign: TextAlign.center,
                    style: TextStyle(fontSize: 14, color: secondary),
                  ),
                ],
              ),
            ),
          if (_suggestions.isNotEmpty)
            PebbleFormGroup(
              children: [
                for (final suggestion in _suggestions)
                  CupertinoButton(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 14,
                      vertical: 10,
                    ),
                    minimumSize: const Size(0, 52),
                    alignment: AlignmentDirectional.centerStart,
                    onPressed: _current && !busy
                        ? () => _choose(suggestion)
                        : null,
                    child: Row(
                      children: [
                        Icon(
                          suggestion.isFavorite
                              ? CupertinoIcons.star_fill
                              : CupertinoIcons.person_crop_circle,
                          size: 20,
                          color: suggestion.isFavorite
                              ? PebbleColors.star
                              : tertiary,
                        ),
                        const SizedBox(width: 12),
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(
                                suggestion.name ?? suggestion.address,
                                maxLines: 2,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(fontSize: 15, color: ink),
                              ),
                              const SizedBox(height: 2),
                              Text(
                                '${suggestion.address} · ${suggestion.isSaved ? (_zh ? '已保存' : 'Saved') : (_zh ? '近期' : 'Recent')}',
                                maxLines: 2,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(fontSize: 12, color: secondary),
                              ),
                            ],
                          ),
                        ),
                        if (!suggestion.isSaved)
                          CupertinoButton(
                            padding: const EdgeInsets.all(8),
                            minimumSize: const Size(36, 36),
                            onPressed: _current && !busy
                                ? () => _hide(suggestion)
                                : null,
                            child: Icon(
                              CupertinoIcons.eye_slash,
                              size: 17,
                              color: tertiary,
                              semanticLabel: _zh
                                  ? '隐藏近期建议'
                                  : 'Hide recent suggestion',
                            ),
                          ),
                      ],
                    ),
                  ),
              ],
            ),
        ],
      ),
    );
  }
}
