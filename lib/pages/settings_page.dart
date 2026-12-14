import 'package:flutter/material.dart';
import '../services/settings_service.dart';
import '../services/notification_service.dart';
import '../services/truck_alert_service.dart';
import '../services/cache_service.dart';

class SettingsPage extends StatelessWidget {
  final SettingsService settingsService;
  const SettingsPage({super.key, required this.settingsService});

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final textTheme = Theme.of(context).textTheme;

    return ListenableBuilder(
      listenable: settingsService,
      builder: (context, _) {
        final notifEnabled = settingsService.notificationsEnabled;
        return ListView(
          padding: const EdgeInsets.symmetric(vertical: 8),
          children: [
            // ─── 通知設定 ───
            _sectionHeader(context, '通知設定', Icons.notifications_outlined),
            ListTile(
              title: const Text('到站提醒音效測試'),
              subtitle: const Text('新北市單次到站提醒（前 3 站）：少女的祈禱＋震動'),
              trailing: OutlinedButton.icon(
                icon: const Icon(Icons.volume_up_outlined, size: 18),
                label: const Text('試聽'),
                onPressed: () async {
                  final err = await TruckAlertService.instance.testAlert();
                  if (err != null && context.mounted) {
                    ScaffoldMessenger.of(context).showSnackBar(
                      SnackBar(
                        behavior: SnackBarBehavior.floating,
                        content: Text(err),
                      ),
                    );
                  }
                },
              ),
            ),
            SwitchListTile(
              title: const Text('啟用推播通知'),
              subtitle: const Text('垃圾車接近最愛站點時發送提醒'),
              value: notifEnabled,
              onChanged: (v) async {
                if (v) {
                  final granted = await NotificationService().requestPermission();
                  if (!granted) return;
                }
                settingsService.setNotificationsEnabled(v);
              },
            ),
            // 全寬 Slider 版面（符合 M3 / HIG，避免大字體或窄螢幕擠壓）
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 8, 16, 4),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      Expanded(
                        child: Text(
                          '提前通知站數',
                          style: textTheme.bodyLarge?.copyWith(
                            color: notifEnabled
                                ? cs.onSurface
                                : cs.onSurface.withValues(alpha: 0.38),
                          ),
                        ),
                      ),
                      Container(
                        padding: const EdgeInsets.symmetric(
                            horizontal: 10, vertical: 4),
                        decoration: BoxDecoration(
                          color: notifEnabled
                              ? cs.primaryContainer
                              : cs.surfaceContainerHighest,
                          borderRadius: BorderRadius.circular(20),
                        ),
                        child: Text(
                          '前 ${settingsService.stopsBeforeArrival} 站',
                          style: textTheme.labelLarge?.copyWith(
                            fontWeight: FontWeight.bold,
                            color: notifEnabled
                                ? cs.onPrimaryContainer
                                : cs.onSurfaceVariant.withValues(alpha: 0.6),
                          ),
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 2),
                  Text(
                    '車輛距離最愛站點 ${settingsService.stopsBeforeArrival} 站以內時提醒',
                    style: textTheme.bodySmall?.copyWith(
                      color: notifEnabled
                          ? cs.onSurfaceVariant
                          : cs.onSurfaceVariant.withValues(alpha: 0.5),
                    ),
                  ),
                  Slider(
                    value: settingsService.stopsBeforeArrival.toDouble(),
                    min: 1,
                    max: 10,
                    divisions: 9,
                    label: '${settingsService.stopsBeforeArrival} 站',
                    onChanged: notifEnabled
                        ? (v) => settingsService.setStopsBeforeArrival(v.round())
                        : null,
                  ),
                ],
              ),
            ),
            const Divider(height: 24),

            // ─── 外觀設定 ───
            _sectionHeader(context, '外觀', Icons.palette_outlined),
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 8, 16, 12),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text('主題模式', style: textTheme.bodyLarge),
                  const SizedBox(height: 10),
                  SizedBox(
                    width: double.infinity,
                    child: SegmentedButton<ThemeMode>(
                      segments: const [
                        ButtonSegment(
                          value: ThemeMode.system,
                          icon: Icon(Icons.brightness_auto, size: 18),
                          label: Text('系統'),
                        ),
                        ButtonSegment(
                          value: ThemeMode.light,
                          icon: Icon(Icons.light_mode, size: 18),
                          label: Text('淺色'),
                        ),
                        ButtonSegment(
                          value: ThemeMode.dark,
                          icon: Icon(Icons.dark_mode, size: 18),
                          label: Text('深色'),
                        ),
                      ],
                      selected: {settingsService.themeMode},
                      onSelectionChanged: (v) =>
                          settingsService.setThemeMode(v.first),
                    ),
                  ),
                ],
              ),
            ),
            const Divider(height: 24),

            // ─── 儲存空間 ───
            _sectionHeader(context, '儲存空間', Icons.storage_outlined),
            const _CacheTile(),
            const Divider(height: 24),

            // ─── 關於 ───
            _sectionHeader(context, '關於', Icons.info_outlined),
            const ListTile(
              title: Text('雙北垃圾車時刻表'),
              subtitle: Text(
                '版本 1.2.0\n'
                '資料來源：新北市政府開放資料平臺、臺北市政府資料大平臺\n'
                '※ 新北市提供即時 GPS 位置；台北市依官方時刻表推估車輛位置',
              ),
              isThreeLine: true,
            ),
          ],
        );
      },
    );
  }

  Widget _sectionHeader(BuildContext context, String title, IconData icon) {
    final cs = Theme.of(context).colorScheme;
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 12, 16, 4),
      child: Row(
        children: [
          Icon(icon, size: 18, color: cs.primary),
          const SizedBox(width: 8),
          Text(
            title,
            style: Theme.of(context).textTheme.labelLarge?.copyWith(
                  fontWeight: FontWeight.bold,
                  color: cs.primary,
                ),
          ),
        ],
      ),
    );
  }
}

class _CacheTile extends StatefulWidget {
  const _CacheTile();

  @override
  State<_CacheTile> createState() => _CacheTileState();
}

class _CacheTileState extends State<_CacheTile> {
  final CacheService _cacheService = CacheService();
  int? _cacheBytes;
  bool _clearing = false;

  @override
  void initState() {
    super.initState();
    _loadSize();
  }

  Future<void> _loadSize() async {
    final bytes = await _cacheService.getCacheSizeBytes();
    if (mounted) setState(() => _cacheBytes = bytes);
  }

  Future<void> _clearCache() async {
    setState(() => _clearing = true);
    await _cacheService.clear();
    await _loadSize();
    if (mounted) {
      setState(() => _clearing = false);
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('已清除路線快取並回收空間')),
      );
    }
  }

  String _formatBytes(int bytes) {
    if (bytes < 1024) return '$bytes B';
    if (bytes < 1024 * 1024) return '${(bytes / 1024).toStringAsFixed(1)} KB';
    return '${(bytes / (1024 * 1024)).toStringAsFixed(2)} MB';
  }

  @override
  void dispose() {
    _cacheService.close();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final subtitle = _cacheBytes == null
        ? '計算中...'
        : '本地路線快取：${_formatBytes(_cacheBytes!)}';
    return ListTile(
      title: const Text('清除路線快取'),
      subtitle: Text(subtitle),
      trailing: OutlinedButton(
        onPressed: _clearing ? null : _clearCache,
        child: _clearing
            ? const SizedBox(
                width: 16,
                height: 16,
                child: CircularProgressIndicator(strokeWidth: 2),
              )
            : const Text('清除'),
      ),
    );
  }
}
