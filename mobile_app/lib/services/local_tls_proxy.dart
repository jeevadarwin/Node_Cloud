import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:http/http.dart' as http;

/// Pure-Dart loopback HTTP bridge on `127.0.0.1:0` (ephemeral port) so
/// ExoPlayer (just_audio) and libmpv (media_kit) request relative `/api/...`
/// paths on localhost while the proxy resolves `endpointManager.activeBaseUrl`
/// dynamically per request and fails over transparently across route changes.
class LocalTlsProxy {
  HttpServer? _server;
  String _nonce = '';
  http.Client Function()? _clientProvider;
  Map<String, String> Function()? _headersProvider;
  String Function()? _baseUrlProvider;
  Future<bool> Function()? _failoverRefreshFn;
  Future<Map<String, String>> Function(String method, Uri targetUri)?
  _signedHeadersProvider;

  bool get isRunning => _server != null;
  int get port => _server?.port ?? 0;

  void configure({
    required http.Client Function() clientProvider,
    required Map<String, String> Function() headersProvider,
    String Function()? baseUrlProvider,
    Future<bool> Function()? failoverRefreshFn,
    Future<Map<String, String>> Function(String method, Uri targetUri)?
    signedHeadersProvider,
  }) {
    _clientProvider = clientProvider;
    _headersProvider = headersProvider;
    if (baseUrlProvider != null) _baseUrlProvider = baseUrlProvider;
    if (failoverRefreshFn != null) _failoverRefreshFn = failoverRefreshFn;
    if (signedHeadersProvider != null) {
      _signedHeadersProvider = signedHeadersProvider;
    }
  }

  Future<void> ensureStarted() async {
    if (kIsWeb || _server != null) return;
    final rng = Random.secure();
    final bytes = List<int>.generate(24, (_) => rng.nextInt(256));
    _nonce = base64UrlEncode(bytes).replaceAll('=', '');

    _server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    _server!.idleTimeout = const Duration(seconds: 45);
    _server!.listen(_handleRequest, onError: (_) {});
  }

  Future<void> stop() async {
    final s = _server;
    _server = null;
    if (s != null) {
      await s.close(force: true);
    }
  }

  /// Wraps a relative API path (plus query, e.g. `/api/stream?drive=A&path=B`)
  /// into a stable localhost proxy URL whose upstream base URL is resolved live
  /// on every HTTP request / Range chunk.
  String wrapRelativePath(String relativePath) {
    final cleanRel = _sanitizeRelativePath(relativePath);
    if (kIsWeb || _server == null) return cleanRel;
    return 'http://127.0.0.1:${_server!.port}/proxy?p=${Uri.encodeQueryComponent(cleanRel)}';
  }

  /// Legacy compatibility wrapper: converts relative `/api/...` paths or full
  /// API URLs to dynamic relative proxying when `_baseUrlProvider` is set.
  String wrapUrl(String upstreamUrl) {
    if (kIsWeb || _server == null) return upstreamUrl;
    final parsed = Uri.tryParse(upstreamUrl);
    if (_baseUrlProvider != null &&
        parsed != null &&
        parsed.path.startsWith('/api/')) {
      final rel = parsed.hasQuery ? '${parsed.path}?${parsed.query}' : parsed.path;
      return wrapRelativePath(rel);
    }
    if (_nonce.isEmpty) return upstreamUrl;
    final encoded = base64UrlEncode(utf8.encode(upstreamUrl));
    return 'http://127.0.0.1:${_server!.port}/$_nonce/proxy?u=$encoded';
  }

  static String? _tryExtractSafeRelativePath(String raw) {
    var rel = raw.trim();
    if (rel.isEmpty) return null;
    if (!rel.startsWith('/')) rel = '/$rel';
    if (rel.startsWith('//')) return null;
    final parsed = Uri.tryParse(rel);
    if (parsed == null || parsed.hasScheme || parsed.hasAuthority) return null;
    return rel;
  }

  static String _sanitizeRelativePath(String raw) {
    return _tryExtractSafeRelativePath(raw) ?? '/';
  }

  bool _isConnectionFailure(Object e) {
    return e is SocketException ||
        e is TimeoutException ||
        e is HandshakeException ||
        e is HttpException ||
        e is TlsException ||
        e is http.ClientException;
  }

  String _resolveBaseUrl() {
    final base = (_baseUrlProvider?.call() ?? '').trim();
    return base.replaceAll(RegExp(r'/+$'), '');
  }

  Future<http.StreamedResponse> _dispatchUpstream(
    http.Client client,
    HttpRequest req,
    Uri targetUri,
  ) async {
    final upstreamReq = http.Request(req.method, targetUri);
    upstreamReq.headers[HttpHeaders.connectionHeader] = 'keep-alive';
    for (final h in const [HttpHeaders.rangeHeader, HttpHeaders.ifRangeHeader]) {
      final v = req.headers.value(h);
      if (v != null && v.isNotEmpty) {
        upstreamReq.headers[h] = v;
      }
    }
    final auth = _headersProvider?.call() ?? const {};
    upstreamReq.headers.addAll(auth);
    if (_signedHeadersProvider != null) {
      try {
        final sig = await _signedHeadersProvider!(req.method, targetUri);
        upstreamReq.headers.addAll(sig);
      } catch (_) {}
    }
    return client.send(upstreamReq).timeout(const Duration(seconds: 10));
  }

  bool _isPlaylistResponse(String relPath, http.StreamedResponse upstreamRes) {
    final pathOnly = relPath.split('?').first.toLowerCase();
    if (pathOnly.endsWith('.m3u8')) return true;
    final ct = (upstreamRes.headers[HttpHeaders.contentTypeHeader] ?? '')
        .toLowerCase();
    return ct.contains('mpegurl');
  }

  String _rewriteM3u8Playlist(String body, String playlistRelPath) {
    final playlistUri = Uri.parse(playlistRelPath);
    final uriAttrRe = RegExp(r'URI="([^"]+)"');
    final lines = const LineSplitter().convert(body);
    final out = StringBuffer();
    for (final line in lines) {
      final trimmed = line.trim();
      if (trimmed.isEmpty) {
        out.writeln(line);
        continue;
      }
      if (trimmed.startsWith('#')) {
        final rewrittenTag = line.replaceAllMapped(uriAttrRe, (m) {
          final rawRef = m.group(1) ?? '';
          final resolved = _resolveChildRefToProxy(playlistUri, rawRef);
          return resolved == null ? m.group(0)! : 'URI="$resolved"';
        });
        out.writeln(rewrittenTag);
        continue;
      }
      final proxied = _resolveChildRefToProxy(playlistUri, trimmed);
      out.writeln(proxied ?? line);
    }
    return out.toString();
  }

  String? _resolveChildRefToProxy(Uri baseRelUri, String ref) {
    final parsed = Uri.tryParse(ref);
    if (parsed == null) return null;
    if (parsed.hasScheme || parsed.hasAuthority) {
      if (!parsed.path.startsWith('/api/')) return null;
      final rel = parsed.hasQuery ? '${parsed.path}?${parsed.query}' : parsed.path;
      return wrapRelativePath(rel);
    }
    final resolved = baseRelUri.resolveUri(parsed);
    final rel = resolved.hasQuery
        ? '${resolved.path}?${resolved.query}'
        : resolved.path;
    return wrapRelativePath(rel);
  }

  Future<void> _handleRequest(HttpRequest req) async {
    try {
      final path = req.uri.path;
      final isRelativeProxy = path == '/proxy';
      final isNonceProxy = _nonce.isNotEmpty && path == '/$_nonce/proxy';
      if (!isRelativeProxy && !isNonceProxy) {
        req.response.statusCode = HttpStatus.forbidden;
        await req.response.close();
        return;
      }

      final client = _clientProvider?.call();
      if (client == null) {
        req.response.statusCode = HttpStatus.serviceUnavailable;
        await req.response.close();
        return;
      }

      final relParam = req.uri.queryParameters['p'];
      final legacyParam = req.uri.queryParameters['u'];

      String? relPath;
      Uri? targetUri;
      String usedBase = '';

      if (relParam != null && relParam.isNotEmpty) {
        relPath = _tryExtractSafeRelativePath(relParam);
        if (relPath == null) {
          req.response.statusCode = HttpStatus.badRequest;
          await req.response.close();
          return;
        }
        usedBase = _resolveBaseUrl();
        if (usedBase.isEmpty) {
          req.response.statusCode = HttpStatus.serviceUnavailable;
          await req.response.close();
          return;
        }
        targetUri = Uri.parse('$usedBase$relPath');
      } else if (isNonceProxy && legacyParam != null && legacyParam.isNotEmpty) {
        final upstreamUrl = utf8.decode(base64Url.decode(legacyParam));
        targetUri = Uri.parse(upstreamUrl);
      } else {
        req.response.statusCode = HttpStatus.badRequest;
        await req.response.close();
        return;
      }

      http.StreamedResponse upstreamRes;
      try {
        upstreamRes = await _dispatchUpstream(client, req, targetUri);
      } catch (e) {
        if (relPath != null &&
            _failoverRefreshFn != null &&
            _isConnectionFailure(e)) {
          await _failoverRefreshFn!();
          final nextBase = _resolveBaseUrl();
          if (nextBase.isNotEmpty && nextBase != usedBase) {
            final retryClient = _clientProvider?.call() ?? client;
            targetUri = Uri.parse('$nextBase$relPath');
            upstreamRes = await _dispatchUpstream(retryClient, req, targetUri);
          } else {
            rethrow;
          }
        } else {
          rethrow;
        }
      }

      req.response.statusCode = upstreamRes.statusCode;

      if (relPath != null &&
          upstreamRes.statusCode == HttpStatus.ok &&
          _isPlaylistResponse(relPath, upstreamRes)) {
        final rawBytes = await upstreamRes.stream.toBytes();
        final rewritten = _rewriteM3u8Playlist(
          utf8.decode(rawBytes, allowMalformed: true),
          relPath,
        );
        final outBytes = utf8.encode(rewritten);
        final ct = upstreamRes.headers[HttpHeaders.contentTypeHeader];
        if (ct != null && ct.isNotEmpty) {
          req.response.headers.set(HttpHeaders.contentTypeHeader, ct);
        }
        req.response.headers.contentLength = outBytes.length;
        req.response.add(outBytes);
        await req.response.close();
        return;
      }

      for (final h in const [
        HttpHeaders.contentTypeHeader,
        HttpHeaders.contentLengthHeader,
        HttpHeaders.contentRangeHeader,
        HttpHeaders.acceptRangesHeader,
        HttpHeaders.etagHeader,
        HttpHeaders.lastModifiedHeader,
      ]) {
        final v = upstreamRes.headers[h];
        if (v != null && v.isNotEmpty) {
          req.response.headers.set(h, v);
        }
      }

      StreamSubscription<List<int>>? sub;
      final done = Completer<void>();
      var clientClosed = false;
      req.response.done.whenComplete(() async {
        clientClosed = true;
        await sub?.cancel().catchError((_) {});
        if (!done.isCompleted) done.complete();
      });
      sub = upstreamRes.stream.listen(
        (chunk) {
          if (clientClosed) return;
          try {
            req.response.add(chunk);
          } catch (_) {
            clientClosed = true;
            unawaited(sub?.cancel().catchError((_) {}));
            if (!done.isCompleted) done.complete();
          }
        },
        onError: (Object err, StackTrace st) {
          if (!done.isCompleted) done.completeError(err, st);
        },
        onDone: () {
          if (!done.isCompleted) done.complete();
        },
        cancelOnError: true,
      );
      try {
        await done.future;
        if (!clientClosed) {
          await req.response.flush().catchError((_) {});
        }
        await req.response.close().catchError((_) {});
      } finally {
        await sub.cancel().catchError((_) {});
      }
    } catch (_) {
      try {
        req.response.statusCode = HttpStatus.badGateway;
        await req.response.close();
      } catch (_) {}
    }
  }
}
