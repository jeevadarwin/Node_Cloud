import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:mobile_scanner/mobile_scanner.dart';
import 'package:permission_handler/permission_handler.dart';

import '../services/pairing_token.dart';

class QrPairingScreen extends StatefulWidget {
  const QrPairingScreen({super.key});

  @override
  State<QrPairingScreen> createState() => _QrPairingScreenState();
}

class _QrPairingScreenState extends State<QrPairingScreen> {
  final MobileScannerController _controller = MobileScannerController(
    autoStart: true,
    cameraResolution: const Size(1920, 1080),
    detectionSpeed: DetectionSpeed.noDuplicates,
    formats: const [BarcodeFormat.qrCode],
  );
  bool _handled = false;
  bool _permissionGranted = false;
  bool _checkingPermission = true;
  String? _error;

  @override
  void initState() {
    super.initState();
    _initCamera();
  }

  Future<void> _initCamera() async {
    setState(() {
      _checkingPermission = true;
      _error = null;
    });
    final status = await Permission.camera.request();
    if (!mounted) return;
    if (status.isGranted) {
      setState(() {
        _permissionGranted = true;
        _checkingPermission = false;
      });
    } else {
      setState(() {
        _permissionGranted = false;
        _checkingPermission = false;
        _error = status.isPermanentlyDenied
            ? 'Camera permission permanently denied. Enable it in App Settings.'
            : 'Camera permission is required to scan the pairing QR code.';
      });
    }
  }

  void _tryConsumePayload(String raw) {
    if (_handled) return;
    final trimmed = raw.trim();
    if (trimmed.isEmpty) return;
    try {
      _consumeParsedPairing(PairingTokenParser.parse(trimmed));
    } catch (_) {
      if (mounted) {
        final isNodeCloud =
            trimmed.startsWith('NC1.') || trimmed.startsWith('{');
        setState(
          () => _error = isNodeCloud
              ? 'Pairing code could not be read. Try Pick QR Image or Paste Token.'
              : 'Not a Node Cloud pairing code. Scan the QR shown by this server’s Admin page.',
        );
      }
    }
  }

  void _consumeParsedPairing(PairingPayload parsed) {
    if (_handled || !mounted) return;
    final url = parsed.localUrl.isNotEmpty ? parsed.localUrl : parsed.remoteUrl;
    if (url.isEmpty && parsed.tailcatAddress.isEmpty || parsed.token.isEmpty) {
      setState(
        () => _error = 'Pairing code is missing a server route or token',
      );
      return;
    }
    _handled = true;
    _controller.stop();
    Navigator.of(context).pop(<String, String>{
      'url': url,
      if (parsed.localUrl.isNotEmpty) 'local_url': parsed.localUrl,
      if (parsed.remoteUrl.isNotEmpty) 'remote_url': parsed.remoteUrl,
      if (parsed.syncPointerUrl.isNotEmpty)
        'sync_pointer_url': parsed.syncPointerUrl,
      if (parsed.syncKey.isNotEmpty) 'sync_key': parsed.syncKey,
      'token': parsed.token,
      'device': parsed.device,
      if (parsed.serverId.isNotEmpty) 'server_id': parsed.serverId,
      if (parsed.role.isNotEmpty) 'role': parsed.role,
      if (parsed.tlsFingerprint.isNotEmpty)
        'cert_sha256': parsed.tlsFingerprint,
      if (parsed.profileId.isNotEmpty) 'profile_id': parsed.profileId,
      if (parsed.profileName.isNotEmpty) 'profile_name': parsed.profileName,
      if (parsed.deviceId != null) 'device_id': parsed.deviceId.toString(),
      if (parsed.tailcatAddress.isNotEmpty)
        'tailcat_address': parsed.tailcatAddress,
    });
  }

  void _onDetect(BarcodeCapture capture) {
    for (final barcode in capture.barcodes) {
      final raw = barcode.rawValue;
      if (raw != null && raw.trim().isNotEmpty) {
        _tryConsumePayload(raw);
        if (_handled) return;
      }
    }
  }

  Future<void> _pickQrImage() async {
    try {
      final files = await FilePicker.pickFiles(type: FileType.image);
      if (files.isEmpty || files.first.path == null) return;
      final capture = await _controller.analyzeImage(files.first.path!);
      if (capture != null && capture.barcodes.isNotEmpty) {
        _onDetect(capture);
      } else if (mounted) {
        setState(() => _error = 'No QR code detected in selected image');
      }
    } catch (e) {
      if (mounted) {
        setState(() => _error = 'Image scan failed: $e');
      }
    }
  }

  Future<void> _openPasteDialog() async {
    final jsonCtrl = TextEditingController();
    final urlCtrl = TextEditingController(text: 'http://');
    final tokenCtrl = TextEditingController();
    final res = await showDialog<Map<String, String>>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Manual Pairing'),
        content: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const Text(
                'Paste the pairing code from the admin page, or enter the server URL and API token manually.',
                style: TextStyle(fontSize: 12),
              ),
              const SizedBox(height: 10),
              TextField(
                controller: jsonCtrl,
                decoration: const InputDecoration(
                  labelText: 'Pairing code or QR JSON (optional)',
                  hintText: 'NC1.… or {"url":"http://…","token":"…"}',
                ),
                maxLines: 2,
              ),
              const SizedBox(height: 10),
              TextField(
                controller: urlCtrl,
                decoration: const InputDecoration(labelText: 'Server URL'),
              ),
              const SizedBox(height: 8),
              TextField(
                controller: tokenCtrl,
                decoration: const InputDecoration(labelText: 'API Token'),
              ),
            ],
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () {
              final raw = jsonCtrl.text.trim();
              if (raw.isNotEmpty) {
                try {
                  final parsed = PairingTokenParser.parse(raw);
                  final url = parsed.localUrl.isNotEmpty
                      ? parsed.localUrl
                      : parsed.remoteUrl;
                  Navigator.pop(ctx, {
                    'url': url,
                    if (parsed.localUrl.isNotEmpty)
                      'local_url': parsed.localUrl,
                    if (parsed.remoteUrl.isNotEmpty)
                      'remote_url': parsed.remoteUrl,
                    if (parsed.syncPointerUrl.isNotEmpty)
                      'sync_pointer_url': parsed.syncPointerUrl,
                    if (parsed.syncKey.isNotEmpty) 'sync_key': parsed.syncKey,
                    'token': parsed.token,
                    'device': parsed.device,
                    if (parsed.serverId.isNotEmpty)
                      'server_id': parsed.serverId,
                    if (parsed.role.isNotEmpty) 'role': parsed.role,
                    if (parsed.tlsFingerprint.isNotEmpty)
                      'cert_sha256': parsed.tlsFingerprint,
                    if (parsed.profileId.isNotEmpty)
                      'profile_id': parsed.profileId,
                    if (parsed.tailcatAddress.isNotEmpty)
                      'tailcat_address': parsed.tailcatAddress,
                    if (parsed.profileName.isNotEmpty)
                      'profile_name': parsed.profileName,
                    if (parsed.deviceId != null)
                      'device_id': parsed.deviceId.toString(),
                  });
                  return;
                } catch (_) {}
              }
              final u = urlCtrl.text.trim();
              final t = tokenCtrl.text.trim();
              if (u.isNotEmpty && t.isNotEmpty) {
                Navigator.pop(ctx, {'url': u, 'token': t, 'device': 'Manual'});
              }
            },
            child: const Text('Connect'),
          ),
        ],
      ),
    );
    if (res != null && mounted && !_handled) {
      _handled = true;
      Navigator.of(context).pop(res);
    }
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: Colors.black,
      appBar: AppBar(
        backgroundColor: Colors.black,
        foregroundColor: Colors.white,
        title: const Text(
          'Scan Admin Pairing QR',
          style: TextStyle(fontSize: 16),
        ),
        actions: [
          IconButton(
            tooltip: 'Pick QR Image',
            icon: const Icon(Icons.photo_library_outlined),
            onPressed: _pickQrImage,
          ),
          IconButton(
            tooltip: 'Paste Token',
            icon: const Icon(Icons.content_paste_rounded),
            onPressed: _openPasteDialog,
          ),
          IconButton(
            tooltip: 'Toggle Flash',
            icon: const Icon(Icons.flash_on_outlined),
            onPressed: _controller.toggleTorch,
          ),
        ],
      ),
      body: Stack(
        children: [
          if (_checkingPermission)
            const Center(
              child: CircularProgressIndicator(color: Color(0xFF38BDF8)),
            )
          else if (!_permissionGranted)
            Center(
              child: Padding(
                padding: const EdgeInsets.all(24),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    const Icon(
                      Icons.camera_alt_outlined,
                      color: Colors.white54,
                      size: 48,
                    ),
                    const SizedBox(height: 12),
                    Text(
                      _error ?? 'Camera permission required',
                      textAlign: TextAlign.center,
                      style: const TextStyle(
                        color: Colors.white70,
                        fontSize: 14,
                      ),
                    ),
                    const SizedBox(height: 16),
                    Wrap(
                      spacing: 12,
                      runSpacing: 8,
                      alignment: WrapAlignment.center,
                      children: [
                        ElevatedButton(
                          onPressed: _initCamera,
                          child: const Text('Retry'),
                        ),
                        OutlinedButton(
                          onPressed: openAppSettings,
                          child: const Text('App Settings'),
                        ),
                        OutlinedButton(
                          onPressed: _openPasteDialog,
                          child: const Text('Paste Token'),
                        ),
                      ],
                    ),
                  ],
                ),
              ),
            )
          else
            MobileScanner(
              controller: _controller,
              onDetect: _onDetect,
              errorBuilder: (context, error, child) {
                final details = error.errorDetails?.message;
                return Center(
                  child: Padding(
                    padding: const EdgeInsets.all(24),
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        const Icon(
                          Icons.error_outline,
                          color: Colors.redAccent,
                          size: 44,
                        ),
                        const SizedBox(height: 12),
                        Text(
                          'Camera unavailable: ${error.errorCode.name}'
                          '${details != null && details.isNotEmpty ? '\n$details' : ''}',
                          textAlign: TextAlign.center,
                          style: const TextStyle(
                            color: Colors.white70,
                            fontSize: 13,
                          ),
                        ),
                        const SizedBox(height: 14),
                        Wrap(
                          spacing: 10,
                          runSpacing: 8,
                          alignment: WrapAlignment.center,
                          children: [
                            ElevatedButton.icon(
                              onPressed: _pickQrImage,
                              icon: const Icon(
                                Icons.photo_library_outlined,
                                size: 16,
                              ),
                              label: const Text('Pick QR Image'),
                            ),
                            OutlinedButton.icon(
                              onPressed: _openPasteDialog,
                              icon: const Icon(
                                Icons.content_paste_rounded,
                                size: 16,
                              ),
                              label: const Text('Paste Token'),
                            ),
                          ],
                        ),
                      ],
                    ),
                  ),
                );
              },
            ),
          Center(
            child: IgnorePointer(
              child: Container(
                width: 320,
                height: 320,
                decoration: BoxDecoration(
                  borderRadius: BorderRadius.circular(20),
                  border: Border.all(color: const Color(0xFF38BDF8), width: 3),
                ),
              ),
            ),
          ),
          Positioned(
            left: 24,
            right: 24,
            bottom: 36,
            child: Container(
              padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
              decoration: BoxDecoration(
                color: Colors.black87,
                borderRadius: BorderRadius.circular(14),
                border: Border.all(color: Colors.white12),
              ),
              child: Text(
                _error ?? 'Scan the Pairing QR shown in the Node Cloud admin panel on your PC, or use the top icons to pick an image / paste token.',
                textAlign: TextAlign.center,
                style: TextStyle(
                  fontSize: 12,
                  color: _error != null ? Colors.redAccent : Colors.white70,
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }
}
