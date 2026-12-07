import 'dart:async';

import 'package:cupertino_ui/cupertino_ui.dart';

import 'mail_actions.dart';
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
  Widget build(BuildContext context) => CupertinoPageScaffold(
    navigationBar: CupertinoNavigationBar(
      middle: Text(_zh ? '选择收件人' : 'Choose recipient'),
    ),
    child: SafeArea(
      child: Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 680),
          child: ListView(
            padding: const EdgeInsets.all(20),
            children: [
              CupertinoSearchTextField(
                key: const ValueKey('recipient-query'),
                controller: _query,
                onChanged: _search,
                enabled: _current && !_hiding,
                placeholder: _zh
                    ? '搜索联系人或近期地址'
                    : 'Search contacts or recent addresses',
              ),
              const SizedBox(height: 16),
              if (_invalid)
                Text(
                  _zh
                      ? '编辑权限已失效，请返回后重试。'
                      : 'Editing access ended. Go back and retry.',
                )
              else if (_loading || _hiding)
                const Center(child: CupertinoActivityIndicator()),
              if (_failed && !_invalid) ...[
                Semantics(
                  liveRegion: true,
                  child: Text(
                    _zh
                        ? '无法加载或更新建议，请重试。'
                        : 'Suggestions could not be loaded or updated. Retry.',
                  ),
                ),
                CupertinoButton(
                  onPressed: _loading || _hiding
                      ? null
                      : () => _load(++_revision),
                  child: Text(_zh ? '重试' : 'Retry'),
                ),
              ],
              if (!_loading && !_failed && !_invalid && _suggestions.isEmpty)
                Text(
                  _zh
                      ? '暂无匹配地址，可返回手动输入。'
                      : 'No matching addresses. Go back to enter one manually.',
                ),
              for (final suggestion in _suggestions)
                Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    CupertinoListTile(
                      title: Text(
                        suggestion.name ?? suggestion.address,
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                      ),
                      subtitle: Text(
                        '${suggestion.address} · ${suggestion.isSaved ? (_zh ? '已保存' : 'Saved') : (_zh ? '近期' : 'Recent')}',
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                      ),
                      leading: suggestion.isFavorite
                          ? const Icon(CupertinoIcons.star_fill)
                          : null,
                      onTap: _current && !_loading && !_hiding
                          ? () => _choose(suggestion)
                          : null,
                    ),
                    if (!suggestion.isSaved)
                      CupertinoButton(
                        onPressed: _current && !_loading && !_hiding
                            ? () => _hide(suggestion)
                            : null,
                        child: Text(_zh ? '隐藏近期建议' : 'Hide recent suggestion'),
                      ),
                  ],
                ),
            ],
          ),
        ),
      ),
    ),
  );
}
