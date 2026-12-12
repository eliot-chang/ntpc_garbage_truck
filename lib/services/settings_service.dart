import 'package:flutter/material.dart';
import 'package:shared_preferences/shared_preferences.dart';

class SettingsService extends ChangeNotifier {
  static const _notificationsEnabledKey = 'notifications_enabled';
  static const _stopsBeforeArrivalKey = 'stops_before_arrival';
  static const _darkModeKey = 'dark_mode';
  static const _themeModeKey = 'theme_mode';

  bool _notificationsEnabled = false;
  int _stopsBeforeArrival = 3;
  ThemeMode _themeMode = ThemeMode.system;

  bool get notificationsEnabled => _notificationsEnabled;
  int get stopsBeforeArrival => _stopsBeforeArrival;
  ThemeMode get themeMode => _themeMode;
  bool get darkMode => _themeMode == ThemeMode.dark;

  Future<void> load() async {
    final prefs = await SharedPreferences.getInstance();
    _notificationsEnabled = prefs.getBool(_notificationsEnabledKey) ?? false;
    _stopsBeforeArrival = prefs.getInt(_stopsBeforeArrivalKey) ?? 3;

    final savedMode = prefs.getString(_themeModeKey);
    if (savedMode != null) {
      _themeMode = switch (savedMode) {
        'light' => ThemeMode.light,
        'dark' => ThemeMode.dark,
        _ => ThemeMode.system,
      };
    } else if (prefs.containsKey(_darkModeKey)) {
      // 相容舊版布林設定
      _themeMode =
          (prefs.getBool(_darkModeKey) ?? false) ? ThemeMode.dark : ThemeMode.light;
    } else {
      _themeMode = ThemeMode.system;
    }
    notifyListeners();
  }

  Future<void> setNotificationsEnabled(bool value) async {
    _notificationsEnabled = value;
    notifyListeners();
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(_notificationsEnabledKey, value);
  }

  Future<void> setStopsBeforeArrival(int value) async {
    _stopsBeforeArrival = value.clamp(1, 10);
    notifyListeners();
    final prefs = await SharedPreferences.getInstance();
    await prefs.setInt(_stopsBeforeArrivalKey, _stopsBeforeArrival);
  }

  Future<void> setThemeMode(ThemeMode mode) async {
    _themeMode = mode;
    notifyListeners();
    final prefs = await SharedPreferences.getInstance();
    final raw = switch (mode) {
      ThemeMode.light => 'light',
      ThemeMode.dark => 'dark',
      ThemeMode.system => 'system',
    };
    await prefs.setString(_themeModeKey, raw);
    await prefs.setBool(_darkModeKey, mode == ThemeMode.dark);
  }

  Future<void> setDarkMode(bool value) =>
      setThemeMode(value ? ThemeMode.dark : ThemeMode.light);
}
