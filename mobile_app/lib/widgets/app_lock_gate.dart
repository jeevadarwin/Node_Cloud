import 'package:flutter/material.dart';
import '../core/app_theme.dart';
import '../services/app_lock_service.dart';

class AppLockGate extends StatefulWidget {
  final AppLockService lockService;
  final Widget child;

  const AppLockGate({
    super.key,
    required this.lockService,
    required this.child,
  });

  @override
  State<AppLockGate> createState() => _AppLockGateState();
}

class _AppLockGateState extends State<AppLockGate> with WidgetsBindingObserver {
  bool _locked = false;
  bool _didInitialLock = false;
  DateTime? _pausedAt;
  DateTime? _lastUnlockedAt;
  String _pin = '';
  String? _error;
  bool _bioBusy = false;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    widget.lockService.addListener(_onLockServiceChanged);
    if (widget.lockService.loaded) {
      _didInitialLock = true;
      if (widget.lockService.enabled) {
        _locked = true;
        _tryBiometricUnlock();
      }
    }
  }

  void _onLockServiceChanged() {
    if (!mounted) return;
    if (widget.lockService.loaded && !_didInitialLock) {
      _didInitialLock = true;
      if (widget.lockService.enabled && !_locked) {
        setState(() {
          _locked = true;
          _pin = '';
          _error = null;
        });
        _tryBiometricUnlock();
        return;
      }
    }
    if (!widget.lockService.enabled && _locked) {
      _unlock();
    }
  }

  void _unlock() {
    _pausedAt = null;
    _lastUnlockedAt = DateTime.now();
    if (!mounted) return;
    setState(() {
      _locked = false;
      _pin = '';
      _error = null;
    });
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.paused || state == AppLifecycleState.hidden) {
      // Ignore lifecycle pause caused by Android's own BiometricPrompt overlay.
      if (!_bioBusy && !_locked) {
        _pausedAt ??= DateTime.now();
      }
    } else if (state == AppLifecycleState.resumed) {
      if (_bioBusy || _locked) {
        _pausedAt = null;
        return;
      }
      if (_lastUnlockedAt != null &&
          DateTime.now().difference(_lastUnlockedAt!) < const Duration(seconds: 2)) {
        _pausedAt = null;
        return;
      }
      if (widget.lockService.shouldLockOnResume(_pausedAt)) {
        setState(() {
          _locked = true;
          _pin = '';
          _error = null;
        });
        _tryBiometricUnlock();
      }
      _pausedAt = null;
    }
  }

  Future<void> _tryBiometricUnlock() async {
    if (_bioBusy || !widget.lockService.biometricsEnabled) return;
    _bioBusy = true;
    try {
      final ok = await widget.lockService.authenticateBiometric();
      if (ok && mounted) {
        _unlock();
      }
    } finally {
      _pausedAt = null;
      _bioBusy = false;
    }
  }

  Future<void> _onDigit(String d) async {
    if (_pin.length >= 6) return;
    final nextPin = _pin + d;
    setState(() {
      _pin = nextPin;
      _error = null;
    });
    if (nextPin.length >= 4) {
      final ok = await widget.lockService.verifyPin(nextPin);
      if (ok && mounted) {
        _unlock();
      } else if (nextPin.length == 6 && mounted && _pin == nextPin) {
        setState(() {
          _pin = '';
          _error = 'Incorrect PIN';
        });
      }
    }
  }

  Future<void> _submitPin() async {
    if (_pin.length < 4) {
      setState(() => _error = 'Enter 4–6 digit PIN');
      return;
    }
    final ok = await widget.lockService.verifyPin(_pin);
    if (!mounted) return;
    if (ok) {
      _unlock();
    } else {
      setState(() {
        _pin = '';
        _error = 'Incorrect PIN';
      });
    }
  }

  @override
  void dispose() {
    widget.lockService.removeListener(_onLockServiceChanged);
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Stack(
      children: [
        widget.child,
        if (_locked)
          Positioned.fill(
            child: Material(
              color: const Color(0xFF09090B),
              child: SafeArea(
                child: Center(
                  child: ConstrainedBox(
                    constraints: const BoxConstraints(maxWidth: 320),
                    child: Column(
                      mainAxisAlignment: MainAxisAlignment.center,
                      children: [
                        Container(
                          padding: const EdgeInsets.all(16),
                          decoration: BoxDecoration(
                            color: AppColors.accent.withValues(alpha: 0.14),
                            shape: BoxShape.circle,
                          ),
                          child: const Icon(Icons.lock_outline_rounded, size: 36, color: AppColors.accent),
                        ),
                        const SizedBox(height: 14),
                        const Text(
                          'Node Cloud Locked',
                          style: TextStyle(fontSize: 20, fontWeight: FontWeight.w700, color: Colors.white),
                        ),
                        const SizedBox(height: 6),
                        Text(
                          _error ?? 'Enter your PIN to continue',
                          style: TextStyle(
                            fontSize: 13,
                            color: _error != null ? Colors.redAccent : Colors.white60,
                          ),
                        ),
                        const SizedBox(height: 20),
                        Row(
                          mainAxisAlignment: MainAxisAlignment.center,
                          children: List.generate(6, (i) {
                            final filled = i < _pin.length;
                            return Container(
                              margin: const EdgeInsets.symmetric(horizontal: 6),
                              width: 12,
                              height: 12,
                              decoration: BoxDecoration(
                                shape: BoxShape.circle,
                                color: filled ? AppColors.accent : Colors.white24,
                              ),
                            );
                          }),
                        ),
                        const SizedBox(height: 24),
                        for (final row in [
                          ['1', '2', '3'],
                          ['4', '5', '6'],
                          ['7', '8', '9'],
                        ])
                          Padding(
                            padding: const EdgeInsets.only(bottom: 10),
                            child: Row(
                              mainAxisAlignment: MainAxisAlignment.spaceEvenly,
                              children: row.map((d) => _padBtn(d, () => _onDigit(d))).toList(),
                            ),
                          ),
                        Row(
                          mainAxisAlignment: MainAxisAlignment.spaceEvenly,
                          children: [
                            widget.lockService.biometricsEnabled
                                ? IconButton(
                                    onPressed: _tryBiometricUnlock,
                                    icon: const Icon(Icons.fingerprint, size: 30, color: AppColors.accent),
                                  )
                                : const SizedBox(width: 48),
                            _padBtn('0', () => _onDigit('0')),
                            IconButton(
                              onPressed: () {
                                if (_pin.isNotEmpty) {
                                  setState(() => _pin = _pin.substring(0, _pin.length - 1));
                                }
                              },
                              icon: const Icon(Icons.backspace_outlined, color: Colors.white70),
                            ),
                          ],
                        ),
                        const SizedBox(height: 10),
                        TextButton(
                          onPressed: _submitPin,
                          child: const Text('Unlock'),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            ),
          ),
      ],
    );
  }

  Widget _padBtn(String label, VoidCallback onTap) {
    return SizedBox(
      width: 68,
      height: 68,
      child: Material(
        color: const Color(0xFF141418),
        shape: const CircleBorder(),
        child: InkWell(
          customBorder: const CircleBorder(),
          onTap: onTap,
          child: Center(
            child: Text(
              label,
              style: const TextStyle(fontSize: 22, fontWeight: FontWeight.w600, color: Colors.white),
            ),
          ),
        ),
      ),
    );
  }
}
