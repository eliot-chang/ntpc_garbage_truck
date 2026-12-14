import 'package:flutter/material.dart';
import 'models/route_stop.dart';
import 'pages/home_page.dart';
import 'pages/favorites_page.dart';
import 'pages/settings_page.dart';
import 'services/favorites_service.dart';
import 'services/settings_service.dart';
import 'services/notification_service.dart';
import 'services/truck_alert_service.dart';

void main() async {
  WidgetsFlutterBinding.ensureInitialized();

  final favoritesService = FavoritesService();
  final settingsService = SettingsService();
  await Future.wait([
    favoritesService.load(),
    settingsService.load(),
  ]);

  final notificationService = NotificationService();
  await notificationService.init();
  await TruckAlertService.instance.syncStatus();

  runApp(MyApp(
    favoritesService: favoritesService,
    settingsService: settingsService,
  ));
}

class MyApp extends StatelessWidget {
  final FavoritesService favoritesService;
  final SettingsService settingsService;

  const MyApp({
    super.key,
    required this.favoritesService,
    required this.settingsService,
  });

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: settingsService,
      builder: (context, _) {
        return MaterialApp(
          title: '雙北垃圾車時刻表',
          debugShowCheckedModeBanner: false,
          themeMode: settingsService.themeMode,
          theme: ThemeData(
            colorScheme: ColorScheme.fromSeed(seedColor: const Color(0xFF2E7D32)),
            useMaterial3: true,
          ),
          darkTheme: ThemeData(
            colorScheme: ColorScheme.fromSeed(
              seedColor: const Color(0xFF2E7D32),
              brightness: Brightness.dark,
            ),
            useMaterial3: true,
          ),
          home: MainScreen(
            favoritesService: favoritesService,
            settingsService: settingsService,
          ),
        );
      },
    );
  }
}

class MainScreen extends StatefulWidget {
  final FavoritesService favoritesService;
  final SettingsService settingsService;

  const MainScreen({
    super.key,
    required this.favoritesService,
    required this.settingsService,
  });

  @override
  State<MainScreen> createState() => _MainScreenState();
}

class _MainScreenState extends State<MainScreen> {
  int _currentIndex = 0;
  final ValueNotifier<RouteStop?> _focusStopNotifier = ValueNotifier(null);

  late final Widget _favoritesPage = FavoritesPage(
    favoritesService: widget.favoritesService,
    onStopTap: _jumpToStopOnMap,
  );
  late final Widget _settingsPage =
      SettingsPage(settingsService: widget.settingsService);

  final List<String> _titles = const [
    '附近車況',
    '我的最愛',
    '設定',
  ];

  void _jumpToStopOnMap(RouteStop stop) {
    setState(() => _currentIndex = 0);
    // 先清再設，確保連續點擊同一個站點也能觸發定位
    _focusStopNotifier.value = null;
    _focusStopNotifier.value = stop;
  }

  @override
  void dispose() {
    _focusStopNotifier.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: _currentIndex == 0
          ? null
          : AppBar(
              title: Text(_titles[_currentIndex]),
              scrolledUnderElevation: 2,
            ),
      // IndexedStack 保留首頁 GoogleMap 與雙北 3 萬筆索引狀態，避免切 Tab 整頁銷毀重建
      body: IndexedStack(
        index: _currentIndex,
        children: [
          HomePage(
            favoritesService: widget.favoritesService,
            settingsService: widget.settingsService,
            isActive: _currentIndex == 0,
            focusStopNotifier: _focusStopNotifier,
          ),
          _favoritesPage,
          _settingsPage,
        ],
      ),
      bottomNavigationBar: NavigationBar(
        selectedIndex: _currentIndex,
        onDestinationSelected: (index) {
          setState(() => _currentIndex = index);
        },
        destinations: const [
          NavigationDestination(
            icon: Icon(Icons.local_shipping_outlined),
            selectedIcon: Icon(Icons.local_shipping),
            label: '附近車況',
          ),
          NavigationDestination(
            icon: Icon(Icons.favorite_border),
            selectedIcon: Icon(Icons.favorite),
            label: '最愛',
          ),
          NavigationDestination(
            icon: Icon(Icons.settings_outlined),
            selectedIcon: Icon(Icons.settings),
            label: '設定',
          ),
        ],
      ),
    );
  }
}
