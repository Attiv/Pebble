import 'dart:io';
import 'dart:typed_data';

import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:file_selector/file_selector.dart' show XTypeGroup;

import 'pebble_secondary.dart';
import 'deep_settings_layout.dart';
import 'background_image_preferences.dart';
import 'document_files.dart';
import 'pebble_form.dart';
import 'pebble_tokens.dart';
import 'profile_accounts.dart';
import 'rust_api.dart';

typedef PickBackgroundImage =
    Future<({String name, Uint8List bytes})?> Function({
      required int maximumBytes,
      List<XTypeGroup> types,
    });
typedef ImportBackgroundImage = Future<ImportedBackgroundImage> Function({
  required String profileDir,
  required List<int> bytes,
});
typedef DeleteBackgroundImage = Future<void> Function({
  required String profileDir,
  required String path,
});

class BackgroundImageSettingsPage extends StatefulWidget {
  const BackgroundImageSettingsPage({
    super.key,
    required this.preferences,
    this.loadDirectory = loadProfileDirectory,
    this.pickImage = pickDocument,
    this.importImage = importBackgroundImageFromProfile,
    this.deleteImage = deleteBackgroundImageFromProfile,
  });

  final BackgroundImagePreferences preferences;
  final Future<String> Function() loadDirectory;
  final PickBackgroundImage pickImage;
  final ImportBackgroundImage importImage;
  final DeleteBackgroundImage deleteImage;

  @override
  State<BackgroundImageSettingsPage> createState() =>
      _BackgroundImageSettingsPageState();
}

class _BackgroundImageSettingsPageState
    extends State<BackgroundImageSettingsPage> {
  var _busy = false;
  var _generation = 0;
  String? _error;
  bool get _zh => Localizations.localeOf(context).languageCode == 'zh';
  bool get _current => mounted;

  @override
  void initState() {
    super.initState();
    widget.preferences.addListener(_changed);
  }

  @override
  void didUpdateWidget(BackgroundImageSettingsPage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.preferences != widget.preferences) {
      oldWidget.preferences.removeListener(_changed);
      widget.preferences.addListener(_changed);
      _generation++;
      _busy = false;
      _error = null;
    }
  }

  void _changed() {
    if (mounted) setState(() {});
  }

  @override
  void dispose() {
    _generation++;
    widget.preferences.removeListener(_changed);
    super.dispose();
  }

  Future<bool> _isCurrent(int request, String directory) async =>
      _current &&
      request == _generation &&
      await widget.preferences.isCurrentProfile(directory);

  Future<void> _chooseImage() async {
    if (_busy || widget.preferences.busy) return;
    final request = ++_generation;
    setState(() {
      _busy = true;
      _error = null;
    });
    String? importedPath;
    String? directory;
    try {
      directory = await widget.loadDirectory();
      if (!await _isCurrent(request, directory)) return;
      final selected = await widget.pickImage(
        maximumBytes: maximumBackgroundImageBytes,
        types: const [
          XTypeGroup(
            label: 'Background image',
            extensions: ['png', 'jpg', 'jpeg', 'gif', 'webp'],
          ),
        ],
      );
      if (selected == null || !await _isCurrent(request, directory)) return;
      final imported = await widget.importImage(
        profileDir: directory,
        bytes: selected.bytes,
      );
      importedPath = imported.path;
      if (!await _isCurrent(request, directory)) {
        await widget.deleteImage(profileDir: directory, path: imported.path);
        return;
      }
      await widget.preferences.setImage(
        profileDirectory: directory,
        path: imported.path,
        filename: imported.filename,
      );
      if (await _isCurrent(request, directory) &&
          widget.preferences.status == BackgroundImagePreferenceStatus.ready) {
        setState(() => _error = null);
      } else if (await _isCurrent(request, directory)) {
        setState(
          () => _error = _zh ? '图片已保存，但偏好设置未能保存；请重试。' : 'The image was saved, but its preference could not be saved. Retry.',
        );
      }
    } catch (_) {
      if (_current && request == _generation) {
        setState(
          () => _error = _zh
              ? '无法导入图片。请选择 PNG、JPEG、GIF 或 WebP 图片（最大 10 MiB）后重试。'
              : 'Could not import the image. Choose a PNG, JPEG, GIF, or WebP image up to 10 MiB and retry.',
        );
      }
    } finally {
      if (_current && request == _generation) setState(() => _busy = false);
      if (importedPath != null &&
          directory != null &&
          !await widget.preferences.isCurrentProfile(directory)) {
        try {
          await widget.deleteImage(profileDir: directory, path: importedPath);
        } catch (_) {}
      }
    }
  }

  Future<void> _removeImage() async {
    final current = widget.preferences.image;
    if (_busy || current == null || widget.preferences.busy) return;
    final confirmed = await showCupertinoDialog<bool>(
      context: context,
      builder: (dialog) => CupertinoAlertDialog(
        title: Text(_zh ? '移除背景图片？' : 'Remove background image?'),
        content: Text(
          _zh ? '将删除本机保存的这张图片。' : 'This removes the locally stored image.',
        ),
        actions: [
          CupertinoDialogAction(
            onPressed: () => Navigator.pop(dialog, false),
            child: Text(_zh ? '取消' : 'Cancel'),
          ),
          CupertinoDialogAction(
            isDestructiveAction: true,
            onPressed: () => Navigator.pop(dialog, true),
            child: Text(_zh ? '移除' : 'Remove'),
          ),
        ],
      ),
    );
    if (confirmed != true || !_current) return;
    final request = ++_generation;
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final directory = await widget.loadDirectory();
      if (!await _isCurrent(request, directory)) return;
      await widget.deleteImage(profileDir: directory, path: current.path);
      if (!await _isCurrent(request, directory)) return;
      await widget.preferences.clearImage(directory);
      if (await _isCurrent(request, directory) &&
          widget.preferences.status != BackgroundImagePreferenceStatus.ready) {
        setState(
          () => _error = _zh ? '图片已删除，但偏好设置未能保存；请重试。' : 'The image was removed, but the preference could not be saved. Retry.',
        );
      }
    } catch (_) {
      if (_current && request == _generation) {
        setState(
          () => _error = _zh
              ? '无法移除背景图片，请重试。'
              : 'Could not remove the background image. Please retry.',
        );
      }
    } finally {
      if (_current && request == _generation) setState(() => _busy = false);
    }
  }

  Future<void> _chooseFit() async {
    final image = widget.preferences.image;
    if (_busy || image == null || widget.preferences.busy) return;
    final selected = await showCupertinoModalPopup<BackgroundImageFit>(
      context: context,
      builder: (context) => CupertinoActionSheet(
        title: PebbleEditorHeading(_zh ? '图片显示方式' : 'Image fit',icon:CupertinoIcons.photo),
        actions: [
          for (final fit in BackgroundImageFit.values)
            CupertinoActionSheetAction(
              onPressed: () => Navigator.pop(context, fit),
              child: Text(_fitLabel(fit)),
            ),
        ],
        cancelButton: CupertinoActionSheetAction(
          onPressed: () => Navigator.pop(context),
          child: Text(_zh ? '取消' : 'Cancel'),
        ),
      ),
    );
    if (selected == null || !_current || widget.preferences.image != image) {
      return;
    }
    try {
      await widget.preferences.setFit(selected);
      if (_current &&
          widget.preferences.status ==
              BackgroundImagePreferenceStatus.saveError) {
        setState(
          () => _error = _zh
              ? '显示方式未能保存，请重试。'
              : 'The display setting could not be saved. Retry.',
        );
      }
    } catch (_) {
      if (_current) {
        setState(
          () => _error = _zh
              ? '显示方式未能保存，请重试。'
              : 'The display setting could not be saved. Retry.',
        );
      }
    }
  }

  Future<void> _saveOpacity() async {
    if (_busy) return;
    try {
      await widget.preferences.savePreviewedOpacity();
      if (_current &&
          widget.preferences.status ==
              BackgroundImagePreferenceStatus.saveError) {
        setState(
          () => _error = _zh
              ? '透明度未能保存，请重试。'
              : 'Opacity could not be saved. Retry.',
        );
      }
    } catch (_) {
      if (_current) {
        setState(
          () => _error = _zh
              ? '透明度未能保存，请重试。'
              : 'Opacity could not be saved. Retry.',
        );
      }
    }
  }

  String _fitLabel(BackgroundImageFit fit) => switch (fit) {
    BackgroundImageFit.cover => _zh ? '填充' : 'Fill',
    BackgroundImageFit.contain => _zh ? '适应' : 'Fit',
    BackgroundImageFit.repeat => _zh ? '平铺' : 'Tile',
  };

  @override
  Widget build(BuildContext context) {
    final image = widget.preferences.image;
    final busy = _busy || widget.preferences.busy;
    final status = widget.preferences.status;
    final ink = PebbleColors.text.resolveFrom(context);
    final secondary = PebbleColors.textSecondary.resolveFrom(context);
    final tertiary = PebbleColors.textTertiary.resolveFrom(context);
    return PebbleWorkspacePage(
      area: PebbleArea.device,
      child: CustomScrollView(
        slivers: [
          CupertinoSliverNavigationBar(
            largeTitle: Text(_zh ? '外观' : 'Appearance'),
          ),
          SliverToBoxAdapter(
            child: SafeArea(
              top: false,
              child: Center(
                child: ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: 680),
                  child: Padding(
                    padding: const EdgeInsets.fromLTRB(20, 12, 20, 32),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
              ToolTitle(_zh?'阅读背景':'Reading background', _zh?'预览当前图片，再微调透明度与显示方式。':'Preview your image, then adjust its opacity and framing.',icon:CupertinoIcons.photo),
                        PebbleFormGroup(
                          title: _zh ? '背景图片' : 'Background image',
                          footnote: _zh
                              ? '保存在当前资料库目录；支持 PNG、JPEG、GIF、WebP，最大 10 MiB。'
                              : 'Stored in the current profile. PNG, JPEG, GIF, or WebP up to 10 MiB.',
                          children: [
                            // 预览 + 当前文件名
                            Padding(
                              padding: const EdgeInsets.all(14),
                              child: Row(
                                children: [
                                  ClipRRect(
                                    borderRadius: BorderRadius.circular(
                                      PebbleRadius.control,
                                    ),
                                    child: SizedBox(
                                      width: 108,
                                      height: 72,
                                      child: image == null
                                          ? DecoratedBox(
                                              decoration: BoxDecoration(
                                                color: PebbleColors.sunken
                                                    .resolveFrom(context),
                                              ),
                                              child: Icon(
                                                CupertinoIcons.photo,
                                                size: 20,
                                                color: tertiary,
                                              ),
                                            )
                                          : Image.file(
                                              File(image.path),
                                              fit: BoxFit.cover,
                                              excludeFromSemantics: true,
                                              errorBuilder: (_, _, _) => Icon(
                                                CupertinoIcons.photo,
                                                size: 20,
                                                color: tertiary,
                                              ),
                                            ),
                                    ),
                                  ),
                                  const SizedBox(width: 14),
                                  Expanded(
                                    child: Text(
                                      image?.filename ??
                                          (_zh
                                              ? '未选择图片'
                                              : 'No background image'),
                                      maxLines: 2,
                                      overflow: TextOverflow.ellipsis,
                                      style: TextStyle(
                                        fontSize: 15,
                                        color: ink,
                                      ),
                                    ),
                                  ),
                                ],
                              ),
                            ),
                            if (image != null)
                              PebbleFormActionRow(
                                label: _zh ? '图片显示方式' : 'Image fit',
                                value: _fitLabel(image.fit),
                                onPressed: busy ? null : _chooseFit,
                              ),
                            if (image != null)
                              Padding(
                                padding: const EdgeInsets.fromLTRB(
                                  14,
                                  10,
                                  14,
                                  6,
                                ),
                                child: Row(
                                  children: [
                                    Expanded(
                                      child: Text(
                                        _zh ? '图片透明度' : 'Image opacity',
                                        style: TextStyle(
                                          fontSize: 15,
                                          color: ink,
                                        ),
                                      ),
                                    ),
                                    Text(
                                      '${(image.opacity * 100).round()}%',
                                      style: TextStyle(
                                        fontSize: 14,
                                        color: secondary,
                                      ),
                                    ),
                                  ],
                                ),
                              ),
                            if (image != null)
                              Padding(
                                padding: const EdgeInsets.fromLTRB(
                                  10,
                                  0,
                                  10,
                                  8,
                                ),
                                child: Semantics(
                                  label: _zh ? '图片透明度' : 'Image opacity',
                                  value: '${(image.opacity * 100).round()}%',
                                  child: CupertinoSlider(
                                    min: 0.05,
                                    max: 1,
                                    divisions: 95,
                                    value: image.opacity,
                                    onChanged: busy
                                        ? null
                                        : widget.preferences.previewOpacity,
                                    onChangeEnd: (_) => _saveOpacity(),
                                  ),
                                ),
                              ),
                          ],
                        ),
                        const SizedBox(height: 16),
                        PebbleFormButton(
                          buttonKey: const ValueKey('choose-background-image'),
                          label: _busy
                              ? (_zh ? '正在保存…' : 'Saving…')
                              : (_zh ? '选择图片…' : 'Choose image…'),
                          primary: true,
                          onPressed: busy ||
                                  status ==
                                      BackgroundImagePreferenceStatus.loadError
                              ? null
                              : _chooseImage,
                        ),
                        if (image != null) ...[
                          const SizedBox(height: 10),
                          PebbleFormButton(
                            buttonKey: const ValueKey('remove-background-image'),
                            label: _zh ? '移除图片…' : 'Remove image…',
                            destructive: true,
                            onPressed: busy ? null : _removeImage,
                          ),
                        ],
                        if (_error != null ||
                            status ==
                                BackgroundImagePreferenceStatus.loadError ||
                            status ==
                                BackgroundImagePreferenceStatus.saveError)
                          PebbleFormStatus(
                            _error ??
                                (_zh
                                    ? '外观设置无法保存，请重试。'
                                    : 'Appearance settings could not be saved. Please retry.'),
                            error: true,
                          ),
                        if (status == BackgroundImagePreferenceStatus.loadError) ...[
                          const SizedBox(height: 12),
                          PebbleFormButton(
                            label: _zh ? '重试读取' : 'Retry loading',
                            onPressed: busy ? null : widget.preferences.retry,
                          ),
                        ],
                        if (status == BackgroundImagePreferenceStatus.saveError) ...[
                          const SizedBox(height: 12),
                          PebbleFormButton(
                            label: _zh ? '重试保存' : 'Retry saving',
                            onPressed: busy ? null : widget.preferences.retry,
                          ),
                        ],
                        if (busy)
                          const Padding(
                            padding: EdgeInsets.symmetric(vertical: 16),
                            child: Center(child: CupertinoActivityIndicator()),
                          ),
                      ],
                    ),
                  ),
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }
}
