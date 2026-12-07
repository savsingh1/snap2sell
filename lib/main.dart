import 'dart:async';

import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import 'app_navigator.dart';
import 'app_theme.dart';
import 'providers/app_state.dart';
import 'screens/welcome_screen.dart';

void main() {
  WidgetsFlutterBinding.ensureInitialized();
  // Startup guard: an async error that escapes during launch — a
  // platform plugin failing inside a fire-and-forget startup future,
  // such as the accounts session restore — must never kill the app at
  // launch; in a release build an uncaught zone error terminates the
  // process. Errors landing here are logged, not hidden: framework
  // errors still go through FlutterError's normal reporting, and this
  // handler only catches what would otherwise crash the app outright.
  runZonedGuarded(
    () => runApp(
      ChangeNotifierProvider(
        create: (_) => AppState()..init(),
        child: const Snap2SellApp(),
      ),
    ),
    (error, stackTrace) => debugPrint('Snap2Sell startup error: $error'),
  );
}

class Snap2SellApp extends StatelessWidget {
  const Snap2SellApp({super.key});

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'Snap2Sell',
      debugShowCheckedModeBanner: false,
      theme: buildSnapTheme(),
      navigatorKey: appNavigatorKey,
      home: const WelcomeScreen(),
    );
  }
}
