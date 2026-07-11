import 'package:firebase_core/firebase_core.dart' show FirebaseOptions;
import 'package:flutter/foundation.dart'
    show defaultTargetPlatform, kIsWeb, TargetPlatform;

class DefaultFirebaseOptions {
  static FirebaseOptions get currentPlatform {
    if (kIsWeb) {
      return web;
    }
    switch (defaultTargetPlatform) {
      case TargetPlatform.android:
        return android;
      case TargetPlatform.iOS:
        return ios;
      default:
        throw UnsupportedError(
          'DefaultFirebaseOptions are not supported for this platform.',
        );
    }
  }

  static const FirebaseOptions web = FirebaseOptions(
    apiKey: 'AIzaSyD1DfOI2oqbP22VFbTcwWXpcO8O_94QI1s',
    appId: '1:958400204183:web:d6d3439cddc7d92c11c8d2',
    messagingSenderId: '958400204183',
    projectId: 'vel-demo-80846',
    authDomain: 'vel-demo-80846.firebaseapp.com',
    storageBucket: 'vel-demo-80846.firebasestorage.app',
  );

  static const FirebaseOptions android = FirebaseOptions(
    apiKey: 'AIzaSyD1DfOI2oqbP22VFbTcwWXpcO8O_94QI1s',
    appId: '1:958400204183:android:d6d3439cddc7d92c11c8d2', // Note: using a mocked android appId based on web
    messagingSenderId: '958400204183',
    projectId: 'vel-demo-80846',
    storageBucket: 'vel-demo-80846.firebasestorage.app',
  );

  static const FirebaseOptions ios = FirebaseOptions(
    apiKey: 'AIzaSyD1DfOI2oqbP22VFbTcwWXpcO8O_94QI1s',
    appId: '1:958400204183:ios:d6d3439cddc7d92c11c8d2', // Note: using a mocked ios appId based on web
    messagingSenderId: '958400204183',
    projectId: 'vel-demo-80846',
    storageBucket: 'vel-demo-80846.firebasestorage.app',
    iosBundleId: 'com.example.flutterApplication1',
  );
}
