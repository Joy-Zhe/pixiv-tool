import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../app/providers.dart';
import '../../domain/models.dart';
import '../../l10n/app_localizations.dart';
import '../common/artwork_viewer.dart';
import '../common/common_widgets.dart';

class PidPage extends ConsumerStatefulWidget {
  const PidPage({super.key});

  @override
  ConsumerState<PidPage> createState() => _PidPageState();
}

class _PidPageState extends ConsumerState<PidPage> {
  final _controller = TextEditingController();
  IllustDetail? _preview;
  bool _busy = false;
  String? _error;

  late final ValueNotifier<AccountSession?> _account;

  @override
  void initState() {
    super.initState();
    _account = ref.read(appServicesProvider).accountState;
    _account.addListener(_reset);
  }

  void _reset() {
    setState(() {
      _preview = null;
      _busy = false;
      _error = null;
      _controller.clear();
    });
  }

  @override
  void dispose() {
    _account.removeListener(_reset);
    _controller.dispose();
    super.dispose();
  }

  Future<void> _loadPreview() => _resolve(download: false);
  Future<void> _download() => _resolve(download: true);

  Future<void> _resolve({required bool download}) async {
    final account = _account.value;
    if (_busy || account == null) return;
    final pid = _controller.text.trim();
    if (!RegExp(r'^\d+$').hasMatch(pid)) {
      setState(() => _error = AppLocalizations.of(context).invalidPid);
      return;
    }
    final services = ref.read(appServicesProvider);
    bool current() => mounted && _account.value == account;
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final detail = download && _preview?.pid == pid
          ? _preview!
          : await services.api.getIllust(pid);
      if (!current()) return;
      if (!download) {
        setState(() => _preview = detail);
        return;
      }
      await services.downloads.enqueue(
        DownloadRequest(
          source: DownloadSource.pid,
          rootPath: services.preferenceState.value!.pidRoot,
          accountId: account.profile.id,
          candidates: [
            DownloadCandidate(
              pid: detail.pid,
              title: detail.title,
              authorId: detail.authorId,
              authorName: detail.authorName,
              type: detail.type,
            ),
          ],
        ),
      );
      if (mounted && current()) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text(AppLocalizations.of(context).addedToQueue)),
        );
      }
    } on Object catch (error) {
      if (current()) setState(() => _error = error.toString());
    } finally {
      if (current()) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final services = ref.watch(appServicesProvider);
    final l10n = AppLocalizations.of(context);
    return FeaturePage(
      title: l10n.pid,
      child: AccountRequired(
        services: services,
        child: Align(
          alignment: Alignment.topCenter,
          child: SizedBox(
            width: 760,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                TextField(
                  controller: _controller,
                  readOnly: _busy,
                  onChanged: (_) {
                    if (_preview != null || _error != null) {
                      setState(() {
                        _preview = null;
                        _error = null;
                      });
                    }
                  },
                  autofocus: true,
                  keyboardType: TextInputType.number,
                  decoration: InputDecoration(
                    labelText: l10n.pid,
                    errorText: _error,
                  ),
                  onSubmitted: (_) => _loadPreview(),
                ),
                const SizedBox(height: 12),
                Row(
                  children: [
                    OutlinedButton.icon(
                      onPressed: _busy ? null : _loadPreview,
                      icon: const Icon(Icons.visibility),
                      label: Text(l10n.preview),
                    ),
                    const SizedBox(width: 12),
                    FilledButton.icon(
                      onPressed: _busy ? null : _download,
                      icon: const Icon(Icons.download),
                      label: Text(l10n.download),
                    ),
                    if (_busy) ...[
                      const SizedBox(width: 16),
                      const SizedBox.square(
                        dimension: 20,
                        child: CircularProgressIndicator(strokeWidth: 2),
                      ),
                    ],
                  ],
                ),
                const SizedBox(height: 24),
                if (_preview case final detail?)
                  Card(
                    clipBehavior: Clip.antiAlias,
                    child: Row(
                      children: [
                        SizedBox(
                          width: 260,
                          height: 260,
                          child: ArtworkThumbnail(
                            services: services,
                            pid: detail.pid,
                            title: detail.title,
                            authorName: detail.authorName,
                            url: detail.thumbnailUrl,
                            errorIconSize: 64,
                          ),
                        ),
                        Expanded(
                          child: Padding(
                            padding: const EdgeInsets.all(20),
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Text(
                                  detail.title,
                                  style: Theme.of(context)
                                      .textTheme
                                      .headlineSmall,
                                ),
                                const SizedBox(height: 8),
                                Text(
                                  '${detail.authorName} · ${l10n.pagesCount(detail.pageCount)}',
                                ),
                                Text(
                                  'PID ${detail.pid} · ${switch (detail.type) {
                                    IllustType.illust => l10n.illust,
                                    IllustType.manga => l10n.manga,
                                    IllustType.ugoira => l10n.ugoira,
                                  }}',
                                ),
                              ],
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
