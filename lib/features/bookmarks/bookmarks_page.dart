import 'dart:async';
import 'dart:collection';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../app/providers.dart';
import '../../domain/models.dart';
import '../../l10n/app_localizations.dart';
import '../common/artwork_viewer.dart';
import '../common/common_widgets.dart';

class BookmarksPage extends ConsumerStatefulWidget {
  const BookmarksPage({super.key});

  @override
  ConsumerState<BookmarksPage> createState() => _BookmarksPageState();
}

class _BookmarksPageState extends ConsumerState<BookmarksPage> {
  final _scroll = ScrollController();
  final _selected = <String, BookmarkItem>{};
  final _items = <BookmarkItem>[];
  final _shownPids = <String>{};
  final _tags = SplayTreeSet<String>();
  late final ValueNotifier<AccountSession?> _accountState;
  BookmarkVisibility _visibility = BookmarkVisibility.public;
  IllustType? _type;
  String _tag = '';
  int _offset = 0;
  bool _fromCache = true;
  bool _hasMore = false;
  bool _loading = false;
  String? _error;
  String? _accountId;
  int _filterGeneration = 0;

  @override
  void initState() {
    super.initState();
    _scroll.addListener(_onScroll);
    _accountState = ref.read(appServicesProvider).accountState;
    _accountState.addListener(_accountChanged);
    WidgetsBinding.instance.addPostFrameCallback((_) => _accountChanged());
  }

  @override
  void dispose() {
    _accountState.removeListener(_accountChanged);
    _scroll
      ..removeListener(_onScroll)
      ..dispose();
    super.dispose();
  }

  BookmarkFilter? get _filter {
    final id = _accountId;
    if (id == null) return null;
    return BookmarkFilter(
      accountId: id,
      visibility: _visibility,
      tag: _tag,
      type: _type,
    );
  }

  void _accountChanged() {
    if (!mounted) return;
    final id = _accountState.value?.profile.id;
    if (id != _accountId) {
      _accountId = id;
      _selected.clear();
      _visibility = BookmarkVisibility.public;
      _tag = '';
      _type = null;
    }
    _changeFilter(reloadTags: true);
  }

  void _changeFilter({bool reloadTags = false}) {
    _filterGeneration++;
    setState(() {
      _loading = false;
      _error = null;
      _offset = 0;
      _hasMore = false;
      _fromCache = true;
      if (reloadTags) _tags.clear();
      _showItems(const [], replace: true);
    });
    final filter = _filter;
    if (filter == null) return;
    unawaited(_refresh());
    if (reloadTags) unawaited(_loadTags(filter));
  }

  Future<void> _loadTags(BookmarkFilter filter) async {
    try {
      final tags = await ref
          .read(appServicesProvider)
          .bookmarks
          .cachedTags(filter);
      if (mounted &&
          _accountId == filter.accountId &&
          _visibility == filter.visibility) {
        setState(() => _tags.addAll(tags));
      }
    } on Object {
      // The live pages still supply their own tags if the cache is unavailable.
    }
  }

  void _showItems(Iterable<BookmarkItem> items, {required bool replace}) {
    if (replace) {
      _items.clear();
      _shownPids.clear();
    }
    for (final item in items) {
      if (_type != null && item.type != _type) continue;
      if (_shownPids.add(item.pid)) {
        _items.add(item);
        _tags.addAll(item.tags);
      }
    }
  }

  void _onScroll() {
    if (_error == null &&
        _scroll.hasClients &&
        _scroll.position.extentAfter < 500) {
      unawaited(_loadMore());
    }
  }

  Future<void> _run(
    Future<void> Function(BookmarkFilter filter, bool Function() isCurrent)
    action,
  ) async {
    final filter = _filter;
    if (filter == null || _loading) return;
    final generation = _filterGeneration;
    bool isCurrent() => mounted && generation == _filterGeneration;
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      await action(filter, isCurrent);
    } on Object catch (error) {
      if (isCurrent()) setState(() => _error = error.toString());
    } finally {
      if (isCurrent()) setState(() => _loading = false);
    }
  }

  Future<void> _refresh() => _loadPage(0);

  Future<void> _loadMore() async {
    if (_hasMore) await _loadPage(_offset);
  }

  Future<void> _loadPage(int offset) => _run((filter, isCurrent) async {
    final repository = ref.read(appServicesProvider).bookmarks;
    // While offline, the next page continues the local cursor. The first
    // successful refresh switches to the server cursor and replaces the preview.
    if (_fromCache && (offset > 0 || _items.isEmpty)) {
      try {
        final page = await repository.cachedPage(filter, offset);
        if (!isCurrent()) return;
        setState(() {
          _showItems(page.items, replace: offset == 0);
          _offset = offset + page.items.length;
          _hasMore = page.hasMore;
        });
      } on Object {
        if (offset > 0) rethrow;
      }
      if (offset > 0 || !isCurrent()) return;
    }
    final result = await repository.loadPage(
      filter,
      offset,
      isCurrent: isCurrent,
    );
    if (!isCurrent()) return;
    setState(() {
      _fromCache = false;
      _showItems(result.items, replace: offset == 0);
      _offset = offset + result.items.length;
      _hasMore = result.hasMore;
      _error = null;
    });
  });

  Future<void> _syncAll({bool download = false}) => _run((
    filter,
    isCurrent,
  ) async {
    final snapshot = await ref
        .read(appServicesProvider)
        .bookmarks
        .syncSnapshot(filter, isCurrent: isCurrent);
    if (!mounted || !isCurrent()) return;
    final result = snapshot.summary;
    setState(() {
      _fromCache = false;
      if (_tag.isEmpty && _type == null) _tags.clear();
      _showItems(snapshot.items, replace: true);
      _offset = result.received;
      _hasMore = false;
      _error = null;
    });
    if (download) {
      await _enqueue(snapshot.items, DownloadSource.bookmarkBatch, isCurrent);
    } else {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            AppLocalizations.of(context)
                .syncSummary(result.received, result.removed),
          ),
        ),
      );
    }
  });

  Future<void> _enqueue(
    List<BookmarkItem> items,
    DownloadSource source,
    bool Function() isCurrent,
  ) async {
    final services = ref.read(appServicesProvider);
    if (items.isNotEmpty) {
      await services.downloads.enqueue(
        DownloadRequest(
          source: source,
          rootPath: services.preferenceState.value!.bookmarkRoot,
          accountId: _accountId,
          candidates: items
              .map(
                (item) => DownloadCandidate(
                  pid: item.pid,
                  title: item.title,
                  authorId: item.authorId,
                  authorName: item.authorName,
                  type: item.type,
                ),
              )
              .toList(growable: false),
        ),
      );
    }
    if (mounted && isCurrent()) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(AppLocalizations.of(context).queuedWorks(items.length)),
        ),
      );
    }
  }

  Future<void> _downloadSelected() => _run(
    (_, isCurrent) => _enqueue(
      _selected.values.toList(growable: false),
      DownloadSource.bookmarkSelection,
      isCurrent,
    ),
  );

  @override
  Widget build(BuildContext context) {
    final services = ref.watch(appServicesProvider);
    final l10n = AppLocalizations.of(context);
    return FeaturePage(
      title: l10n.bookmarks,
      actions: [
        IconButton(
          tooltip: l10n.refresh,
          onPressed: _loading ? null : _refresh,
          icon: const Icon(Icons.refresh),
        ),
        TextButton.icon(
          onPressed: _loading ? null : _syncAll,
          icon: const Icon(Icons.sync),
          label: Text(l10n.syncAll),
        ),
        const SizedBox(width: 12),
      ],
      child: AccountRequired(
        services: services,
        child: Column(
          children: [
            Wrap(
              spacing: 12,
              runSpacing: 8,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                SegmentedButton<BookmarkVisibility>(
                  segments: [
                    ButtonSegment(
                      value: BookmarkVisibility.public,
                      label: Text(l10n.publicBookmarks),
                    ),
                    ButtonSegment(
                      value: BookmarkVisibility.private,
                      label: Text(l10n.privateBookmarks),
                    ),
                  ],
                  selected: {_visibility},
                  onSelectionChanged: (value) {
                    _visibility = value.single;
                    _tag = '';
                    _changeFilter(reloadTags: true);
                  },
                ),
                DropdownButton<IllustType?>(
                  value: _type,
                  items: [
                    DropdownMenuItem(value: null, child: Text(l10n.all)),
                    DropdownMenuItem(
                      value: IllustType.illust,
                      child: Text(l10n.illust),
                    ),
                    DropdownMenuItem(
                      value: IllustType.manga,
                      child: Text(l10n.manga),
                    ),
                    DropdownMenuItem(
                      value: IllustType.ugoira,
                      child: Text(l10n.ugoira),
                    ),
                  ],
                  onChanged: (value) {
                    _type = value;
                    _changeFilter();
                  },
                ),
                PopupMenuButton<String>(
                  initialValue: _tag,
                  tooltip: l10n.filterTag,
                  itemBuilder: (_) => [
                    PopupMenuItem(value: '', child: Text(l10n.filterTag)),
                    ..._tags.map(
                      (tag) => PopupMenuItem(value: tag, child: Text(tag)),
                    ),
                  ],
                  onSelected: (value) {
                    _tag = value;
                    _changeFilter();
                  },
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      ConstrainedBox(
                        constraints: const BoxConstraints(maxWidth: 220),
                        child: Text(
                          _tag.isEmpty ? l10n.filterTag : _tag,
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                      const Icon(Icons.arrow_drop_down),
                    ],
                  ),
                ),
                Text(l10n.selectedCount(_selected.length)),
                OutlinedButton(
                  onPressed: () => setState(
                    () => _selected.addEntries(
                      _items.map((item) => MapEntry(item.pid, item)),
                    ),
                  ),
                  child: Text(l10n.selectLoaded),
                ),
                OutlinedButton(
                  onPressed: () => setState(_selected.clear),
                  child: Text(l10n.clearSelection),
                ),
                FilledButton(
                  onPressed: _loading || _selected.isEmpty
                      ? null
                      : _downloadSelected,
                  child: Text(l10n.downloadSelected),
                ),
                FilledButton.tonal(
                  onPressed: _loading ? null : () => _syncAll(download: true),
                  child: Text(l10n.downloadFiltered),
                ),
                if (_hasMore && !_loading)
                  TextButton.icon(
                    onPressed: _loadMore,
                    icon: const Icon(Icons.expand_more),
                    label: Text(l10n.nextPage),
                  ),
              ],
            ),
            if (_error != null)
              Padding(
                padding: const EdgeInsets.all(8),
                child: Text(
                  _error!,
                  style: TextStyle(color: Theme.of(context).colorScheme.error),
                ),
              ),
            const SizedBox(height: 12),
            Expanded(
              child: _items.isEmpty && !_loading
                  ? Center(child: Text(l10n.noItems))
                  : GridView.builder(
                      controller: _scroll,
                      gridDelegate:
                          const SliverGridDelegateWithMaxCrossAxisExtent(
                            maxCrossAxisExtent: 260,
                            mainAxisExtent: 330,
                            crossAxisSpacing: 12,
                            mainAxisSpacing: 12,
                          ),
                      itemCount: _items.length + (_loading ? 1 : 0),
                      itemBuilder: (context, index) {
                        if (index == _items.length)
                          return const Center(
                            child: CircularProgressIndicator(),
                          );
                        final item = _items[index];
                        final selected = _selected.containsKey(item.pid);
                        return Card(
                          clipBehavior: Clip.antiAlias,
                          child: InkWell(
                            onTap: () => setState(
                              () => selected
                                  ? _selected.remove(item.pid)
                                  : _selected[item.pid] = item,
                            ),
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.stretch,
                              children: [
                                Expanded(
                                  child: Stack(
                                    fit: StackFit.expand,
                                    children: [
                                      ArtworkThumbnail(
                                        services: services,
                                        pid: item.pid,
                                        title: item.title,
                                        authorName: item.authorName,
                                        url: item.thumbnailUrl,
                                      ),
                                      Positioned(
                                        top: 6,
                                        right: 6,
                                        child: Checkbox(
                                          value: selected,
                                          onChanged: (_) => setState(
                                            () => selected
                                                ? _selected.remove(item.pid)
                                                : _selected[item.pid] = item,
                                          ),
                                        ),
                                      ),
                                      if (item.type == IllustType.ugoira)
                                        Positioned(
                                          left: 8,
                                          bottom: 8,
                                          child: IgnorePointer(
                                            child: Chip(
                                              label: Text(
                                                l10n.ugoiraUnsupported,
                                              ),
                                            ),
                                          ),
                                        ),
                                    ],
                                  ),
                                ),
                                Padding(
                                  padding: const EdgeInsets.all(10),
                                  child: Column(
                                    crossAxisAlignment:
                                        CrossAxisAlignment.start,
                                    children: [
                                      Text(
                                        item.title,
                                        maxLines: 1,
                                        overflow: TextOverflow.ellipsis,
                                        style: const TextStyle(
                                          fontWeight: FontWeight.w600,
                                        ),
                                      ),
                                      Text(
                                        '${item.authorName} · ${item.pageCount}p',
                                        maxLines: 1,
                                        overflow: TextOverflow.ellipsis,
                                      ),
                                      Text(
                                        'PID ${item.pid}',
                                        style: Theme.of(context)
                                            .textTheme
                                            .bodySmall,
                                      ),
                                    ],
                                  ),
                                ),
                              ],
                            ),
                          ),
                        );
                      },
                    ),
            ),
          ],
        ),
      ),
    );
  }
}
