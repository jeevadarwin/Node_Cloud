import 'dart:typed_data';
import 'package:cached_network_image/cached_network_image.dart';
import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:flutter/material.dart';
import '../services/api_client.dart';

class AuthNetworkImage extends StatefulWidget {
  static String cacheKeyForUrl(String rawUrl, {String serverId = ''}) {
    final parsed = Uri.tryParse(rawUrl.trim());
    if (parsed != null && parsed.path.isNotEmpty) {
      final rel = parsed.hasQuery ? '${parsed.path}?${parsed.query}' : parsed.path;
      final srv = serverId.trim();
      return srv.isNotEmpty ? 'nodecloud:$srv:$rel' : 'nodecloud:$rel';
    }
    return rawUrl;
  }

  final String url;
  final CloudApiClient api;
  final double? width;
  final double? height;
  final BoxFit fit;
  final int? memCacheWidth;
  final int? memCacheHeight;
  final BorderRadius? borderRadius;
  final Widget Function(BuildContext context, String url)? placeholder;
  final Widget Function(BuildContext context, String url, Object error)? errorWidget;
  final Duration fadeInDuration;
  final Duration fadeOutDuration;
  final Duration placeholderFadeInDuration;

  const AuthNetworkImage({
    super.key,
    required this.url,
    required this.api,
    this.width,
    this.height,
    this.fit = BoxFit.cover,
    this.memCacheWidth,
    this.memCacheHeight,
    this.borderRadius,
    this.placeholder,
    this.errorWidget,
    this.fadeInDuration = Duration.zero,
    this.fadeOutDuration = Duration.zero,
    this.placeholderFadeInDuration = Duration.zero,
  });

  @override
  State<AuthNetworkImage> createState() => _AuthNetworkImageState();
}

class _AuthNetworkImageState extends State<AuthNetworkImage> {
  Future<Uint8List?>? _bytesFuture;

  @override
  void initState() {
    super.initState();
    _initWebFuture();
  }

  @override
  void didUpdateWidget(covariant AuthNetworkImage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.url != widget.url || oldWidget.api.apiToken != widget.api.apiToken) {
      _initWebFuture();
    }
  }

  void _initWebFuture() {
    if (kIsWeb) {
      final cached = widget.api.peekAuthenticatedBytes(widget.url);
      _bytesFuture = cached != null ? Future.value(cached) : widget.api.getAuthenticatedBytes(widget.url);
    }
  }

  Widget _wrapRadius(Widget child) {
    if (widget.borderRadius == null) return child;
    return ClipRRect(borderRadius: widget.borderRadius!, child: child);
  }

  Widget _buildPlaceholder(BuildContext context) {
    if (widget.placeholder != null) {
      return widget.placeholder!(context, widget.url);
    }
    return Container(
      width: widget.width,
      height: widget.height,
      color: Colors.white10,
    );
  }

  Widget _buildError(BuildContext context, Object err) {
    if (widget.errorWidget != null) {
      return widget.errorWidget!(context, widget.url, err);
    }
    return Container(
      width: widget.width,
      height: widget.height,
      color: Colors.white10,
      child: const Icon(Icons.broken_image_outlined, color: Colors.white38, size: 22),
    );
  }

  @override
  Widget build(BuildContext context) {
    if (widget.url.isEmpty || widget.api.failedThumbUrls.contains(widget.url)) {
      return _wrapRadius(_buildError(context, 'Unavailable'));
    }

    if (kIsWeb) {
      final mem = widget.api.peekAuthenticatedBytes(widget.url);
      if (mem != null) {
        return _wrapRadius(
          Image.memory(
            mem,
            key: ValueKey('mem_${widget.url}'),
            width: widget.width,
            height: widget.height,
            fit: widget.fit,
            gaplessPlayback: true,
            errorBuilder: (_, e, _) => _buildError(context, e),
          ),
        );
      }
      return _wrapRadius(
        FutureBuilder<Uint8List?>(
          future: _bytesFuture,
          builder: (ctx, snap) {
            if (snap.connectionState == ConnectionState.waiting) {
              return _buildPlaceholder(ctx);
            }
            final data = snap.data;
            if (data == null || data.isEmpty) {
              return _buildError(ctx, snap.error ?? 'Failed');
            }
            return Image.memory(
              data,
              key: ValueKey('mem_${widget.url}'),
              width: widget.width,
              height: widget.height,
              fit: widget.fit,
              gaplessPlayback: true,
              errorBuilder: (_, e, _) => _buildError(ctx, e),
            );
          },
        ),
      );
    }

    final stableCacheKey = AuthNetworkImage.cacheKeyForUrl(
      widget.url,
      serverId: widget.api.savedServerId,
    );

    return _wrapRadius(
      CachedNetworkImage(
        key: ValueKey('net_$stableCacheKey'),
        imageUrl: widget.url,
        cacheKey: stableCacheKey,
        cacheManager: widget.api.pinnedCacheManager,
        width: widget.width,
        height: widget.height,
        fit: widget.fit,
        memCacheWidth: widget.memCacheWidth,
        memCacheHeight: widget.memCacheHeight,
        fadeInDuration: widget.fadeInDuration,
        fadeOutDuration: widget.fadeOutDuration,
        placeholderFadeInDuration: widget.placeholderFadeInDuration,
        placeholder: widget.placeholder,
        errorWidget: (ctx, url, err) {
          if ('$err'.contains('404')) {
            widget.api.failedThumbUrls.add(url);
          }
          return _buildError(ctx, err);
        },
      ),
    );
  }
}
