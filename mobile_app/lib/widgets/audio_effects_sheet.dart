import 'package:flutter/material.dart';
import '../services/audio_controller.dart';

void showAudioEffectsSheet(BuildContext context, AudioController audio) {
  showModalBottomSheet(
    context: context,
    backgroundColor: const Color(0xFF141418),
    isScrollControlled: true,
    shape: const RoundedRectangleBorder(
      borderRadius: BorderRadius.vertical(top: Radius.circular(22)),
    ),
    builder: (_) => AudioEffectsSheet(audio: audio),
  );
}

class AudioEffectsSheet extends StatelessWidget {
  final AudioController audio;
  const AudioEffectsSheet({super.key, required this.audio});

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: audio,
      builder: (context, _) {
        final presets = [...AudioController.eqPresets.keys, 'Custom'];
        return SafeArea(
          child: Padding(
            padding: const EdgeInsets.fromLTRB(20, 14, 20, 20),
            child: SingleChildScrollView(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      const Icon(Icons.equalizer, color: Color(0xFF38BDF8)),
                      const SizedBox(width: 10),
                      const Text(
                        'Audio Effects & Transitions',
                        style: TextStyle(color: Colors.white, fontSize: 16, fontWeight: FontWeight.w700),
                      ),
                      const Spacer(),
                      IconButton(
                        icon: const Icon(Icons.close, color: Colors.white60),
                        onPressed: () => Navigator.pop(context),
                      ),
                    ],
                  ),
                  const SizedBox(height: 10),
                  const Text(
                    'Crossfade (Gapless when Off)',
                    style: TextStyle(color: Colors.white70, fontSize: 12, fontWeight: FontWeight.w600),
                  ),
                  const SizedBox(height: 8),
                  Wrap(
                    spacing: 8,
                    children: [0, 2, 4, 6, 8].map((sec) {
                      final active = audio.crossfadeSeconds == sec;
                      return ChoiceChip(
                        label: Text(sec == 0 ? 'Off (Gapless)' : '${sec}s'),
                        selected: active,
                        onSelected: (_) => audio.setCrossfadeSeconds(sec),
                      );
                    }).toList(),
                  ),
                  const SizedBox(height: 14),
                  SwitchListTile(
                    contentPadding: EdgeInsets.zero,
                    title: const Text('Volume Normalization (ReplayGain)', style: TextStyle(color: Colors.white, fontSize: 14, fontWeight: FontWeight.w600)),
                    subtitle: Text(
                      audio.hasAndroidAudioEffects
                          ? 'Balances track loudness using embedded ReplayGain tags'
                          : 'Android AudioPipeline required',
                      style: const TextStyle(color: Colors.white54, fontSize: 11),
                    ),
                    value: audio.volumeNormalization,
                    onChanged: audio.hasAndroidAudioEffects ? audio.setVolumeNormalization : null,
                  ),
                  const Divider(color: Colors.white12),
                  SwitchListTile(
                    contentPadding: EdgeInsets.zero,
                    title: const Text('5-Band Equalizer', style: TextStyle(color: Colors.white, fontSize: 14, fontWeight: FontWeight.w600)),
                    value: audio.eqEnabled,
                    onChanged: audio.hasAndroidAudioEffects ? audio.setEqEnabled : null,
                  ),
                  if (audio.hasAndroidAudioEffects && audio.eqBandGains.isNotEmpty) ...[
                    const SizedBox(height: 6),
                    SingleChildScrollView(
                      scrollDirection: Axis.horizontal,
                      child: Row(
                        children: presets.map((p) {
                          final active = audio.eqPreset == p;
                          return Padding(
                            padding: const EdgeInsets.only(right: 6),
                            child: ChoiceChip(
                              label: Text(p, style: const TextStyle(fontSize: 12)),
                              selected: active,
                              onSelected: p == 'Custom' ? null : (_) => audio.applyEqPreset(p),
                            ),
                          );
                        }).toList(),
                      ),
                    ),
                    const SizedBox(height: 10),
                    for (int i = 0; i < audio.eqBandGains.length; i++)
                      Row(
                        children: [
                          SizedBox(
                            width: 56,
                            child: Text(
                              i < audio.eqBandLabels.length ? audio.eqBandLabels[i] : 'B${i + 1}',
                              style: const TextStyle(color: Colors.white70, fontSize: 11),
                            ),
                          ),
                          Expanded(
                            child: Slider(
                              value: audio.eqBandGains[i].clamp(audio.eqMinDb, audio.eqMaxDb),
                              min: audio.eqMinDb,
                              max: audio.eqMaxDb,
                              onChanged: audio.eqEnabled ? (v) => audio.setEqBandGain(i, v) : null,
                            ),
                          ),
                          SizedBox(
                            width: 44,
                            child: Text(
                              '${audio.eqBandGains[i].toStringAsFixed(1)}dB',
                              textAlign: TextAlign.right,
                              style: const TextStyle(color: Colors.white60, fontSize: 11),
                            ),
                          ),
                        ],
                      ),
                  ] else if (!audio.hasAndroidAudioEffects)
                    const Padding(
                      padding: EdgeInsets.only(top: 6),
                      child: Text(
                        'Equalizer bands are available on Android devices.',
                        style: TextStyle(color: Colors.white54, fontSize: 12),
                      ),
                    ),
                ],
              ),
            ),
          ),
        );
      },
    );
  }
}
