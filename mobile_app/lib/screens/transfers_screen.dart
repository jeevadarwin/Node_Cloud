import 'package:flutter/material.dart';

import '../core/app_theme.dart';
import '../services/bandwidth_limiter.dart';
import '../services/transfer_queue.dart';

void showTransferSettingsSheet(
  BuildContext context,
  TransferQueueService queue,
) {
  showModalBottomSheet(
    context: context,
    backgroundColor: const Color(0xFF141418),
    isScrollControlled: true,
    shape: const RoundedRectangleBorder(
      borderRadius: BorderRadius.vertical(top: Radius.circular(22)),
    ),
    builder: (_) => ListenableBuilder(
      listenable: queue,
      builder: (ctx, _) => SafeArea(
        child: Padding(
          padding: const EdgeInsets.fromLTRB(20, 14, 20, 20),
          child: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    const Icon(Icons.tune, color: Color(0xFF38BDF8)),
                    const SizedBox(width: 10),
                    const Text(
                      'Transfer Settings',
                      style: TextStyle(
                        color: Colors.white,
                        fontSize: 16,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                    const Spacer(),
                    IconButton(
                      icon: const Icon(Icons.close, color: Colors.white60),
                      onPressed: () => Navigator.pop(ctx),
                    ),
                  ],
                ),
                const SizedBox(height: 10),
                const Text(
                  'Concurrent Uploads',
                  style: TextStyle(
                    color: Colors.white70,
                    fontSize: 12,
                    fontWeight: FontWeight.w600,
                  ),
                ),
                const SizedBox(height: 6),
                Wrap(
                  spacing: 8,
                  children: [1, 2, 3].map((n) {
                    return ChoiceChip(
                      label: Text('$n'),
                      selected: queue.maxConcurrentTransfers == n,
                      onSelected: (_) => queue.updateSettings(maxConcurrent: n),
                    );
                  }).toList(),
                ),
                const SizedBox(height: 12),
                ListTile(
                  contentPadding: EdgeInsets.zero,
                  title: const Text(
                    'Upload Speed Limit',
                    style: TextStyle(color: Colors.white, fontSize: 14),
                  ),
                  trailing: DropdownButton<int>(
                    value:
                        BandwidthLimiter.uploadPresetsKbps.contains(
                          queue.limiter.uploadLimitKbps,
                        )
                        ? queue.limiter.uploadLimitKbps
                        : 0,
                    dropdownColor: const Color(0xFF1C1C22),
                    underline: const SizedBox.shrink(),
                    items: BandwidthLimiter.uploadPresetsKbps
                        .map(
                          (k) => DropdownMenuItem(
                            value: k,
                            child: Text(
                              BandwidthLimiter.formatLimit(k),
                              style: const TextStyle(color: Colors.white),
                            ),
                          ),
                        )
                        .toList(),
                    onChanged: (v) {
                      if (v != null) queue.updateSettings(uploadKbps: v);
                    },
                  ),
                ),
                ListTile(
                  contentPadding: EdgeInsets.zero,
                  title: const Text(
                    'Download Speed Limit',
                    style: TextStyle(color: Colors.white, fontSize: 14),
                  ),
                  trailing: DropdownButton<int>(
                    value:
                        BandwidthLimiter.downloadPresetsKbps.contains(
                          queue.limiter.downloadLimitKbps,
                        )
                        ? queue.limiter.downloadLimitKbps
                        : 0,
                    dropdownColor: const Color(0xFF1C1C22),
                    underline: const SizedBox.shrink(),
                    items: BandwidthLimiter.downloadPresetsKbps
                        .map(
                          (k) => DropdownMenuItem(
                            value: k,
                            child: Text(
                              BandwidthLimiter.formatLimit(k),
                              style: const TextStyle(color: Colors.white),
                            ),
                          ),
                        )
                        .toList(),
                    onChanged: (v) {
                      if (v != null) queue.updateSettings(downloadKbps: v);
                    },
                  ),
                ),
                const Divider(color: Colors.white12),
                SwitchListTile(
                  contentPadding: EdgeInsets.zero,
                  title: const Text(
                    'Charging Only',
                    style: TextStyle(color: Colors.white, fontSize: 14),
                  ),
                  subtitle: const Text(
                    'Hold queued transfers until connected to power',
                    style: TextStyle(color: Colors.white54, fontSize: 11),
                  ),
                  value: queue.chargingOnly,
                  onChanged: (v) => queue.updateSettings(onlyCharging: v),
                ),
                SwitchListTile(
                  contentPadding: EdgeInsets.zero,
                  title: const Text(
                    'Wi-Fi Only',
                    style: TextStyle(color: Colors.white, fontSize: 14),
                  ),
                  subtitle: const Text(
                    'Pause transfers on mobile/cellular data',
                    style: TextStyle(color: Colors.white54, fontSize: 11),
                  ),
                  value: queue.networkPolicy == 'wifi_only',
                  onChanged: (v) =>
                      queue.updateSettings(netPolicy: v ? 'wifi_only' : 'any'),
                ),
              ],
            ),
          ),
        ),
      ),
    ),
  );
}

class TransfersScreen extends StatelessWidget {
  final TransferQueueService queue;

  const TransfersScreen({super.key, required this.queue});

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: queue,
      builder: (context, _) {
        final active = queue.activeTasks;
        final hist = queue.history;
        return DefaultTabController(
          length: 2,
          child: Scaffold(
            appBar: AppBar(
              title: const Text('Transfers'),
              actions: [
                IconButton(
                  tooltip: 'Transfer Settings',
                  icon: const Icon(Icons.tune),
                  onPressed: () => showTransferSettingsSheet(context, queue),
                ),
                if (active.isNotEmpty)
                  TextButton(
                    onPressed: queue.cancelAll,
                    child: const Text(
                      'Cancel All',
                      style: TextStyle(color: Colors.redAccent),
                    ),
                  ),
              ],
              bottom: TabBar(
                tabs: [
                  Tab(text: 'Active (${active.length})'),
                  Tab(text: 'History (${hist.length})'),
                ],
              ),
            ),
            body: Column(
              children: [
                if (queue.persistenceError != null)
                  MaterialBanner(
                    backgroundColor: Colors.red.shade900.withValues(alpha: 0.4),
                    content: Text(
                      queue.persistenceError!,
                      style: const TextStyle(fontSize: 12),
                    ),
                    actions: [
                      TextButton(
                        onPressed: queue.retrySave,
                        child: const Text('Retry Save'),
                      ),
                    ],
                  ),
                if (queue.scheduleReason != null &&
                    active.any((t) => t.status == 'waitingSchedule'))
                  Container(
                    width: double.infinity,
                    padding: const EdgeInsets.symmetric(
                      horizontal: 14,
                      vertical: 10,
                    ),
                    color: const Color(0xFF38BDF8).withValues(alpha: 0.14),
                    child: Row(
                      children: [
                        const Icon(
                          Icons.schedule,
                          size: 18,
                          color: Color(0xFF38BDF8),
                        ),
                        const SizedBox(width: 8),
                        Expanded(
                          child: Text(
                            queue.scheduleReason!,
                            style: const TextStyle(
                              fontSize: 12,
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                        ),
                        TextButton(
                          onPressed: queue.transferNowAnyway,
                          child: const Text('Transfer Now Anyway'),
                        ),
                      ],
                    ),
                  ),
                Expanded(
                  child: TabBarView(
                    children: [_buildActiveTab(active), _buildHistoryTab(hist)],
                  ),
                ),
              ],
            ),
          ),
        );
      },
    );
  }

  Widget _buildActiveTab(List<TransferTask> active) {
    if (active.isEmpty) {
      return const Center(
        child: Text(
          'No active or pending transfers',
          style: TextStyle(color: Colors.white54),
        ),
      );
    }
    return ListView.builder(
      padding: const EdgeInsets.fromLTRB(14, 10, 14, 24),
      itemCount: active.length,
      itemBuilder: (_, idx) {
        final t = active[idx];
        final statusColor = t.status == 'completed' || t.status == 'skipped'
            ? AppColors.green
            : (t.status == 'failed' || t.status == 'conflict')
            ? Colors.redAccent
            : (t.status == 'paused' || t.status == 'waitingSchedule')
            ? Colors.orangeAccent
            : const Color(0xFF38BDF8);
        String retryText = '';
        if (t.status == 'retrying' && t.nextRetryAt != null) {
          final remSec = t.nextRetryAt!
              .difference(DateTime.now())
              .inSeconds
              .clamp(0, 60);
          retryText =
              'Reconnecting in ${remSec}s (${t.retryAttempt}/${TransferTask.maxRetries})';
        }
        final speedText = TransferQueueService.formatBytesPerSec(
          t.bytesPerSecond,
        );
        final etaText = (t.etaSeconds != null && t.status == 'running')
            ? '${t.etaSeconds}s left'
            : '';

        return Card(
          margin: const EdgeInsets.only(bottom: 10),
          child: Padding(
            padding: const EdgeInsets.all(14),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    Expanded(
                      child: Text(
                        t.filename,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(fontWeight: FontWeight.w700),
                      ),
                    ),
                    const SizedBox(width: 8),
                    if (t.sha256.isNotEmpty)
                      const Padding(
                        padding: EdgeInsets.only(right: 6),
                        child: Icon(
                          Icons.verified_outlined,
                          size: 15,
                          color: Color(0xFF4ADE80),
                        ),
                      ),
                    Text(
                      t.status.toUpperCase(),
                      style: TextStyle(
                        fontSize: 10,
                        fontWeight: FontWeight.w700,
                        color: statusColor,
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 4),
                Text(
                  '${t.drive}/${t.relDir} • ${AppFormatters.fmtBytes(t.bytesSent)} / ${AppFormatters.fmtBytes(t.totalBytes)}'
                  '${speedText.isNotEmpty ? ' · $speedText' : ''}'
                  '${etaText.isNotEmpty ? ' · $etaText' : ''}',
                  style: const TextStyle(fontSize: 12, color: Colors.white60),
                ),
                if (t.statusNote != null && t.statusNote!.isNotEmpty)
                  Padding(
                    padding: const EdgeInsets.only(top: 4),
                    child: Text(
                      t.statusNote!,
                      style: const TextStyle(
                        fontSize: 11,
                        color: Colors.orangeAccent,
                      ),
                    ),
                  ),
                if (retryText.isNotEmpty)
                  Padding(
                    padding: const EdgeInsets.only(top: 4),
                    child: Text(
                      retryText,
                      style: const TextStyle(
                        fontSize: 11,
                        color: Color(0xFF38BDF8),
                      ),
                    ),
                  ),
                if (t.errorMessage != null &&
                    t.errorMessage!.isNotEmpty &&
                    retryText.isEmpty)
                  Padding(
                    padding: const EdgeInsets.only(top: 4),
                    child: Text(
                      t.errorMessage!,
                      style: const TextStyle(
                        fontSize: 11,
                        color: Colors.redAccent,
                      ),
                    ),
                  ),
                const SizedBox(height: 8),
                LinearProgressIndicator(value: t.progress, minHeight: 5),
                const SizedBox(height: 8),
                Row(
                  mainAxisAlignment: MainAxisAlignment.end,
                  children: [
                    if (t.status == 'running' ||
                        t.status == 'queued' ||
                        t.status == 'retrying')
                      TextButton.icon(
                        onPressed: () => queue.pauseTask(t.id),
                        icon: const Icon(Icons.pause, size: 16),
                        label: const Text('Pause'),
                      ),
                    if (t.status == 'paused' ||
                        t.status == 'failed' ||
                        t.status == 'conflict' ||
                        t.status == 'waitingSchedule')
                      TextButton.icon(
                        onPressed: () => queue.resumeTask(t.id),
                        icon: const Icon(Icons.play_arrow, size: 16),
                        label: Text(t.status == 'failed' ? 'Retry' : 'Resume'),
                      ),
                    TextButton.icon(
                      onPressed: () => queue.cancelTask(t.id),
                      icon: const Icon(
                        Icons.close,
                        size: 16,
                        color: Colors.redAccent,
                      ),
                      label: const Text(
                        'Cancel',
                        style: TextStyle(color: Colors.redAccent),
                      ),
                    ),
                  ],
                ),
              ],
            ),
          ),
        );
      },
    );
  }

  Widget _buildHistoryTab(List<TransferHistoryRecord> hist) {
    if (hist.isEmpty) {
      return const Center(
        child: Text(
          'No transfer history yet',
          style: TextStyle(color: Colors.white54),
        ),
      );
    }
    return Column(
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 8, 16, 4),
          child: Row(
            children: [
              Text(
                '${hist.length} records',
                style: const TextStyle(fontSize: 12, color: Colors.white54),
              ),
              const Spacer(),
              TextButton(
                onPressed: queue.clearHistory,
                child: const Text('Clear History'),
              ),
            ],
          ),
        ),
        Expanded(
          child: ListView.builder(
            padding: const EdgeInsets.fromLTRB(14, 4, 14, 24),
            itemCount: hist.length,
            itemBuilder: (_, idx) {
              final h = hist[idx];
              final ok = h.status == 'completed' || h.status == 'skipped';
              final spd = TransferQueueService.formatBytesPerSec(
                h.avgBytesPerSec,
              );
              return ListTile(
                leading: Icon(
                  ok
                      ? Icons.check_circle_outline
                      : (h.status == 'cancelled'
                            ? Icons.cancel_outlined
                            : Icons.error_outline),
                  color: ok
                      ? const Color(0xFF4ADE80)
                      : (h.status == 'cancelled'
                            ? Colors.white54
                            : Colors.redAccent),
                ),
                title: Row(
                  children: [
                    Expanded(
                      child: Text(
                        h.filename,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                    if (h.sha256Verified)
                      const Padding(
                        padding: EdgeInsets.only(left: 6),
                        child: Icon(
                          Icons.verified,
                          size: 14,
                          color: Color(0xFF4ADE80),
                        ),
                      ),
                  ],
                ),
                subtitle: Text(
                  '${h.drive}/${h.relDir} • ${AppFormatters.fmtBytes(h.totalBytes)}'
                  '${spd.isNotEmpty ? ' · $spd' : ''}'
                  '${h.errorMessage != null ? '\n${h.errorMessage}' : ''}',
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(fontSize: 11),
                ),
                trailing: (h.status == 'failed' && h.localPath.isNotEmpty)
                    ? IconButton(
                        tooltip: 'Retry Upload',
                        icon: const Icon(Icons.refresh),
                        onPressed: () => queue.retryFromHistory(h),
                      )
                    : null,
              );
            },
          ),
        ),
      ],
    );
  }
}
