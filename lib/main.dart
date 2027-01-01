import 'package:firebase_core/firebase_core.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/painting.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:media_kit/media_kit.dart';

import 'app.dart';
import 'firebase_options.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();

  await Firebase.initializeApp(
    options: DefaultFirebaseOptions.currentPlatform,
  );

  MediaKit.ensureInitialized();
  // Keep decoded posters bounded in memory so iOS stays responsive without
  // GC pauses or memory-pressure stalls while browsing movies and TV.
  PaintingBinding.instance.imageCache.maximumSize = kIsWeb ? 1000 : 350;
  PaintingBinding.instance.imageCache.maximumSizeBytes =
      (kIsWeb ? 160 : 96) << 20;
  runApp(const ProviderScope(child: CinematyApp()));
}
