import 'dart:async';
import 'dart:math';
import 'dart:ui' as ui;
import 'package:flutter/material.dart';
import 'package:google_maps_flutter/google_maps_flutter.dart';
import 'package:geolocator/geolocator.dart';
import '../models/route_stop.dart';
import '../models/truck_location.dart';
import '../services/favorites_service.dart';
import '../services/settings_service.dart';
import '../services/notification_service.dart';
import '../services/truck_alert_service.dart';
import '../services/garbage_data_service.dart';
import '../services/spatial_index.dart';

enum TimePeriod {
  morning('上午'),
  afternoon('下午'),
  evening('晚上');

  final String label;
  const TimePeriod(this.label);
}

const _weekdayLabels = {
  1: '一',
  2: '二',
  3: '三',
  4: '四',
  5: '五',
  6: '六',
  7: '日',
};

/// 依 (isDark, dpr) 快取高解析度地圖 Marker Icon
class _MarkerIconSet {
  final Map<int, BitmapDescriptor> dots;
  final Map<int, BitmapDescriptor> trucks;
  final Map<int, BitmapDescriptor> arrows;
  final BitmapDescriptor passedGrey;
  final BitmapDescriptor passedArrow;

  const _MarkerIconSet({
    required this.dots,
    required this.trucks,
    required this.arrows,
    required this.passedGrey,
    required this.passedArrow,
  });
}

class HomePage extends StatefulWidget {
  final FavoritesService favoritesService;
  final SettingsService settingsService;
  final bool isActive;
  final ValueNotifier<RouteStop?>? focusStopNotifier;

  const HomePage({
    super.key,
    required this.favoritesService,
    required this.settingsService,
    this.isActive = true,
    this.focusStopNotifier,
  });

  @override
  State<HomePage> createState() => _HomePageState();
}

class _HomePageState extends State<HomePage> {
  GoogleMapController? _mapController;
  final GarbageDataService _dataService = GarbageDataService();

  // 兩市資料分開存
  List<RouteStop> _ntpcStops = [];
  List<RouteStop> _taipeiStops = [];
  // 依 lineId 預先分組並按 rank 排序（O(1) 查詢，避免全表 .where() 掃描）
  Map<String, List<RouteStop>> _ntpcStopsByLine = {};
  Map<String, List<RouteStop>> _taipeiStopsByLine = {};
  List<TruckLocation> _truckLocations = [];
  String _lastTruckSignature = '';
  DateTime? _lastTruckRefreshAt;

  // 空間索引
  final SpatialIndex _ntpcIndex = SpatialIndex();
  final SpatialIndex _taipeiIndex = SpatialIndex();
  SpatialIndex get _currentIndex =>
      _citySource == CitySource.taipei ? _taipeiIndex : _ntpcIndex;

  // 目前選中的市 → 對應的 stops 與路線索引
  CitySource _citySource = CitySource.newTaipei;
  List<RouteStop> get _allStops =>
      _citySource == CitySource.taipei ? _taipeiStops : _ntpcStops;
  Map<String, List<RouteStop>> get _currentStopsByLine =>
      _citySource == CitySource.taipei ? _taipeiStopsByLine : _ntpcStopsByLine;
  List<String> _allCities = [];
  double _currentZoom = 16;

  bool _isLoadingRoutes = true;
  bool _isLoadingTrucks = false;
  bool _isDarkMode = false;
  String? _errorMessage;
  Timer? _progressTimer;
  Timer? _cameraDebounce;
  static const _refreshIntervalSec = 30;
  int _loadedPages = 0;
  int _loadedItems = 0;
  String? _selectedCity;
  int _selectedWeekday = DateTime.now().weekday;
  TimePeriod _selectedPeriod = _defaultPeriod();
  final Set<String> _selectedRouteIds = {};
  final Set<String> _hiddenRouteIds = {};
  String? _focusedLineId;
  LatLng _pinPosition = _defaultPosition;

  // 全域靜態高 DPR Icon 快取（依主題與 DPR 區分）
  static final Map<String, _MarkerIconSet> _iconSetCache = {};
  _MarkerIconSet? _activeIconSet;
  String? _activeIconKey;

  // 地圖元素快取（避免每次 build 重算）
  Set<Polyline> _cachedPolylines = {};
  Set<Marker> _cachedMarkers = {};
  Set<Circle> _cachedCircles = {};
  Map<String, List<RouteStop>> _cachedVisibleRoutes = {};
  List<String> _cachedRouteKeys = [];
  Map<String, int> _cachedTruckNearestStops = {};

  // 狀態膠囊更新秒數（ValueNotifier，不觸發整頁 rebuild）
  final ValueNotifier<int> _secondsSinceRefresh = ValueNotifier(0);

  static const LatLng _defaultPosition = LatLng(25.0143, 121.4611);
  static const LatLng _taipeiDefaultPosition = LatLng(25.0330, 121.5654);
  static const double _radiusKm = 1.0;

  // WCAG AA 高對比色（4.5:1+ 對白底；🔒 保留原色組）
  static const List<Color> _routeColors = [
    Color(0xFF0055B8), // 深藍
    Color(0xFFC62828), // 深紅
    Color(0xFF2E7D32), // 深綠
    Color(0xFF6A1B9A), // 深紫
    Color(0xFF00695C), // 深青
    Color(0xFFAD1457), // 深粉
    Color(0xFF283593), // 深靛
    Color(0xFF4E342E), // 深棕
    Color(0xFF00838F), // 深藍綠
    Color(0xFFE65100), // 深橘
  ];

  /// 依 lineId 決定固定路線基礎色（移動地圖、切換篩選、重開 App 顏色都不會跳動）
  static Color _colorForLineId(String lineId) {
    final numeric = int.tryParse(lineId);
    if (numeric != null) {
      return _routeColors[numeric.abs() % _routeColors.length];
    }
    final parts = lineId.split('_');
    final base = parts.first;
    int hash = 2166136261;
    for (int i = 0; i < base.length; i++) {
      hash ^= base.codeUnitAt(i);
      hash = (hash * 16777619) & 0x7FFFFFFF;
    }
    int tripOffset = 0;
    if (parts.length > 1) {
      final digits = parts.sublist(1).join().replaceAll(RegExp(r'[^0-9]'), '');
      tripOffset = int.tryParse(digits) ?? 0;
    }
    return _routeColors[(hash + tripOffset) % _routeColors.length];
  }

  /// 深色模式自動提亮路線色，確保深色底與深色地圖上皆符合 WCAG AA 對比度
  static Color _adaptiveColor(Color base, bool isDark) {
    if (!isDark) return base;
    final hsl = HSLColor.fromColor(base);
    return hsl
        .withLightness(hsl.lightness.clamp(0.70, 0.78))
        .withSaturation((hsl.saturation * 0.85).clamp(0.50, 0.85))
        .toColor();
  }

  static Map<String, List<RouteStop>> _buildLineIndex(List<RouteStop> stops) {
    final map = <String, List<RouteStop>>{};
    for (final stop in stops) {
      if (!stop.hasValidCoordinates) continue;
      map.putIfAbsent(stop.lineId, () => []).add(stop);
    }
    for (final list in map.values) {
      list.sort((a, b) => a.rank.compareTo(b.rank));
    }
    return map;
  }

  static TimePeriod _defaultPeriod() {
    final hour = DateTime.now().hour;
    if (hour < 12) return TimePeriod.morning;
    if (hour < 17) return TimePeriod.afternoon;
    return TimePeriod.evening;
  }

  @override
  void initState() {
    super.initState();
    widget.focusStopNotifier?.addListener(_handleFocusStopRequest);
    _init();
    if (widget.isActive) {
      _startProgressTimer();
    }
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final dpr = MediaQuery.devicePixelRatioOf(context).clamp(1.0, 3.0);
    final key = '${isDark ? 'd' : 'l'}_${dpr.toStringAsFixed(1)}';
    final brightnessChanged = isDark != _isDarkMode;
    _isDarkMode = isDark;

    if (key != _activeIconKey) {
      _ensureIcons(dpr: dpr, isDark: isDark, key: key);
    } else if (brightnessChanged && !_isLoadingRoutes) {
      _rebuildMapData(precomputedRoutes: _cachedVisibleRoutes);
    }
  }

  @override
  void didUpdateWidget(covariant HomePage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.focusStopNotifier != widget.focusStopNotifier) {
      oldWidget.focusStopNotifier?.removeListener(_handleFocusStopRequest);
      widget.focusStopNotifier?.addListener(_handleFocusStopRequest);
    }
    if (oldWidget.isActive != widget.isActive) {
      if (widget.isActive) {
        _startProgressTimer();
        final last = _lastTruckRefreshAt;
        if (!_isLoadingRoutes &&
            (last == null ||
                DateTime.now().difference(last).inSeconds >=
                    _refreshIntervalSec)) {
          _loadTruckLocations();
        }
      } else {
        _progressTimer?.cancel();
        _progressTimer = null;
      }
    }
  }

  Future<void> _ensureIcons({
    required double dpr,
    required bool isDark,
    required String key,
  }) async {
    _activeIconKey = key;
    final cached = _iconSetCache[key];
    if (cached != null) {
      _activeIconSet = cached;
      if (!_isLoadingRoutes) {
        _rebuildMapData(precomputedRoutes: _cachedVisibleRoutes);
      }
      return;
    }

    try {
      final dots = <int, BitmapDescriptor>{};
      final trucks = <int, BitmapDescriptor>{};
      final arrows = <int, BitmapDescriptor>{};
      for (final baseColor in _routeColors) {
        final c = _adaptiveColor(baseColor, isDark);
        dots[baseColor.hashCode] = await _createCircleIcon(c, 7.5, dpr, isDark);
        trucks[baseColor.hashCode] = await _createTruckIcon(c, dpr, isDark);
        arrows[baseColor.hashCode] =
            await _createArrowIcon(c, dpr, isDark);
      }
      final passedColor =
          isDark ? const Color(0xFF788496) : const Color(0xFFBDBDBD);
      final passedGrey = await _createCircleIcon(passedColor, 6.5, dpr, isDark);
      final passedArrow = await _createArrowIcon(passedColor, dpr, isDark);

      final iconSet = _MarkerIconSet(
        dots: dots,
        trucks: trucks,
        arrows: arrows,
        passedGrey: passedGrey,
        passedArrow: passedArrow,
      );
      _iconSetCache[key] = iconSet;
      if (mounted && _activeIconKey == key) {
        _activeIconSet = iconSet;
        if (!_isLoadingRoutes) {
          _rebuildMapData(precomputedRoutes: _cachedVisibleRoutes);
        } else {
          setState(() {});
        }
      }
    } catch (e) {
      debugPrint('Icon creation failed: $e');
    }
  }

  /// 高 DPR 圓點 icon
  Future<BitmapDescriptor> _createCircleIcon(
    Color color,
    double logicalRadius,
    double dpr,
    bool isDark,
  ) async {
    final logicalSize = logicalRadius * 2 + 4;
    final px = (logicalSize * dpr).ceil();
    final recorder = ui.PictureRecorder();
    final canvas = Canvas(recorder);
    canvas.scale(dpr);

    final center = Offset(logicalSize / 2, logicalSize / 2);
    // 細微投影
    canvas.drawCircle(
      center.translate(0, 1),
      logicalRadius,
      Paint()..color = Colors.black.withValues(alpha: 0.22),
    );
    // 主色圓
    canvas.drawCircle(center, logicalRadius, Paint()..color = color);
    // 高對比外框
    canvas.drawCircle(
      center,
      logicalRadius,
      Paint()
        ..color = isDark ? const Color(0xFF1C2331) : Colors.white
        ..style = PaintingStyle.stroke
        ..strokeWidth = 1.8,
    );

    final picture = recorder.endRecording();
    final image = await picture.toImage(px, px);
    final bytes = await image.toByteData(format: ui.ImageByteFormat.png);
    image.dispose();
    picture.dispose();
    return BitmapDescriptor.bytes(
      bytes!.buffer.asUint8List(),
      imagePixelRatio: dpr,
    );
  }

  /// 高 DPR 向量垃圾車標記（以 Material 向量 Icon 取代模糊 Emoji，外框放大易辨識）
  Future<BitmapDescriptor> _createTruckIcon(
    Color color,
    double dpr,
    bool isDark,
  ) async {
    const double logicalSize = 34.0;
    final px = (logicalSize * dpr).ceil();
    final recorder = ui.PictureRecorder();
    final canvas = Canvas(recorder);
    canvas.scale(dpr);

    final center = const Offset(logicalSize / 2, logicalSize / 2);
    const radius = 14.0;

    // 底部陰影
    canvas.drawCircle(
      center.translate(0, 1.5),
      radius + 0.5,
      Paint()..color = Colors.black.withValues(alpha: 0.28),
    );
    // 內填底色
    canvas.drawCircle(
      center,
      radius,
      Paint()..color = isDark ? const Color(0xFF1E293B) : Colors.white,
    );
    // 粗路線色環
    canvas.drawCircle(
      center,
      radius - 1.2,
      Paint()
        ..color = color
        ..style = PaintingStyle.stroke
        ..strokeWidth = 2.8,
    );

    // 繪製清晰 Material 向量貨車 Icon
    const iconData = Icons.local_shipping;
    final textPainter = TextPainter(
      text: TextSpan(
        text: String.fromCharCode(iconData.codePoint),
        style: TextStyle(
          fontSize: 16,
          fontFamily: iconData.fontFamily,
          package: iconData.fontPackage,
          color: color,
        ),
      ),
      textDirection: TextDirection.ltr,
    )..layout();
    textPainter.paint(
      canvas,
      Offset(
        center.dx - textPainter.width / 2,
        center.dy - textPainter.height / 2,
      ),
    );

    final picture = recorder.endRecording();
    final image = await picture.toImage(px, px);
    final bytes = await image.toByteData(format: ui.ImageByteFormat.png);
    image.dispose();
    picture.dispose();
    return BitmapDescriptor.bytes(
      bytes!.buffer.asUint8List(),
      imagePixelRatio: dpr,
    );
  }

  /// 高 DPR 方向箭頭 icon（加細外框避免與底圖混色）
  Future<BitmapDescriptor> _createArrowIcon(
    Color color,
    double dpr,
    bool isDark,
  ) async {
    const double logicalSize = 16.0;
    final px = (logicalSize * dpr).ceil();
    final recorder = ui.PictureRecorder();
    final canvas = Canvas(recorder);
    canvas.scale(dpr);

    const s = logicalSize / 2;
    final path = Path()
      ..moveTo(s, 2.5)
      ..lineTo(logicalSize - 3.0, logicalSize - 3.0)
      ..lineTo(3.0, logicalSize - 3.0)
      ..close();

    canvas.drawPath(
      path,
      Paint()
        ..color = isDark ? const Color(0xFF1C2331) : Colors.white
        ..style = PaintingStyle.stroke
        ..strokeWidth = 2.0
        ..strokeJoin = StrokeJoin.round,
    );
    canvas.drawPath(path, Paint()..color = color);

    final picture = recorder.endRecording();
    final image = await picture.toImage(px, px);
    final bytes = await image.toByteData(format: ui.ImageByteFormat.png);
    image.dispose();
    picture.dispose();
    return BitmapDescriptor.bytes(
      bytes!.buffer.asUint8List(),
      imagePixelRatio: dpr,
    );
  }

  Future<void> _init() async {
    await _getCurrentLocation();
    await _loadBothCities();
    if (!mounted) return;
    _citySource = _detectCityFromData(_pinPosition);
    _refreshCityList();
    _autoSelectCity();
    _updateVisibleRoutes();
    _loadTruckLocations();

    // 若在載入期間使用者從最愛點擊站點，載入完後立即定位
    if (widget.focusStopNotifier?.value != null) {
      _handleFocusStopRequest();
    }
  }

  /// 從「我的最愛」點擊站點 → 切換城市、飛轉地圖並彈出站點詳情
  void _handleFocusStopRequest() {
    final stop = widget.focusStopNotifier?.value;
    if (stop == null || _isLoadingRoutes) return;
    widget.focusStopNotifier?.value = null;

    if (!stop.hasValidCoordinates) return;
    final targetCity = _taipeiStopsByLine.containsKey(stop.lineId)
        ? CitySource.taipei
        : CitySource.newTaipei;

    final cityChanged = targetCity != _citySource;
    _citySource = targetCity;
    if (cityChanged) {
      _refreshCityList();
      _loadTruckLocations();
    }

    final targetPos = LatLng(stop.latitude, stop.longitude);
    _pinPosition = targetPos;
    _currentZoom = 16.5;
    _selectedCity = stop.city.isNotEmpty ? stop.city : _selectedCity;
    _selectedPeriod = _periodFromRoute(stop.lineName, [stop]);
    // 從「我的最愛」跳轉時自動進入該路線降噪模式，只顯示此路線不受其他路線干擾
    _focusedLineId = stop.lineId;
    _hiddenRouteIds.clear();

    final now = DateTime.now();
    if (!stop.hasServiceOnWeekday(_selectedWeekday)) {
      if (stop.hasServiceOnWeekday(now.weekday)) {
        _selectedWeekday = now.weekday;
      } else {
        for (int d = 1; d <= 7; d++) {
          if (stop.hasServiceOnWeekday(d)) {
            _selectedWeekday = d;
            break;
          }
        }
      }
    }

    _mapController?.animateCamera(CameraUpdate.newLatLngZoom(targetPos, 16.5));
    _updateVisibleRoutes();

    final isNearest = _cachedTruckNearestStops[stop.lineId] == stop.rank;
    final isPassed = _isStopPassed(stop, now);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _showStopSheet(stop, isNearest, isPassed);
    });
  }

  Future<void> _getCurrentLocation() async {
    try {
      bool serviceEnabled = await Geolocator.isLocationServiceEnabled();
      if (!serviceEnabled) return;
      LocationPermission permission = await Geolocator.checkPermission();
      if (permission == LocationPermission.denied) {
        permission = await Geolocator.requestPermission();
        if (permission == LocationPermission.denied) return;
      }
      if (permission == LocationPermission.deniedForever) return;
      final position = await Geolocator.getCurrentPosition(
        locationSettings: const LocationSettings(
          accuracy: LocationAccuracy.high,
          timeLimit: Duration(seconds: 10),
        ),
      );
      final latLng = LatLng(position.latitude, position.longitude);
      _pinPosition = latLng;
      _mapController?.animateCamera(CameraUpdate.newLatLngZoom(latLng, 16));
    } catch (_) {}
  }

  /// 同時載入兩市資料（直接接收回傳值，避免並行寫入共用欄位競態）
  Future<void> _loadBothCities() async {
    setState(() {
      _isLoadingRoutes = true;
      _errorMessage = null;
      _loadedPages = 0;
      _loadedItems = 0;
    });
    try {
      final results = await Future.wait([
        _dataService.loadRouteStops(
          city: CitySource.newTaipei,
          onProgress: (pages, items) {
            if (mounted) {
              setState(() {
                _loadedPages = pages;
                _loadedItems = items;
              });
            }
          },
        ),
        _dataService.loadRouteStops(
          city: CitySource.taipei,
          onProgress: (_, __) {},
        ),
      ]);
      _ntpcStops = results[0];
      _taipeiStops = results[1];

      // 建立空間索引與 O(1) 路線索引
      _ntpcIndex.build(_ntpcStops);
      _taipeiIndex.build(_taipeiStops);
      _ntpcStopsByLine = _buildLineIndex(_ntpcStops);
      _taipeiStopsByLine = _buildLineIndex(_taipeiStops);
      TruckAlertService.instance.registerNtpcStopsByLine(_ntpcStopsByLine);

      if (mounted) {
        setState(() {
          _isLoadingRoutes = false;
        });
      }
    } catch (e) {
      if (mounted) {
        setState(() {
          _errorMessage = e.toString();
          _isLoadingRoutes = false;
        });
      }
    }
  }

  void _refreshCityList() {
    _allCities = _allStops.map((s) => s.city).toSet().toList()..sort();
  }

  static String _truckSignature(List<TruckLocation> trucks) {
    if (trucks.isEmpty) return '';
    final buf = StringBuffer();
    for (final t in trucks) {
      buf
        ..write(t.lineId)
        ..write('@')
        ..write(t.latitude.toStringAsFixed(4))
        ..write(',')
        ..write(t.longitude.toStringAsFixed(4))
        ..write(';');
    }
    return buf.toString();
  }

  Future<void> _loadTruckLocations() async {
    if (_isLoadingTrucks) return;
    setState(() => _isLoadingTrucks = true);
    try {
      List<TruckLocation> newLocations;
      if (_citySource == CitySource.newTaipei) {
        await _dataService.loadTruckLocations();
        newLocations = _dataService.truckLocations;
      } else {
        newLocations = _estimateTaipeiTrucks();
      }
      _lastTruckRefreshAt = DateTime.now();
      _secondsSinceRefresh.value = 0;

      if (mounted) {
        final newSig = _truckSignature(newLocations);
        final changed = newSig != _lastTruckSignature;
        _lastTruckSignature = newSig;
        _truckLocations = newLocations;
        setState(() => _isLoadingTrucks = false);
        if (changed) _rebuildMapData();

        if (widget.settingsService.notificationsEnabled) {
          await NotificationService().checkAndNotify(
            allStops: _allStops,
            stopsByLineId: _currentStopsByLine,
            truckLocations: _truckLocations,
            favorites: widget.favoritesService.favorites,
            stopsBeforeArrival: widget.settingsService.stopsBeforeArrival,
          );
        }
      }
    } catch (_) {
      if (mounted) {
        setState(() => _isLoadingTrucks = false);
      }
    }
  }

  /// 台北市：根據當前時間推估每條路線的車輛在哪個站（直接走預排序 _taipeiStopsByLine）
  List<TruckLocation> _estimateTaipeiTrucks() {
    final now = DateTime.now();
    final nowMinutes = now.hour * 60 + now.minute;
    final today = now.weekday;

    final trucks = <TruckLocation>[];
    for (final entry in _taipeiStopsByLine.entries) {
      final stops = entry.value;
      if (stops.isEmpty || !stops.first.hasServiceOnWeekday(today)) continue;

      RouteStop? currentStop;
      for (final stop in stops) {
        final min = _timeToMinutes(stop.time);
        if (min == null) continue;
        if (min <= nowMinutes) {
          currentStop = stop;
        } else {
          break;
        }
      }

      if (currentStop != null) {
        trucks.add(TruckLocation(
          lineId: entry.key,
          car: '台北${stops.first.lineName}',
          time: now,
          location: currentStop.name,
          longitude: currentStop.longitude,
          latitude: currentStop.latitude,
          cityId: '',
          cityName: currentStop.city,
        ));
      }
    }
    return trucks;
  }

  /// 每秒更新狀態膠囊秒數，滿 30 秒自動刷新（不觸發整頁 setState）
  void _startProgressTimer() {
    _progressTimer?.cancel();
    _progressTimer = Timer.periodic(const Duration(seconds: 1), (_) {
      if (!mounted) return;
      final last = _lastTruckRefreshAt;
      if (last == null) return;
      final elapsed = DateTime.now().difference(last).inSeconds;
      _secondsSinceRefresh.value = elapsed;
      if (elapsed >= _refreshIntervalSec && !_isLoadingTrucks) {
        _loadTruckLocations();
      }
    });
  }

  static const _darkMapStyle = '''[
    {"elementType":"geometry","stylers":[{"color":"#242f3e"}]},
    {"elementType":"labels.text.stroke","stylers":[{"color":"#242f3e"}]},
    {"elementType":"labels.text.fill","stylers":[{"color":"#746855"}]},
    {"featureType":"administrative.locality","elementType":"labels.text.fill","stylers":[{"color":"#d59563"}]},
    {"featureType":"poi","elementType":"labels.text.fill","stylers":[{"color":"#d59563"}]},
    {"featureType":"poi.park","elementType":"geometry","stylers":[{"color":"#263c3f"}]},
    {"featureType":"poi.park","elementType":"labels.text.fill","stylers":[{"color":"#6b9a76"}]},
    {"featureType":"road","elementType":"geometry","stylers":[{"color":"#38414e"}]},
    {"featureType":"road","elementType":"geometry.stroke","stylers":[{"color":"#212a37"}]},
    {"featureType":"road","elementType":"labels.text.fill","stylers":[{"color":"#9ca5b3"}]},
    {"featureType":"road.highway","elementType":"geometry","stylers":[{"color":"#746855"}]},
    {"featureType":"road.highway","elementType":"geometry.stroke","stylers":[{"color":"#1f2835"}]},
    {"featureType":"road.highway","elementType":"labels.text.fill","stylers":[{"color":"#f3d19c"}]},
    {"featureType":"transit","elementType":"geometry","stylers":[{"color":"#2f3948"}]},
    {"featureType":"transit.station","elementType":"labels.text.fill","stylers":[{"color":"#d59563"}]},
    {"featureType":"water","elementType":"geometry","stylers":[{"color":"#17263c"}]},
    {"featureType":"water","elementType":"labels.text.fill","stylers":[{"color":"#515c6d"}]},
    {"featureType":"water","elementType":"labels.text.stroke","stylers":[{"color":"#17263c"}]}
  ]''';

  Future<void> _onCameraIdle() async {
    if (_mapController == null || _isLoadingRoutes) return;

    _cameraDebounce?.cancel();
    _cameraDebounce = Timer(const Duration(milliseconds: 300), () async {
      if (!mounted || _mapController == null) return;

      final zoom = await _mapController!.getZoomLevel();
      final bounds = await _mapController!.getVisibleRegion();
      final center = LatLng(
        (bounds.northeast.latitude + bounds.southwest.latitude) / 2,
        (bounds.northeast.longitude + bounds.southwest.longitude) / 2,
      );
      final moved = _distanceKm(_pinPosition, center) >= 0.05;
      final zoomChanged = (zoom - _currentZoom).abs() > 0.5;
      if (!moved && !zoomChanged) return;
      _pinPosition = center;
      _currentZoom = zoom;

      // 降噪鎖定單一路線時，滑動不跨市切換，避免追蹤跨橋路線時被切走
      if (_focusedLineId == null) {
        final newCity = _detectCityFromData(center);
        if (newCity != _citySource) {
          _citySource = newCity;
          _refreshCityList();
          _loadTruckLocations();
        }
      }

      _autoSelectCity();
      _updateVisibleRoutes();
    });
  }

  /// 計算指定行政區所有站點的平均中心座標
  LatLng? _centroidForDistrict(String district, List<RouteStop> stops) {
    double sumLat = 0;
    double sumLng = 0;
    int count = 0;
    for (final s in stops) {
      if (s.city == district && s.hasValidCoordinates) {
        sumLat += s.latitude;
        sumLng += s.longitude;
        count++;
      }
    }
    if (count == 0) return null;
    return LatLng(sumLat / count, sumLng / count);
  }

  /// 切換縣市下拉：實際飛轉鏡頭到目標城市（同時離開降噪鎖定）
  void _onCitySourceChanged(CitySource? city) {
    if (city == null || city == _citySource) return;
    _focusedLineId = null;
    _hiddenRouteIds.clear();
    _citySource = city;
    _refreshCityList();
    _selectedCity = null;

    // 若目前位置離目標城市超過 3km，飛轉至目標城市代表區中心
    final nearest =
        _currentIndex.findNearest(_pinPosition.latitude, _pinPosition.longitude, maxRadiusKm: 3);
    if (nearest == null) {
      final fallback = city == CitySource.taipei
          ? _taipeiDefaultPosition
          : _defaultPosition;
      _pinPosition = fallback;
      _currentZoom = 15.5;
      _mapController?.animateCamera(CameraUpdate.newLatLngZoom(fallback, 15.5));
    }

    _autoSelectCity();
    _updateVisibleRoutes();
    _loadTruckLocations();
  }

  /// 切換行政區下拉：實際飛轉鏡頭至該行政區中心（同時離開降噪鎖定）
  void _onDistrictChanged(String? district) {
    if (district == null || district == _selectedCity) return;
    _focusedLineId = null;
    _hiddenRouteIds.clear();
    _selectedCity = district;
    final centroid = _centroidForDistrict(district, _allStops);
    if (centroid != null) {
      _pinPosition = centroid;
      _currentZoom = 15.5;
      _mapController?.animateCamera(CameraUpdate.newLatLngZoom(centroid, 15.5));
    }
    _updateVisibleRoutes();
  }

  /// 用空間索引比較，找離座標最近的站點屬於哪個市
  CitySource _detectCityFromData(LatLng pos) {
    final ntpcNearest =
        _ntpcIndex.findNearest(pos.latitude, pos.longitude, maxRadiusKm: 3);
    final tpNearest =
        _taipeiIndex.findNearest(pos.latitude, pos.longitude, maxRadiusKm: 3);

    if (ntpcNearest == null && tpNearest == null) return CitySource.newTaipei;
    if (ntpcNearest == null) return CitySource.taipei;
    if (tpNearest == null) return CitySource.newTaipei;

    final dNtpc =
        _distanceKm(pos, LatLng(ntpcNearest.latitude, ntpcNearest.longitude));
    final dTp =
        _distanceKm(pos, LatLng(tpNearest.latitude, tpNearest.longitude));
    return dTp < dNtpc ? CitySource.taipei : CitySource.newTaipei;
  }

  void _autoSelectCity() {
    if (_currentIndex.isEmpty) return;
    final nearest =
        _currentIndex.findNearest(_pinPosition.latitude, _pinPosition.longitude);
    if (nearest != null && nearest.city != _selectedCity) {
      _selectedCity = nearest.city;
    }
  }

  void _updateVisibleRoutes() {
    final visibleRoutes = _computeVisibleRoutes();
    if (_focusedLineId != null) {
      // 降噪模式：無論怎麼滑動地圖，只鎖定顯示該路線，不讓其他路線跑出來干擾
      _selectedRouteIds
        ..clear()
        ..add(_focusedLineId!);
    } else {
      _selectedRouteIds.retainAll(visibleRoutes.keys);
      for (final key in visibleRoutes.keys) {
        if (!_hiddenRouteIds.contains(key)) {
          _selectedRouteIds.add(key);
        }
      }
    }
    _rebuildMapData(precomputedRoutes: visibleRoutes);
  }

  void _exitFocusMode() {
    _focusedLineId = null;
    _hiddenRouteIds.clear();
    _updateVisibleRoutes();
  }

  static double _distanceKm(LatLng a, LatLng b) {
    const R = 6371.0;
    final dLat = _deg2rad(b.latitude - a.latitude);
    final dLng = _deg2rad(b.longitude - a.longitude);
    final sinDLat = sin(dLat / 2);
    final sinDLng = sin(dLng / 2);
    final h = sinDLat * sinDLat +
        cos(_deg2rad(a.latitude)) * cos(_deg2rad(b.latitude)) * sinDLng * sinDLng;
    return R * 2 * atan2(sqrt(h), sqrt(1 - h));
  }

  static double _deg2rad(double deg) => deg * pi / 180;

  /// 從路線名稱判斷時段，若名稱無關鍵字則用站點時間推斷
  static TimePeriod _periodFromRoute(String lineName, List<RouteStop> stops) {
    if (lineName.contains('上午')) return TimePeriod.morning;
    if (lineName.contains('下午')) return TimePeriod.afternoon;
    if (lineName.contains('晚上')) return TimePeriod.evening;

    if (stops.isNotEmpty) {
      final minutes = _timeToMinutes(stops.first.time);
      if (minutes != null) {
        if (minutes < 720) return TimePeriod.morning;
        if (minutes < 1020) return TimePeriod.afternoon;
        return TimePeriod.evening;
      }
    }
    return TimePeriod.evening;
  }

  static int? _timeToMinutes(String timeStr) {
    final parts = timeStr.split(':');
    if (parts.length != 2) return null;
    final h = int.tryParse(parts[0]);
    final m = int.tryParse(parts[1]);
    if (h == null || m == null) return null;
    return h * 60 + m;
  }

  bool _isStopPassed(RouteStop stop, DateTime now) {
    if (_selectedWeekday != now.weekday) return false;
    if (!stop.hasServiceOnWeekday(now.weekday)) return false;
    final stopMinutes = _timeToMinutes(stop.time);
    if (stopMinutes == null) return false;
    return stopMinutes < now.hour * 60 + now.minute;
  }

  /// O(1) 透過 _currentStopsByLine 找車輛最近站點 rank
  int? _findNearestStopRank(String lineId, TruckLocation truck) {
    final routeStops = _currentStopsByLine[lineId];
    if (routeStops == null || routeStops.isEmpty) return null;
    int? nearestRank;
    double minDistSq = double.infinity;
    final cosLat = cos(truck.latitude * pi / 180);
    for (final stop in routeStops) {
      final dLat = stop.latitude - truck.latitude;
      final dLng = (stop.longitude - truck.longitude) * cosLat;
      final distSq = dLat * dLat + dLng * dLng;
      if (distSq < minDistSq) {
        minDistSq = distSq;
        nearestRank = stop.rank;
      }
    }
    return nearestRank;
  }

  // ─── 地圖資料重建（核心效能優化：只在資料變更時計算一次）───

  void _rebuildMapData({Map<String, List<RouteStop>>? precomputedRoutes}) {
    final now = DateTime.now();

    _cachedVisibleRoutes = precomputedRoutes ?? _computeVisibleRoutes();
    _cachedRouteKeys = _cachedVisibleRoutes.keys.toList()..sort();

    final selectedGrouped = <String, List<RouteStop>>{};
    for (final lineId in _cachedRouteKeys) {
      if (_selectedRouteIds.contains(lineId)) {
        selectedGrouped[lineId] = _cachedVisibleRoutes[lineId]!;
      }
    }

    // 基礎色（供 icon cache key）與深淺適配顯示色
    final baseColorMap = <String, Color>{
      for (final lineId in _cachedRouteKeys) lineId: _colorForLineId(lineId),
    };
    final displayColorMap = <String, Color>{
      for (final e in baseColorMap.entries)
        e.key: _adaptiveColor(e.value, _isDarkMode),
    };

    final truckNearestStops = <String, int>{};
    for (final truck in _truckLocations) {
      if (!selectedGrouped.containsKey(truck.lineId) ||
          !truck.hasValidCoordinates) {
        continue;
      }
      final rank = _findNearestStopRank(truck.lineId, truck);
      if (rank != null) truckNearestStops[truck.lineId] = rank;
    }
    _cachedTruckNearestStops = truckNearestStops;

    _cachedPolylines = _computePolylines(selectedGrouped, displayColorMap, now);
    _cachedMarkers =
        _computeMarkers(selectedGrouped, baseColorMap, truckNearestStops, now);

    final circleAccent = _isDarkMode
        ? const Color(0xFF81C784)
        : const Color(0xFF2E7D32);
    _cachedCircles = {
      Circle(
        circleId: const CircleId('range'),
        center: _pinPosition,
        radius: _radiusKm * 1000,
        fillColor: circleAccent.withValues(alpha: 0.05),
        strokeColor: circleAccent.withValues(alpha: 0.30),
        strokeWidth: 1,
      ),
    };

    if (mounted) setState(() {});
  }

  Map<String, List<RouteStop>> _computeVisibleRoutes() {
    if (_selectedCity == null && _focusedLineId == null) return {};
    final filtered = <String, List<RouteStop>>{};

    if (_selectedCity != null) {
      final nearbyStops = _currentIndex.queryRadius(
        _pinPosition.latitude,
        _pinPosition.longitude,
        _radiusKm,
      );
      final grouped = <String, List<RouteStop>>{};
      for (final stop in nearbyStops) {
        grouped.putIfAbsent(stop.lineId, () => []).add(stop);
      }
      for (final entry in grouped.entries) {
        final stops = entry.value;
        if (stops.isEmpty) continue;
        final period = _periodFromRoute(stops.first.lineName, stops);
        if (period != _selectedPeriod) continue;
        if (!stops.any((s) => s.hasServiceOnWeekday(_selectedWeekday))) continue;
        stops.sort((a, b) => a.rank.compareTo(b.rank));
        filtered[entry.key] = stops;
      }
    }

    // 降噪模式：完整保留鎖定路線的全部站點，滑動沿線查看時不會被 1km 裁切或消失
    final focusedId = _focusedLineId;
    if (focusedId != null) {
      final fullLineStops = _currentStopsByLine[focusedId];
      if (fullLineStops != null && fullLineStops.isNotEmpty) {
        filtered[focusedId] = fullLineStops;
      }
    }
    return filtered;
  }

  // ─── 地圖元素計算 ───

  Color get _passedLineColor =>
      _isDarkMode ? const Color(0xFF64748B) : const Color(0xFFBDBDBD);

  Set<Polyline> _computePolylines(
    Map<String, List<RouteStop>> groupedStops,
    Map<String, Color> displayColorMap,
    DateTime now,
  ) {
    final polylines = <Polyline>{};
    for (final entry in groupedStops.entries) {
      final validStops =
          entry.value.where((s) => s.hasValidCoordinates).toList();
      if (validStops.length < 2) continue;

      final color = displayColorMap[entry.key] ??
          _adaptiveColor(_colorForLineId(entry.key), _isDarkMode);

      int runIndex = 0;
      bool? currentPassed;
      List<LatLng> runPoints = [];

      void flushRun() {
        final passed = currentPassed;
        if (runPoints.length >= 2 && passed != null) {
          polylines.add(Polyline(
            polylineId: PolylineId('${entry.key}_run_${runIndex++}'),
            points: runPoints,
            color: passed ? _passedLineColor : color,
            width: passed ? 3 : 4,
          ));
        }
      }

      for (int i = 0; i < validStops.length - 1; i++) {
        final from = validStops[i];
        final to = validStops[i + 1];
        final bothPassed = _isStopPassed(from, now) && _isStopPassed(to, now);
        final fromLatLng = LatLng(from.latitude, from.longitude);
        final toLatLng = LatLng(to.latitude, to.longitude);

        if (currentPassed == null) {
          currentPassed = bothPassed;
          runPoints = [fromLatLng, toLatLng];
        } else if (currentPassed == bothPassed) {
          runPoints.add(toLatLng);
        } else {
          flushRun();
          currentPassed = bothPassed;
          runPoints = [fromLatLng, toLatLng];
        }
      }
      flushRun();
    }
    return polylines;
  }

  Set<Marker> _computeMarkers(
    Map<String, List<RouteStop>> groupedStops,
    Map<String, Color> baseColorMap,
    Map<String, int> truckNearestStops,
    DateTime now,
  ) {
    final icons = _activeIconSet;
    if (icons == null) return {};
    final markers = <Marker>{};

    // 縮放階層降噪：
    // < 11：不顯示；11~14.5：僅顯示車輛位置；14.5~15.5：顯示站點+車輛；>= 15.5：含方向箭頭
    if (_currentZoom < 11) return markers;
    final showStopDots = _currentZoom >= 14.5;
    final showArrows = _currentZoom >= 15.5;

    final usedPositions = <String>{};

    for (final entry in groupedStops.entries) {
      final lineId = entry.key;
      final stops = entry.value;
      final baseColor = baseColorMap[lineId] ?? _colorForLineId(lineId);
      final nearestRank = truckNearestStops[lineId];

      for (final stop in stops) {
        if (!stop.hasValidCoordinates) continue;
        final isNearestToTruck = nearestRank == stop.rank;

        // 縮遠時只保留車輛標記，隱藏密集圓點避免畫面雜亂
        if (!showStopDots && !isNearestToTruck) continue;

        final posKey =
            '${stop.latitude.toStringAsFixed(4)}_${stop.longitude.toStringAsFixed(4)}';
        if (!isNearestToTruck && usedPositions.contains(posKey)) continue;
        usedPositions.add(posKey);

        final isPassed = _isStopPassed(stop, now);
        BitmapDescriptor icon;
        if (isNearestToTruck) {
          icon = icons.trucks[baseColor.hashCode] ??
              BitmapDescriptor.defaultMarkerWithHue(BitmapDescriptor.hueGreen);
        } else if (isPassed) {
          icon = icons.passedGrey;
        } else {
          icon = icons.dots[baseColor.hashCode] ??
              BitmapDescriptor.defaultMarkerWithHue(BitmapDescriptor.hueRed);
        }

        markers.add(Marker(
          markerId: MarkerId('s_${stop.lineId}_${stop.rank}'),
          position: LatLng(stop.latitude, stop.longitude),
          icon: icon,
          anchor: const Offset(0.5, 0.5),
          zIndexInt: isNearestToTruck ? 20 : (isPassed ? 0 : 5),
          onTap: () => _showStopSheet(stop, isNearestToTruck, isPassed),
        ));
      }

      if (!showArrows) continue;
      final coords = stops.where((s) => s.hasValidCoordinates).toList();
      if (coords.length < 2) continue;

      for (int i = 0; i < coords.length - 1; i++) {
        final fromStop = coords[i];
        final toStop = coords[i + 1];
        final bothPassed =
            _isStopPassed(fromStop, now) && _isStopPassed(toStop, now);
        final arrowIcon =
            bothPassed ? icons.passedArrow : icons.arrows[baseColor.hashCode];
        if (arrowIcon == null) continue;

        final midLat = (fromStop.latitude + toStop.latitude) / 2;
        final midLng = (fromStop.longitude + toStop.longitude) / 2;
        final angle = atan2(
          toStop.longitude - fromStop.longitude,
          toStop.latitude - fromStop.latitude,
        );
        markers.add(Marker(
          markerId: MarkerId('arrow_${lineId}_$i'),
          position: LatLng(midLat, midLng),
          icon: arrowIcon,
          anchor: const Offset(0.5, 0.5),
          rotation: angle * 180 / pi,
          flat: true,
          zIndexInt: 1,
        ));
      }
    }

    return markers;
  }

  // ─── 日期與時段選擇 Bottom Sheet（44dp+ 合規觸控目標）───

  void _showScheduleFilterSheet() {
    showModalBottomSheet(
      context: context,
      showDragHandle: true,
      builder: (ctx) {
        final cs = Theme.of(ctx).colorScheme;
        final textTheme = Theme.of(ctx).textTheme;
        final today = DateTime.now().weekday;

        return StatefulBuilder(
          builder: (ctx, setSheetState) {
            return SafeArea(
              child: Padding(
                padding: const EdgeInsets.fromLTRB(20, 0, 20, 24),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        Text(
                          '篩選星期與時段',
                          style: textTheme.titleMedium?.copyWith(
                            fontWeight: FontWeight.bold,
                          ),
                        ),
                        const Spacer(),
                        TextButton(
                          onPressed: () {
                            _selectedWeekday = today;
                            _selectedPeriod = _defaultPeriod();
                            _focusedLineId = null;
                            _hiddenRouteIds.clear();
                            setSheetState(() {});
                            _updateVisibleRoutes();
                          },
                          child: const Text('重設為現在'),
                        ),
                      ],
                    ),
                    const SizedBox(height: 12),
                    Text('星期',
                        style: textTheme.labelLarge
                            ?.copyWith(color: cs.onSurfaceVariant)),
                    const SizedBox(height: 8),
                    Row(
                      mainAxisAlignment: MainAxisAlignment.spaceBetween,
                      children: List.generate(7, (i) {
                        final wd = i + 1;
                        final isSelected = _selectedWeekday == wd;
                        final isToday = wd == today;
                        return InkWell(
                          borderRadius: BorderRadius.circular(12),
                          onTap: () {
                            _selectedWeekday = wd;
                            _focusedLineId = null;
                            _hiddenRouteIds.clear();
                            setSheetState(() {});
                            _updateVisibleRoutes();
                          },
                          child: Container(
                            width: 44,
                            height: 44,
                            alignment: Alignment.center,
                            decoration: BoxDecoration(
                              color: isSelected
                                  ? cs.primary
                                  : cs.surfaceContainerHighest
                                      .withValues(alpha: 0.5),
                              borderRadius: BorderRadius.circular(12),
                              border: Border.all(
                                color: isToday
                                    ? cs.primary
                                    : Colors.transparent,
                                width: 2,
                              ),
                            ),
                            child: Text(
                              _weekdayLabels[wd]!,
                              style: textTheme.titleSmall?.copyWith(
                                fontWeight: FontWeight.bold,
                                color:
                                    isSelected ? cs.onPrimary : cs.onSurface,
                              ),
                            ),
                          ),
                        );
                      }),
                    ),
                    const SizedBox(height: 20),
                    Text('時段',
                        style: textTheme.labelLarge
                            ?.copyWith(color: cs.onSurfaceVariant)),
                    const SizedBox(height: 8),
                    SizedBox(
                      width: double.infinity,
                      child: SegmentedButton<TimePeriod>(
                        segments: TimePeriod.values
                            .map((p) => ButtonSegment(
                                  value: p,
                                  label: Text(p.label),
                                ))
                            .toList(),
                        selected: {_selectedPeriod},
                        onSelectionChanged: (v) {
                          _selectedPeriod = v.first;
                          _focusedLineId = null;
                          _hiddenRouteIds.clear();
                          setSheetState(() {});
                          _updateVisibleRoutes();
                        },
                      ),
                    ),
                  ],
                ),
              ),
            );
          },
        );
      },
    );
  }

  // ─── 站點詳情 Bottom Sheet（補齊 memo、週排程、即時/推估標示、單線聚焦）───

  void _showStopSheet(RouteStop stop, bool isNearestToTruck, bool isPassed) {
    final favService = widget.favoritesService;
    final now = DateTime.now();
    final services = stop.todayServices(now);
    final routeColor =
        _adaptiveColor(_colorForLineId(stop.lineId), _isDarkMode);

    // 找同路線車輛狀態
    TruckLocation? routeTruck;
    for (final t in _truckLocations) {
      if (t.lineId == stop.lineId && t.hasValidCoordinates) {
        routeTruck = t;
        break;
      }
    }
    final truckRank = _cachedTruckNearestStops[stop.lineId];
    final stopsAway = truckRank != null ? stop.rank - truckRank : null;
    final isTaipei = _citySource == CitySource.taipei;

    // 倒數文案
    String? timeBadge;
    bool isUpcoming = false;
    final stopMin = _timeToMinutes(stop.time);
    final nowMin = now.hour * 60 + now.minute;
    if (stop.hasServiceOnWeekday(now.weekday) && stopMin != null) {
      final diff = stopMin - nowMin;
      if (diff >= 0) {
        isUpcoming = true;
        timeBadge = diff == 0
            ? '● 即將到站'
            : (diff < 60
                ? '● 還有 $diff 分鐘'
                : '● 還有 ${diff ~/ 60} 時 ${diff % 60} 分');
      } else {
        timeBadge = '✓ 今日已過站';
      }
    }

    showModalBottomSheet(
      context: context,
      showDragHandle: true,
      isScrollControlled: true,
      builder: (ctx) {
        final theme = Theme.of(ctx);
        final cs = theme.colorScheme;

        return StatefulBuilder(
          builder: (ctx, setSheetState) {
            final isFav = favService.isFavorite(stop.lineId, stop.rank);
            final isOnlyThisRoute = _focusedLineId == stop.lineId;

            return SafeArea(
              child: Padding(
                padding: const EdgeInsets.fromLTRB(20, 0, 20, 20),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    // ─── 標題列：時間 + 狀態標籤 + 最愛鈕（48dp）───
                    Row(
                      children: [
                        Text(
                          stop.time,
                          style: theme.textTheme.headlineSmall?.copyWith(
                            fontWeight: FontWeight.bold,
                            color: isPassed ? cs.onSurfaceVariant : cs.primary,
                            decoration:
                                isPassed ? TextDecoration.lineThrough : null,
                          ),
                        ),
                        if (timeBadge != null) ...[
                          const SizedBox(width: 10),
                          Container(
                            padding: const EdgeInsets.symmetric(
                                horizontal: 10, vertical: 4),
                            decoration: BoxDecoration(
                              color: isUpcoming
                                  ? cs.primaryContainer
                                  : cs.surfaceContainerHighest,
                              borderRadius: BorderRadius.circular(20),
                            ),
                            child: Text(
                              timeBadge,
                              style: theme.textTheme.labelMedium?.copyWith(
                                color: isUpcoming
                                    ? cs.onPrimaryContainer
                                    : cs.onSurfaceVariant,
                                fontWeight: FontWeight.w600,
                              ),
                            ),
                          ),
                        ],
                        const Spacer(),
                        IconButton(
                          tooltip: isFav ? '取消最愛' : '加入最愛',
                          icon: Icon(
                            isFav ? Icons.favorite : Icons.favorite_border,
                            color: isFav ? cs.error : cs.onSurfaceVariant,
                          ),
                          onPressed: () async {
                            final wasFav = isFav;
                            await favService.toggle(stop);
                            setSheetState(() {});
                            if (mounted) {
                              setState(() {});
                              if (wasFav) {
                                final messenger = ScaffoldMessenger.of(context);
                                messenger.clearSnackBars();
                                messenger.showSnackBar(
                                  SnackBar(
                                    behavior: SnackBarBehavior.floating,
                                    content: Text('已移除最愛「${stop.name}」'),
                                    action: SnackBarAction(
                                      label: '復原',
                                      onPressed: () => favService.add(stop),
                                    ),
                                  ),
                                );
                              }
                            }
                          },
                        ),
                      ],
                    ),
                    const SizedBox(height: 6),

                    // ─── 站名 ───
                    Text(
                      stop.name,
                      style: theme.textTheme.titleMedium?.copyWith(
                        fontWeight: FontWeight.bold,
                      ),
                    ),
                    const SizedBox(height: 8),

                    // ─── 路線色標 + 行政區 ───
                    Wrap(
                      spacing: 8,
                      runSpacing: 6,
                      crossAxisAlignment: WrapCrossAlignment.center,
                      children: [
                        Container(
                          padding: const EdgeInsets.symmetric(
                              horizontal: 8, vertical: 3),
                          decoration: BoxDecoration(
                            color: routeColor.withValues(alpha: 0.16),
                            borderRadius: BorderRadius.circular(6),
                            border: Border.all(
                                color: routeColor.withValues(alpha: 0.6)),
                          ),
                          child: Text(
                            stop.lineName,
                            style: theme.textTheme.labelMedium?.copyWith(
                              color: routeColor,
                              fontWeight: FontWeight.bold,
                            ),
                          ),
                        ),
                        Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Icon(Icons.location_on_outlined,
                                size: 15, color: cs.onSurfaceVariant),
                            const SizedBox(width: 2),
                            Text(
                              '${stop.city} ${stop.village}'.trim(),
                              style: theme.textTheme.bodySmall?.copyWith(
                                color: cs.onSurfaceVariant,
                              ),
                            ),
                          ],
                        ),
                      ],
                    ),

                    // ─── 站點備註（如停留分鐘數）───
                    if (stop.memo.trim().isNotEmpty) ...[
                      const SizedBox(height: 10),
                      Container(
                        width: double.infinity,
                        padding: const EdgeInsets.symmetric(
                            horizontal: 12, vertical: 8),
                        decoration: BoxDecoration(
                          color: cs.surfaceContainerHighest
                              .withValues(alpha: 0.6),
                          borderRadius: BorderRadius.circular(10),
                        ),
                        child: Row(
                          children: [
                            Icon(Icons.info_outline,
                                size: 16, color: cs.onSurfaceVariant),
                            const SizedBox(width: 8),
                            Expanded(
                              child: Text(
                                stop.memo.trim(),
                                style: theme.textTheme.bodySmall?.copyWith(
                                  color: cs.onSurface,
                                ),
                              ),
                            ),
                          ],
                        ),
                      ),
                    ],

                    // ─── 車輛動態與資料來源透明度標示 ───
                    if (routeTruck != null) ...[
                      const SizedBox(height: 10),
                      Container(
                        width: double.infinity,
                        padding: const EdgeInsets.symmetric(
                            horizontal: 12, vertical: 8),
                        decoration: BoxDecoration(
                          color: cs.secondaryContainer.withValues(alpha: 0.55),
                          borderRadius: BorderRadius.circular(10),
                        ),
                        child: Row(
                          children: [
                            Icon(Icons.local_shipping,
                                size: 18, color: cs.onSecondaryContainer),
                            const SizedBox(width: 8),
                            Expanded(
                              child: Text(
                                isNearestToTruck
                                    ? '車輛目前接近本站（${isTaipei ? '時刻表推估' : '即時 GPS'}）'
                                    : (stopsAway != null && stopsAway > 0
                                        ? '車輛目前約在「${routeTruck.location}」，距離本站 $stopsAway 站（${isTaipei ? '時刻表推估' : '即時 GPS'}）'
                                        : '車輛目前約在「${routeTruck.location}」（${isTaipei ? '時刻表推估' : '即時 GPS'}）'),
                                style: theme.textTheme.bodySmall?.copyWith(
                                  color: cs.onSecondaryContainer,
                                  fontWeight: FontWeight.w500,
                                ),
                              ),
                            ),
                          ],
                        ),
                      ),
                    ],

                    const SizedBox(height: 14),

                    // ─── 週一至週日收運排程 ───
                    Row(
                      children: List.generate(7, (i) {
                        final wd = i + 1;
                        final hasService = stop.hasServiceOnWeekday(wd);
                        final isToday = wd == now.weekday;
                        return Padding(
                          padding: const EdgeInsets.only(right: 6),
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
                              _weekdayLabels[wd]!,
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
                    const SizedBox(height: 12),

                    // ─── 今日服務（圖示＋文字，紅綠色覺友善）───
                    if (services.isNotEmpty)
                      Wrap(
                        spacing: 6,
                        runSpacing: 6,
                        children: [
                          if (stop.isGarbageToday(now))
                            _sheetServiceChip(
                                ctx, '垃圾', Icons.delete_outline, cs.primary),
                          if (stop.isRecyclingToday(now))
                            _sheetServiceChip(
                                ctx, '回收', Icons.recycling, cs.tertiary),
                          if (stop.isFoodScrapsToday(now))
                            _sheetServiceChip(
                                ctx, '廚餘', Icons.compost, cs.secondary),
                        ],
                      )
                    else
                      Text(
                        '今日無收運',
                        style: theme.textTheme.bodySmall
                            ?.copyWith(color: cs.onSurfaceVariant),
                      ),

                    // ─── 行動列：新北前 3 站震動提醒（單次）＋ 單線聚焦（降噪）───
                    if (TruckAlertService.isNewTaipeiStop(stop)) ...[
                      const SizedBox(height: 16),
                      ListenableBuilder(
                        listenable: TruckAlertService.instance,
                        builder: (_, __) {
                          final alert = TruckAlertService.instance;
                          final isTrackingThis = alert.isTrackingStop(stop);
                          return SizedBox(
                            width: double.infinity,
                            child: isTrackingThis
                                ? FilledButton.tonalIcon(
                                    icon: const Icon(
                                        Icons.notifications_off_outlined),
                                    label: Text(alert.stopsAway != null &&
                                            alert.stopsAway! > 0
                                        ? '取消到站提醒（目前剩 ${alert.stopsAway} 站）'
                                        : '取消到站提醒（追蹤中）'),
                                    onPressed: () async {
                                      await alert.stopTracking();
                                      if (ctx.mounted) Navigator.of(ctx).pop();
                                    },
                                  )
                                : FilledButton.icon(
                                    icon: const Icon(
                                        Icons.notifications_active_outlined),
                                    label: const Text('到站提醒（單次）'),
                                    onPressed: () async {
                                      final err =
                                          await alert.startTracking(stop);
                                      if (!ctx.mounted) return;
                                      Navigator.of(ctx).pop();
                                      if (!mounted) return;
                                      final messenger =
                                          ScaffoldMessenger.of(context);
                                      messenger.clearSnackBars();
                                      messenger.showSnackBar(
                                        SnackBar(
                                          behavior: SnackBarBehavior.floating,
                                          content: Text(err ??
                                              '已啟動單次到站提醒：${stop.lineName} 距 ${stop.name} 前 3 站時提醒您'),
                                        ),
                                      );
                                    },
                                  ),
                          );
                        },
                      ),
                    ],
                    if (_cachedRouteKeys.length > 1 || isOnlyThisRoute) ...[
                      SizedBox(
                          height: TruckAlertService.isNewTaipeiStop(stop)
                              ? 8
                              : 16),
                      SizedBox(
                        width: double.infinity,
                        child: FilledButton.tonalIcon(
                          icon: Icon(isOnlyThisRoute
                              ? Icons.layers
                              : Icons.filter_center_focus),
                          label: Text(
                              isOnlyThisRoute ? '離開降噪（顯示全部路線）' : '只看此路線（降噪）'),
                          onPressed: () {
                            if (isOnlyThisRoute) {
                              _exitFocusMode();
                            } else {
                              _focusedLineId = stop.lineId;
                              _hiddenRouteIds.clear();
                              _updateVisibleRoutes();
                            }
                            Navigator.of(ctx).pop();
                          },
                        ),
                      ),
                    ],
                  ],
                ),
              ),
            );
          },
        );
      },
    );
  }

  Widget _sheetServiceChip(
      BuildContext context, String label, IconData icon, Color accent) {
    final cs = Theme.of(context).colorScheme;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
      decoration: BoxDecoration(
        color: accent.withValues(alpha: 0.14),
        borderRadius: BorderRadius.circular(8),
        border: Border.all(color: accent.withValues(alpha: 0.45)),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(icon, size: 15, color: cs.onSurface),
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

  // ─── UI ───

  @override
  Widget build(BuildContext context) {
    final topPadding = MediaQuery.of(context).padding.top;
    final cs = Theme.of(context).colorScheme;

    return Stack(
      children: [
        GoogleMap(
          initialCameraPosition:
              CameraPosition(target: _pinPosition, zoom: 16),
          style: _isDarkMode ? _darkMapStyle : null,
          onMapCreated: (c) {
            _mapController = c;
          },
          onCameraIdle: _onCameraIdle,
          polylines: _cachedPolylines,
          markers: _cachedMarkers,
          circles: _cachedCircles,
          myLocationEnabled: true,
          myLocationButtonEnabled: false,
          zoomControlsEnabled: false,
          mapToolbarEnabled: false,
          padding: const EdgeInsets.only(bottom: 72),
        ),

        // 上方精簡雙排篩選卡片
        if (!_isLoadingRoutes && _allCities.isNotEmpty)
          Positioned(
            top: topPadding + 8,
            left: 12,
            right: 12,
            child: _buildFilterPanel(context),
          ),

        if (_isLoadingRoutes) _buildLoadingOverlay(),
        if (_errorMessage != null) _buildErrorBanner(topPadding),

        // 單次等車震動追蹤中浮動提示條（位於左下狀態膠囊上方，不遮擋操作）
        Positioned(
          left: 12,
          right: 84,
          bottom: 66,
          child: ListenableBuilder(
            listenable: TruckAlertService.instance,
            builder: (context, _) {
              final alert = TruckAlertService.instance;
              if (!alert.isActive) return const SizedBox.shrink();
              return Material(
                elevation: 3,
                color: cs.primaryContainer,
                borderRadius: BorderRadius.circular(14),
                child: Padding(
                  padding: const EdgeInsets.fromLTRB(12, 8, 6, 8),
                  child: Row(
                    children: [
                      Icon(Icons.notifications_active,
                          size: 18, color: cs.onPrimaryContainer),
                      const SizedBox(width: 8),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Text(
                              alert.stopsAway != null && alert.stopsAway! > 0
                                  ? '到站提醒：${alert.lineName ?? ''}・剩 ${alert.stopsAway} 站'
                                  : '到站提醒：${alert.lineName ?? ''}（前 3 站）',
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: Theme.of(context)
                                  .textTheme
                                  .labelLarge
                                  ?.copyWith(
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
                              style: Theme.of(context)
                                  .textTheme
                                  .bodySmall
                                  ?.copyWith(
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
                          visualDensity: VisualDensity.compact,
                        ),
                        onPressed: () => alert.stopTracking(),
                        child: const Text('取消'),
                      ),
                    ],
                  ),
                ),
              );
            },
          ),
        ),

        // 左下角：誠實資料狀態＋手動刷新膠囊（取代無語意 3px 進度條）
        if (!_isLoadingRoutes)
          Positioned(
            left: 12,
            bottom: 16,
            child: _buildStatusRefreshPill(context),
          ),

        // 右下角：單一標準尺寸定位 FAB（移除冗餘 40dp 縮放鈕，避免誤觸）
        Positioned(
          right: 16,
          bottom: 16,
          child: FloatingActionButton(
            heroTag: 'relocate',
            tooltip: '回到目前位置',
            backgroundColor: cs.surface,
            foregroundColor: cs.primary,
            onPressed: () async {
              await _getCurrentLocation();
              if (_focusedLineId == null) {
                final newCity = _detectCityFromData(_pinPosition);
                if (newCity != _citySource) {
                  _citySource = newCity;
                  _refreshCityList();
                  _loadTruckLocations();
                }
              }
              _autoSelectCity();
              _updateVisibleRoutes();
            },
            child: const Icon(Icons.my_location),
          ),
        ),
      ],
    );
  }

  Widget _buildStatusRefreshPill(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final textTheme = Theme.of(context).textTheme;
    final sourceLabel =
        _citySource == CitySource.taipei ? '時刻表推估' : '即時 GPS';

    return Material(
      elevation: 2,
      color: cs.surface.withValues(alpha: 0.94),
      shape: StadiumBorder(
        side: BorderSide(color: cs.outlineVariant, width: 0.8),
      ),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: _isLoadingTrucks ? null : _loadTruckLocations,
        child: Container(
          constraints: const BoxConstraints(minHeight: 40),
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
          child: ValueListenableBuilder<int>(
            valueListenable: _secondsSinceRefresh,
            builder: (_, sec, __) {
              final timeText = _isLoadingTrucks
                  ? '更新中...'
                  : (sec < 3 ? '剛剛更新' : '$sec秒前');
              return Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  if (_isLoadingTrucks)
                    SizedBox(
                      width: 14,
                      height: 14,
                      child: CircularProgressIndicator(
                        strokeWidth: 2,
                        color: cs.primary,
                      ),
                    )
                  else
                    Icon(
                      _citySource == CitySource.taipei
                          ? Icons.schedule
                          : Icons.sensors,
                      size: 15,
                      color: cs.primary,
                    ),
                  const SizedBox(width: 6),
                  Text(
                    '$sourceLabel · $timeText',
                    style: textTheme.labelMedium?.copyWith(
                      color: cs.onSurface,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                  const SizedBox(width: 4),
                  Icon(Icons.refresh, size: 15, color: cs.onSurfaceVariant),
                ],
              );
            },
          ),
        ),
      ),
    );
  }

  /// 精簡雙排頂部篩選卡（省去 1 排高度、拉大觸控目標至 ≥ 40-44dp、支援大字體）
  Widget _buildFilterPanel(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final textTheme = Theme.of(context).textTheme;

    return Card(
      elevation: 3,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
      color: cs.surface.withValues(alpha: 0.96),
      child: Padding(
        padding: const EdgeInsets.fromLTRB(12, 8, 12, 10),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          mainAxisSize: MainAxisSize.min,
          children: [
            // 第一排：縣市 + 行政區（可實際飛轉地圖）＋ 星期時段膠囊按鈕
            Row(
              children: [
                DropdownButtonHideUnderline(
                  child: DropdownButton<CitySource>(
                    value: _citySource,
                    isDense: true,
                    icon: Icon(Icons.arrow_drop_down,
                        size: 20, color: cs.primary),
                    style: textTheme.titleSmall?.copyWith(
                      fontWeight: FontWeight.bold,
                      color: cs.onSurface,
                    ),
                    items: CitySource.values
                        .map((c) => DropdownMenuItem(
                              value: c,
                              child: Text(
                                c.label,
                                style: textTheme.titleSmall?.copyWith(
                                  fontWeight: FontWeight.bold,
                                  color: c == CitySource.taipei
                                      ? cs.tertiary
                                      : cs.primary,
                                ),
                              ),
                            ))
                        .toList(),
                    onChanged: _onCitySourceChanged,
                  ),
                ),
                Container(
                  width: 1,
                  height: 20,
                  margin: const EdgeInsets.symmetric(horizontal: 6),
                  color: cs.outlineVariant,
                ),
                Expanded(
                  child: DropdownButtonHideUnderline(
                    child: DropdownButton<String>(
                      value: _selectedCity,
                      hint: Text(
                        '選擇區',
                        style: textTheme.bodyMedium
                            ?.copyWith(color: cs.onSurfaceVariant),
                      ),
                      isExpanded: true,
                      isDense: true,
                      icon: Icon(Icons.arrow_drop_down,
                          size: 20, color: cs.primary),
                      style: textTheme.bodyMedium?.copyWith(
                        color: cs.onSurface,
                        fontWeight: FontWeight.w500,
                      ),
                      items: _allCities
                          .map((c) => DropdownMenuItem(
                                value: c,
                                child: Text(c, overflow: TextOverflow.ellipsis),
                              ))
                          .toList(),
                      onChanged: _onDistrictChanged,
                    ),
                  ),
                ),
                const SizedBox(width: 6),
                // 星期＋時段合併膠囊（點擊開大按鈕 Sheet）
                Material(
                  color: cs.primaryContainer,
                  borderRadius: BorderRadius.circular(20),
                  clipBehavior: Clip.antiAlias,
                  child: InkWell(
                    onTap: _showScheduleFilterSheet,
                    child: Container(
                      constraints: const BoxConstraints(minHeight: 38),
                      padding: const EdgeInsets.symmetric(
                          horizontal: 10, vertical: 6),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Text(
                            '週${_weekdayLabels[_selectedWeekday]} ${_selectedPeriod.label}',
                            style: textTheme.labelLarge?.copyWith(
                              color: cs.onPrimaryContainer,
                              fontWeight: FontWeight.bold,
                            ),
                          ),
                          const SizedBox(width: 2),
                          Icon(
                            Icons.expand_more,
                            size: 18,
                            color: cs.onPrimaryContainer,
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
              ],
            ),

            // 第二排：路線 FilterChips（固定配色、高對比、右緣漸層淡出提示可橫滑）
            if (_selectedCity != null) ...[
              const SizedBox(height: 8),
              _buildRouteChipsInline(context),
            ],
          ],
        ),
      ),
    );
  }

  Widget _buildRouteChipsInline(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final textTheme = Theme.of(context).textTheme;
    final routes = _cachedVisibleRoutes;

    if (routes.isEmpty) {
      return Padding(
        padding: const EdgeInsets.symmetric(vertical: 4),
        child: Text(
          '附近 1 公里內無符合時段的路線',
          style: textTheme.bodySmall?.copyWith(color: cs.onSurfaceVariant),
        ),
      );
    }

    final keys = List<String>.from(_cachedRouteKeys);
    // 降噪模式時把鎖定路線排在最前面，方便一眼辨識
    if (_focusedLineId != null && keys.remove(_focusedLineId)) {
      keys.insert(0, _focusedLineId!);
    }
    final isFocused = _focusedLineId != null;
    final showResetAll = isFocused ||
        (_selectedRouteIds.length < keys.length && keys.length > 1);
    final totalCount = keys.length + (showResetAll ? 1 : 0);

    return SizedBox(
      height: 38,
      child: ShaderMask(
        shaderCallback: (Rect bounds) => const LinearGradient(
          begin: Alignment.centerLeft,
          end: Alignment.centerRight,
          stops: [0.0, 0.90, 1.0],
          colors: [Colors.white, Colors.white, Colors.transparent],
        ).createShader(bounds),
        blendMode: BlendMode.dstIn,
        child: ListView.separated(
          scrollDirection: Axis.horizontal,
          padding: const EdgeInsets.only(right: 20),
          itemCount: totalCount,
          separatorBuilder: (_, __) => const SizedBox(width: 6),
          itemBuilder: (context, index) {
            if (showResetAll && index == 0) {
              return ActionChip(
                avatar: isFocused
                    ? Icon(Icons.close, size: 15, color: cs.onTertiaryContainer)
                    : null,
                label: Text(
                  isFocused ? '結束降噪' : '全部顯示',
                  style: textTheme.labelMedium?.copyWith(
                    color: isFocused
                        ? cs.onTertiaryContainer
                        : cs.onSecondaryContainer,
                    fontWeight: FontWeight.bold,
                  ),
                ),
                backgroundColor: isFocused
                    ? cs.tertiaryContainer
                    : cs.secondaryContainer,
                side: BorderSide.none,
                visualDensity: VisualDensity.compact,
                onPressed: _exitFocusMode,
              );
            }

            final keyIndex = showResetAll ? index - 1 : index;
            final id = keys[keyIndex];
            final name = routes[id]!.first.lineName;
            final color = _adaptiveColor(_colorForLineId(id), _isDarkMode);
            final sel = _selectedRouteIds.contains(id);

            return FilterChip(
              label: Text(
                name,
                style: textTheme.labelMedium?.copyWith(
                  color: sel ? color : cs.onSurfaceVariant,
                  fontWeight: sel ? FontWeight.bold : FontWeight.normal,
                ),
              ),
              selected: sel,
              onSelected: (s) {
                if (_focusedLineId != null) {
                  if (id == _focusedLineId && !s) {
                    // 取消勾選鎖定路線 → 退出降噪並恢復全部附近路線
                    _exitFocusMode();
                    return;
                  }
                  // 降噪中點擊其他路線 → 解除單線鎖定，並保留目前勾選組合
                  _focusedLineId = null;
                  _hiddenRouteIds
                    ..clear()
                    ..addAll(keys.where((k) => !_selectedRouteIds.contains(k)));
                }
                if (s) {
                  _selectedRouteIds.add(id);
                  _hiddenRouteIds.remove(id);
                } else {
                  _selectedRouteIds.remove(id);
                  _hiddenRouteIds.add(id);
                }
                _rebuildMapData(precomputedRoutes: _cachedVisibleRoutes);
              },
              selectedColor: color.withValues(alpha: _isDarkMode ? 0.22 : 0.14),
              checkmarkColor: color,
              backgroundColor: cs.surface,
              side: BorderSide(
                color: sel ? color : cs.outlineVariant,
                width: sel ? 1.2 : 0.8,
              ),
              elevation: 0,
              shadowColor: Colors.transparent,
              visualDensity: VisualDensity.compact,
              padding: const EdgeInsets.symmetric(horizontal: 6),
            );
          },
        ),
      ),
    );
  }

  Widget _buildLoadingOverlay() {
    final cs = Theme.of(context).colorScheme;
    final textTheme = Theme.of(context).textTheme;
    return Center(
      child: Card(
        elevation: 6,
        color: cs.surface,
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const CircularProgressIndicator(),
              const SizedBox(height: 16),
              Text('正在載入雙北路線資料...', style: textTheme.titleMedium),
              if (_loadedPages > 0)
                Padding(
                  padding: const EdgeInsets.only(top: 8),
                  child: Text(
                    '已載入 $_loadedPages 頁 / $_loadedItems 筆',
                    style: textTheme.bodySmall
                        ?.copyWith(color: cs.onSurfaceVariant),
                  ),
                ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildErrorBanner(double topPadding) {
    final cs = Theme.of(context).colorScheme;
    return Positioned(
      top: topPadding + 8,
      left: 16,
      right: 16,
      child: Card(
        color: cs.errorContainer,
        child: Padding(
          padding: const EdgeInsets.all(12),
          child: Row(
            children: [
              Icon(Icons.error_outline, color: cs.onErrorContainer),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  _errorMessage!,
                  style: TextStyle(fontSize: 13, color: cs.onErrorContainer),
                ),
              ),
              TextButton(
                onPressed: _loadBothCities,
                child: Text('重試',
                    style: TextStyle(color: cs.onErrorContainer)),
              ),
            ],
          ),
        ),
      ),
    );
  }

  @override
  void dispose() {
    widget.focusStopNotifier?.removeListener(_handleFocusStopRequest);
    _progressTimer?.cancel();
    _cameraDebounce?.cancel();
    _secondsSinceRefresh.dispose();
    _mapController?.dispose();
    _dataService.dispose();
    super.dispose();
  }
}
