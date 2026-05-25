import 'package:flutter/material.dart';

void main() {
  runApp(const MyApp());
}

class MyApp extends StatelessWidget {
  const MyApp({super.key});

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      debugShowCheckedModeBanner: false,
      title: 'Rapxi',
      home: Scaffold(
        backgroundColor: Colors.yellow[700], // El amarillo de las motos
        body: Center(
          child: Column(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              const Icon(Icons.motorcycle, size: 100, color: Colors.black),
              const SizedBox(height: 20),
              const Text(
                'RAPXI',
                style: TextStyle(fontSize: 40, fontWeight: FontWeight.bold),
              ),
              const SizedBox(height: 10),
              const Text(
                'Hola Miguel 🚀',
                style: TextStyle(fontSize: 22, fontStyle: FontStyle.italic),
              ),
            ],
          ),
        ),
      ),
    );
  }
}