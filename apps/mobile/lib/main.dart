import 'package:flutter/material.dart';

import 'ui/home_page.dart';

void main() {
  runApp(const ScreenBridgeApp());
}

class ScreenBridgeApp extends StatelessWidget {
  const ScreenBridgeApp({super.key});

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'ScreenBridge',
      debugShowCheckedModeBanner: false,
      theme: ThemeData(
        useMaterial3: true,
        colorScheme: ColorScheme.fromSeed(
          seedColor: const Color(0xFF3DDC97),
          brightness: Brightness.dark,
        ),
      ),
      home: const HomePage(),
    );
  }
}
