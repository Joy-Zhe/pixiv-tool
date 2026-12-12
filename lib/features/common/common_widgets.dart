import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_inappwebview/flutter_inappwebview.dart';

import '../../app/app_services.dart';
import '../../infrastructure/network/pixiv_http_client.dart';
import '../../l10n/app_localizations.dart';
import '../auth/web_login_dialog.dart';

Future<Uint8List> loadPixivImageBytes(
  PixivHttpClient client,
  String url,
) async {
  if (url.isEmpty) throw StateError('Thumbnail URL is empty');
  final normalized = url.startsWith('//') ? 'https:$url' : url;
  return client.getThumbnail(Uri.parse(normalized));
}

class PixivImage extends StatefulWidget {
  const PixivImage({
    required this.url,
    required this.client,
    this.fit = BoxFit.cover,
    this.errorIconSize = 48,
    super.key,
  });

  final String url;
  final PixivHttpClient client;
  final BoxFit fit;
  final double errorIconSize;

  @override
  State<PixivImage> createState() => _PixivImageState();
}

class _PixivImageState extends State<PixivImage> {
  late Future<Uint8List> _bytes;
  late int _session;

  @override
  void initState() {
    super.initState();
    _obtain();
  }

  @override
  void didUpdateWidget(covariant PixivImage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.url != widget.url ||
        oldWidget.client != widget.client ||
        _session != widget.client.sessionGeneration) {
      _obtain();
    }
  }

  void _obtain() {
    _session = widget.client.sessionGeneration;
    _bytes = loadPixivImageBytes(widget.client, widget.url);
  }

  @override
  Widget build(BuildContext context) => FutureBuilder<Uint8List>(
    key: ObjectKey(_bytes),
    future: _bytes,
    builder: (context, snapshot) {
      if (snapshot.hasData) {
        return LayoutBuilder(
          builder: (context, bounds) {
            final scale = MediaQuery.devicePixelRatioOf(context);
            // Decode to physical width, preserving the source aspect ratio.
            final width = bounds.hasBoundedWidth && bounds.maxWidth > 0
                ? (bounds.maxWidth * scale).ceil()
                : null;
            return Image.memory(
              snapshot.data!,
              fit: widget.fit,
              cacheWidth: width,
              errorBuilder: (_, _, _) => Center(
                child: Icon(Icons.broken_image, size: widget.errorIconSize),
              ),
            );
          },
        );
      }
      if (snapshot.hasError) {
        return Tooltip(
          message: snapshot.error.toString(),
          child: Center(
            child: Icon(Icons.broken_image, size: widget.errorIconSize),
          ),
        );
      }
      return const ColoredBox(
        color: Color(0x0AFFFFFF),
        child: Center(
          child: SizedBox.square(
            dimension: 22,
            child: CircularProgressIndicator(strokeWidth: 2),
          ),
        ),
      );
    },
  );
}

class FeaturePage extends StatelessWidget {
  const FeaturePage({
    required this.title,
    required this.child,
    this.actions = const [],
    super.key,
  });

  final String title;
  final Widget child;
  final List<Widget> actions;

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(title: Text(title), actions: actions),
    body: Padding(padding: const EdgeInsets.all(20), child: child),
  );
}

class AccountRequired extends StatelessWidget {
  const AccountRequired({
    required this.services,
    required this.child,
    super.key,
  });

  final AppServices services;
  final Widget child;

  @override
  Widget build(BuildContext context) => ValueListenableBuilder(
    valueListenable: services.accountState,
    builder: (context, account, _) {
      if (account != null) return child;
      return Center(
        child: FilledButton.icon(
          onPressed: () => signInWithWebView(context, services),
          icon: const Icon(Icons.login),
          label: Text(AppLocalizations.of(context).signIn),
        ),
      );
    },
  );
}

Future<void> signInWithWebView(
  BuildContext context,
  AppServices services,
) async {
  if (Platform.isWindows) {
    try {
      final version = await WebViewEnvironment.getAvailableVersion();
      if (version == null || version.isEmpty) {
        if (context.mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(
              content: Text(AppLocalizations.of(context).webView2Missing),
            ),
          );
        }
        return;
      }
    } on Object {
      if (context.mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text(AppLocalizations.of(context).webView2Missing)),
        );
      }
      return;
    }
  }
  if (!context.mounted) return;
  final cookie = await WebLoginDialog.show(context);
  if (cookie == null || !context.mounted) return;
  try {
    await services.loginWithCookie(cookie);
  } on Object catch (error) {
    if (!context.mounted) return;
    final l10n = AppLocalizations.of(context);
    await showDialog<void>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text(l10n.signIn),
        content: SelectableText(l10n.operationFailed(error.toString())),
        actions: [
          FilledButton(
            onPressed: () => Navigator.pop(context),
            child: Text(l10n.ok),
          ),
        ],
      ),
    );
  }
}
