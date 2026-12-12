import 'dart:async';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../app/app_services.dart';
import '../../domain/models.dart';
import '../../infrastructure/network/pixiv_http_client.dart';
import '../../infrastructure/network/request_cancellation.dart';
import '../../l10n/app_localizations.dart';
import 'common_widgets.dart';

/// The image opens the viewer. The surrounding card still handles selection.
class ArtworkThumbnail extends StatelessWidget {
  const ArtworkThumbnail({
    required this.services,
    required this.pid,
    required this.title,
    required this.authorName,
    required this.url,
    this.errorIconSize = 48,
    super.key,
  });

  final AppServices services;
  final String pid;
  final String title;
  final String authorName;
  final String url;
  final double errorIconSize;

  @override
  Widget build(BuildContext context) => Tooltip(
    message: AppLocalizations.of(context).viewLargeImage,
    child: InkWell(
      mouseCursor: SystemMouseCursors.zoomIn,
      onTap: () => showDialog<void>(
        context: context,
        builder: (_) => _ArtworkViewer(
          services: services,
          pid: pid,
          title: title,
          authorName: authorName,
        ),
      ),
      child: PixivImage(
        url: url,
        client: services.http,
        errorIconSize: errorIconSize,
      ),
    ),
  );
}

class _ArtworkViewer extends StatefulWidget {
  const _ArtworkViewer({
    required this.services,
    required this.pid,
    required this.title,
    required this.authorName,
  });
  final AppServices services;
  final String pid;
  final String title;
  final String authorName;

  @override
  State<_ArtworkViewer> createState() => _ArtworkViewerState();
}

class _ArtworkViewerState extends State<_ArtworkViewer> {
  final _transform = TransformationController();
  final _viewport = GlobalKey();
  static const _maxScale = 8.0;
  RequestCancellation? _request;
  List<IllustPage> _pages = const [];
  int _page = 0;
  bool _original = false;
  Object? _error;
  ui.Image? _image;
  Offset? _doubleTap;

  @override
  void initState() {
    super.initState();
    widget.services.accountState.addListener(_close);
    unawaited(_load(0));
  }

  void _close() {
    _request?.cancel();
    if (mounted && ModalRoute.of(context)?.isCurrent == true)
      Navigator.pop(context);
  }

  @override
  void dispose() {
    widget.services.accountState.removeListener(_close);
    _request?.cancel();
    _image?.dispose();
    _transform.dispose();
    super.dispose();
  }

  Future<void> _load(int index, {bool original = false}) async {
    _request?.cancel();
    final request = _request = RequestCancellation();
    _transform.value = Matrix4.identity();
    setState(() {
      _page = index;
      _original = original;
      _error = null;
      _image?.dispose();
      _image = null;
    });
    try {
      if (_pages.isEmpty) {
        final pages = await widget.services.api.getIllustPages(
          widget.pid,
          cancellation: request,
        );
        request.throwIfCancelled();
        if (pages.isEmpty) throw const FormatException('No image pages');
        setState(() => _pages = pages);
      }
      final page = _pages[index];
      final usePreview =
          !original &&
          page.regularUrl.isNotEmpty &&
          page.regularUrl != page.originalUrl;
      ui.Image image;
      if (usePreview) {
        try {
          image = await _read(page.regularUrl, request);
        } on Object catch (error) {
          request.throwIfCancelled();
          // A missing or broken preview can still have a valid original.
          if (error is PreviewTooLarge) rethrow;
          if (error is! FormatException &&
              !(error is PixivHttpException && error.statusCode == 404)) {
            rethrow;
          }
          image = await _read(page.originalUrl, request);
          if (!request.isCancelled) _original = true;
        }
      } else {
        image = await _read(page.originalUrl, request);
      }
      if (!mounted || request.isCancelled) {
        image.dispose();
        return;
      }
      setState(() => _image = image);
    } on Object catch (error) {
      if (mounted && !request.isCancelled) setState(() => _error = error);
    }
  }

  Future<ui.Image> _read(String url, RequestCancellation request) async {
    final uri = Uri.parse(url.startsWith('//') ? 'https:$url' : url);
    final bytes = await widget.services.http.getPreview(
      uri,
      cancellation: request,
    );
    request.throwIfCancelled();
    // Decode a single frame outside Flutter's global image cache. Bound both
    // the long edge and pixel count for unusually large originals.
    final buffer = await ui.ImmutableBuffer.fromUint8List(bytes);
    try {
      final descriptor = await ui.ImageDescriptor.encoded(buffer);
      try {
        request.throwIfCancelled();
        final w = descriptor.width;
        final h = descriptor.height;
        final scale = math.min(
          1.0,
          math.min(8192 / math.max(w, h), math.sqrt(24000000 / (w * h))),
        );
        final codec = await descriptor.instantiateCodec(
          targetWidth: math.max(1, (w * scale).round()),
          targetHeight: math.max(1, (h * scale).round()),
        );
        try {
          request.throwIfCancelled();
          return (await codec.getNextFrame()).image;
        } finally {
          codec.dispose();
        }
      } finally {
        descriptor.dispose();
      }
    } on RequestCancelled {
      rethrow;
    } on Object {
      throw const FormatException('Invalid image');
    } finally {
      buffer.dispose();
    }
  }

  void _turn(int delta) {
    final next = _page + delta;
    if (next >= 0 && next < _pages.length)
      unawaited(_load(next, original: _original));
  }

  void _zoom(double factor, [Offset? focal]) {
    final size = _viewport.currentContext?.size;
    if (_image == null || size == null) return;
    final center = focal ?? size.center(Offset.zero);
    final point = _transform.toScene(center);
    final scale = (_transform.value.getMaxScaleOnAxis() * factor).clamp(
      1.0,
      _maxScale,
    );
    _transform.value = Matrix4.diagonal3Values(scale, scale, 1)
      ..setTranslationRaw(
        (center.dx - point.dx * scale).clamp(size.width * (1 - scale), 0.0),
        (center.dy - point.dy * scale).clamp(size.height * (1 - scale), 0.0),
        0,
      );
  }

  void _fit() => _transform.value = Matrix4.identity();

  Widget _canvas(AppLocalizations l10n) {
    final error = _error;
    if (error != null) {
      final message = error is PreviewTooLarge
          ? l10n.imageTooLarge
          : error is PixivHttpException && error.statusCode == 401
          ? l10n.sessionExpired
          : l10n.imageLoadFailed;
      return Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const Icon(
              Icons.broken_image_outlined,
              size: 42,
              color: Colors.white54,
            ),
            const SizedBox(height: 12),
            Text(message, textAlign: TextAlign.center),
            const SizedBox(height: 12),
            FilledButton.tonalIcon(
              onPressed: () => _load(_page, original: _original),
              icon: const Icon(Icons.refresh),
              label: Text(l10n.retry),
            ),
          ],
        ),
      );
    }
    if (_image == null)
      return Center(
        child: CircularProgressIndicator(semanticsLabel: l10n.loading),
      );
    return GestureDetector(
      key: _viewport,
      onDoubleTapDown: (details) => _doubleTap = details.localPosition,
      onDoubleTap: () {
        if (_transform.value.getMaxScaleOnAxis() > 1.001) {
          _fit();
        } else {
          _zoom(2, _doubleTap);
        }
      },
      child: InteractiveViewer(
        transformationController: _transform,
        maxScale: _maxScale,
        child: SizedBox.expand(
          child: RawImage(
            image: _image,
            fit: BoxFit.contain,
            filterQuality: FilterQuality.medium,
          ),
        ),
      ),
    );
  }

  Widget _toolbar(AppLocalizations l10n) {
    final page = _pages.isEmpty ? null : _pages[_page];
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 8, horizontal: 12),
      child: Wrap(
        alignment: WrapAlignment.center,
        crossAxisAlignment: WrapCrossAlignment.center,
        spacing: 12,
        children: [
          if (_pages.length > 1)
            Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                IconButton(
                  tooltip: l10n.previousPage,
                  onPressed: _page > 0 ? () => _turn(-1) : null,
                  icon: const Icon(Icons.chevron_left),
                ),
                Text('${_page + 1} / ${_pages.length}'),
                IconButton(
                  tooltip: l10n.nextPage,
                  onPressed: _page + 1 < _pages.length ? () => _turn(1) : null,
                  icon: const Icon(Icons.chevron_right),
                ),
              ],
            ),
          if (_image != null)
            ValueListenableBuilder(
              valueListenable: _transform,
              builder: (context, matrix, _) {
                final scale = matrix.getMaxScaleOnAxis();
                return Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    IconButton(
                      tooltip: l10n.imageZoomOut,
                      onPressed: scale > 1 ? () => _zoom(1 / 1.25) : null,
                      icon: const Icon(Icons.remove),
                    ),
                    SizedBox(
                      width: 56,
                      child: Text(
                        '${(scale * 100).round()}%',
                        textAlign: TextAlign.center,
                      ),
                    ),
                    IconButton(
                      tooltip: l10n.imageZoomIn,
                      onPressed: scale < _maxScale ? () => _zoom(1.25) : null,
                      icon: const Icon(Icons.add),
                    ),
                    IconButton(
                      tooltip: l10n.imageFit,
                      onPressed: _fit,
                      icon: const Icon(Icons.fit_screen_outlined),
                    ),
                  ],
                );
              },
            ),
          if (page != null &&
              page.regularUrl.isNotEmpty &&
              page.regularUrl != page.originalUrl)
            FilterChip(
              label: Text(l10n.originalImage),
              selected: _original,
              onSelected: (value) => _load(_page, original: value),
            ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    final caption = [
      if (widget.authorName.isNotEmpty) widget.authorName,
      'PID ${widget.pid}',
    ].join('  ·  ');
    return PopScope<void>(
      onPopInvokedWithResult: (popped, _) {
        if (popped) _request?.cancel();
      },
      child: CallbackShortcuts(
        bindings: {
          const SingleActivator(LogicalKeyboardKey.arrowLeft): () => _turn(-1),
          const SingleActivator(LogicalKeyboardKey.arrowRight): () => _turn(1),
          const SingleActivator(LogicalKeyboardKey.equal): () => _zoom(1.25),
          const SingleActivator(LogicalKeyboardKey.equal, shift: true): () =>
              _zoom(1.25),
          const SingleActivator(LogicalKeyboardKey.minus): () =>
              _zoom(1 / 1.25),
          const SingleActivator(LogicalKeyboardKey.digit0): _fit,
          const SingleActivator(LogicalKeyboardKey.escape): _close,
        },
        child: Focus(
          autofocus: true,
          child: Theme(
            data: ThemeData(
              colorScheme: ColorScheme.fromSeed(
                seedColor: const Color(0xff0096fa),
                brightness: Brightness.dark,
              ),
            ),
            child: Dialog.fullscreen(
              backgroundColor: const Color(0xff111316),
              child: SafeArea(
                child: Column(
                  children: [
                    Padding(
                      padding: const EdgeInsets.fromLTRB(20, 10, 10, 10),
                      child: Row(
                        children: [
                          Expanded(
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                if (widget.title.isNotEmpty)
                                  Text(
                                    widget.title,
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: const TextStyle(
                                      fontSize: 17,
                                      fontWeight: FontWeight.w600,
                                    ),
                                  ),
                                Text(
                                  caption,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: const TextStyle(
                                    fontSize: 13,
                                    color: Colors.white70,
                                  ),
                                ),
                              ],
                            ),
                          ),
                          CloseButton(onPressed: _close),
                        ],
                      ),
                    ),
                    Expanded(
                      child: ColoredBox(
                        color: const Color(0xff08090b),
                        child: _canvas(l10n),
                      ),
                    ),
                    _toolbar(l10n),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}
