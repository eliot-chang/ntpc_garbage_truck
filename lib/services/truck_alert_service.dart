import 'dart:convert';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import '../models/route_stop.dart';
import 'notification_service.dart';

/// 單次啟動的新北市垃圾車「抵達前 3 站震動提醒」服務（Android Foreground Service）
class TruckAlertService extends ChangeNotifier {
  static final TruckAlertService instance = TruckAlertService._();
  TruckAlertService._() {
    _channel.setMethodCallHandler(_handleNativeCall);
  }

  static const _channel =
      MethodChannel('com.ntpc.ntpc_garbage_truck/truck_alert');

  /// 固定預設前 3 站（配合新北 GPS 官方約 2 分鐘同步週期最保險）
  static const int defaultStopsBeforeArrival = 3;

  bool _active = false;
  String? _lineId;
  String? _lineName;
  int? _targetRank;
  String? _stopName;
  String? _stopTime;
  int? _stopsAway;
  String? _truckLocation;
  String _state = 'idle';
  String _message = '';

  // 供「我的最愛」頁也能直接取得該新北市路線全部站點座標
  Map<String, List<RouteStop>> _ntpcStopsByLine = const {};

  bool get isActive => _active;
  String? get lineId => _lineId;
  String? get lineName => _lineName;
  int? get targetRank => _targetRank;
  String? get stopName => _stopName;
  String? get stopTime => _stopTime;
  int? get stopsAway => _stopsAway;
  String? get truckLocation => _truckLocation;
  String get state => _state;
  String get message => _message;

  /// 判斷是否為新北市站點（新北市 lineId 皆為純數字；台北市為「局編_第N車」）
  static bool isNewTaipeiStop(RouteStop stop) =>
      int.tryParse(stop.lineId) != null;

  bool isTrackingStop(RouteStop stop) =>
      _active && _lineId == stop.lineId && _targetRank == stop.rank;

  void registerNtpcStopsByLine(Map<String, List<RouteStop>> stopsByLine) {
    _ntpcStopsByLine = stopsByLine;
  }

  Future<void> syncStatus() async {
    try {
      final raw = await _channel.invokeMapMethod<String, dynamic>('getStatus');
      if (raw != null) _applyStatusMap(raw);
    } catch (_) {}
  }

  /// 啟動單次等車震動追蹤（僅限新北市；預設前 3 站）
  /// 回傳錯誤訊息；null 表示成功啟動
  Future<String?> startTracking(RouteStop stop) async {
    if (!isNewTaipeiStop(stop)) {
      return '僅支援新北市站點（台北市無即時 GPS）';
    }

    final routeStops = _ntpcStopsByLine[stop.lineId];
    if (routeStops == null || routeStops.isEmpty) {
      return '路線資料尚未載入完成，請稍後再試';
    }

    // Android 13+ 請求通知權限
    final granted = await NotificationService().requestPermission();
    if (!granted) {
      return '請先允許通知權限，才能在背景提醒您';
    }

    final compactStops = routeStops
        .where((s) => s.hasValidCoordinates)
        .map((s) => [s.rank, s.latitude, s.longitude])
        .toList(growable: false);

    try {
      await _channel.invokeMethod('startTracking', {
        'lineId': stop.lineId,
        'lineName': stop.lineName,
        'targetRank': stop.rank,
        'stopName': stop.name,
        'stopTime': stop.time,
        'stopsBeforeArrival': defaultStopsBeforeArrival,
        'routeStopsJson': jsonEncode(compactStops),
      });
      _active = true;
      _lineId = stop.lineId;
      _lineName = stop.lineName;
      _targetRank = stop.rank;
      _stopName = stop.name;
      _stopTime = stop.time;
      _stopsAway = null;
      _truckLocation = null;
      _state = 'tracking';
      _message = '正在查詢即時 GPS 位置...';
      notifyListeners();
      return null;
    } catch (e) {
      return '啟動追蹤失敗：$e';
    }
  }

  Future<void> stopTracking() async {
    try {
      await _channel.invokeMethod('stopTracking');
    } catch (_) {}
    _active = false;
    _lineId = null;
    _targetRank = null;
    _stopsAway = null;
    _state = 'stopped';
    _message = '已取消到站提醒';
    notifyListeners();
  }

  /// 立即試聽「少女的祈禱」通知音與強震動（不影響進行中的追蹤）
  Future<String?> testAlert() async {
    final granted = await NotificationService().requestPermission();
    if (!granted) {
      return '請先允許通知權限才能測試音效與震動';
    }
    try {
      await _channel.invokeMethod('testAlert');
      return null;
    } catch (e) {
      return '測試失敗：$e';
    }
  }

  Future<dynamic> _handleNativeCall(MethodCall call) async {
    if (call.method == 'onStatusChanged' && call.arguments is Map) {
      final map = Map<String, dynamic>.from(call.arguments as Map);
      _applyStatusMap(map);
    }
  }

  void _applyStatusMap(Map<String, dynamic> map) {
    _active = map['active'] == true;
    _lineId = map['lineId'] as String?;
    _lineName = map['lineName'] as String?;
    _targetRank = (map['targetRank'] as num?)?.toInt();
    _stopName = map['stopName'] as String?;
    _stopTime = map['stopTime'] as String?;
    _stopsAway = (map['stopsAway'] as num?)?.toInt();
    _truckLocation = map['truckLocation'] as String?;
    _state = (map['state'] as String?) ?? 'idle';
    _message = (map['message'] as String?) ?? '';
    notifyListeners();
  }
}
