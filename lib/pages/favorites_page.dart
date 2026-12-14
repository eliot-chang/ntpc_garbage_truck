import 'package:flutter/material.dart';
import '../models/route_stop.dart';
import '../services/favorites_service.dart';
import '../services/truck_alert_service.dart';

const _dayLabels = ['一', '二', '三', '四', '五', '六', '日'];

class FavoritesPage extends StatelessWidget {
  final FavoritesService favoritesService;
  final void Function(RouteStop stop)? onStopTap;

  const FavoritesPage({
    super.key,
    required this.favoritesService,
    this.onStopTap,
  });

  static int? _timeToMinutes(String time) {
    final parts = time.split(':');
    if (parts.length != 2) return null;
    final h = int.tryParse(parts[0]);
    final m = int.tryParse(parts[1]);
    if (h == null || m == null) return null;
    return h * 60 + m;
  }

  /// 計算站點狀態與倒數文案（回傳：(badgeText, isUpcomingToday, isPassedToday, sortPriority)）
  static ({String label, bool isUpcoming, bool isPassed, int sortKey})
      _statusFor(RouteStop stop, DateTime now) {
    final stopMin = _timeToMinutes(stop.time);
    final nowMin = now.hour * 60 + now.minute;
    final hasToday = stop.hasServiceOnWeekday(now.weekday);

    if (hasToday && stopMin != null) {
      final diff = stopMin - nowMin;
      if (diff >= 0) {
        final countdown = diff == 0
            ? '● 即將到站'
            : (diff < 60
                ? '● 還有 $diff 分鐘'
                : '● 還有 ${diff ~/ 60} 時 ${diff % 60} 分');
        return (
          label: countdown,
          isUpcoming: true,
          isPassed: false,
          sortKey: diff,
        );
      }
      return (
        label: '✓ 今日已過站',
        isUpcoming: false,
        isPassed: true,
        sortKey: 10000 + stopMin,
      );
    }

    // 今日無收運：找下一個有收運的星期
    for (int offset = 1; offset <= 7; offset++) {
      final nextDay = ((now.weekday - 1 + offset) % 7) + 1;
      if (stop.hasServiceOnWeekday(nextDay)) {
        final dayLabel = offset == 1 ? '明日' : '週${_dayLabels[nextDay - 1]}';
        return (
          label: '△ $dayLabel收運',
          isUpcoming: false,
          isPassed: false,
          sortKey: 20000 + offset * 1440 + (stopMin ?? 0),
        );
      }
    }

    return (
      label: '△ 無排程',
      isUpcoming: false,
      isPassed: false,
      sortKey: 99999,
    );
  }

  void _removeWithUndo(BuildContext context, RouteStop stop) {
    favoritesService.remove(stop.lineId, stop.rank);
    final messenger = ScaffoldMessenger.of(context);
    messenger.clearSnackBars();
    messenger.showSnackBar(
      SnackBar(
        behavior: SnackBarBehavior.floating,
        content: Text('已移除「${stop.name}」'),
        action: SnackBarAction(
          label: '復原',
          onPressed: () => favoritesService.add(stop),
        ),
      ),
    );
  }

  Future<void> _toggleStopAlert(BuildContext context, RouteStop stop) async {
    final alert = TruckAlertService.instance;
    final messenger = ScaffoldMessenger.of(context);
    messenger.clearSnackBars();

    if (alert.isTrackingStop(stop)) {
      await alert.stopTracking();
      if (!context.mounted) return;
      messenger.showSnackBar(
        const SnackBar(
          behavior: SnackBarBehavior.floating,
          content: Text('已取消到站提醒'),
        ),
      );
      return;
    }

    final err = await alert.startTracking(stop);
    if (!context.mounted) return;
    messenger.showSnackBar(
      SnackBar(
        behavior: SnackBarBehavior.floating,
        content: Text(
          err ?? '已啟動單次到站提醒：${stop.lineName} 距 ${stop.name} 前 3 站時提醒您',
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;

    return ListenableBuilder(
      listenable:
          Listenable.merge([favoritesService, TruckAlertService.instance]),
      builder: (context, _) {
        final favorites = favoritesService.favorites;
        final alert = TruckAlertService.instance;

        if (favorites.isEmpty) {
          return Center(
            child: Padding(
              padding: const EdgeInsets.all(32),
              child: Column(
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  Icon(Icons.favorite_border,
                      size: 64, color: cs.outlineVariant),
                  const SizedBox(height: 16),
                  Text(
                    '尚無最愛站點',
                    style: theme.textTheme.titleMedium?.copyWith(
                      color: cs.onSurfaceVariant,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                  const SizedBox(height: 8),
                  Text(
                    '在地圖上點擊任一站點，按愛心即可收藏並接收接近提醒',
                    textAlign: TextAlign.center,
                    style: theme.textTheme.bodyMedium?.copyWith(
                      color: cs.onSurfaceVariant,
                    ),
                  ),
                ],
              ),
            ),
          );
        }

        final now = DateTime.now();
        // 今日即將到站優先排最上面，接著依時間排序
        final entries = favorites
            .map((stop) => (stop: stop, status: _statusFor(stop, now)))
            .toList()
          ..sort((a, b) => a.status.sortKey.compareTo(b.status.sortKey));

        final hasBanner = alert.isActive;
        return ListView.separated(
          padding: const EdgeInsets.fromLTRB(12, 8, 12, 24),
          itemCount: entries.length + (hasBanner ? 1 : 0),
          separatorBuilder: (_, __) => const SizedBox(height: 10),
          itemBuilder: (context, index) {
            if (hasBanner && index == 0) {
              return Card(
                elevation: 0,
                color: cs.primaryContainer,
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(14),
                ),
                child: Padding(
                  padding: const EdgeInsets.fromLTRB(14, 10, 8, 10),
                  child: Row(
                    children: [
                      Icon(Icons.notifications_active,
                          color: cs.onPrimaryContainer),
                      const SizedBox(width: 10),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              alert.stopsAway != null && alert.stopsAway! > 0
                                  ? '到站提醒中：${alert.lineName ?? ''}（剩 ${alert.stopsAway} 站）'
                                  : '到站提醒中：${alert.lineName ?? ''}（前 3 站）',
                              style: theme.textTheme.labelLarge?.copyWith(
                                color: cs.onPrimaryContainer,
                                fontWeight: FontWeight.bold,
                              ),
                            ),
                            Text(
                              alert.message.isNotEmpty
                                  ? alert.message
                                  : (alert.stopName ?? ''),
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: theme.textTheme.bodySmall?.copyWith(
                                color: cs.onPrimaryContainer
                                    .withValues(alpha: 0.85),
                              ),
                            ),
                          ],
                        ),
                      ),
                      TextButton(
                        style: TextButton.styleFrom(
                          foregroundColor: cs.onPrimaryContainer,
                        ),
                        onPressed: () => alert.stopTracking(),
                        child: const Text('取消'),
                      ),
                    ],
                  ),
                ),
              );
            }

            final itemIndex = hasBanner ? index - 1 : index;
            final stop = entries[itemIndex].stop;
            final status = entries[itemIndex].status;
            final services = stop.todayServices(now);
            final isNtpc = TruckAlertService.isNewTaipeiStop(stop);
            final isTrackingThis = alert.isTrackingStop(stop);

            final cardBg = status.isPassed
                ? cs.surfaceContainerLow
                : cs.surfaceContainerLowest;
            final borderColor = status.isUpcoming
                ? cs.primary.withValues(alpha: 0.35)
                : cs.outlineVariant;

            return Card(
              elevation: status.isPassed ? 0 : 1,
              color: cardBg,
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(16),
                side: BorderSide(color: borderColor, width: 1),
              ),
              clipBehavior: Clip.antiAlias,
              child: InkWell(
                onTap: onStopTap != null ? () => onStopTap!(stop) : null,
                child: Padding(
                  padding: const EdgeInsets.fromLTRB(16, 14, 8, 14),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      // ─── 主要：時間 + 倒數／過站狀態 + 刪除鈕 ───
                      Row(
                        children: [
                          Text(
                            stop.time,
                            style: theme.textTheme.headlineSmall?.copyWith(
                              fontWeight: FontWeight.bold,
                              color: status.isPassed
                                  ? cs.onSurfaceVariant
                                  : cs.primary,
                              decoration: status.isPassed
                                  ? TextDecoration.lineThrough
                                  : null,
                            ),
                          ),
                          const SizedBox(width: 10),
                          Flexible(
                            child: Container(
                              padding: const EdgeInsets.symmetric(
                                  horizontal: 10, vertical: 4),
                              decoration: BoxDecoration(
                                color: status.isUpcoming
                                    ? cs.primaryContainer
                                    : cs.surfaceContainerHighest,
                                borderRadius: BorderRadius.circular(20),
                              ),
                              child: Text(
                                status.label,
                                overflow: TextOverflow.ellipsis,
                                style: theme.textTheme.labelMedium?.copyWith(
                                  color: status.isUpcoming
                                      ? cs.onPrimaryContainer
                                      : cs.onSurfaceVariant,
                                  fontWeight: FontWeight.w600,
                                ),
                              ),
                            ),
                          ),
                          const Spacer(),
                          IconButton(
                            tooltip: '移除最愛',
                            icon: Icon(Icons.favorite,
                                color: cs.error, size: 22),
                            onPressed: () => _removeWithUndo(context, stop),
                          ),
                        ],
                      ),
                      const SizedBox(height: 6),

                      // ─── 站名 ───
                      Text(
                        stop.name,
                        style: theme.textTheme.titleMedium?.copyWith(
                          color: status.isPassed
                              ? cs.onSurfaceVariant
                              : cs.onSurface,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                      const SizedBox(height: 2),

                      // ─── 路線與行政區 ───
                      Text(
                        '${stop.lineName}・${stop.city}${stop.village.isNotEmpty ? ' ${stop.village}' : ''}',
                        style: theme.textTheme.bodySmall?.copyWith(
                          color: cs.onSurfaceVariant,
                        ),
                      ),
                      if (stop.memo.trim().isNotEmpty) ...[
                        const SizedBox(height: 4),
                        Text(
                          '備註：${stop.memo.trim()}',
                          style: theme.textTheme.bodySmall?.copyWith(
                            color: cs.onSurfaceVariant,
                          ),
                        ),
                      ],
                      const SizedBox(height: 10),

                      // ─── 週一至週日收運排程（WCAG AA 高對比）───
                      Row(
                        children: List.generate(7, (i) {
                          final weekday = i + 1;
                          final hasService = stop.hasServiceOnWeekday(weekday);
                          final isToday = weekday == now.weekday;
                          return Padding(
                            padding: const EdgeInsets.only(right: 5),
                            child: Container(
                              width: 30,
                              height: 30,
                              alignment: Alignment.center,
                              decoration: BoxDecoration(
                                color: hasService
                                    ? (isToday
                                        ? cs.primary
                                        : cs.secondaryContainer)
                                    : Colors.transparent,
                                borderRadius: BorderRadius.circular(8),
                                border: Border.all(
                                  color: isToday
                                      ? cs.primary
                                      : (hasService
                                          ? cs.outline.withValues(alpha: 0.4)
                                          : cs.outlineVariant),
                                  width: isToday ? 2 : 1,
                                ),
                              ),
                              child: Text(
                                _dayLabels[i],
                                style: theme.textTheme.labelMedium?.copyWith(
                                  fontWeight: isToday || hasService
                                      ? FontWeight.bold
                                      : FontWeight.normal,
                                  color: hasService
                                      ? (isToday
                                          ? cs.onPrimary
                                          : cs.onSecondaryContainer)
                                      : cs.onSurfaceVariant
                                          .withValues(alpha: 0.55),
                                ),
                              ),
                            ),
                          );
                        }),
                      ),
                      const SizedBox(height: 10),

                      // ─── 今日服務類型（圖示 + 文字，色覺友善）+ 地圖捷徑 ───
                      Row(
                        children: [
                          Expanded(
                            child: services.isNotEmpty
                                ? Wrap(
                                    spacing: 6,
                                    runSpacing: 4,
                                    children: [
                                      if (stop.isGarbageToday(now))
                                        _serviceChip(context, '垃圾',
                                            Icons.delete_outline, cs.primary),
                                      if (stop.isRecyclingToday(now))
                                        _serviceChip(
                                            context,
                                            '回收',
                                            Icons.recycling,
                                            cs.tertiary),
                                      if (stop.isFoodScrapsToday(now))
                                        _serviceChip(
                                            context,
                                            '廚餘',
                                            Icons.compost,
                                            cs.secondary),
                                    ],
                                  )
                                : Text(
                                    '今日無收運',
                                    style: theme.textTheme.bodySmall?.copyWith(
                                      color: cs.onSurfaceVariant,
                                    ),
                                  ),
                          ),
                          if (isNtpc)
                            Padding(
                              padding: const EdgeInsets.only(right: 6),
                              child: FilledButton.tonalIcon(
                                style: FilledButton.styleFrom(
                                  visualDensity: VisualDensity.compact,
                                  padding: const EdgeInsets.symmetric(
                                      horizontal: 10, vertical: 6),
                                  backgroundColor: isTrackingThis
                                      ? cs.primary
                                      : cs.secondaryContainer,
                                  foregroundColor: isTrackingThis
                                      ? cs.onPrimary
                                      : cs.onSecondaryContainer,
                                ),
                                icon: Icon(
                                  isTrackingThis
                                      ? Icons.notifications_active
                                      : Icons.notifications_active_outlined,
                                  size: 16,
                                ),
                                label: Text(
                                  isTrackingThis ? '提醒中' : '到站提醒',
                                  style: const TextStyle(
                                      fontSize: 12,
                                      fontWeight: FontWeight.w600),
                                ),
                                onPressed: () =>
                                    _toggleStopAlert(context, stop),
                              ),
                            ),
                          if (onStopTap != null)
                            Padding(
                              padding: const EdgeInsets.only(right: 8),
                              child: Row(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  Icon(Icons.map_outlined,
                                      size: 16, color: cs.primary),
                                  const SizedBox(width: 4),
                                  Text(
                                    '看地圖',
                                    style: theme.textTheme.labelMedium
                                        ?.copyWith(
                                      color: cs.primary,
                                      fontWeight: FontWeight.w600,
                                    ),
                                  ),
                                ],
                              ),
                            ),
                        ],
                      ),
                    ],
                  ),
                ),
              ),
            );
          },
        );
      },
    );
  }

  Widget _serviceChip(
      BuildContext context, String label, IconData icon, Color accent) {
    final cs = Theme.of(context).colorScheme;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
      decoration: BoxDecoration(
        color: accent.withValues(alpha: 0.14),
        borderRadius: BorderRadius.circular(8),
        border: Border.all(color: accent.withValues(alpha: 0.45)),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(icon, size: 14, color: cs.onSurface),
          const SizedBox(width: 4),
          Text(
            label,
            style: Theme.of(context).textTheme.labelMedium?.copyWith(
                  color: cs.onSurface,
                  fontWeight: FontWeight.w600,
                ),
          ),
        ],
      ),
    );
  }
}
