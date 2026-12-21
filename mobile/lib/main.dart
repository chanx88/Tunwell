import 'package:flutter_foreground_task/flutter_foreground_task.dart';
import 'package:material_ui/material_ui.dart';

import 'pages/connect_page.dart';
import 'pages/home_page.dart';
import 'services/foreground_service.dart';
import 'services/settings_store.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  // 前台服务与主 isolate 的通信端口（备份期间通知栏进度保活）
  FlutterForegroundTask.initCommunicationPort();
  ForegroundService.init();
  final store = await SettingsStore.load();
  runApp(TunwellApp(store: store));
}

class TunwellApp extends StatelessWidget {
  const TunwellApp({super.key, required this.store});

  final SettingsStore store;

  @override
  Widget build(BuildContext context) {
    const seed = Color(0xFF2F6FED);
    return MaterialApp(
      title: 'Tunwell 备份',
      debugShowCheckedModeBanner: false,
      theme: ThemeData(
        useMaterial3: true,
        colorScheme: ColorScheme.fromSeed(seedColor: seed),
        scaffoldBackgroundColor: const Color(0xFFF4F6F9),
      ),
      darkTheme: ThemeData(
        useMaterial3: true,
        colorScheme: ColorScheme.fromSeed(seedColor: seed, brightness: Brightness.dark),
      ),
      home: store.settings.paired
          ? HomePage(store: store)
          : ConnectPage(store: store, firstRun: true),
    );
  }
}
