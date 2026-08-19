import 'dart:async';
import 'dart:math';
import 'dart:ui';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_background_service/flutter_background_service.dart';
import 'package:geolocator/geolocator.dart';
import 'package:permission_handler/permission_handler.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:firebase_core/firebase_core.dart';
import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:firebase_storage/firebase_storage.dart';
import 'package:image_picker/image_picker.dart';
import 'package:url_launcher/url_launcher.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:socket_io_client/socket_io_client.dart' as io;

import 'firebase_options.dart';
import 'services/driver_api_client.dart';

const String ownerAccountDeduction = 'owner_account';
const String driverCommissionDeduction = 'driver_commission';

bool isDriverCommissionDeduction(dynamic source) {
  final value = source?.toString() ?? '';
  return value == driverCommissionDeduction || value == 'driver_salary';
}

bool isOwnerAccountDeduction(dynamic source) {
  final value = source?.toString() ?? '';
  return value == ownerAccountDeduction || value == 'admin_account';
}

int parseSalaryPayoutDay(dynamic value) {
  final parsed = int.tryParse(value?.toString() ?? '') ?? 10;
  return parsed.clamp(1, 31);
}

double parseMoney(dynamic value) {
  return double.tryParse(value?.toString() ?? '') ?? 0.0;
}

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();

  // Set premium status bar appearance
  SystemChrome.setSystemUIOverlayStyle(
    const SystemUiOverlayStyle(
      statusBarColor: Colors.transparent,
      statusBarIconBrightness: Brightness.light,
    ),
  );

  // Initialize Firebase
  try {
    await Firebase.initializeApp(
      options: DefaultFirebaseOptions.currentPlatform,
    );
  } catch (e) {
    debugPrint("Firebase initialization error: $e");
  }

  runApp(const VelDriverApp());
}

bool _trackingServiceConfigured = false;

Future<void> initializeTrackingService() async {
  if (_trackingServiceConfigured) return;

  const AndroidNotificationChannel channel = AndroidNotificationChannel(
    'vel_driver_tracking', // id
    'VEL Driver Tracking', // title
    description: 'This channel is used for location tracking notifications.', // description
    importance: Importance.low, // importance must be at low or higher level
  );

  final FlutterLocalNotificationsPlugin flutterLocalNotificationsPlugin =
      FlutterLocalNotificationsPlugin();

  if (Platform.isAndroid) {
    await flutterLocalNotificationsPlugin
        .resolvePlatformSpecificImplementation<
            AndroidFlutterLocalNotificationsPlugin>()
        ?.createNotificationChannel(channel);
  }

  final service = FlutterBackgroundService();

  await service.configure(
    androidConfiguration: AndroidConfiguration(
      onStart: onTrackingServiceStart,
      autoStart: false,
      isForegroundMode: true,
      notificationChannelId: 'vel_driver_tracking',
      initialNotificationTitle: 'VEL Driver tracking',
      initialNotificationContent: 'Location tracking is ready.',
      foregroundServiceNotificationId: 428,
      foregroundServiceTypes: [AndroidForegroundType.location],
    ),
    iosConfiguration: IosConfiguration(
      autoStart: false,
      onForeground: onTrackingServiceStart,
      onBackground: onIosBackground,
    ),
  );

  _trackingServiceConfigured = true;
}

Future<bool> hasBackgroundLocationPermission() async {
  try {
    final serviceEnabled = await Geolocator.isLocationServiceEnabled();
    if (!serviceEnabled) return false;

    final permission = await Geolocator.checkPermission();
    if (permission == LocationPermission.denied ||
        permission == LocationPermission.deniedForever) {
      return false;
    }

    if (!await Permission.locationAlways.isGranted) {
      return false;
    }

    if (Platform.isAndroid && await Permission.notification.isDenied) {
      return false;
    }

    return true;
  } catch (e) {
    debugPrint('Error checking background location permission: $e');
    return false;
  }
}

Future<bool> requestBackgroundLocationPermission() async {
  try {
    final serviceEnabled = await Geolocator.isLocationServiceEnabled();
    if (!serviceEnabled) return false;

    var permission = await Geolocator.checkPermission();
    if (permission == LocationPermission.denied) {
      permission = await Geolocator.requestPermission();
    }

    if (permission == LocationPermission.denied ||
        permission == LocationPermission.deniedForever) {
      return false;
    }

    final alwaysStatus = await Permission.locationAlways.status;
    if (alwaysStatus.isGranted) {
      return true;
    }

    final requestedAlwaysStatus = await Permission.locationAlways.request();
    if (!requestedAlwaysStatus.isGranted) {
      return false;
    }

    if (Platform.isAndroid) {
      final notificationStatus = await Permission.notification.status;
      if (notificationStatus.isDenied) {
        final requestedNotificationStatus = await Permission.notification
            .request();
        return requestedNotificationStatus.isGranted;
      }
    }

    return true;
  } catch (e) {
    debugPrint('Error requesting background location permission: $e');
    return false;
  }
}

@pragma('vm:entry-point')
Future<bool> onIosBackground(ServiceInstance service) async {
  DartPluginRegistrant.ensureInitialized();
  return true;
}

@pragma('vm:entry-point')
void onTrackingServiceStart(ServiceInstance service) async {
  DartPluginRegistrant.ensureInitialized();

  if (service is AndroidServiceInstance) {
    service.setAsForegroundService();
    service.setForegroundNotificationInfo(
      title: 'VEL Driver tracking',
      content: 'Tracking driver location in the background.',
    );
  }

  // Initialize Firebase inside the background isolate
  try {
    await Firebase.initializeApp(
      options: DefaultFirebaseOptions.currentPlatform,
    );
  } catch (e) {
    debugPrint("Firebase init in background isolate failed: $e");
  }

  io.Socket? socket;
  try {
    socket = io.io(
      'https://vel-backend-5l0o.onrender.com',
      io.OptionBuilder()
          .setTransports(['websocket'])
          .disableAutoConnect()
          .build(),
    );
    socket.connect();
    socket.onConnect((_) => debugPrint('Driver BG tracker connected to WS server'));
  } catch (e) {
    debugPrint("Failed to initialize Socket.io client in BG isolate: $e");
  }

  bool isFetching = false;
  Timer.periodic(const Duration(seconds: 10), (timer) async {
    if (isFetching) return;
    isFetching = true;
    try {
      final enabled = await Geolocator.isLocationServiceEnabled();
      if (!enabled) {
        isFetching = false;
        return;
      }

      final permission = await Geolocator.checkPermission();
      if (permission == LocationPermission.denied ||
          permission == LocationPermission.deniedForever) {
        isFetching = false;
        return;
      }

      final position = await Geolocator.getCurrentPosition(
        locationSettings: const LocationSettings(
          accuracy: LocationAccuracy.high,
          distanceFilter: 25,
        ),
      );

      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(
        'lastLatitude',
        position.latitude.toStringAsFixed(6),
      );
      await prefs.setString(
        'lastLongitude',
        position.longitude.toStringAsFixed(6),
      );
      await prefs.setString('lastTrackedAt', DateTime.now().toIso8601String());

      final driverName = prefs.getString('driverName');
      if (driverName != null) {
        if (socket != null) {
          if (!socket.connected) {
            socket.connect();
          }
          socket.emit('driver_location_update', {
            'driverName': driverName,
            'latitude': position.latitude,
            'longitude': position.longitude,
          });
        }
      }
    } catch (e) {
      debugPrint("Error in background location tracking: $e");
    } finally {
      isFetching = false;
    }
  });

  service.on('stopTracking').listen((event) {
    service.stopSelf();
  });
}

class VelDriverApp extends StatelessWidget {
  const VelDriverApp({super.key});

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      debugShowCheckedModeBanner: false,
      title: 'VEL Driver',
      theme: ThemeData(
        useMaterial3: true,
        colorScheme: ColorScheme.fromSeed(
          seedColor: const Color(0xFF0056D2),
          primary: const Color(0xFF0056D2),
          secondary: const Color(0xFF10B981),
          surface: const Color(0xFFFFFFFF),
        ),
        scaffoldBackgroundColor: const Color(0xFFF4F7FC),
        fontFamily: 'Roboto',
      ),
      home: const AppGate(),
    );
  }
}

class AppGate extends StatefulWidget {
  const AppGate({super.key});

  @override
  State<AppGate> createState() => _AppGateState();
}

class _AppGateState extends State<AppGate> {
  bool _loading = true;
  bool _seenIntro = false;
  Map<String, dynamic>? _driver;

  @override
  void initState() {
    super.initState();
    _loadSavedState();
  }

  Future<void> _loadSavedState() async {
    final prefs = await SharedPreferences.getInstance();
    final hasApiSession = await DriverApiClient.instance.hasSession;
    final driverName = prefs.getString('driverName');
    final driverPhone = prefs.getString('driverPhone');
    final vehicleNumber = prefs.getString('vehicleNumber');
    final driverId = prefs.getString('driverId');

    setState(() {
      _seenIntro = prefs.getBool('seenIntro') ?? false;
      if (hasApiSession && driverName != null && driverPhone != null) {
        _driver = {
          'id': driverId ?? '',
          'name': driverName,
          'phone': driverPhone,
          'vehicle': vehicleNumber ?? '',
        };
      }
      _loading = false;
    });
  }

  Future<void> _completeIntro() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool('seenIntro', true);
    setState(() => _seenIntro = true);
  }

  Future<void> _login(Map<String, dynamic> driverData) async {
    final prefs = await SharedPreferences.getInstance();
    
    final String deviceId = DateTime.now().millisecondsSinceEpoch.toString() + Random().nextInt(10000).toString();
    await prefs.setString('deviceId', deviceId);

    try {
      await FirebaseFirestore.instance.collection('drivers').doc(driverData['id']).update({
        'currentDeviceId': deviceId,
      });
    } catch(e) {
      debugPrint('Error updating deviceId: $e');
    }

    await prefs.setString('driverName', driverData['name'] ?? '');
    await prefs.setString('driverPhone', driverData['phone'] ?? '');
    await prefs.setString('vehicleNumber', driverData['vehicle'] ?? '');
    await prefs.setString('driverId', driverData['id'] ?? '');
    setState(() => _driver = driverData);
  }

  Future<void> _logout() async {
    await DriverApiClient.instance.logout();
    final prefs = await SharedPreferences.getInstance();
    await prefs.remove('driverName');
    await prefs.remove('driverPhone');
    await prefs.remove('vehicleNumber');
    await prefs.remove('driverId');
    await prefs.remove('deviceId');
    await prefs.setBool('trackingEnabled', false);
    setState(() => _driver = null);
  }

  @override
  Widget build(BuildContext context) {
    if (_loading) {
      return const Scaffold(
        body: Center(
          child: CircularProgressIndicator(color: Color(0xFF0056D2)),
        ),
      );
    }

    if (!_seenIntro) {
      return IntroScreen(onFinished: _completeIntro);
    }

    if (_driver == null) {
      return LoginScreen(onLogin: _login);
    }

    return DriverShell(driver: _driver!, onLogout: _logout);
  }
}

// -------------------------------------------------------------
// INTRO SCREEN
// -------------------------------------------------------------
class IntroScreen extends StatefulWidget {
  const IntroScreen({super.key, required this.onFinished});
  final VoidCallback onFinished;

  @override
  State<IntroScreen> createState() => _IntroScreenState();
}

class _IntroScreenState extends State<IntroScreen> {
  final PageController _controller = PageController();
  int _index = 0;

  static const _slides = [
    IntroSlideData(
      icon: Icons.local_shipping,
      title: 'Live Trip Control',
      body:
          'View assigned trips, loading point, unloading point, LR number, and status from one mobile dashboard.',
      color: Color(0xFF0056D2),
    ),
    IntroSlideData(
      icon: Icons.my_location,
      title: '24 Hour Tracking',
      body:
          'Keep driver location available for dispatch and admin follow-up while duty tracking is enabled.',
      color: Color(0xFF10B981),
    ),
    IntroSlideData(
      icon: Icons.receipt_long,
      title: 'Expenses & Earnings',
      body:
          'Submit petrol, toll, food, and trip expenses, then check commission and payable amount clearly.',
      color: Color(0xFFF59E0B),
    ),
  ];

  void _next() {
    if (_index == _slides.length - 1) {
      widget.onFinished();
      return;
    }
    _controller.nextPage(
      duration: const Duration(milliseconds: 250),
      curve: Curves.easeOut,
    );
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: Colors.white,
      body: SafeArea(
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 24.0, vertical: 16.0),
          child: Column(
            children: [
              Align(
                alignment: Alignment.centerRight,
                child: TextButton(
                  onPressed: widget.onFinished,
                  child: const Text(
                    'Skip',
                    style: TextStyle(
                      color: Color(0xFF64748B),
                      fontWeight: FontWeight.bold,
                    ),
                  ),
                ),
              ),
              Expanded(
                child: PageView.builder(
                  controller: _controller,
                  itemCount: _slides.length,
                  onPageChanged: (value) => setState(() => _index = value),
                  itemBuilder: (context, index) {
                    final slide = _slides[index];
                    return Column(
                      mainAxisAlignment: MainAxisAlignment.center,
                      children: [
                        Container(
                          width: 140,
                          height: 140,
                          decoration: BoxDecoration(
                            color: slide.color.withValues(alpha: 0.1),
                            shape: BoxShape.circle,
                          ),
                          child: Icon(slide.icon, size: 64, color: slide.color),
                        ),
                        const SizedBox(height: 40),
                        Text(
                          slide.title,
                          textAlign: TextAlign.center,
                          style: const TextStyle(
                            fontSize: 28,
                            fontWeight: FontWeight.w900,
                            color: Color(0xFF0F172A),
                            height: 1.2,
                          ),
                        ),
                        const SizedBox(height: 16),
                        Text(
                          slide.body,
                          textAlign: TextAlign.center,
                          style: const TextStyle(
                            color: Color(0xFF64748B),
                            fontSize: 16,
                            height: 1.5,
                          ),
                        ),
                      ],
                    );
                  },
                ),
              ),
              Row(
                mainAxisAlignment: MainAxisAlignment.center,
                children: List.generate(
                  _slides.length,
                  (dot) => AnimatedContainer(
                    duration: const Duration(milliseconds: 200),
                    width: dot == _index ? 28 : 8,
                    height: 8,
                    margin: const EdgeInsets.symmetric(horizontal: 4),
                    decoration: BoxDecoration(
                      borderRadius: BorderRadius.circular(99),
                      color: dot == _index
                          ? _slides[_index].color
                          : const Color(0xFFE2E8F0),
                    ),
                  ),
                ),
              ),
              const SizedBox(height: 32),
              SizedBox(
                width: double.infinity,
                height: 56,
                child: FilledButton.icon(
                  onPressed: _next,
                  style: FilledButton.styleFrom(
                    backgroundColor: _slides[_index].color,
                    shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(12),
                    ),
                  ),
                  icon: Icon(
                    _index == _slides.length - 1
                        ? Icons.login
                        : Icons.arrow_forward,
                  ),
                  label: Text(
                    _index == _slides.length - 1
                        ? 'Go to Driver Login'
                        : 'Next',
                    style: const TextStyle(
                      fontWeight: FontWeight.bold,
                      fontSize: 16,
                    ),
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class IntroSlideData {
  const IntroSlideData({
    required this.icon,
    required this.title,
    required this.body,
    required this.color,
  });

  final IconData icon;
  final String title;
  final String body;
  final Color color;
}

// -------------------------------------------------------------
// LOGIN SCREEN
// -------------------------------------------------------------
class LoginScreen extends StatefulWidget {
  const LoginScreen({super.key, required this.onLogin});
  final ValueChanged<Map<String, dynamic>> onLogin;

  @override
  State<LoginScreen> createState() => _LoginScreenState();
}

class _LoginScreenState extends State<LoginScreen> {
  final _formKey = GlobalKey<FormState>();
  final _loginIdController = TextEditingController();
  final _passwordController = TextEditingController();
  bool _loading = false;
  String? _errorMessage;

  @override
  void dispose() {
    _loginIdController.dispose();
    _passwordController.dispose();
    super.dispose();
  }

  Future<void> _submit() async {
    if (!_formKey.currentState!.validate()) return;
    setState(() {
      _loading = true;
      _errorMessage = null;
    });

    try {
      final safeLoginId = _loginIdController.text.trim();
      final password = _passwordController.text.trim();

      final driverData = await DriverApiClient.instance.login(
        safeLoginId,
        password,
      );

      widget.onLogin({
        'id': driverData['driverId'] ?? '',
        'name': driverData['name'] ?? '',
        'phone': driverData['phone'] ?? '',
        'vehicle': driverData['vehicle'] ?? '',
      });
    } catch (e) {
      setState(() {
        _errorMessage = e.toString().replaceAll('Exception: ', '');
      });
    } finally {
      setState(() {
        _loading = false;
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: Colors.white,
      body: SafeArea(
        child: SingleChildScrollView(
          padding: const EdgeInsets.symmetric(horizontal: 24.0, vertical: 32.0),
          child: Form(
            key: _formKey,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const SizedBox(height: 20),
                const Row(
                  children: [
                    Icon(
                      Icons.local_shipping,
                      color: Color(0xFF0056D2),
                      size: 36,
                    ),
                    SizedBox(width: 8),
                    Text(
                      'Veerashaiva Express',
                      style: TextStyle(
                        fontSize: 24,
                        fontWeight: FontWeight.bold,
                        color: Color(0xFF0056D2),
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 32),
                const Text(
                  'Driver Sign In',
                  style: TextStyle(
                    fontSize: 32,
                    fontWeight: FontWeight.w900,
                    color: Color(0xFF0F172A),
                  ),
                ),
                const SizedBox(height: 8),
                const Text(
                  'Enter your driver user ID (registered phone or login ID) and password to sync your trips.',
                  style: TextStyle(color: Color(0xFF64748B), height: 1.4),
                ),
                const SizedBox(height: 32),
                if (_errorMessage != null) ...[
                  Container(
                    width: double.infinity,
                    padding: const EdgeInsets.all(12),
                    decoration: BoxDecoration(
                      color: const Color(0xFFFEE2E2),
                      borderRadius: BorderRadius.circular(8),
                      border: Border.all(color: const Color(0xFFFCA5A5)),
                    ),
                    child: Text(
                      _errorMessage!,
                      style: const TextStyle(
                        color: Color(0xFF991B1B),
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ),
                  const SizedBox(height: 20),
                ],
                TextFormField(
                  controller: _loginIdController,
                  validator: (val) => val == null || val.isEmpty
                      ? 'Please enter User ID'
                      : null,
                  decoration: InputDecoration(
                    labelText: 'Driver User ID / Phone',
                    prefixIcon: const Icon(Icons.person_outline),
                    border: OutlineInputBorder(
                      borderRadius: BorderRadius.circular(12),
                    ),
                    filled: true,
                    fillColor: const Color(0xFFF8FAFC),
                  ),
                ),
                const SizedBox(height: 18),
                TextFormField(
                  controller: _passwordController,
                  obscureText: true,
                  validator: (val) => val == null || val.isEmpty
                      ? 'Please enter Password'
                      : null,
                  decoration: InputDecoration(
                    labelText: 'Password',
                    prefixIcon: const Icon(Icons.lock_outline),
                    border: OutlineInputBorder(
                      borderRadius: BorderRadius.circular(12),
                    ),
                    filled: true,
                    fillColor: const Color(0xFFF8FAFC),
                  ),
                ),
                const SizedBox(height: 32),
                SizedBox(
                  width: double.infinity,
                  height: 56,
                  child: FilledButton(
                    onPressed: _loading ? null : _submit,
                    style: FilledButton.styleFrom(
                      backgroundColor: const Color(0xFF0056D2),
                      shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(12),
                      ),
                    ),
                    child: _loading
                        ? const SizedBox(
                            width: 24,
                            height: 24,
                            child: CircularProgressIndicator(
                              color: Colors.white,
                              strokeWidth: 2.5,
                            ),
                          )
                        : const Text(
                            'Secure Login',
                            style: TextStyle(
                              fontWeight: FontWeight.bold,
                              fontSize: 16,
                            ),
                          ),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

// -------------------------------------------------------------
// DART/FIREBASE DATA FLOW HELPERS
// -------------------------------------------------------------
class FirestoreData {
  static Stream<List<Map<String, dynamic>>> getBookingsStream(
    String driverName,
  ) {
    return FirebaseFirestore.instance.collection('bookings').snapshots().map((
      snap,
    ) {
      final list = snap.docs
          .map((doc) {
            final data = doc.data();
            data['id'] = doc.id;
            return data;
          })
          .where((data) {
            final d1 = data['driver']?.toString().trim();
            final d2 = data['driver2']?.toString().trim();
            return d1 == driverName || d2 == driverName;
          })
          .toList();

      list.sort((a, b) {
        final aTime = a['createdAt']?.toString() ?? '';
        final bTime = b['createdAt']?.toString() ?? '';
        return bTime.compareTo(aTime);
      });
      return list;
    });
  }

  static Stream<List<Map<String, dynamic>>> getTransactionsStream(
    String driverName,
  ) {
    return FirebaseFirestore.instance
        .collection('transactions')
        .snapshots()
        .map((snap) {
          final list = snap.docs
              .map((doc) {
                final data = doc.data();
                data['id'] = doc.id;
                return data;
              })
              .where((data) {
                final payee =
                    data['driverName']?.toString().trim() ??
                    data['payeeName']?.toString().trim() ??
                    data['payee']?.toString().trim() ??
                    '';
                return payee == driverName;
              })
              .toList();

          list.sort((a, b) {
            final aTime =
                a['date']?.toString() ?? a['createdAt']?.toString() ?? '';
            final bTime =
                b['date']?.toString() ?? b['createdAt']?.toString() ?? '';
            return bTime.compareTo(aTime);
          });
          return list;
        });
  }

  static Stream<List<Map<String, dynamic>>> getSubmissionsStream(
    String driverName,
  ) {
    return FirebaseFirestore.instance
        .collection('driver_submissions')
        .snapshots()
        .map((snap) {
          final list = snap.docs
              .map((doc) {
                final data = doc.data();
                data['id'] = doc.id;
                return data;
              })
              .where((data) {
                final payee =
                    data['driverName']?.toString().trim() ??
                    data['payeeName']?.toString().trim() ??
                    data['payee']?.toString().trim() ??
                    '';
                return payee == driverName;
              })
              .toList();

          list.sort((a, b) {
            final aTime = a['createdAt']?.toString() ?? '';
            final bTime = b['createdAt']?.toString() ?? '';
            return bTime.compareTo(aTime);
          });
          return list;
        });
  }

  static Stream<Map<String, dynamic>?> getDriverProfileStream(
    String driverName,
  ) {
    return FirebaseFirestore.instance
        .collection('drivers')
        .where('name', isEqualTo: driverName)
        .snapshots()
        .map((snap) {
          if (snap.docs.isEmpty) return null;
          final data = snap.docs.first.data();
          data['id'] = snap.docs.first.id;
          return data;
        });
  }

  static Stream<Map<String, dynamic>> getSystemSettingsStream() {
    return FirebaseFirestore.instance
        .collection('settings')
        .doc('company_profile')
        .snapshots()
        .map((snap) {
          final data = snap.data() ?? {};
          return {
            'driverBookingEnabled': data['driverBookingEnabled'] != false,
            'salaryPayoutDay': parseSalaryPayoutDay(data['salaryPayoutDay']),
          };
        });
  }

  static Map<String, double> calculateWallet(
    List<Map<String, dynamic>> transactions,
    List<Map<String, dynamic>> submissions,
  ) {
    double givenByAdmin = 0;
    double approvedSpent = 0;
    double pendingSpent = 0;

    for (var tx in transactions) {
      final category = tx['category'] ?? '';
      final amount = double.tryParse(tx['amount']?.toString() ?? '') ?? 0.0;
      final type = tx['type'] ?? '';

      if (category == 'Driver Advance') {
        givenByAdmin += amount;
      } else if (category != 'Driver Salary' &&
          !isDriverCommissionDeduction(tx['deductionSource']) &&
          type != 'IN' &&
          type != 'TRANSFER_IN') {
        approvedSpent += amount;
      }
    }

    for (var sub in submissions) {
      final amount = double.tryParse(sub['amount']?.toString() ?? '') ?? 0.0;
      final status = (sub['status'] ?? '').toString().toLowerCase();

      if (!isDriverCommissionDeduction(sub['deductionSource']) &&
          (status == 'pending approval' || status == 'pending')) {
        pendingSpent += amount;
      }
    }

    return {
      'given': givenByAdmin,
      'approved': approvedSpent,
      'pending': pendingSpent,
      'available': givenByAdmin - approvedSpent - pendingSpent,
    };
  }
}

// -------------------------------------------------------------
// MAIN DRIVER SHELL (BOTTOM NAV CONTAINER)
// -------------------------------------------------------------
class DriverShell extends StatefulWidget {
  const DriverShell({super.key, required this.driver, required this.onLogout});
  final Map<String, dynamic> driver;
  final VoidCallback onLogout;

  @override
  State<DriverShell> createState() => _DriverShellState();
}

class _DriverShellState extends State<DriverShell> {
  int _selectedIndex = 0;
  List<Map<String, dynamic>> _bookings = [];
  List<Map<String, dynamic>> _transactions = [];
  List<Map<String, dynamic>> _submissions = [];
  Map<String, dynamic>? _profile;
  Map<String, dynamic> _systemSettings = {
    'driverBookingEnabled': true,
    'salaryPayoutDay': 10,
  };

  StreamSubscription? _bookingsSub;
  StreamSubscription? _txSub;
  StreamSubscription? _subSub;
  StreamSubscription? _profileSub;
  StreamSubscription? _settingsSub;

  @override
  void initState() {
    super.initState();
    final driverName = widget.driver['name'] ?? '';

    _bookingsSub = FirestoreData.getBookingsStream(driverName).listen((data) {
      if (mounted) setState(() => _bookings = data);
    });

    _txSub = FirestoreData.getTransactionsStream(driverName).listen((data) {
      if (mounted) setState(() => _transactions = data);
    });

    _subSub = FirestoreData.getSubmissionsStream(driverName).listen((data) {
      if (mounted) setState(() => _submissions = data);
    });

    _profileSub = FirestoreData.getDriverProfileStream(driverName).listen((
      data,
    ) async {
      if (mounted) setState(() => _profile = data);
      
      if (data != null) {
        final prefs = await SharedPreferences.getInstance();
        final localDeviceId = prefs.getString('deviceId');
        final currentDeviceId = data['currentDeviceId'];
        if (localDeviceId != null && currentDeviceId != null && localDeviceId != currentDeviceId) {
          debugPrint('Device ID mismatch! Logging out.');
          widget.onLogout();
        }
      }
    });

    _settingsSub = FirestoreData.getSystemSettingsStream().listen((data) {
      if (mounted) setState(() => _systemSettings = data);
    });

    _clearStaleTrackingState();
  }

  Future<void> _clearStaleTrackingState() async {
    // Disabled intentionally. Tracking start is handled by auto-start feature.
  }

  @override
  void dispose() {
    _bookingsSub?.cancel();
    _txSub?.cancel();
    _subSub?.cancel();
    _profileSub?.cancel();
    _settingsSub?.cancel();
    super.dispose();
  }

  Map<String, dynamic>? get _activeTrip {
    try {
      return _bookings.firstWhere(
        (trip) => trip['status'] != 'Booking Completed',
      );
    } catch (_) {
      return null;
    }
  }

  @override
  Widget build(BuildContext context) {
    final wallet = FirestoreData.calculateWallet(_transactions, _submissions);

    final pages = [
      DashboardScreen(
        driver: widget.driver,
        bookings: _bookings,
        activeTrip: _activeTrip,
        wallet: wallet,
        systemSettings: _systemSettings,
        onTabSelect: (idx) => setState(() => _selectedIndex = idx),
      ),
      ExpensesScreen(
        wallet: wallet,
        transactions: _transactions,
        submissions: _submissions,
        activeTrip: _activeTrip,
      ),
      // Custom FAB handles TRIP Details Screen
      TripDetailsScreen(trip: _activeTrip, embedded: true),
      EarningsScreen(
        driverId: widget.driver['id']?.toString() ?? '',
        bookings: _bookings,
        transactions: _transactions,
        submissions: _submissions,
        profile: _profile,
        systemSettings: _systemSettings,
      ),
      ProfileScreen(driver: widget.driver, onLogout: widget.onLogout),
    ];

    return Scaffold(
      body: IndexedStack(index: _selectedIndex, children: pages),
      bottomNavigationBar: Container(
        height: 72,
        decoration: BoxDecoration(
          color: Colors.white,
          border: Border(
            top: BorderSide(color: Colors.grey.withValues(alpha: 0.2), width: 1),
          ),
          boxShadow: [
            BoxShadow(
              color: Colors.black.withValues(alpha: 0.04),
              blurRadius: 10,
              offset: const Offset(0, -2),
            ),
          ],
        ),
        child: Row(
          mainAxisAlignment: MainAxisAlignment.spaceAround,
          children: [
            _buildNavItem(0, Icons.home_outlined, Icons.home, 'Home'),
            _buildNavItem(
              1,
              Icons.receipt_long_outlined,
              Icons.receipt_long,
              'Expenses',
            ),
            _buildCenterFab(),
            _buildNavItem(
              3,
              Icons.payments_outlined,
              Icons.payments,
              'Earnings',
            ),
            _buildNavItem(4, Icons.person_outline, Icons.person, 'Profile'),
          ],
        ),
      ),
    );
  }

  Widget _buildNavItem(
    int index,
    IconData outlineIcon,
    IconData solidIcon,
    String label,
  ) {
    final isSelected = _selectedIndex == index;
    return GestureDetector(
      onTap: () => setState(() => _selectedIndex = index),
      behavior: HitTestBehavior.opaque,
      child: SizedBox(
        width: 65,
        child: Column(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            Icon(
              isSelected ? solidIcon : outlineIcon,
              color: isSelected
                  ? const Color(0xFF0056D2)
                  : const Color(0xFF64748B),
              size: 26,
            ),
            const SizedBox(height: 4),
            Text(
              label,
              style: TextStyle(
                fontSize: 10,
                fontWeight: isSelected ? FontWeight.w900 : FontWeight.w500,
                color: isSelected
                    ? const Color(0xFF0056D2)
                    : const Color(0xFF64748B),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildCenterFab() {
    return GestureDetector(
      onTap: () {
        setState(() => _selectedIndex = 2);
      },
      child: Transform.translate(
        offset: const Offset(0, -12),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Container(
              width: 58,
              height: 58,
              decoration: const BoxDecoration(
                color: Color(0xFF0056D2),
                shape: BoxShape.circle,
                boxShadow: [
                  BoxShadow(
                    color: Color(0x600056D2),
                    blurRadius: 12,
                    offset: Offset(0, 4),
                  ),
                ],
              ),
              child: const Icon(
                Icons.local_shipping,
                color: Colors.white,
                size: 30,
              ),
            ),
            const SizedBox(height: 2),
            const Text(
              'TRIP',
              style: TextStyle(
                fontSize: 10,
                fontWeight: FontWeight.w900,
                color: Color(0xFF0056D2),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

// -------------------------------------------------------------
// 1. HOME SCREEN (DASHBOARD)
// -------------------------------------------------------------
class DashboardScreen extends StatefulWidget {
  const DashboardScreen({
    super.key,
    required this.driver,
    required this.bookings,
    required this.activeTrip,
    required this.wallet,
    required this.systemSettings,
    required this.onTabSelect,
  });

  final Map<String, dynamic> driver;
  final List<Map<String, dynamic>> bookings;
  final Map<String, dynamic>? activeTrip;
  final Map<String, double> wallet;
  final Map<String, dynamic> systemSettings;
  final ValueChanged<int> onTabSelect;

  @override
  State<DashboardScreen> createState() => _DashboardScreenState();
}

class _DashboardScreenState extends State<DashboardScreen> {
  bool _tracking = false;
  String _trackingMessage = 'Background tracking not started';
  final FlutterBackgroundService _service = FlutterBackgroundService();

  @override
  void initState() {
    super.initState();
    _checkTrackingStatus();
  }

  Future<void> _checkTrackingStatus() async {
    final prefs = await SharedPreferences.getInstance();
    bool explicitlyDisabled = prefs.getBool('trackingExplicitlyDisabled') ?? false;
    bool isRunning = await FlutterBackgroundService().isRunning();

    if (!explicitlyDisabled && !isRunning) {
      await _toggleTracking(); 
    } else {
      if (mounted) {
        setState(() {
          _tracking = isRunning;
          _trackingMessage = isRunning ? 'Tracking active in background' : 'Background tracking not started';
        });
      }
    }
  }

  Future<void> _toggleTracking() async {
    if (_tracking) {
      _service.invoke('stopTracking');
      final prefs = await SharedPreferences.getInstance();
      await prefs.setBool('trackingEnabled', false);
      await prefs.setBool('trackingExplicitlyDisabled', true);
      setState(() {
        _tracking = false;
        _trackingMessage = 'Background tracking stopped';
      });
      return;
    }

    final hasPerm = await _requestLocationPermissions();
    if (!hasPerm) {
      setState(() {
        _trackingMessage = 'Allow Always location permission to track 24 hours';
      });
      return;
    }

    try {
      await initializeTrackingService();
      await _service.startService();
      final prefs = await SharedPreferences.getInstance();
      await prefs.setBool('trackingEnabled', true);
      await prefs.setBool('trackingExplicitlyDisabled', false);
      setState(() {
        _tracking = true;
        _trackingMessage = 'Tracking active in background';
      });
    } catch (e) {
      debugPrint('Error starting tracking service: $e');
      final prefs = await SharedPreferences.getInstance();
      await prefs.setBool('trackingEnabled', false);
      setState(() {
        _tracking = false;
        _trackingMessage =
            'Tracking could not start. Check location permission.';
      });
    }
  }

  Future<bool> _requestLocationPermissions() async {
    return requestBackgroundLocationPermission();
  }

  String _formatCurrency(double val) {
    return '₹${val.toStringAsFixed(0).replaceAllMapped(RegExp(r'(\d{1,3})(?=(\d{3})+(?!\d))'), (Match m) => '${m[1]},')}';
  }

  @override
  Widget build(BuildContext context) {
    final available = widget.wallet['available'] ?? 0.0;
    final given = widget.wallet['given'] ?? 0.0;
    final approved = widget.wallet['approved'] ?? 0.0;
    final pending = widget.wallet['pending'] ?? 0.0;
    final driverBookingEnabled =
        widget.systemSettings['driverBookingEnabled'] != false;

    return Scaffold(
      body: SingleChildScrollView(
        child: Column(
          children: [
            // Header Curved Panel
            Container(
              width: double.infinity,
              padding: const EdgeInsets.fromLTRB(20, 52, 20, 32),
              decoration: const BoxDecoration(
                color: Color(0xFF0056D2),
                borderRadius: BorderRadius.only(
                  bottomLeft: Radius.circular(32),
                  bottomRight: Radius.circular(32),
                ),
              ),
              child: Column(
                children: [
                  Row(
                    mainAxisAlignment: MainAxisAlignment.spaceBetween,
                    children: [
                      Row(
                        children: [
                          Container(
                            padding: const EdgeInsets.all(2),
                            decoration: const BoxDecoration(
                              color: Colors.white,
                              shape: BoxShape.circle,
                            ),
                            child: const CircleAvatar(
                              radius: 24,
                              backgroundImage: NetworkImage(
                                'https://images.unsplash.com/photo-1534528741775-53994a69daeb?w=150',
                              ),
                            ),
                          ),
                          const SizedBox(width: 12),
                          Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Row(
                                children: [
                                  const Text(
                                    'Welcome Back, ',
                                    style: TextStyle(
                                      color: Colors.white70,
                                      fontSize: 13,
                                    ),
                                  ),
                                  Container(
                                    padding: const EdgeInsets.symmetric(
                                      horizontal: 6,
                                      vertical: 2,
                                    ),
                                    decoration: BoxDecoration(
                                      color: const Color(0xFF10B981),
                                      borderRadius: BorderRadius.circular(4),
                                    ),
                                    child: const Text(
                                      'Online',
                                      style: TextStyle(
                                        color: Colors.white,
                                        fontSize: 8,
                                        fontWeight: FontWeight.bold,
                                      ),
                                    ),
                                  ),
                                ],
                              ),
                              Text(
                                widget.driver['name'] ?? 'Sangamesh',
                                style: const TextStyle(
                                  color: Colors.white,
                                  fontSize: 18,
                                  fontWeight: FontWeight.w900,
                                ),
                              ),
                            ],
                          ),
                        ],
                      ),
                      Row(
                        children: [
                          Container(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 10,
                              vertical: 5,
                            ),
                            decoration: BoxDecoration(
                              color: Colors.white.withValues(alpha: 0.15),
                              borderRadius: BorderRadius.circular(20),
                              border: Border.all(color: Colors.white30),
                            ),
                            child: Row(
                              children: [
                                const Icon(
                                  Icons.local_shipping,
                                  color: Colors.white,
                                  size: 14,
                                ),
                                const SizedBox(width: 4),
                                Text(
                                  widget.driver['vehicle'] ?? 'KA20AD0743',
                                  style: const TextStyle(
                                    color: Colors.white,
                                    fontSize: 11,
                                    fontWeight: FontWeight.bold,
                                  ),
                                ),
                              ],
                            ),
                          ),
                          const SizedBox(width: 8),
                          IconButton(
                            onPressed: () {
                              Navigator.push(
                                context,
                                MaterialPageRoute(
                                  builder: (context) =>
                                      const NotificationsScreen(),
                                ),
                              );
                            },
                            icon: const Icon(
                              Icons.notifications_outlined,
                              color: Colors.white,
                            ),
                          ),
                        ],
                      ),
                    ],
                  ),
                ],
              ),
            ),

            Padding(
              padding: const EdgeInsets.all(16.0),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  // Active Trip Card
                  if (widget.activeTrip != null) ...[
                    GestureDetector(
                      onTap: () {
                        Navigator.push(
                          context,
                          MaterialPageRoute(
                            builder: (context) =>
                                TripDetailsScreen(trip: widget.activeTrip!),
                          ),
                        );
                      },
                      child: Container(
                        padding: const EdgeInsets.all(16),
                        decoration: BoxDecoration(
                          color: Colors.white,
                          borderRadius: BorderRadius.circular(16),
                          boxShadow: [
                            BoxShadow(
                              color: Colors.black.withValues(alpha: 0.04),
                              blurRadius: 16,
                              offset: const Offset(0, 4),
                            ),
                          ],
                        ),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Row(
                              mainAxisAlignment: MainAxisAlignment.spaceBetween,
                              children: [
                                Column(
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  children: [
                                    const Text(
                                      'CURRENT TRIP',
                                      style: TextStyle(
                                        color: Color(0xFF64748B),
                                        fontSize: 10,
                                        fontWeight: FontWeight.bold,
                                        letterSpacing: 1,
                                      ),
                                    ),
                                    Text(
                                      '#${widget.activeTrip!['trackingId']}',
                                      style: const TextStyle(
                                        fontSize: 18,
                                        fontWeight: FontWeight.w900,
                                        color: Color(0xFF0F172A),
                                      ),
                                    ),
                                  ],
                                ),
                                Container(
                                  padding: const EdgeInsets.symmetric(
                                    horizontal: 12,
                                    vertical: 6,
                                  ),
                                  decoration: BoxDecoration(
                                    color: const Color(0xFFEFF6FF),
                                    borderRadius: BorderRadius.circular(20),
                                  ),
                                  child: Text(
                                    widget.activeTrip!['status'] ??
                                        'In Transit',
                                    style: const TextStyle(
                                      color: Color(0xFF0056D2),
                                      fontSize: 11,
                                      fontWeight: FontWeight.bold,
                                    ),
                                  ),
                                ),
                              ],
                            ),
                            const Divider(height: 24, color: Color(0xFFF1F5F9)),
                            Row(
                              children: [
                                Column(
                                  children: [
                                    const Icon(
                                      Icons.radio_button_checked,
                                      color: Color(0xFF0056D2),
                                      size: 20,
                                    ),
                                    Container(
                                      width: 2,
                                      height: 24,
                                      color: const Color(0xFFE2E8F0),
                                    ),
                                    const Icon(
                                      Icons.location_on,
                                      color: Color(0xFF10B981),
                                      size: 20,
                                    ),
                                  ],
                                ),
                                const SizedBox(width: 12),
                                Expanded(
                                  child: Column(
                                    crossAxisAlignment:
                                        CrossAxisAlignment.start,
                                    children: [
                                      Text(
                                        widget.activeTrip!['from'] ??
                                            'Kolkata, WB',
                                        style: const TextStyle(
                                          fontWeight: FontWeight.bold,
                                          color: Color(0xFF334155),
                                        ),
                                      ),
                                      const SizedBox(height: 20),
                                      Text(
                                        widget.activeTrip!['to'] ??
                                            'Anantapur, AP',
                                        style: const TextStyle(
                                          fontWeight: FontWeight.bold,
                                          color: Color(0xFF334155),
                                        ),
                                      ),
                                    ],
                                  ),
                                ),
                              ],
                            ),
                            const Divider(height: 24, color: Color(0xFFF1F5F9)),
                            Row(
                              mainAxisAlignment: MainAxisAlignment.spaceBetween,
                              children: [
                                Column(
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  children: [
                                    const Text(
                                      'LR Number',
                                      style: TextStyle(
                                        color: Color(0xFF64748B),
                                        fontSize: 10,
                                      ),
                                    ),
                                    Text(
                                      widget.activeTrip!['lrNumber'] ?? 'N/A',
                                      style: const TextStyle(
                                        fontWeight: FontWeight.bold,
                                        fontSize: 13,
                                      ),
                                    ),
                                  ],
                                ),
                                Column(
                                  crossAxisAlignment: CrossAxisAlignment.end,
                                  children: [
                                    const Text(
                                      'Freight',
                                      style: TextStyle(
                                        color: Color(0xFF64748B),
                                        fontSize: 10,
                                      ),
                                    ),
                                    Text(
                                      _formatCurrency(
                                        double.tryParse(
                                              widget.activeTrip!['freight']
                                                      ?.toString() ??
                                                  '',
                                            ) ??
                                            0.0,
                                      ),
                                      style: const TextStyle(
                                        fontWeight: FontWeight.bold,
                                        fontSize: 13,
                                        color: Color(0xFF10B981),
                                      ),
                                    ),
                                  ],
                                ),
                              ],
                            ),
                          ],
                        ),
                      ),
                    ),
                  ] else ...[
                    Container(
                      width: double.infinity,
                      padding: const EdgeInsets.all(24),
                      decoration: BoxDecoration(
                        color: Colors.white,
                        borderRadius: BorderRadius.circular(16),
                        border: Border.all(color: const Color(0xFFE2E8F0)),
                      ),
                      child: const Column(
                        children: [
                          Icon(
                            Icons.check_circle_outline,
                            color: Color(0xFF10B981),
                            size: 48,
                          ),
                          SizedBox(height: 12),
                          Text(
                            'No Active Trips Assigned',
                            style: TextStyle(
                              fontWeight: FontWeight.bold,
                              fontSize: 16,
                            ),
                          ),
                          SizedBox(height: 4),
                          Text(
                            'You will see trip details here once assigned.',
                            style: TextStyle(
                              color: Color(0xFF64748B),
                              fontSize: 12,
                            ),
                          ),
                        ],
                      ),
                    ),
                  ],

                  const SizedBox(height: 20),

                  // Expense Advance Widget
                  Container(
                    width: double.infinity,
                    padding: const EdgeInsets.all(18),
                    decoration: BoxDecoration(
                      gradient: const LinearGradient(
                        colors: [Color(0xFF0056D2), Color(0xFF0EA5E9)],
                        begin: Alignment.topLeft,
                        end: Alignment.bottomRight,
                      ),
                      borderRadius: BorderRadius.circular(16),
                      boxShadow: [
                        BoxShadow(
                          color: const Color(0xFF0056D2).withValues(alpha: 0.2),
                          blurRadius: 16,
                          offset: const Offset(0, 6),
                        ),
                      ],
                    ),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Row(
                          mainAxisAlignment: MainAxisAlignment.spaceBetween,
                          children: [
                            const Text(
                              'EXPENSE ADVANCE',
                              style: TextStyle(
                                color: Colors.white70,
                                fontSize: 11,
                                fontWeight: FontWeight.bold,
                                letterSpacing: 1,
                              ),
                            ),
                            GestureDetector(
                              onTap: () => widget.onTabSelect(1),
                              child: const Text(
                                'View All',
                                style: TextStyle(
                                  color: Colors.white,
                                  fontSize: 12,
                                  fontWeight: FontWeight.bold,
                                  decoration: TextDecoration.underline,
                                ),
                              ),
                            ),
                          ],
                        ),
                        const SizedBox(height: 8),
                        Text(
                          _formatCurrency(available),
                          style: const TextStyle(
                            color: Colors.white,
                            fontSize: 32,
                            fontWeight: FontWeight.w900,
                          ),
                        ),
                        const SizedBox(height: 16),
                        Row(
                          mainAxisAlignment: MainAxisAlignment.spaceBetween,
                          children: [
                            _buildWalletStat('Given', _formatCurrency(given)),
                            _buildWalletStat(
                              'Approved',
                              _formatCurrency(approved),
                            ),
                            _buildWalletStat(
                              'Pending',
                              _formatCurrency(pending),
                            ),
                          ],
                        ),
                      ],
                    ),
                  ),

                  const SizedBox(height: 24),

                  // Quick Actions Grid (Updated: 2x3 Grid with checklist features)
                  const Text(
                    'Quick Actions',
                    style: TextStyle(
                      fontSize: 16,
                      fontWeight: FontWeight.bold,
                      color: Color(0xFF0F172A),
                    ),
                  ),
                  const SizedBox(height: 12),
                  GridView.count(
                    crossAxisCount: 4,
                    shrinkWrap: true,
                    physics: const NeverScrollableScrollPhysics(),
                    crossAxisSpacing: 10,
                    mainAxisSpacing: 12,
                    childAspectRatio: 0.85,
                    children: [
                      if (driverBookingEnabled)
                        _buildQuickActionButton(
                          context,
                          Icons.add_road_outlined,
                          'New Booking',
                          Colors.green,
                          () {
                            Navigator.push(
                              context,
                              MaterialPageRoute(
                                builder: (context) => DriverCreateBookingScreen(
                                  driver: widget.driver,
                                  bookingEnabled: driverBookingEnabled,
                                ),
                              ),
                            );
                          },
                        ),
                      _buildQuickActionButton(
                        context,
                        Icons.sync_alt,
                        'Update Status',
                        Colors.blue,
                        () {
                          if (widget.activeTrip == null) {
                            ScaffoldMessenger.of(context).showSnackBar(
                              const SnackBar(content: Text('No active trip.')),
                            );
                            return;
                          }
                          Navigator.push(
                            context,
                            MaterialPageRoute(
                              builder: (context) =>
                                  UpdateStatusScreen(trip: widget.activeTrip!),
                            ),
                          );
                        },
                      ),
                      _buildQuickActionButton(
                        context,
                        Icons.add_card,
                        'Add Expense',
                        Colors.orange,
                        () {
                          if (widget.activeTrip == null) {
                            ScaffoldMessenger.of(context).showSnackBar(
                              const SnackBar(content: Text('No active trip.')),
                            );
                            return;
                          }
                          Navigator.push(
                            context,
                            MaterialPageRoute(
                              builder: (context) =>
                                  AddExpenseScreen(trip: widget.activeTrip!),
                            ),
                          );
                        },
                      ),
                      _buildQuickActionButton(
                        context,
                        Icons.map_outlined,
                        'View Route',
                        Colors.teal,
                        () {
                          if (widget.activeTrip == null) {
                            ScaffoldMessenger.of(context).showSnackBar(
                              const SnackBar(content: Text('No active trip.')),
                            );
                            return;
                          }
                          Navigator.push(
                            context,
                            MaterialPageRoute(
                              builder: (context) =>
                                  TripTrackingScreen(trip: widget.activeTrip!),
                            ),
                          );
                        },
                      ),
                      _buildQuickActionButton(
                        context,
                        Icons.cloud_upload_outlined,
                        'Upload POD',
                        Colors.purple,
                        () {
                          if (widget.activeTrip == null) {
                            ScaffoldMessenger.of(context).showSnackBar(
                              const SnackBar(content: Text('No active trip.')),
                            );
                            return;
                          }
                          showPODUploadSheet(context, widget.activeTrip!);
                        },
                      ),
                      _buildQuickActionButton(
                        context,
                        Icons.build_outlined,
                        'Repairs Log',
                        Colors.indigo,
                        () {
                          if (widget.activeTrip == null) {
                            ScaffoldMessenger.of(context).showSnackBar(
                              const SnackBar(content: Text('No active trip.')),
                            );
                            return;
                          }
                          showServiceRequestSheet(context, widget.activeTrip!);
                        },
                      ),
                      _buildQuickActionButton(
                        context,
                        Icons.emergency_share,
                        'SOS Emergency',
                        Colors.red,
                        () => showSOSSheet(context),
                      ),
                      _buildQuickActionButton(
                        context,
                        Icons.history_edu,
                        'My Trips',
                        Colors.blueGrey,
                        () {
                          Navigator.push(
                            context,
                            MaterialPageRoute(
                              builder: (context) =>
                                  MyTripsScreen(bookings: widget.bookings),
                            ),
                          );
                        },
                      ),
                      _buildQuickActionButton(
                        context,
                        Icons.help_center_outlined,
                        'Help Desk',
                        Colors.green,
                        () {
                          ScaffoldMessenger.of(context).showSnackBar(
                            const SnackBar(
                              content: Text('Contacting support hotline...'),
                            ),
                          );
                        },
                      ),
                    ],
                  ),

                  const SizedBox(height: 20),

                  // Tracking Switch Card
                  Container(
                    padding: const EdgeInsets.all(16),
                    decoration: BoxDecoration(
                      color: Colors.white,
                      borderRadius: BorderRadius.circular(16),
                      border: Border.all(color: const Color(0xFFE2E8F0)),
                    ),
                    child: Row(
                      children: [
                        Container(
                          width: 48,
                          height: 48,
                          decoration: BoxDecoration(
                            color: _tracking
                                ? const Color(0xFFDCFCE7)
                                : const Color(0xFFFEF3C7),
                            shape: BoxShape.circle,
                          ),
                          child: Icon(
                            _tracking
                                ? Icons.my_location
                                : Icons.location_searching,
                            color: _tracking
                                ? const Color(0xFF166534)
                                : const Color(0xFFB45309),
                          ),
                        ),
                        const SizedBox(width: 14),
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              const Text(
                                '24 Hours Driver Tracking',
                                style: TextStyle(
                                  fontWeight: FontWeight.bold,
                                  fontSize: 14,
                                  color: Color(0xFF0F172A),
                                ),
                              ),
                              const SizedBox(height: 2),
                              Text(
                                _trackingMessage,
                                style: const TextStyle(
                                  color: Color(0xFF64748B),
                                  fontSize: 11,
                                ),
                              ),
                            ],
                          ),
                        ),
                        Switch(
                          value: _tracking,
                          onChanged: (_) => _toggleTracking(),
                          activeThumbColor: const Color(0xFF0056D2),
                        ),
                      ],
                    ),
                  ),
                  const SizedBox(height: 20),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildWalletStat(String label, String value) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          label,
          style: const TextStyle(color: Colors.white70, fontSize: 11),
        ),
        const SizedBox(height: 2),
        Text(
          value,
          style: const TextStyle(
            color: Colors.white,
            fontSize: 15,
            fontWeight: FontWeight.bold,
          ),
        ),
      ],
    );
  }

  Widget _buildQuickActionButton(
    BuildContext context,
    IconData icon,
    String label,
    Color color,
    VoidCallback onTap,
  ) {
    return GestureDetector(
      onTap: onTap,
      child: Column(
        children: [
          Container(
            width: 54,
            height: 54,
            decoration: BoxDecoration(
              color: color.withValues(alpha: 0.08),
              borderRadius: BorderRadius.circular(16),
              border: Border.all(color: color.withValues(alpha: 0.15)),
            ),
            child: Icon(icon, color: color, size: 24),
          ),
          const SizedBox(height: 6),
          Text(
            label,
            textAlign: TextAlign.center,
            style: const TextStyle(
              fontSize: 9,
              fontWeight: FontWeight.bold,
              color: Color(0xFF475569),
            ),
          ),
        ],
      ),
    );
  }
}

// -------------------------------------------------------------
// 2. TRIP DETAILS SCREEN
// -------------------------------------------------------------
class TripDetailsScreen extends StatelessWidget {
  const TripDetailsScreen({
    super.key,
    required this.trip,
    this.embedded = false,
  });
  final Map<String, dynamic>? trip;
  final bool embedded;

  String _formatCurrency(double val) {
    return '₹${val.toStringAsFixed(0).replaceAllMapped(RegExp(r'(\d{1,3})(?=(\d{3})+(?!\d))'), (Match m) => '${m[1]},')}';
  }

  @override
  Widget build(BuildContext context) {
    if (trip == null) {
      return Scaffold(
        appBar: embedded ? null : AppBar(title: const Text('Trip Details')),
        body: const Center(
          child: Padding(
            padding: EdgeInsets.all(24.0),
            child: Column(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                Icon(Icons.local_shipping, size: 64, color: Colors.grey),
                SizedBox(height: 16),
                Text(
                  'No Active Trip Found',
                  style: TextStyle(fontSize: 18, fontWeight: FontWeight.bold),
                ),
                SizedBox(height: 4),
                Text(
                  'You currently do not have any active shipments assigned to your driver dashboard.',
                  textAlign: TextAlign.center,
                  style: TextStyle(color: Colors.grey),
                ),
              ],
            ),
          ),
        ),
      );
    }

    final double freight =
        double.tryParse(trip!['freight']?.toString() ?? '') ?? 0.0;
    final currentStatus = trip!['status'] ?? 'Pending';

    // Horizontal Stepper Map
    final statuses = [
      'Moving Towards Load',
      'Loading',
      'In Transit',
      'Reached Destination',
      'Unloading',
      'Delivered',
    ];
    final currentIndex = statuses.indexOf(currentStatus);

    Widget content = SingleChildScrollView(
      padding: const EdgeInsets.all(16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          // Basic Info
          Container(
            padding: const EdgeInsets.all(16),
            decoration: BoxDecoration(
              color: Colors.white,
              borderRadius: BorderRadius.circular(16),
              boxShadow: [
                BoxShadow(
                  color: Colors.black.withValues(alpha: 0.02),
                  blurRadius: 10,
                ),
              ],
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  mainAxisAlignment: MainAxisAlignment.spaceBetween,
                  children: [
                    Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          'Trip ID',
                          style: TextStyle(
                            color: Colors.grey[600],
                            fontSize: 11,
                          ),
                        ),
                        Text(
                          '#${trip!['trackingId']}',
                          style: const TextStyle(
                            fontWeight: FontWeight.w900,
                            fontSize: 22,
                          ),
                        ),
                      ],
                    ),
                    Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 12,
                        vertical: 6,
                      ),
                      decoration: BoxDecoration(
                        color: const Color(0xFFEFF6FF),
                        borderRadius: BorderRadius.circular(20),
                      ),
                      child: Text(
                        currentStatus,
                        style: const TextStyle(
                          color: Color(0xFF0056D2),
                          fontWeight: FontWeight.bold,
                          fontSize: 12,
                        ),
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 4),
                Text(
                  'Date: ${trip!['loadingDate'] ?? '28 May 2026'}',
                  style: TextStyle(color: Colors.grey[600], fontSize: 12),
                ),
                const Divider(height: 24),

                // Loading Point
                _buildRoutePoint(
                  Icons.circle,
                  const Color(0xFFF97316),
                  'Loading Point',
                  trip!['from'] ?? 'Kolkata, WB, India',
                  'Loading Point Date: 28 May 2026',
                ),
                const Padding(
                  padding: EdgeInsets.only(left: 8.0),
                  child: SizedBox(
                    height: 16,
                    child: VerticalDivider(
                      thickness: 1.5,
                      color: Color(0xFFE2E8F0),
                    ),
                  ),
                ),
                _buildRoutePoint(
                  Icons.location_on,
                  const Color(0xFF10B981),
                  'Unloading Point',
                  trip!['to'] ?? 'Anantapur, AP, India',
                  'Expected Unloading: 02 June 2026',
                ),
              ],
            ),
          ),
          const SizedBox(height: 16),

          // Metadata Grid
          Container(
            padding: const EdgeInsets.all(16),
            decoration: BoxDecoration(
              color: Colors.white,
              borderRadius: BorderRadius.circular(16),
              boxShadow: [
                BoxShadow(
                  color: Colors.black.withValues(alpha: 0.02),
                  blurRadius: 10,
                ),
              ],
            ),
            child: GridView.count(
              crossAxisCount: 2,
              shrinkWrap: true,
              physics: const NeverScrollableScrollPhysics(),
              childAspectRatio: 2.2,
              crossAxisSpacing: 12,
              mainAxisSpacing: 12,
              children: [
                _buildGridTile(
                  'Freight Amount',
                  _formatCurrency(freight),
                  Colors.green,
                ),
                _buildGridTile(
                  'Vehicle',
                  trip!['vehicle'] ?? 'KA20AD0743',
                  Colors.blue,
                ),
                _buildGridTile(
                  'LR Number',
                  trip!['lrNumber'] ?? 'KA20AD0743',
                  Colors.orange,
                ),
                _buildGridTile(
                  'Driver',
                  trip!['driver'] ?? 'Sangamesh',
                  Colors.purple,
                ),
              ],
            ),
          ),
          const SizedBox(height: 16),

          // Trip Progress Stepper
          Container(
            padding: const EdgeInsets.all(16),
            decoration: BoxDecoration(
              color: Colors.white,
              borderRadius: BorderRadius.circular(16),
              boxShadow: [
                BoxShadow(
                  color: Colors.black.withValues(alpha: 0.02),
                  blurRadius: 10,
                ),
              ],
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const Text(
                  'Trip Progress',
                  style: TextStyle(
                    fontWeight: FontWeight.bold,
                    fontSize: 15,
                    color: Color(0xFF0F172A),
                  ),
                ),
                const SizedBox(height: 16),
                SingleChildScrollView(
                  scrollDirection: Axis.horizontal,
                  child: Row(
                    children: List.generate(statuses.length, (index) {
                      final status = statuses[index];
                      final isPassed = index <= currentIndex;
                      final isCurrent = index == currentIndex;

                      return Row(
                        children: [
                          Column(
                            children: [
                              Container(
                                width: 24,
                                height: 24,
                                decoration: BoxDecoration(
                                  color: isPassed
                                      ? const Color(0xFF0056D2)
                                      : Colors.white,
                                  shape: BoxShape.circle,
                                  border: Border.all(
                                    color: isPassed
                                        ? const Color(0xFF0056D2)
                                        : const Color(0xFFCBD5E1),
                                    width: 2,
                                  ),
                                ),
                                child: isPassed
                                    ? const Icon(
                                        Icons.check,
                                        size: 14,
                                        color: Colors.white,
                                      )
                                    : null,
                              ),
                              const SizedBox(height: 6),
                              Text(
                                status,
                                style: TextStyle(
                                  fontSize: 9,
                                  fontWeight: isCurrent
                                      ? FontWeight.bold
                                      : FontWeight.normal,
                                  color: isCurrent
                                      ? const Color(0xFF0056D2)
                                      : const Color(0xFF64748B),
                                ),
                              ),
                            ],
                          ),
                          if (index < statuses.length - 1)
                            Container(
                              width: 32,
                              height: 2,
                              color: index < currentIndex
                                  ? const Color(0xFF0056D2)
                                  : const Color(0xFFE2E8F0),
                            ),
                        ],
                      );
                    }),
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(height: 24),

          // Actions
          Row(
            children: [
              Expanded(
                child: OutlinedButton.icon(
                  onPressed: () => showPODUploadSheet(context, trip!),
                  style: OutlinedButton.styleFrom(
                    padding: const EdgeInsets.symmetric(vertical: 14),
                    side: const BorderSide(color: Color(0xFF0056D2)),
                    shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(10),
                    ),
                  ),
                  icon: const Icon(
                    Icons.cloud_upload_outlined,
                    color: Color(0xFF0056D2),
                  ),
                  label: const Text(
                    'Upload POD',
                    style: TextStyle(
                      color: Color(0xFF0056D2),
                      fontWeight: FontWeight.bold,
                    ),
                  ),
                ),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: FilledButton.icon(
                  onPressed: () {
                    Navigator.push(
                      context,
                      MaterialPageRoute(
                        builder: (context) => UpdateStatusScreen(trip: trip!),
                      ),
                    );
                  },
                  style: FilledButton.styleFrom(
                    backgroundColor: const Color(0xFF0056D2),
                    padding: const EdgeInsets.symmetric(vertical: 14),
                    shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(10),
                    ),
                  ),
                  icon: const Icon(Icons.sync_alt),
                  label: const Text(
                    'Update Status',
                    style: TextStyle(fontWeight: FontWeight.bold),
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 12),
          Row(
            children: [
              Expanded(
                child: OutlinedButton.icon(
                  onPressed: () => showServiceRequestSheet(context, trip!),
                  style: OutlinedButton.styleFrom(
                    padding: const EdgeInsets.symmetric(vertical: 12),
                    side: const BorderSide(color: Colors.indigo),
                    shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(10),
                    ),
                  ),
                  icon: const Icon(Icons.build_outlined, color: Colors.indigo),
                  label: const Text(
                    'Repairs & Service',
                    style: TextStyle(
                      color: Colors.indigo,
                      fontWeight: FontWeight.bold,
                    ),
                  ),
                ),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: OutlinedButton.icon(
                  onPressed: () => showSOSSheet(context),
                  style: OutlinedButton.styleFrom(
                    padding: const EdgeInsets.symmetric(vertical: 12),
                    side: const BorderSide(color: Colors.red),
                    shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(10),
                    ),
                  ),
                  icon: const Icon(Icons.emergency_share, color: Colors.red),
                  label: const Text(
                    'SOS Emergency',
                    style: TextStyle(
                      color: Colors.red,
                      fontWeight: FontWeight.bold,
                    ),
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 12),
          SizedBox(
            width: double.infinity,
            child: FilledButton.icon(
              onPressed: () => _showCallSheet(context, trip!),
              style: FilledButton.styleFrom(
                backgroundColor: const Color(0xFF10B981),
                padding: const EdgeInsets.symmetric(vertical: 14),
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(10),
                ),
              ),
              icon: const Icon(Icons.phone_in_talk),
              label: const Text(
                'Contact Party / Agent',
                style: TextStyle(fontWeight: FontWeight.bold),
              ),
            ),
          ),
          const SizedBox(height: 20),
        ],
      ),
    );

    if (embedded) {
      return Scaffold(
        appBar: AppBar(
          title: const Text(
            'Active Trip Details',
            style: TextStyle(fontWeight: FontWeight.w900),
          ),
          backgroundColor: Colors.white,
          elevation: 0,
          actions: [
            IconButton(
              icon: const Icon(Icons.phone_in_talk_outlined),
              onPressed: () {},
            ),
            IconButton(
              icon: const Icon(Icons.chat_bubble_outline),
              onPressed: () {},
            ),
          ],
        ),
        body: content,
      );
    }

    return Scaffold(
      appBar: AppBar(
        title: const Text(
          'Trip Details',
          style: TextStyle(fontWeight: FontWeight.w900),
        ),
        backgroundColor: Colors.white,
        elevation: 0,
        actions: [
          IconButton(
            icon: const Icon(Icons.phone_in_talk_outlined),
            onPressed: () {},
          ),
          IconButton(
            icon: const Icon(Icons.chat_bubble_outline),
            onPressed: () {},
          ),
        ],
      ),
      body: content,
    );
  }

  Widget _buildRoutePoint(
    IconData icon,
    Color color,
    String title,
    String address,
    String subtitle,
  ) {
    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Icon(icon, color: color, size: 20),
        const SizedBox(width: 12),
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                title,
                style: TextStyle(
                  color: Colors.grey[500],
                  fontSize: 10,
                  fontWeight: FontWeight.bold,
                ),
              ),
              Text(
                address,
                style: const TextStyle(
                  fontWeight: FontWeight.bold,
                  fontSize: 14,
                  color: Color(0xFF1E293B),
                ),
              ),
              Text(
                subtitle,
                style: TextStyle(color: Colors.grey[500], fontSize: 11),
              ),
            ],
          ),
        ),
      ],
    );
  }

  Widget _buildGridTile(String label, String value, Color color) {
    return Container(
      padding: const EdgeInsets.all(8),
      decoration: BoxDecoration(
        color: const Color(0xFFF8FAFC),
        borderRadius: BorderRadius.circular(8),
        border: Border.all(color: const Color(0xFFE2E8F0)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisAlignment: MainAxisAlignment.center,
        children: [
          Text(
            label,
            style: const TextStyle(
              color: Color(0xFF64748B),
              fontSize: 9,
              fontWeight: FontWeight.bold,
            ),
          ),
          const SizedBox(height: 2),
          Text(
            value,
            style: TextStyle(
              fontWeight: FontWeight.w900,
              fontSize: 13,
              color: color,
            ),
          ),
        ],
      ),
    );
  }

  void _showCallSheet(BuildContext context, Map<String, dynamic> trip) {
    showModalBottomSheet(
      context: context,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
      ),
      builder: (context) {
        return Padding(
          padding: const EdgeInsets.all(24.0),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const Text(
                'Who do you want to contact?',
                style: TextStyle(fontSize: 18, fontWeight: FontWeight.bold),
              ),
              const SizedBox(height: 16),
              if (trip['agentNo'] != null &&
                  trip['agentNo'].toString().isNotEmpty)
                ListTile(
                  leading: const Icon(
                    Icons.support_agent,
                    color: Color(0xFF0056D2),
                  ),
                  title: Text('Call Agent (${trip['agent'] ?? 'Agent'})'),
                  subtitle: Text(trip['agentNo'].toString()),
                  trailing: const Icon(Icons.call, color: Colors.green),
                  onTap: () => _makeCall(trip['agentNo'].toString()),
                ),
              if (trip['pickupPartyNo'] != null &&
                  trip['pickupPartyNo'].toString().isNotEmpty)
                ListTile(
                  leading: const Icon(
                    Icons.storefront,
                    color: Color(0xFF0056D2),
                  ),
                  title: const Text('Call Pickup Party'),
                  subtitle: Text(trip['pickupPartyNo'].toString()),
                  trailing: const Icon(Icons.call, color: Colors.green),
                  onTap: () => _makeCall(trip['pickupPartyNo'].toString()),
                ),
              if (trip['deliveryPartyNo'] != null &&
                  trip['deliveryPartyNo'].toString().isNotEmpty)
                ListTile(
                  leading: const Icon(
                    Icons.local_shipping,
                    color: Color(0xFF0056D2),
                  ),
                  title: const Text('Call Delivery Party'),
                  subtitle: Text(trip['deliveryPartyNo'].toString()),
                  trailing: const Icon(Icons.call, color: Colors.green),
                  onTap: () => _makeCall(trip['deliveryPartyNo'].toString()),
                ),
              if ((trip['agentNo'] == null ||
                      trip['agentNo'].toString().isEmpty) &&
                  (trip['pickupPartyNo'] == null ||
                      trip['pickupPartyNo'].toString().isEmpty) &&
                  (trip['deliveryPartyNo'] == null ||
                      trip['deliveryPartyNo'].toString().isEmpty))
                const Padding(
                  padding: EdgeInsets.symmetric(vertical: 16.0),
                  child: Text(
                    'No contact numbers provided for this trip.',
                    style: TextStyle(color: Colors.grey),
                  ),
                ),
            ],
          ),
        );
      },
    );
  }

  void _makeCall(String number) async {
    final Uri url = Uri.parse('tel:$number');
    if (await canLaunchUrl(url)) {
      await launchUrl(url);
    }
  }
}

// -------------------------------------------------------------
// 3. UPDATE STATUS SCREEN (Updated: Breakdown logger & payment confirmation)
// -------------------------------------------------------------
class UpdateStatusScreen extends StatefulWidget {
  const UpdateStatusScreen({super.key, required this.trip});
  final Map<String, dynamic> trip;

  @override
  State<UpdateStatusScreen> createState() => _UpdateStatusScreenState();
}

class _UpdateStatusScreenState extends State<UpdateStatusScreen> {
  final _locationController = TextEditingController(
    text: 'Jabalpur, MP, India',
  );
  final _odoController = TextEditingController();

  // Payment confirmation fields
  bool _collectedPayment = false;
  final _paymentAmountController = TextEditingController();
  String _paymentMode = 'Cash';

  bool _submitting = false;

  final List<String> _statuses = [
    'Moving Towards Load',
    'Loading',
    'In Transit',
    'Reached Destination',
    'Unloading',
    'Delivered',
  ];

  @override
  void initState() {
    super.initState();
    _fetchCurrentLocation();
  }

  Future<void> _fetchCurrentLocation() async {
    try {
      bool serviceEnabled = await Geolocator.isLocationServiceEnabled();
      if (!serviceEnabled) return;

      LocationPermission permission = await Geolocator.checkPermission();
      if (permission == LocationPermission.denied) {
        permission = await Geolocator.requestPermission();
        if (permission == LocationPermission.denied) return;
      }
      if (permission == LocationPermission.deniedForever) return;

      final pos = await Geolocator.getCurrentPosition(
        locationSettings: const LocationSettings(
          accuracy: LocationAccuracy.high,
        ),
      );
      if (mounted) {
        setState(() {
          _locationController.text =
              "${pos.latitude.toStringAsFixed(4)}, ${pos.longitude.toStringAsFixed(4)}";
        });
      }
    } catch (e) {
      debugPrint("Location error: $e");
    }
  }

  @override
  void dispose() {
    _locationController.dispose();
    _odoController.dispose();
    _paymentAmountController.dispose();
    super.dispose();
  }

  Future<void> _updateStatus(String nextStatus) async {
    if (_odoController.text.trim().isEmpty ||
        double.tryParse(_odoController.text.trim()) == null) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Please enter a valid odometer reading.')),
      );
      return;
    }

    setState(() => _submitting = true);

    try {
      final timestamp = DateTime.now().toIso8601String();
      final odoVal = double.parse(_odoController.text.trim());

      final Map<String, dynamic> newHistoryItem = {
        'status': nextStatus,
        'timestamp': timestamp,
        'odometer': odoVal,
        'location': _locationController.text.trim(),
      };

      if (nextStatus == 'Delivered' && _collectedPayment) {
        newHistoryItem['paymentCollected'] = true;
        newHistoryItem['collectedAmount'] =
            double.tryParse(_paymentAmountController.text.trim()) ?? 0.0;
        newHistoryItem['paymentMode'] = _paymentMode;
      }

      final List history = List.from(widget.trip['statusHistory'] ?? []);
      history.add(newHistoryItem);

      final Map<String, dynamic> updateFields = {
        'status': nextStatus,
        'statusHistory': history,
        'updatedAt': timestamp,
      };

      if (nextStatus == 'Delivered' && _collectedPayment) {
        updateFields['paymentCollected'] = true;
        updateFields['collectedAmount'] =
            double.tryParse(_paymentAmountController.text.trim()) ?? 0.0;
        updateFields['paymentMode'] = _paymentMode;
        updateFields['paymentCollectedAt'] = timestamp;
      }

      // Write updates to Firestore
      await FirebaseFirestore.instance
          .collection('bookings')
          .doc(widget.trip['id'])
          .update(updateFields);

      // Write log to truck_odo_logs
      await FirebaseFirestore.instance.collection('truck_odo_logs').add({
        'truckNumber': widget.trip['vehicle'] ?? '',
        'bookingId': widget.trip['id'],
        'trackingId': widget.trip['trackingId'],
        'driverName': widget.trip['driver'] ?? '',
        'status': nextStatus,
        'odometer': odoVal,
        'location': _locationController.text.trim(),
        'timestamp': timestamp,
        'createdAt': timestamp,
      });

      // Log ERP activity
      await FirebaseFirestore.instance.collection('activity_logs').add({
        'action': 'trip_status_updated',
        'module': 'bookings',
        'summary':
            '${widget.trip['driver']} updated trip ${widget.trip['trackingId']} to $nextStatus',
        'targetId': widget.trip['id'],
        'targetType': 'booking',
        'createdAt': timestamp,
        'actorName': widget.trip['driver'] ?? 'System',
        'actorRole': 'driver',
      });

      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('Trip status updated to: $nextStatus ✅')),
        );
        Navigator.pop(context);
      }
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(SnackBar(content: Text('Error updating status: $e')));
      }
    } finally {
      if (mounted) setState(() => _submitting = false);
    }
  }

  // Handle Breakdown Delay log
  Future<void> _logBreakdownDelay() async {
    final reasonController = TextEditingController();
    showDialog(
      context: context,
      builder: (context) {
        return AlertDialog(
          title: const Text(
            'Log Breakdown / Delay',
            style: TextStyle(fontWeight: FontWeight.bold),
          ),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const Text('Enter breakdown or traffic delay details below:'),
              const SizedBox(height: 12),
              TextField(
                controller: reasonController,
                decoration: const InputDecoration(
                  labelText: 'Delay Cause / Mechanical Issue',
                  hintText: 'e.g. Engine overheat, tire flat, engine oil leak',
                  border: OutlineInputBorder(),
                ),
              ),
            ],
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(context),
              child: const Text('Cancel'),
            ),
            FilledButton(
              style: FilledButton.styleFrom(backgroundColor: Colors.red),
              onPressed: () async {
                final reason = reasonController.text.trim();
                if (reason.isEmpty) return;
                Navigator.pop(context);

                setState(() => _submitting = true);
                try {
                  final timestamp = DateTime.now().toIso8601String();
                  final odoVal =
                      double.tryParse(_odoController.text.trim()) ?? 0.0;

                  final Map<String, dynamic> delayHistoryItem = {
                    'status': 'Delay',
                    'timestamp': timestamp,
                    'odometer': odoVal,
                    'location': _locationController.text.trim(),
                    'notes': 'Breakdown log: $reason',
                  };

                  final List history = List.from(
                    widget.trip['statusHistory'] ?? [],
                  );
                  history.add(delayHistoryItem);

                  await FirebaseFirestore.instance
                      .collection('bookings')
                      .doc(widget.trip['id'])
                      .update({
                        'status': 'Delay',
                        'statusHistory': history,
                        'updatedAt': timestamp,
                        'breakdownLogged': true,
                        'breakdownReason': reason,
                      });

                  await FirebaseFirestore.instance.collection('activity_logs').add({
                    'action': 'driver_breakdown_logged',
                    'module': 'bookings',
                    'summary':
                        '${widget.trip['driver']} logged Breakdown delay: $reason',
                    'targetId': widget.trip['id'],
                    'targetType': 'booking',
                    'createdAt': timestamp,
                    'actorName': widget.trip['driver'] ?? 'System',
                    'actorRole': 'driver',
                  });

                  if (mounted) {
                    ScaffoldMessenger.of(this.context).showSnackBar(
                      const SnackBar(
                        content: Text(
                          'Breakdown/Delay logged to active trip! Help dispatched. 🛠️',
                        ),
                      ),
                    );
                    Navigator.pop(this.context);
                  }
                } catch (e) {
                  if (mounted) {
                    ScaffoldMessenger.of(
                      this.context,
                    ).showSnackBar(SnackBar(content: Text('Error: $e')));
                  }
                } finally {
                  if (mounted) setState(() => _submitting = false);
                }
              },
              child: const Text('Log Breakdown'),
            ),
          ],
        );
      },
    );
  }

  @override
  Widget build(BuildContext context) {
    final currentStatus = widget.trip['status'] ?? 'Pending';
    final currentIdx = _statuses.indexOf(currentStatus);

    return Scaffold(
      appBar: AppBar(
        title: const Text(
          'Update Status',
          style: TextStyle(fontWeight: FontWeight.w900),
        ),
        backgroundColor: Colors.white,
        elevation: 0,
      ),
      body: SingleChildScrollView(
        padding: const EdgeInsets.all(16.0),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
              decoration: BoxDecoration(
                color: const Color(0xFFEFF6FF),
                borderRadius: BorderRadius.circular(10),
              ),
              child: Row(
                mainAxisAlignment: MainAxisAlignment.spaceBetween,
                children: [
                  Text(
                    'Trip ID: #${widget.trip['trackingId']}',
                    style: const TextStyle(fontWeight: FontWeight.bold),
                  ),
                  Text(
                    currentStatus,
                    style: const TextStyle(
                      color: Color(0xFF0056D2),
                      fontWeight: FontWeight.bold,
                    ),
                  ),
                ],
              ),
            ),
            const SizedBox(height: 24),
            Row(
              mainAxisAlignment: MainAxisAlignment.spaceBetween,
              children: [
                const Text(
                  'Select Current Status',
                  style: TextStyle(
                    fontSize: 16,
                    fontWeight: FontWeight.bold,
                    color: Color(0xFF0F172A),
                  ),
                ),
                OutlinedButton.icon(
                  onPressed: _logBreakdownDelay,
                  style: OutlinedButton.styleFrom(
                    foregroundColor: Colors.red,
                    side: const BorderSide(color: Colors.red),
                    padding: const EdgeInsets.symmetric(
                      horizontal: 8,
                      vertical: 4,
                    ),
                  ),
                  icon: const Icon(Icons.warning, size: 16),
                  label: const Text(
                    'Report Breakdown',
                    style: TextStyle(fontSize: 11, fontWeight: FontWeight.bold),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 16),
            ListView.builder(
              shrinkWrap: true,
              physics: const NeverScrollableScrollPhysics(),
              itemCount: _statuses.length,
              itemBuilder: (context, index) {
                final status = _statuses[index];
                final isDone = index <= currentIdx;
                final isNext = index == currentIdx + 1;

                return Padding(
                  padding: const EdgeInsets.only(bottom: 12.0),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Row(
                        children: [
                          Icon(
                            isDone
                                ? Icons.check_circle
                                : Icons.radio_button_off,
                            color: isDone
                                ? const Color(0xFF10B981)
                                : (isNext
                                      ? const Color(0xFF0056D2)
                                      : Colors.grey),
                          ),
                          const SizedBox(width: 12),
                          Expanded(
                            child: Text(
                              status,
                              style: TextStyle(
                                fontWeight: (isDone || isNext)
                                    ? FontWeight.bold
                                    : FontWeight.normal,
                                color: isDone
                                    ? const Color(0xFF0F172A)
                                    : (isNext
                                          ? const Color(0xFF0056D2)
                                          : Colors.grey),
                              ),
                            ),
                          ),
                          if (isNext)
                            ElevatedButton(
                              onPressed: _submitting
                                  ? null
                                  : () => _updateStatus(status),
                              style: ElevatedButton.styleFrom(
                                backgroundColor: const Color(0xFF0056D2),
                                foregroundColor: Colors.white,
                              ),
                              child: const Text('Update'),
                            ),
                        ],
                      ),

                      // Show final payment collection fields when status is Delivered
                      if (status == 'Delivered' && isNext) ...[
                        Padding(
                          padding: const EdgeInsets.only(left: 36.0, top: 12.0),
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Row(
                                children: [
                                  Checkbox(
                                    value: _collectedPayment,
                                    activeColor: const Color(0xFF0056D2),
                                    onChanged: (val) => setState(
                                      () => _collectedPayment = val!,
                                    ),
                                  ),
                                  const Text(
                                    'Confirm Final Payment Collected?',
                                    style: TextStyle(
                                      fontWeight: FontWeight.bold,
                                      fontSize: 13,
                                    ),
                                  ),
                                ],
                              ),
                              if (_collectedPayment) ...[
                                const SizedBox(height: 8),
                                TextField(
                                  controller: _paymentAmountController,
                                  keyboardType: TextInputType.number,
                                  decoration: const InputDecoration(
                                    labelText: 'Collected Amount (₹)',
                                    prefixIcon: Icon(Icons.currency_rupee),
                                    border: OutlineInputBorder(),
                                  ),
                                ),
                                const SizedBox(height: 12),
                                DropdownButtonFormField<String>(
                                  initialValue: _paymentMode,
                                  items: const [
                                    DropdownMenuItem(
                                      value: 'Cash',
                                      child: Text('Cash'),
                                    ),
                                    DropdownMenuItem(
                                      value: 'UPI',
                                      child: Text('UPI / PhonePe'),
                                    ),
                                    DropdownMenuItem(
                                      value: 'Bank Transfer',
                                      child: Text('Bank Transfer'),
                                    ),
                                  ],
                                  onChanged: (val) =>
                                      setState(() => _paymentMode = val!),
                                  decoration: const InputDecoration(
                                    labelText: 'Payment Mode',
                                    border: OutlineInputBorder(),
                                  ),
                                ),
                              ],
                            ],
                          ),
                        ),
                      ],
                    ],
                  ),
                );
              },
            ),
            const Divider(height: 32),
            TextField(
              controller: _odoController,
              keyboardType: TextInputType.number,
              decoration: InputDecoration(
                labelText: 'Odometer Reading (km)',
                hintText: 'Enter current odometer reading',
                prefixIcon: const Icon(Icons.speed),
                border: OutlineInputBorder(
                  borderRadius: BorderRadius.circular(10),
                ),
              ),
            ),
            const SizedBox(height: 16),
            TextField(
              controller: _locationController,
              decoration: InputDecoration(
                labelText: 'Add Current Location',
                prefixIcon: const Icon(Icons.pin_drop_outlined),
                suffixIcon: IconButton(
                  icon: const Icon(Icons.my_location, color: Color(0xFF0056D2)),
                  onPressed: _fetchCurrentLocation,
                ),
                border: OutlineInputBorder(
                  borderRadius: BorderRadius.circular(10),
                ),
              ),
            ),
            const SizedBox(height: 24),
          ],
        ),
      ),
    );
  }
}

// -------------------------------------------------------------
// 4. ADD EXPENSE SCREEN
// -------------------------------------------------------------
class AddExpenseScreen extends StatefulWidget {
  const AddExpenseScreen({super.key, required this.trip});
  final Map<String, dynamic> trip;

  @override
  State<AddExpenseScreen> createState() => _AddExpenseScreenState();
}

class _AddExpenseScreenState extends State<AddExpenseScreen> {
  final _amountController = TextEditingController();
  final _descController = TextEditingController();
  String _expenseType = 'Petrol';
  String _deductFrom = ownerAccountDeduction;
  XFile? _receiptPhoto;
  final ImagePicker _picker = ImagePicker();
  bool _submitting = false;
  late final String _submissionId;

  final List<String> _expenseCategories = [
    'Petrol',
    'Fastag',
    'Hamali/Labour Loading Unloading',
    'Police Fine',
    'Check Post Police Tips',
    'Driver Batta',
    'Trip Allowance',
    'AdBlue',
    'Toll',
    'Food',
    'Parking',
    'Other',
  ];

  @override
  void initState() {
    super.initState();
    _submissionId =
        'EXP-${widget.trip['id'] ?? widget.trip['trackingId']}-${DateTime.now().microsecondsSinceEpoch}';
  }

  @override
  void dispose() {
    _amountController.dispose();
    _descController.dispose();
    super.dispose();
  }

  Future<void> _takePhoto() async {
    showModalBottomSheet(
      context: context,
      builder: (BuildContext context) {
        return SafeArea(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              ListTile(
                leading: const Icon(Icons.camera_alt),
                title: const Text('Take Photo'),
                onTap: () async {
                  Navigator.pop(context);
                  final img = await _picker.pickImage(
                    source: ImageSource.camera,
                    imageQuality: 70,
                  );
                  if (img != null) setState(() => _receiptPhoto = img);
                },
              ),
              ListTile(
                leading: const Icon(Icons.photo_library),
                title: const Text('Upload from Gallery'),
                onTap: () async {
                  Navigator.pop(context);
                  final img = await _picker.pickImage(
                    source: ImageSource.gallery,
                    imageQuality: 70,
                  );
                  if (img != null) setState(() => _receiptPhoto = img);
                },
              ),
            ],
          ),
        );
      },
    );
  }

  Future<void> _submitExpense() async {
    final amtStr = _amountController.text.trim();
    final parsedAmount = double.tryParse(amtStr);
    if (parsedAmount == null || parsedAmount <= 0) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Please enter a valid expense amount.')),
      );
      return;
    }

    setState(() => _submitting = true);

    try {
      final submissionId = _submissionId;
      var attachmentUrl = '';
      if (_receiptPhoto != null) {
        final storageRef = FirebaseStorage.instance
            .ref()
            .child('driver-receipts')
            .child(widget.trip['driver']?.toString() ?? 'unknown')
            .child('$submissionId.jpg');
        await storageRef.putFile(
          File(_receiptPhoto!.path),
          SettableMetadata(contentType: 'image/jpeg'),
        );
        attachmentUrl = await storageRef.getDownloadURL();
      }

      final payload = {
        'date': DateTime.now().toIso8601String().split('T')[0],
        'category': _expenseType,
        'amount': parsedAmount,
        'vehicleNumber': widget.trip['vehicle'] ?? '',
        'trackingId': widget.trip['trackingId'] ?? '',
        'bookingId': widget.trip['id'],
        'driverName': widget.trip['driver'] ?? '',
        'notes': _descController.text.trim(),
        'deductionSource': _deductFrom,
        'createdAt': DateTime.now().toIso8601String(),
        'status': 'pending',
        'clientSubmissionId': submissionId,
        'attachments': attachmentUrl.isNotEmpty ? [attachmentUrl] : [],
      };

      final firestore = FirebaseFirestore.instance;
      final submissionRef = firestore
          .collection('driver_submissions')
          .doc(submissionId);
      final activityRef = firestore
          .collection('activity_logs')
          .doc('${submissionId}_submitted');
      final batch = firestore.batch();
      batch.set(submissionRef, payload);
      batch.set(activityRef, {
        'action': 'driver_expense_submitted',
        'module': 'driver_expenses',
        'summary':
            '${widget.trip['driver']} submitted $_expenseType expense of Rs ${double.parse(amtStr).toStringAsFixed(0)}',
        'targetId': submissionId,
        'targetType': 'driver_submission',
        'createdAt': DateTime.now().toIso8601String(),
        'actorName': widget.trip['driver'] ?? 'System',
        'actorRole': 'driver',
      });
      await batch.commit();

      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text('Expense submitted to Admin for approval! ✅'),
          ),
        );
        Navigator.pop(context);
      }
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(SnackBar(content: Text('Error submitting expense: $e')));
      }
    } finally {
      if (mounted) setState(() => _submitting = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: const Text(
          'Add Expense',
          style: TextStyle(fontWeight: FontWeight.w900),
        ),
        backgroundColor: Colors.white,
        elevation: 0,
      ),
      body: SingleChildScrollView(
        padding: const EdgeInsets.all(16.0),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            DropdownButtonFormField<String>(
              initialValue: _expenseType,
              items: _expenseCategories
                  .map(
                    (item) => DropdownMenuItem(value: item, child: Text(item)),
                  )
                  .toList(),
              onChanged: (val) => setState(() => _expenseType = val!),
              decoration: InputDecoration(
                labelText: 'Expense Type',
                filled: true,
                fillColor: Colors.white,
                border: OutlineInputBorder(
                  borderRadius: BorderRadius.circular(10),
                ),
              ),
            ),
            const SizedBox(height: 16),
            TextField(
              controller: _amountController,
              keyboardType: TextInputType.number,
              decoration: InputDecoration(
                labelText: 'Amount (₹)',
                hintText: 'Enter expense amount',
                prefixIcon: const Icon(Icons.currency_rupee),
                border: OutlineInputBorder(
                  borderRadius: BorderRadius.circular(10),
                ),
              ),
            ),
            const SizedBox(height: 16),
            DropdownButtonFormField<String>(
              initialValue: _deductFrom,
              items: const [
                DropdownMenuItem(
                  value: ownerAccountDeduction,
                  child: Text('Owner Account'),
                ),
                DropdownMenuItem(
                  value: driverCommissionDeduction,
                  child: Text('Deduct From Driver Commission'),
                ),
              ],
              onChanged: (val) => setState(() => _deductFrom = val!),
              decoration: InputDecoration(
                labelText: 'Deduct From',
                filled: true,
                fillColor: Colors.white,
                border: OutlineInputBorder(
                  borderRadius: BorderRadius.circular(10),
                ),
              ),
            ),
            const SizedBox(height: 16),
            TextField(
              controller: _descController,
              decoration: InputDecoration(
                labelText: 'Description',
                hintText: 'e.g. 50 Liters Diesel at HP Pump',
                prefixIcon: const Icon(Icons.description_outlined),
                border: OutlineInputBorder(
                  borderRadius: BorderRadius.circular(10),
                ),
              ),
            ),
            const SizedBox(height: 20),

            // Receipt Photo Uploader
            const Text(
              'Upload Bill / Receipt',
              style: TextStyle(
                fontWeight: FontWeight.bold,
                color: Color(0xFF334155),
              ),
            ),
            const SizedBox(height: 10),
            GestureDetector(
              onTap: _takePhoto,
              child: Container(
                width: double.infinity,
                height: 120,
                decoration: BoxDecoration(
                  color: const Color(0xFFF8FAFC),
                  borderRadius: BorderRadius.circular(12),
                  border: Border.all(
                    color: const Color(0xFFE2E8F0),
                    style: BorderStyle.solid,
                  ),
                ),
                child: _receiptPhoto == null
                    ? const Column(
                        mainAxisAlignment: MainAxisAlignment.center,
                        children: [
                          Icon(
                            Icons.add_a_photo_outlined,
                            color: Color(0xFF0056D2),
                            size: 32,
                          ),
                          SizedBox(height: 8),
                          Text(
                            'Add Photo',
                            style: TextStyle(
                              color: Color(0xFF0056D2),
                              fontWeight: FontWeight.bold,
                            ),
                          ),
                        ],
                      )
                    : Stack(
                        children: [
                          Positioned.fill(
                            child: ClipRRect(
                              borderRadius: BorderRadius.circular(12),
                              child: Image.file(
                                File(_receiptPhoto!.path),
                                fit: BoxFit.cover,
                              ),
                            ),
                          ),
                          Positioned(
                            top: 8,
                            right: 8,
                            child: CircleAvatar(
                              backgroundColor: Colors.red,
                              radius: 14,
                              child: IconButton(
                                icon: const Icon(
                                  Icons.close,
                                  size: 12,
                                  color: Colors.white,
                                ),
                                onPressed: () =>
                                    setState(() => _receiptPhoto = null),
                              ),
                            ),
                          ),
                        ],
                      ),
              ),
            ),
            const SizedBox(height: 32),

            // Submit Button
            SizedBox(
              width: double.infinity,
              height: 56,
              child: FilledButton(
                onPressed: _submitting ? null : _submitExpense,
                style: FilledButton.styleFrom(
                  backgroundColor: const Color(0xFF0056D2),
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(12),
                  ),
                ),
                child: _submitting
                    ? const CircularProgressIndicator(color: Colors.white)
                    : const Text(
                        'Submit Expense',
                        style: TextStyle(
                          fontWeight: FontWeight.bold,
                          fontSize: 16,
                        ),
                      ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

// -------------------------------------------------------------
// 5. EXPENSES SCREEN (LIST WITH FILTER TABS)
// -------------------------------------------------------------
class ExpensesScreen extends StatefulWidget {
  const ExpensesScreen({
    super.key,
    required this.wallet,
    required this.transactions,
    required this.submissions,
    required this.activeTrip,
  });

  final Map<String, double> wallet;
  final List<Map<String, dynamic>> transactions;
  final List<Map<String, dynamic>> submissions;
  final Map<String, dynamic>? activeTrip;

  @override
  State<ExpensesScreen> createState() => _ExpensesScreenState();
}

class _ExpensesScreenState extends State<ExpensesScreen> {
  int _selectedTab = 0; // 0 = All, 1 = Approved, 2 = Pending

  String _formatCurrency(double val) {
    return '₹${val.toStringAsFixed(0).replaceAllMapped(RegExp(r'(\d{1,3})(?=(\d{3})+(?!\d))'), (Match m) => '${m[1]},')}';
  }

  @override
  Widget build(BuildContext context) {
    final available = widget.wallet['available'] ?? 0.0;
    final given = widget.wallet['given'] ?? 0.0;
    final approved = widget.wallet['approved'] ?? 0.0;
    final pending = widget.wallet['pending'] ?? 0.0;

    // Build the combined list
    final List<Map<String, dynamic>> allItems = [];

    // Add transactions (Approved)
    for (var tx in widget.transactions) {
      final category = tx['category'] ?? '';
      final deductionSource = tx['deductionSource'] ?? '';
      final type = tx['type'] ?? '';

      if (category != 'Driver Advance' &&
          category != 'Driver Salary' &&
          deductionSource != 'driver_salary' &&
          type != 'IN' &&
          type != 'TRANSFER_IN') {
        allItems.add({
          'category': category,
          'amount': double.tryParse(tx['amount']?.toString() ?? '') ?? 0.0,
          'notes': tx['notes'] ?? '',
          'date': tx['date'] ?? '',
          'status': 'Approved',
        });
      }
    }

    // Add submissions (Pending)
    for (var sub in widget.submissions) {
      final deductionSource = sub['deductionSource'] ?? '';
      final status = sub['status'] ?? '';

      if (deductionSource != 'driver_salary' &&
          (status == 'Pending Approval' || status == 'Pending')) {
        allItems.add({
          'category': sub['category'] ?? '',
          'amount': double.tryParse(sub['amount']?.toString() ?? '') ?? 0.0,
          'notes': sub['notes'] ?? '',
          'date': sub['createdAt']?.toString().split('T')[0] ?? '',
          'status': 'Pending',
        });
      }
    }

    // Sort items by date desc
    allItems.sort((a, b) => b['date'].compareTo(a['date']));

    // Filter based on tab selection
    final filteredItems = allItems.where((item) {
      if (_selectedTab == 1) return item['status'] == 'Approved';
      if (_selectedTab == 2) return item['status'] == 'Pending';
      return true;
    }).toList();

    return Scaffold(
      appBar: AppBar(
        title: const Text(
          'Expenses',
          style: TextStyle(fontWeight: FontWeight.w900),
        ),
        backgroundColor: Colors.white,
        elevation: 0,
      ),
      body: Column(
        children: [
          // Stat Overview Cards
          Padding(
            padding: const EdgeInsets.all(16.0),
            child: GridView.count(
              crossAxisCount: 4,
              shrinkWrap: true,
              physics: const NeverScrollableScrollPhysics(),
              crossAxisSpacing: 8,
              childAspectRatio: 1.15,
              children: [
                _buildStatMetric('Given', _formatCurrency(given), Colors.blue),
                _buildStatMetric(
                  'Approved',
                  _formatCurrency(approved),
                  Colors.green,
                ),
                _buildStatMetric(
                  'Pending',
                  _formatCurrency(pending),
                  Colors.orange,
                ),
                _buildStatMetric(
                  'Available',
                  _formatCurrency(available),
                  Colors.teal,
                ),
              ],
            ),
          ),

          // Custom Tabs Segment
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 16.0),
            child: Container(
              height: 48,
              decoration: BoxDecoration(
                color: const Color(0xFFE2E8F0),
                borderRadius: BorderRadius.circular(10),
              ),
              child: Row(
                children: [
                  _buildTabButton(0, 'All'),
                  _buildTabButton(1, 'Approved'),
                  _buildTabButton(2, 'Pending'),
                ],
              ),
            ),
          ),
          const SizedBox(height: 12),

          // Itemized list
          Expanded(
            child: filteredItems.isEmpty
                ? const Center(
                    child: Text(
                      'No expenses recorded.',
                      style: TextStyle(color: Colors.grey),
                    ),
                  )
                : ListView.builder(
                    itemCount: filteredItems.length,
                    padding: const EdgeInsets.symmetric(horizontal: 16.0),
                    itemBuilder: (context, index) {
                      final item = filteredItems[index];
                      final isApproved = item['status'] == 'Approved';

                      return Container(
                        margin: const EdgeInsets.only(bottom: 12),
                        padding: const EdgeInsets.all(14),
                        decoration: BoxDecoration(
                          color: Colors.white,
                          borderRadius: BorderRadius.circular(12),
                          border: Border.all(color: const Color(0xFFE2E8F0)),
                        ),
                        child: Row(
                          children: [
                            Container(
                              padding: const EdgeInsets.all(10),
                              decoration: BoxDecoration(
                                color: isApproved
                                    ? const Color(0xFFD1FAE5)
                                    : const Color(0xFFFEF3C7),
                                shape: BoxShape.circle,
                              ),
                              child: Icon(
                                isApproved
                                    ? Icons.check_circle_outline
                                    : Icons.pending_actions,
                                color: isApproved
                                    ? const Color(0xFF065F46)
                                    : const Color(0xFF92400E),
                              ),
                            ),
                            const SizedBox(width: 14),
                            Expanded(
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  Text(
                                    item['category'],
                                    style: const TextStyle(
                                      fontWeight: FontWeight.bold,
                                      fontSize: 14,
                                      color: Color(0xFF0F172A),
                                    ),
                                  ),
                                  Text(
                                    item['notes'].isNotEmpty
                                        ? item['notes']
                                        : 'Expense description',
                                    style: const TextStyle(
                                      color: Color(0xFF64748B),
                                      fontSize: 11,
                                    ),
                                  ),
                                  Text(
                                    item['date'],
                                    style: TextStyle(
                                      color: Colors.grey[500],
                                      fontSize: 10,
                                    ),
                                  ),
                                ],
                              ),
                            ),
                            Column(
                              crossAxisAlignment: CrossAxisAlignment.end,
                              children: [
                                Text(
                                  _formatCurrency(item['amount']),
                                  style: const TextStyle(
                                    fontWeight: FontWeight.bold,
                                    fontSize: 15,
                                    color: Color(0xFF0F172A),
                                  ),
                                ),
                                Container(
                                  margin: const EdgeInsets.only(top: 4),
                                  padding: const EdgeInsets.symmetric(
                                    horizontal: 8,
                                    vertical: 2,
                                  ),
                                  decoration: BoxDecoration(
                                    color: isApproved
                                        ? const Color(0xFFDCFCE7)
                                        : const Color(0xFFFEF3C7),
                                    borderRadius: BorderRadius.circular(20),
                                  ),
                                  child: Text(
                                    item['status'],
                                    style: TextStyle(
                                      color: isApproved
                                          ? const Color(0xFF15803D)
                                          : const Color(0xFFB45309),
                                      fontSize: 9,
                                      fontWeight: FontWeight.bold,
                                    ),
                                  ),
                                ),
                              ],
                            ),
                          ],
                        ),
                      );
                    },
                  ),
          ),
        ],
      ),
      floatingActionButton: FloatingActionButton.extended(
        onPressed: () {
          if (widget.activeTrip == null) {
            ScaffoldMessenger.of(context).showSnackBar(
              const SnackBar(content: Text('No active trip assigned.')),
            );
            return;
          }
          Navigator.push(
            context,
            MaterialPageRoute(
              builder: (context) => AddExpenseScreen(trip: widget.activeTrip!),
            ),
          );
        },
        backgroundColor: const Color(0xFF0056D2),
        foregroundColor: Colors.white,
        icon: const Icon(Icons.add),
        label: const Text(
          'Add Expense',
          style: TextStyle(fontWeight: FontWeight.bold),
        ),
      ),
    );
  }

  Widget _buildStatMetric(String label, String value, Color color) {
    return Container(
      padding: const EdgeInsets.all(6),
      decoration: BoxDecoration(
        color: const Color(0xFFF8FAFC),
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: const Color(0xFFCBD5E1)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisAlignment: MainAxisAlignment.center,
        children: [
          Text(
            label,
            style: TextStyle(
              color: Colors.grey[600],
              fontSize: 9,
              fontWeight: FontWeight.bold,
            ),
          ),
          const SizedBox(height: 4),
          Text(
            value,
            style: TextStyle(
              fontWeight: FontWeight.w900,
              fontSize: 11,
              color: color,
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildTabButton(int index, String label) {
    final isSelected = _selectedTab == index;
    return Expanded(
      child: GestureDetector(
        onTap: () => setState(() => _selectedTab = index),
        child: Container(
          margin: const EdgeInsets.all(4),
          alignment: Alignment.center,
          decoration: BoxDecoration(
            color: isSelected ? Colors.white : Colors.transparent,
            borderRadius: BorderRadius.circular(8),
            boxShadow: isSelected
                ? [
                    BoxShadow(
                      color: Colors.black.withValues(alpha: 0.08),
                      blurRadius: 4,
                      offset: const Offset(0, 2),
                    ),
                  ]
                : null,
          ),
          child: Text(
            label,
            style: TextStyle(
              fontWeight: isSelected ? FontWeight.bold : FontWeight.normal,
              color: isSelected
                  ? const Color(0xFF0056D2)
                  : const Color(0xFF64748B),
              fontSize: 13,
            ),
          ),
        ),
      ),
    );
  }
}

// -------------------------------------------------------------
// 6. EARNINGS SCREEN (PAY / COMMISSION CALCULATION)
// -------------------------------------------------------------
class EarningsScreen extends StatefulWidget {
  const EarningsScreen({
    super.key,
    required this.driverId,
    required this.bookings,
    required this.transactions,
    required this.submissions,
    required this.profile,
    required this.systemSettings,
  });

  final String driverId;
  final List<Map<String, dynamic>> bookings;
  final List<Map<String, dynamic>> transactions;
  final List<Map<String, dynamic>> submissions;
  final Map<String, dynamic>? profile;
  final Map<String, dynamic> systemSettings;

  @override
  State<EarningsScreen> createState() => _EarningsScreenState();
}

class _EarningsScreenState extends State<EarningsScreen> {
  String _selectedMonth = DateTime.now().toIso8601String().substring(0, 7);
  Map<String, dynamic>? _financeSummary;
  bool _financeLoading = false;
  String? _financeError;

  @override
  void initState() {
    super.initState();
    _loadFinanceSummary();
  }

  String _monthEnd(String month) {
    final parts = month.split('-');
    final end = DateTime(int.parse(parts[0]), int.parse(parts[1]) + 1, 0);
    return end.toIso8601String().substring(0, 10);
  }

  Future<void> _loadFinanceSummary() async {
    if (widget.driverId.isEmpty) return;
    setState(() {
      _financeLoading = true;
      _financeError = null;
    });
    try {
      final response = await DriverApiClient.instance.getJson(
        '/api/finance/drivers/${widget.driverId}/summary',
        query: {
          'from': '$_selectedMonth-01',
          'to': _monthEnd(_selectedMonth),
        },
      );
      if (!mounted) return;
      setState(() {
        _financeSummary = Map<String, dynamic>.from(response as Map);
        _financeLoading = false;
      });
    } catch (error) {
      if (!mounted) return;
      setState(() {
        _financeError = error.toString();
        _financeLoading = false;
      });
    }
  }

  Future<void> _submitFinanceRequest(String kind) async {
    final amount = TextEditingController();
    final reference = TextEditingController();
    final remarks = TextEditingController();
    final formKey = GlobalKey<FormState>();
    final result = await showDialog<Map<String, dynamic>>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: Text(
          kind == 'advance' ? 'Request an advance' : 'Submit cash deposit',
        ),
        content: Form(
          key: formKey,
          child: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                TextFormField(
                  controller: amount,
                  keyboardType: const TextInputType.numberWithOptions(
                    decimal: true,
                  ),
                  decoration: const InputDecoration(
                    labelText: 'Amount',
                    prefixText: '₹ ',
                    border: OutlineInputBorder(),
                  ),
                  validator: (value) {
                    final parsed = double.tryParse(value ?? '');
                    return parsed == null || parsed <= 0
                        ? 'Enter an amount greater than zero.'
                        : null;
                  },
                ),
                const SizedBox(height: 12),
                TextFormField(
                  controller: reference,
                  decoration: const InputDecoration(
                    labelText: 'Reference number',
                    border: OutlineInputBorder(),
                  ),
                ),
                const SizedBox(height: 12),
                TextFormField(
                  controller: remarks,
                  minLines: 2,
                  maxLines: 4,
                  decoration: const InputDecoration(
                    labelText: 'Remarks',
                    border: OutlineInputBorder(),
                  ),
                ),
              ],
            ),
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogContext),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () {
              if (formKey.currentState!.validate()) {
                Navigator.pop(dialogContext, {
                  'amount': double.parse(amount.text),
                  'paymentMode': 'Cash',
                  'referenceNumber': reference.text.trim(),
                  'remarks': remarks.text.trim(),
                  if (kind == 'advance') 'recoveryMode': 'one_time',
                });
              }
            },
            child: const Text('Submit for approval'),
          ),
        ],
      ),
    );
    amount.dispose();
    reference.dispose();
    remarks.dispose();
    if (result == null || !mounted) return;

    setState(() => _financeLoading = true);
    try {
      await DriverApiClient.instance.postJson(
        kind == 'advance'
            ? '/api/finance/advances'
            : '/api/finance/cash-deposits',
        result,
        idempotencyKey:
            'driver-$kind-${DateTime.now().microsecondsSinceEpoch}-${widget.driverId.hashCode.abs()}',
      );
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Request submitted for admin approval.')),
      );
      await _loadFinanceSummary();
    } catch (error) {
      if (!mounted) return;
      setState(() => _financeLoading = false);
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text(error.toString())));
    }
  }

  String _recordMonth(Map<String, dynamic> record) {
    final raw = record['loadingDate']?.toString() ??
        record['date']?.toString() ??
        record['createdAt']?.toString() ??
        '';
    return raw.length >= 7 ? raw.substring(0, 7) : '';
  }

  List<String> _availableMonths() {
    final months = <String>{DateTime.now().toIso8601String().substring(0, 7)};
    for (final record in [
      ...widget.bookings,
      ...widget.transactions,
      ...widget.submissions,
    ]) {
      final month = _recordMonth(record);
      if (month.isNotEmpty) months.add(month);
    }
    final sorted = months.toList()..sort((a, b) => b.compareTo(a));
    if (!sorted.contains(_selectedMonth)) {
      _selectedMonth = sorted.first;
    }
    return sorted;
  }

  String _formatCurrency(double val) {
    return '₹${val.toStringAsFixed(0).replaceAllMapped(RegExp(r'(\d{1,3})(?=(\d{3})+(?!\d))'), (Match m) => '${m[1]},')}';
  }

  @override
  Widget build(BuildContext context) {
    // 1. Filter trips for selected month
    final monthTrips = widget.bookings.where((t) {
      final date = t['loadingDate']?.toString() ?? '';
      return date.startsWith(_selectedMonth);
    }).toList();

    // 2. Filter salary deductions (transactions & submissions)
    final salaryDeductionTx = widget.transactions.where((tx) {
      final source = tx['deductionSource'] ?? '';
      final date = tx['date']?.toString() ?? tx['createdAt']?.toString() ?? '';
      return source == 'driver_salary' && date.startsWith(_selectedMonth);
    }).toList();

    final salaryDeductionSub = widget.submissions.where((sub) {
      final source = sub['deductionSource'] ?? '';
      final date = sub['createdAt']?.toString() ?? '';
      return source == 'driver_salary' && date.startsWith(_selectedMonth);
    }).toList();

    final double approvedDeductions = salaryDeductionTx.fold(0.0, (total, tx) {
      return total + (double.tryParse(tx['amount']?.toString() ?? '') ?? 0.0);
    });

    final double pendingDeductions = salaryDeductionSub.fold(0.0, (total, sub) {
      return total + (double.tryParse(sub['amount']?.toString() ?? '') ?? 0.0);
    });

    var totalDeductions = approvedDeductions + pendingDeductions;

    // 3. Compute earnings parameters
    final salaryBreakdown = _financeSummary?['salaryBreakdown'];
    final breakdown = salaryBreakdown is Map ? salaryBreakdown : const {};
    final salaryType = breakdown['salaryType'] ?? widget.profile?['salaryType'] ?? 'fixed';
    var fixedSalary = salaryType == 'commission'
        ? 0.0
        : (double.tryParse(widget.profile?['salary']?.toString() ?? '') ?? 0.0);
    var commissionRate = breakdown.isNotEmpty
        ? parseMoney(breakdown['commissionRate'])
        : salaryType == 'fixed'
        ? 0.0
        : (double.tryParse(
                widget.profile?['commissionRate']?.toString() ?? '',
              ) ??
              0.0);

    final double totalFreightAmount = monthTrips.fold(0.0, (total, trip) {
      return total +
          (double.tryParse(trip['freight']?.toString() ?? '') ?? 0.0);
    });

    var commissionEarned = totalFreightAmount * (commissionRate / 100);
    var grossEarnings = fixedSalary + commissionEarned;
    var netPayable = grossEarnings - totalDeductions;
    if (_financeSummary != null) {
      fixedSalary = parseMoney(breakdown['fixedSalary']);
      commissionEarned = parseMoney(breakdown['commissionEarned']);
      grossEarnings = parseMoney(_financeSummary!['grossEarnings']);
      totalDeductions =
          parseMoney(_financeSummary!['deductions']) +
          parseMoney(_financeSummary!['penalties']) +
          parseMoney(_financeSummary!['advanceRecovery']);
      netPayable = parseMoney(_financeSummary!['finalBalance']);
    }
    final commissionDetails = (_financeSummary?['commissionRuleDetails'] as List? ?? const [])
        .whereType<Map>()
        .map((item) => Map<String, dynamic>.from(item))
        .toList();
    final commissionByTrip = <String, Map<String, dynamic>>{};
    for (final detail in commissionDetails) {
      for (final key in [detail['bookingId'], detail['trackingId']]) {
        final normalized = key?.toString() ?? '';
        if (normalized.isNotEmpty) commissionByTrip[normalized] = detail;
      }
    }
    final usesCustomCommissionRules = commissionDetails.any(
      (detail) => detail['ruleId'] != null,
    );

    return Scaffold(
      appBar: AppBar(
        title: const Text(
          'Earnings Breakdown',
          style: TextStyle(fontWeight: FontWeight.w900),
        ),
        backgroundColor: Colors.white,
        elevation: 0,
      ),
      body: SingleChildScrollView(
        padding: const EdgeInsets.all(16.0),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            // Month Picker Dropdown
            DropdownButtonFormField<String>(
              initialValue: _selectedMonth,
              items: _availableMonths()
                  .map((m) => DropdownMenuItem(value: m, child: Text(m)))
                  .toList(),
              onChanged: (val) {
                if (val == null) return;
                setState(() => _selectedMonth = val);
                _loadFinanceSummary();
              },
              decoration: InputDecoration(
                labelText: 'Select Month',
                border: OutlineInputBorder(
                  borderRadius: BorderRadius.circular(10),
                ),
                fillColor: Colors.white,
                filled: true,
              ),
            ),
            if (_financeLoading) ...[
              const SizedBox(height: 8),
              const LinearProgressIndicator(),
            ],
            if (_financeError != null) ...[
              const SizedBox(height: 8),
              MaterialBanner(
                content: Text(
                  'Could not refresh the secure settlement summary: $_financeError',
                ),
                actions: [
                  TextButton(
                    onPressed: _loadFinanceSummary,
                    child: const Text('Retry'),
                  ),
                ],
              ),
            ],
            const SizedBox(height: 20),

            // Pay Plan Strip
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
              decoration: BoxDecoration(
                color: const Color(0xFFEFF6FF),
                borderRadius: BorderRadius.circular(8),
              ),
              child: Row(
                mainAxisAlignment: MainAxisAlignment.spaceBetween,
                children: [
                  const Text(
                    'Pay Plan:',
                    style: TextStyle(fontWeight: FontWeight.bold, fontSize: 13),
                  ),
                  Text(
                    salaryType == 'commission'
                        ? 'Commission Only'
                        : (salaryType == 'fixed_commission'
                              ? 'Fixed + Commission'
                              : 'Fixed Salary'),
                    style: const TextStyle(
                      color: Color(0xFF0056D2),
                      fontWeight: FontWeight.bold,
                      fontSize: 13,
                    ),
                  ),
                ],
              ),
            ),
            const SizedBox(height: 16),

            // Details Grid
            GridView.count(
              crossAxisCount: 2,
              shrinkWrap: true,
              physics: const NeverScrollableScrollPhysics(),
              childAspectRatio: 2.2,
              crossAxisSpacing: 10,
              mainAxisSpacing: 10,
              children: [
                _buildBreakdownGrid(
                  'Fixed Salary',
                  _formatCurrency(fixedSalary),
                ),
                _buildBreakdownGrid(
                  'Booking Amount',
                  _formatCurrency(totalFreightAmount),
                ),
                _buildBreakdownGrid(
                  'Commission Rate',
                  usesCustomCommissionRules
                      ? 'Rule based'
                      : '${commissionRate.toStringAsFixed(0)}%',
                ),
                _buildBreakdownGrid(
                  'Commission Earned',
                  _formatCurrency(commissionEarned),
                ),
                _buildBreakdownGrid(
                  'Deductions',
                  _formatCurrency(totalDeductions),
                ),
                _buildBreakdownGrid(
                  'Net Payable',
                  _formatCurrency(netPayable),
                  isHighlight: true,
                ),
              ],
            ),
            const SizedBox(height: 20),

            if (_financeSummary != null) ...[
              Container(
                padding: const EdgeInsets.all(14),
                decoration: BoxDecoration(
                  color: const Color(0xFFEFF6FF),
                  borderRadius: BorderRadius.circular(12),
                  border: Border.all(color: const Color(0xFFBFDBFE)),
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    const Text(
                      'Cash & advance reconciliation',
                      style: TextStyle(fontWeight: FontWeight.w900),
                    ),
                    const SizedBox(height: 10),
                    _financeLine(
                      'Cash collected',
                      parseMoney(_financeSummary!['cashCollected']),
                    ),
                    _financeLine(
                      'Cash deposited',
                      parseMoney(_financeSummary!['cashDeposited']),
                    ),
                    _financeLine(
                      'Pending cash',
                      parseMoney(_financeSummary!['pendingCash']),
                    ),
                    _financeLine(
                      'Advance outstanding',
                      parseMoney(_financeSummary!['advanceRemaining']),
                    ),
                    _financeLine(
                      'Bonuses & incentives',
                      parseMoney(_financeSummary!['bonuses']) +
                          parseMoney(_financeSummary!['incentives']),
                    ),
                    _financeLine(
                      'Settlements completed',
                      parseMoney(_financeSummary!['settlementPaid']),
                    ),
                    const SizedBox(height: 10),
                    Wrap(
                      spacing: 8,
                      runSpacing: 8,
                      children: [
                        OutlinedButton.icon(
                          onPressed: _financeLoading
                              ? null
                              : () => _submitFinanceRequest('advance'),
                          icon: const Icon(Icons.request_quote_outlined),
                          label: const Text('Request advance'),
                        ),
                        OutlinedButton.icon(
                          onPressed: _financeLoading
                              ? null
                              : () => _submitFinanceRequest('deposit'),
                          icon: const Icon(Icons.account_balance_outlined),
                          label: const Text('Submit cash deposit'),
                        ),
                      ],
                    ),
                  ],
                ),
              ),
              const SizedBox(height: 20),
            ],

            // Trips lists
            Row(
              mainAxisAlignment: MainAxisAlignment.spaceBetween,
              children: [
                Text(
                  'Trips This Month (${monthTrips.length})',
                  style: const TextStyle(
                    fontWeight: FontWeight.bold,
                    fontSize: 15,
                    color: Color(0xFF0F172A),
                  ),
                ),
                const Text(
                  'View All',
                  style: TextStyle(
                    color: Color(0xFF0056D2),
                    fontSize: 12,
                    fontWeight: FontWeight.bold,
                  ),
                ),
              ],
            ),
            const SizedBox(height: 12),

            monthTrips.isEmpty
                ? const Padding(
                    padding: EdgeInsets.symmetric(vertical: 24.0),
                    child: Center(
                      child: Text(
                        'No trips logged this month.',
                        style: TextStyle(color: Colors.grey),
                      ),
                    ),
                  )
                : ListView.builder(
                    shrinkWrap: true,
                    physics: const NeverScrollableScrollPhysics(),
                    itemCount: monthTrips.length,
                    itemBuilder: (context, index) {
                      final trip = monthTrips[index];
                      final freight =
                          double.tryParse(trip['freight']?.toString() ?? '') ??
                          0.0;
                      final ruleDetail = commissionByTrip[trip['id']?.toString()] ??
                          commissionByTrip[trip['trackingId']?.toString()];
                      final tripComm = ruleDetail == null
                          ? freight * (commissionRate / 100)
                          : parseMoney(ruleDetail['earning']);

                      return Container(
                        margin: const EdgeInsets.only(bottom: 10),
                        padding: const EdgeInsets.all(12),
                        decoration: BoxDecoration(
                          color: Colors.white,
                          borderRadius: BorderRadius.circular(12),
                          border: Border.all(color: const Color(0xFFE2E8F0)),
                        ),
                        child: Row(
                          mainAxisAlignment: MainAxisAlignment.spaceBetween,
                          children: [
                            Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Text(
                                  '#${trip['trackingId']}',
                                  style: const TextStyle(
                                    fontWeight: FontWeight.bold,
                                  ),
                                ),
                                Text(
                                  '${trip['loadingDate']} | ${trip['from']} to ${trip['to']}'
                                  '${ruleDetail == null ? '' : ' | ${ruleDetail['ruleName']}'}',
                                  style: const TextStyle(
                                    fontSize: 10,
                                    color: Colors.grey,
                                  ),
                                ),
                              ],
                            ),
                            Column(
                              crossAxisAlignment: CrossAxisAlignment.end,
                              children: [
                                Text(
                                  'Freight: ${_formatCurrency(freight)}',
                                  style: const TextStyle(
                                    fontSize: 10,
                                    color: Colors.grey,
                                  ),
                                ),
                                Text(
                                  '+ ${_formatCurrency(tripComm)}',
                                  style: const TextStyle(
                                    fontWeight: FontWeight.bold,
                                    color: Color(0xFF10B981),
                                  ),
                                ),
                              ],
                            ),
                          ],
                        ),
                      );
                    },
                  ),
            const SizedBox(height: 16),

            // Grand Total Panel
            Container(
              padding: const EdgeInsets.all(16),
              decoration: BoxDecoration(
                color: const Color(0xFFD1FAE5),
                borderRadius: BorderRadius.circular(12),
                border: Border.all(color: const Color(0xFFA7F3D0)),
              ),
              child: Row(
                mainAxisAlignment: MainAxisAlignment.spaceBetween,
                children: [
                  const Text(
                    'NET PAYABLE THIS MONTH',
                    style: TextStyle(
                      fontWeight: FontWeight.w900,
                      fontSize: 13,
                      color: Color(0xFF065F46),
                    ),
                  ),
                  Text(
                    _formatCurrency(netPayable),
                    style: const TextStyle(
                      fontWeight: FontWeight.w900,
                      fontSize: 18,
                      color: Color(0xFF065F46),
                    ),
                  ),
                ],
              ),
            ),
            const SizedBox(height: 20),
          ],
        ),
      ),
    );
  }

  Widget _buildBreakdownGrid(
    String label,
    String value, {
    bool isHighlight = false,
  }) {
    return Container(
      padding: const EdgeInsets.all(10),
      decoration: BoxDecoration(
        color: isHighlight ? const Color(0xFFDCFCE7) : const Color(0xFFF8FAFC),
        borderRadius: BorderRadius.circular(8),
        border: Border.all(
          color: isHighlight
              ? const Color(0xFFA7F3D0)
              : const Color(0xFFE2E8F0),
        ),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisAlignment: MainAxisAlignment.center,
        children: [
          Text(
            label,
            style: TextStyle(
              color: isHighlight
                  ? const Color(0xFF15803D)
                  : const Color(0xFF64748B),
              fontSize: 9,
              fontWeight: FontWeight.bold,
            ),
          ),
          const SizedBox(height: 2),
          Text(
            value,
            style: TextStyle(
              fontWeight: FontWeight.w900,
              fontSize: 14,
              color: isHighlight
                  ? const Color(0xFF15803D)
                  : const Color(0xFF0F172A),
            ),
          ),
        ],
      ),
    );
  }

  Widget _financeLine(String label, double amount) {
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 3),
      child: Row(
        mainAxisAlignment: MainAxisAlignment.spaceBetween,
        children: [
          Text(label, style: const TextStyle(color: Color(0xFF475569))),
          Text(
            _formatCurrency(amount),
            style: const TextStyle(fontWeight: FontWeight.bold),
          ),
        ],
      ),
    );
  }
}

// -------------------------------------------------------------
// 7. MY TRIPS SCREEN
// -------------------------------------------------------------
class MyTripsScreen extends StatelessWidget {
  const MyTripsScreen({super.key, required this.bookings});
  final List<Map<String, dynamic>> bookings;

  @override
  Widget build(BuildContext context) {
    final active = bookings
        .where((b) => b['status'] != 'Booking Completed')
        .toList();
    final past = bookings
        .where((b) => b['status'] == 'Booking Completed')
        .toList();

    return DefaultTabController(
      length: 2,
      child: Scaffold(
        appBar: AppBar(
          title: const Text(
            'My Trips',
            style: TextStyle(fontWeight: FontWeight.w900),
          ),
          backgroundColor: Colors.white,
          elevation: 0,
          bottom: TabBar(
            tabs: [
              Tab(text: 'Active (${active.length})'),
              Tab(text: 'Past (${past.length})'),
            ],
            labelColor: const Color(0xFF0056D2),
            unselectedLabelColor: const Color(0xFF64748B),
            indicatorColor: const Color(0xFF0056D2),
            indicatorWeight: 3,
          ),
        ),
        body: TabBarView(
          children: [
            _buildTripList(context, active),
            _buildTripList(context, past),
          ],
        ),
      ),
    );
  }

  Widget _buildTripList(
    BuildContext context,
    List<Map<String, dynamic>> trips,
  ) {
    if (trips.isEmpty) {
      return const Center(
        child: Text('No trips found.', style: TextStyle(color: Colors.grey)),
      );
    }

    return ListView.builder(
      itemCount: trips.length,
      padding: const EdgeInsets.all(16),
      itemBuilder: (context, index) {
        final trip = trips[index];
        final isCompleted = trip['status'] == 'Booking Completed';

        return GestureDetector(
          onTap: () {
            Navigator.push(
              context,
              MaterialPageRoute(
                builder: (context) => TripDetailsScreen(trip: trip),
              ),
            );
          },
          child: Container(
            margin: const EdgeInsets.only(bottom: 12),
            padding: const EdgeInsets.all(16),
            decoration: BoxDecoration(
              color: Colors.white,
              borderRadius: BorderRadius.circular(16),
              border: Border.all(color: const Color(0xFFE2E8F0)),
              boxShadow: [
                BoxShadow(color: Colors.black.withValues(alpha: 0.01), blurRadius: 8),
              ],
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  mainAxisAlignment: MainAxisAlignment.spaceBetween,
                  children: [
                    Text(
                      '#${trip['trackingId']}',
                      style: const TextStyle(
                        fontWeight: FontWeight.w900,
                        fontSize: 16,
                      ),
                    ),
                    Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 8,
                        vertical: 4,
                      ),
                      decoration: BoxDecoration(
                        color: isCompleted
                            ? const Color(0xFFD1FAE5)
                            : const Color(0xFFDBEAFE),
                        borderRadius: BorderRadius.circular(20),
                      ),
                      child: Text(
                        trip['status'] ?? 'Pending',
                        style: TextStyle(
                          color: isCompleted
                              ? const Color(0xFF065F46)
                              : const Color(0xFF1E40AF),
                          fontSize: 9,
                          fontWeight: FontWeight.bold,
                        ),
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 4),
                Text(
                  trip['loadingDate'] ?? 'Date',
                  style: const TextStyle(color: Colors.grey, fontSize: 11),
                ),
                const Divider(height: 20),
                Text(
                  '${trip['from']} → ${trip['to']}',
                  style: const TextStyle(
                    fontWeight: FontWeight.bold,
                    color: Color(0xFF334155),
                  ),
                ),
              ],
            ),
          ),
        );
      },
    );
  }
}

// -------------------------------------------------------------
// 8. DRIVER CREATE BOOKING SCREEN
// -------------------------------------------------------------
class DriverCreateBookingScreen extends StatefulWidget {
  const DriverCreateBookingScreen({
    super.key,
    required this.driver,
    required this.bookingEnabled,
  });

  final Map<String, dynamic> driver;
  final bool bookingEnabled;

  @override
  State<DriverCreateBookingScreen> createState() =>
      _DriverCreateBookingScreenState();
}

class _DriverCreateBookingScreenState extends State<DriverCreateBookingScreen> {
  final _formKey = GlobalKey<FormState>();
  final _trackingIdController = TextEditingController();
  final _lrNumberController = TextEditingController();
  final _fromController = TextEditingController();
  final _toController = TextEditingController();
  final _distanceController = TextEditingController();
  final _loadingDateController = TextEditingController();
  final _materialController = TextEditingController();
  final _weightController = TextEditingController();
  final _freightController = TextEditingController();
  final _pickupPhoneController = TextEditingController();
  final _deliveryPhoneController = TextEditingController();

  List<String> _parties = [];
  List<String> _vehicles = [];
  String? _selectedParty;
  String? _selectedVehicle;
  String _paymentMode = 'To Pay';
  bool _loading = true;
  bool _saving = false;

  @override
  void initState() {
    super.initState();
    _trackingIdController.text =
        (100000 + Random().nextInt(900000)).toString();
    _loadingDateController.text = DateTime.now().toIso8601String().substring(
      0,
      10,
    );
    _loadFormData();
  }

  Future<void> _loadFormData() async {
    try {
      final settings = await FirebaseFirestore.instance
          .collection('settings')
          .doc('company_profile')
          .get();
      final bookingEnabled =
          (settings.data() ?? {})['driverBookingEnabled'] != false;
      if (!bookingEnabled) {
        if (mounted) {
          setState(() => _loading = false);
        }
        return;
      }

      final pSnap = await FirebaseFirestore.instance.collection('parties').get();
      final vSnap = await FirebaseFirestore.instance.collection('vehicles').get();
      final bSnap = await FirebaseFirestore.instance.collection('bookings').get();

      final lrNumbers = bSnap.docs
          .map((d) => d.data()['lrNumber']?.toString().trim() ?? '')
          .where((lr) => RegExp(r'^\d+$').hasMatch(lr))
          .toList();
      var nextLr = 1;
      var width = 3;
      for (final lr in lrNumbers) {
        final value = int.tryParse(lr) ?? 0;
        if (value >= nextLr) {
          nextLr = value + 1;
          width = lr.length;
        }
      }

      if (mounted) {
        setState(() {
          _parties = pSnap.docs
              .map((d) => d.data()['name']?.toString() ?? '')
              .where((name) => name.isNotEmpty)
              .toList();
          _vehicles = vSnap.docs
              .map((d) => d.data()['number']?.toString() ?? '')
              .where((number) => number.isNotEmpty)
              .toList();
          _selectedVehicle = widget.driver['vehicle']?.toString().isNotEmpty ==
                  true
              ? widget.driver['vehicle']?.toString()
              : null;
          if (_selectedVehicle != null && !_vehicles.contains(_selectedVehicle)) {
            _vehicles = [_selectedVehicle!, ..._vehicles];
          }
          _lrNumberController.text = nextLr.toString().padLeft(width, '0');
          _loading = false;
        });
      }
    } catch (e) {
      debugPrint('Driver booking form load error: $e');
      if (mounted) setState(() => _loading = false);
    }
  }

  Future<void> _saveBooking() async {
    if (!widget.bookingEnabled) return;
    if (!_formKey.currentState!.validate()) return;
    if (_selectedParty == null || _selectedVehicle == null) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Please select party and vehicle.')),
      );
      return;
    }

    setState(() => _saving = true);
    try {
      final settings = await FirebaseFirestore.instance
          .collection('settings')
          .doc('company_profile')
          .get();
      if ((settings.data() ?? {})['driverBookingEnabled'] == false) {
        throw Exception('Driver booking is disabled by admin.');
      }

      final timestamp = DateTime.now().toIso8601String();
      final bookingRef =
          await FirebaseFirestore.instance.collection('bookings').add({
        'trackingId': _trackingIdController.text.trim(),
        'lrNumber': _lrNumberController.text.trim(),
        'party': _selectedParty,
        'customer': _selectedParty,
        'customerName': _selectedParty,
        'vehicle': _selectedVehicle,
        'vehicleNumber': _selectedVehicle,
        'driver': widget.driver['name'] ?? '',
        'driver2': 'None',
        'from': _fromController.text.trim(),
        'fromLocation': _fromController.text.trim(),
        'to': _toController.text.trim(),
        'toLocation': _toController.text.trim(),
        'pickupPartyNo': _pickupPhoneController.text.trim(),
        'deliveryPartyNo': _deliveryPhoneController.text.trim(),
        'material': _materialController.text.trim(),
        'weight': _weightController.text.trim(),
        'loadingDate': _loadingDateController.text.trim(),
        'billingDistance': _distanceController.text.trim(),
        'freight': parseMoney(_freightController.text),
        'advance': 0,
        'commission': 0,
        'paymentMode': _paymentMode,
        'status': 'Pending',
        'statusHistory': [],
        'createdByDriver': true,
        'createdByDriverName': widget.driver['name'] ?? '',
        'createdAt': timestamp,
        'updatedAt': timestamp,
      });

      await FirebaseFirestore.instance.collection('activity_logs').add({
        'action': 'driver_booking_created',
        'module': 'bookings',
        'summary':
            '${widget.driver['name'] ?? 'Driver'} created booking ${_trackingIdController.text.trim()}',
        'targetId': bookingRef.id,
        'targetType': 'booking',
        'createdAt': timestamp,
        'actorName': widget.driver['name'] ?? 'Driver',
        'actorRole': 'driver',
      });

      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('Booking created successfully.')),
        );
        Navigator.pop(context);
      }
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('Could not create booking: $e')),
        );
      }
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  @override
  void dispose() {
    _trackingIdController.dispose();
    _lrNumberController.dispose();
    _fromController.dispose();
    _toController.dispose();
    _distanceController.dispose();
    _loadingDateController.dispose();
    _materialController.dispose();
    _weightController.dispose();
    _freightController.dispose();
    _pickupPhoneController.dispose();
    _deliveryPhoneController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    if (!widget.bookingEnabled) {
      return Scaffold(
        appBar: AppBar(title: const Text('New Booking')),
        body: const Center(
          child: Padding(
            padding: EdgeInsets.all(24.0),
            child: Text(
              'Driver booking is currently disabled by admin.',
              textAlign: TextAlign.center,
            ),
          ),
        ),
      );
    }

    return Scaffold(
      appBar: AppBar(
        title: const Text(
          'Create Booking',
          style: TextStyle(fontWeight: FontWeight.w900),
        ),
        backgroundColor: Colors.white,
        elevation: 0,
      ),
      body: _loading
          ? const Center(child: CircularProgressIndicator())
          : SafeArea(
              child: SingleChildScrollView(
                padding: const EdgeInsets.all(16.0),
                child: Form(
                  key: _formKey,
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Row(
                        children: [
                          Expanded(
                            child: _buildTextField(
                              controller: _trackingIdController,
                              label: 'Tracking ID',
                              icon: Icons.confirmation_number_outlined,
                              readOnly: true,
                            ),
                          ),
                          const SizedBox(width: 10),
                          Expanded(
                            child: _buildTextField(
                              controller: _lrNumberController,
                              label: 'LR Number',
                              icon: Icons.numbers,
                            ),
                          ),
                        ],
                      ),
                      const SizedBox(height: 14),
                      _buildDropdown(
                        label: 'Party',
                        icon: Icons.business_outlined,
                        value: _selectedParty,
                        items: _parties,
                        onChanged: (value) =>
                            setState(() => _selectedParty = value),
                      ),
                      const SizedBox(height: 14),
                      _buildDropdown(
                        label: 'Vehicle',
                        icon: Icons.local_shipping_outlined,
                        value: _selectedVehicle,
                        items: _vehicles,
                        onChanged: (value) =>
                            setState(() => _selectedVehicle = value),
                      ),
                      const SizedBox(height: 14),
                      _buildTextField(
                        controller: _fromController,
                        label: 'From',
                        icon: Icons.location_on_outlined,
                        validator: (value) =>
                            value == null || value.trim().isEmpty
                                ? 'Required'
                                : null,
                      ),
                      const SizedBox(height: 14),
                      _buildTextField(
                        controller: _toController,
                        label: 'To',
                        icon: Icons.flag_outlined,
                        validator: (value) =>
                            value == null || value.trim().isEmpty
                                ? 'Required'
                                : null,
                      ),
                      const SizedBox(height: 14),
                      Row(
                        children: [
                          Expanded(
                            child: _buildTextField(
                              controller: _distanceController,
                              label: 'Distance KM',
                              icon: Icons.straighten,
                              keyboardType: TextInputType.number,
                            ),
                          ),
                          const SizedBox(width: 10),
                          Expanded(
                            child: _buildDateField(),
                          ),
                        ],
                      ),
                      const SizedBox(height: 14),
                      _buildTextField(
                        controller: _materialController,
                        label: 'Material',
                        icon: Icons.inventory_2_outlined,
                      ),
                      const SizedBox(height: 14),
                      Row(
                        children: [
                          Expanded(
                            child: _buildTextField(
                              controller: _weightController,
                              label: 'Weight',
                              icon: Icons.monitor_weight_outlined,
                              keyboardType: TextInputType.number,
                            ),
                          ),
                          const SizedBox(width: 10),
                          Expanded(
                            child: _buildTextField(
                              controller: _freightController,
                              label: 'Freight Rs',
                              icon: Icons.payments_outlined,
                              keyboardType: TextInputType.number,
                              validator: (value) =>
                                  parseMoney(value) <= 0 ? 'Required' : null,
                            ),
                          ),
                        ],
                      ),
                      const SizedBox(height: 14),
                      Row(
                        children: [
                          Expanded(
                            child: _buildTextField(
                              controller: _pickupPhoneController,
                              label: 'Pickup Phone',
                              icon: Icons.call_outlined,
                              keyboardType: TextInputType.phone,
                            ),
                          ),
                          const SizedBox(width: 10),
                          Expanded(
                            child: _buildTextField(
                              controller: _deliveryPhoneController,
                              label: 'Delivery Phone',
                              icon: Icons.phone_forwarded_outlined,
                              keyboardType: TextInputType.phone,
                            ),
                          ),
                        ],
                      ),
                      const SizedBox(height: 14),
                      DropdownButtonFormField<String>(
                        initialValue: _paymentMode,
                        items: const [
                          DropdownMenuItem(
                            value: 'To Pay',
                            child: Text('To Pay'),
                          ),
                          DropdownMenuItem(value: 'Paid', child: Text('Paid')),
                        ],
                        onChanged: (value) =>
                            setState(() => _paymentMode = value ?? 'To Pay'),
                        decoration: _inputDecoration(
                          'Payment Mode',
                          Icons.account_balance_wallet_outlined,
                        ),
                      ),
                      const SizedBox(height: 24),
                      SizedBox(
                        width: double.infinity,
                        height: 52,
                        child: ElevatedButton.icon(
                          onPressed: _saving ? null : _saveBooking,
                          icon: _saving
                              ? const SizedBox(
                                  width: 18,
                                  height: 18,
                                  child: CircularProgressIndicator(
                                    strokeWidth: 2,
                                    color: Colors.white,
                                  ),
                                )
                              : const Icon(Icons.check_circle_outline),
                          label: Text(
                            _saving ? 'Saving Booking...' : 'Save Booking',
                            style: const TextStyle(
                              fontWeight: FontWeight.bold,
                              fontSize: 16,
                            ),
                          ),
                          style: ElevatedButton.styleFrom(
                            backgroundColor: const Color(0xFF0056D2),
                            foregroundColor: Colors.white,
                            shape: RoundedRectangleBorder(
                              borderRadius: BorderRadius.circular(14),
                            ),
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
    );
  }

  InputDecoration _inputDecoration(String label, IconData icon) {
    return InputDecoration(
      labelText: label,
      prefixIcon: Icon(icon),
      filled: true,
      fillColor: Colors.white,
      border: OutlineInputBorder(borderRadius: BorderRadius.circular(14)),
    );
  }

  Widget _buildTextField({
    required TextEditingController controller,
    required String label,
    required IconData icon,
    TextInputType? keyboardType,
    String? Function(String?)? validator,
    bool readOnly = false,
  }) {
    return TextFormField(
      controller: controller,
      readOnly: readOnly,
      keyboardType: keyboardType,
      validator: validator,
      decoration: _inputDecoration(label, icon),
    );
  }

  Widget _buildDropdown({
    required String label,
    required IconData icon,
    required String? value,
    required List<String> items,
    required ValueChanged<String?> onChanged,
  }) {
    return DropdownButtonFormField<String>(
      initialValue: value,
      items: items
          .map((item) => DropdownMenuItem(value: item, child: Text(item)))
          .toList(),
      onChanged: onChanged,
      validator: (value) => value == null || value.isEmpty ? 'Required' : null,
      decoration: _inputDecoration(label, icon),
      isExpanded: true,
    );
  }

  Widget _buildDateField() {
    return TextFormField(
      controller: _loadingDateController,
      readOnly: true,
      decoration: _inputDecoration('Loading Date', Icons.calendar_today),
      onTap: () async {
        final picked = await showDatePicker(
          context: context,
          initialDate: DateTime.now(),
          firstDate: DateTime(2020),
          lastDate: DateTime(2101),
        );
        if (picked != null) {
          setState(() {
            _loadingDateController.text = picked.toIso8601String().substring(
              0,
              10,
            );
          });
        }
      },
    );
  }
}

// -------------------------------------------------------------
// 8. TRIP TRACKING / ROUTE MAP SCREEN
// -------------------------------------------------------------
class TripTrackingScreen extends StatelessWidget {
  const TripTrackingScreen({super.key, required this.trip});
  final Map<String, dynamic> trip;

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: const Text(
          'Trip Tracking',
          style: TextStyle(fontWeight: FontWeight.w900),
        ),
        backgroundColor: Colors.white,
        elevation: 0,
      ),
      body: Column(
        children: [
          // Map Header
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
            color: const Color(0xFFEFF6FF),
            child: Row(
              mainAxisAlignment: MainAxisAlignment.spaceBetween,
              children: [
                Text(
                  'Trip ID: #${trip['trackingId']}',
                  style: const TextStyle(fontWeight: FontWeight.bold),
                ),
                Text(
                  trip['status'] ?? 'In Transit',
                  style: const TextStyle(
                    color: Color(0xFF0056D2),
                    fontWeight: FontWeight.bold,
                  ),
                ),
              ],
            ),
          ),

          // Custom Painted Vector Map
          Expanded(
            child: Stack(
              children: [
                Positioned.fill(
                  child: Container(
                    color: const Color(0xFFEAF0F6),
                    child: CustomPaint(painter: RouteMapPainter()),
                  ),
                ),
                // Overlay Card
                Positioned(
                  bottom: 16,
                  left: 16,
                  right: 16,
                  child: Container(
                    padding: const EdgeInsets.all(16),
                    decoration: BoxDecoration(
                      color: Colors.white,
                      borderRadius: BorderRadius.circular(16),
                      boxShadow: [
                        BoxShadow(
                          color: Colors.black.withValues(alpha: 0.12),
                          blurRadius: 20,
                          offset: const Offset(0, 4),
                        ),
                      ],
                    ),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Row(
                          children: [
                            const Icon(
                              Icons.my_location,
                              color: Color(0xFF0056D2),
                            ),
                            const SizedBox(width: 8),
                            Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: const [
                                Text(
                                  'Current Location',
                                  style: TextStyle(
                                    color: Colors.grey,
                                    fontSize: 10,
                                    fontWeight: FontWeight.bold,
                                  ),
                                ),
                                Text(
                                  'Jabalpur, MP, India',
                                  style: TextStyle(
                                    fontWeight: FontWeight.bold,
                                    fontSize: 14,
                                  ),
                                ),
                              ],
                            ),
                          ],
                        ),
                        const Divider(height: 20),
                        Row(
                          mainAxisAlignment: MainAxisAlignment.spaceBetween,
                          children: const [
                            Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Text(
                                  'Next Stop',
                                  style: TextStyle(
                                    color: Colors.grey,
                                    fontSize: 10,
                                  ),
                                ),
                                Text(
                                  'Anantapur, AP (1020 KM)',
                                  style: TextStyle(
                                    fontWeight: FontWeight.bold,
                                    fontSize: 12,
                                  ),
                                ),
                              ],
                            ),
                            Column(
                              crossAxisAlignment: CrossAxisAlignment.end,
                              children: [
                                Text(
                                  'ETA',
                                  style: TextStyle(
                                    color: Colors.grey,
                                    fontSize: 10,
                                  ),
                                ),
                                Text(
                                  '02 June 2026',
                                  style: TextStyle(
                                    fontWeight: FontWeight.bold,
                                    fontSize: 12,
                                    color: Color(0xFF0056D2),
                                  ),
                                ),
                              ],
                            ),
                          ],
                        ),
                        const SizedBox(height: 14),
                        SizedBox(
                          width: double.infinity,
                          height: 48,
                          child: FilledButton(
                            onPressed: () => Navigator.pop(context),
                            style: FilledButton.styleFrom(
                              backgroundColor: const Color(0xFF0056D2),
                              shape: RoundedRectangleBorder(
                                borderRadius: BorderRadius.circular(10),
                              ),
                            ),
                            child: const Text(
                              'View Full Route',
                              style: TextStyle(fontWeight: FontWeight.bold),
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

class RouteMapPainter extends CustomPainter {
  @override
  void paint(Canvas canvas, Size size) {
    // Draw Grid Lines (Stylized map look)
    final gridPaint = Paint()
      ..color = Colors.white
      ..strokeWidth = 1.0;

    for (double i = 0; i < size.width; i += 40) {
      canvas.drawLine(Offset(i, 0), Offset(i, size.height), gridPaint);
    }
    for (double j = 0; j < size.height; j += 40) {
      canvas.drawLine(Offset(0, j), Offset(size.width, j), gridPaint);
    }

    // Stylized land roads/rivers
    final roadPaint = Paint()
      ..color = Colors.white.withValues(alpha: 0.6)
      ..strokeWidth = 3.0
      ..style = PaintingStyle.stroke;

    final path = Path()
      ..moveTo(20, size.height * 0.2)
      ..quadraticBezierTo(
        size.width * 0.4,
        size.height * 0.1,
        size.width * 0.8,
        size.height * 0.3,
      )
      ..lineTo(size.width * 0.9, size.height * 0.7);
    canvas.drawPath(path, roadPaint);

    // Main Route Line (Kolkata -> Jabalpur -> Nagpur -> Anantapur)
    final routePaint = Paint()
      ..color = const Color(0xFF0056D2)
      ..strokeWidth = 5.0
      ..strokeCap = StrokeCap.round
      ..style = PaintingStyle.stroke;

    final routePath = Path()
      ..moveTo(size.width * 0.85, size.height * 0.25) // Kolkata
      ..lineTo(size.width * 0.55, size.height * 0.45) // Jabalpur
      ..lineTo(size.width * 0.45, size.height * 0.58) // Nagpur
      ..lineTo(size.width * 0.28, size.height * 0.82); // Anantapur

    canvas.drawPath(routePath, routePaint);

    // City dots
    final dotPaint = Paint()..color = const Color(0xFF0F172A);
    final currentDotPaint = Paint()..color = const Color(0xFFF97316);

    // Kolkata
    canvas.drawCircle(
      Offset(size.width * 0.85, size.height * 0.25),
      6,
      dotPaint,
    );
    // Jabalpur (Current Position Indicator)
    canvas.drawCircle(
      Offset(size.width * 0.55, size.height * 0.45),
      10,
      currentDotPaint,
    );
    canvas.drawCircle(
      Offset(size.width * 0.55, size.height * 0.45),
      6,
      Paint()..color = Colors.white,
    );
    // Nagpur
    canvas.drawCircle(
      Offset(size.width * 0.45, size.height * 0.58),
      6,
      dotPaint,
    );
    // Anantapur
    canvas.drawCircle(
      Offset(size.width * 0.28, size.height * 0.82),
      6,
      dotPaint,
    );

    // Draw Labels
    const textStyle = TextStyle(
      color: Color(0xFF0F172A),
      fontSize: 9,
      fontWeight: FontWeight.bold,
    );

    _drawText(
      canvas,
      'Kolkata',
      Offset(size.width * 0.85 + 8, size.height * 0.25 - 6),
      textStyle,
    );
    _drawText(
      canvas,
      'Jabalpur (Active)',
      Offset(size.width * 0.55 + 12, size.height * 0.45 - 6),
      const TextStyle(
        color: Color(0xFFF97316),
        fontSize: 9,
        fontWeight: FontWeight.bold,
      ),
    );
    _drawText(
      canvas,
      'Nagpur',
      Offset(size.width * 0.45 + 8, size.height * 0.58 - 6),
      textStyle,
    );
    _drawText(
      canvas,
      'Anantapur',
      Offset(size.width * 0.28 + 8, size.height * 0.82 - 6),
      textStyle,
    );
  }

  void _drawText(Canvas canvas, String text, Offset offset, TextStyle style) {
    final tp = TextPainter(
      text: TextSpan(text: text, style: style),
      textDirection: TextDirection.ltr,
    );
    tp.layout();
    tp.paint(canvas, offset);
  }

  @override
  bool shouldRepaint(covariant CustomPainter oldDelegate) => false;
}

// -------------------------------------------------------------
// 9. PROFILE SCREEN (SOS triggers integrated)
// -------------------------------------------------------------
class ProfileScreen extends StatelessWidget {
  const ProfileScreen({
    super.key,
    required this.driver,
    required this.onLogout,
  });
  final Map<String, dynamic> driver;
  final VoidCallback onLogout;

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: const Text(
          'Profile',
          style: TextStyle(fontWeight: FontWeight.w900),
        ),
        backgroundColor: Colors.white,
        elevation: 0,
      ),
      body: SingleChildScrollView(
        padding: const EdgeInsets.all(16.0),
        child: Column(
          children: [
            // Driver Card
            Container(
              padding: const EdgeInsets.all(18),
              decoration: BoxDecoration(
                color: Colors.white,
                borderRadius: BorderRadius.circular(16),
                border: Border.all(color: const Color(0xFFE2E8F0)),
              ),
              child: Row(
                children: [
                  const CircleAvatar(
                    radius: 36,
                    backgroundImage: NetworkImage(
                      'https://images.unsplash.com/photo-1534528741775-53994a69daeb?w=150',
                    ),
                  ),
                  const SizedBox(width: 16),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          driver['name'] ?? 'Sangamesh Somayya Hiremath',
                          style: const TextStyle(
                            fontWeight: FontWeight.w900,
                            fontSize: 18,
                            color: Color(0xFF0F172A),
                          ),
                        ),
                        const SizedBox(height: 4),
                        Text(
                          driver['phone'] ?? '+91 98866 12345',
                          style: const TextStyle(
                            color: Color(0xFF64748B),
                            fontSize: 13,
                          ),
                        ),
                      ],
                    ),
                  ),
                ],
              ),
            ),
            const SizedBox(height: 16),

            // Profile Options List
            Container(
              decoration: BoxDecoration(
                color: Colors.white,
                borderRadius: BorderRadius.circular(16),
                border: Border.all(color: const Color(0xFFE2E8F0)),
              ),
              child: Column(
                children: [
                  _buildProfileTile(
                    context,
                    Icons.person_outline,
                    'Personal Details',
                  ),
                  _buildProfileTile(
                    context,
                    Icons.directions_car_outlined,
                    'Vehicle Details',
                  ),
                  _buildProfileTile(
                    context,
                    Icons.account_balance_outlined,
                    'Bank Details',
                  ),
                  _buildProfileTile(
                    context,
                    Icons.description_outlined,
                    'Documents',
                  ),
                  _buildProfileTile(
                    context,
                    Icons.lock_outline,
                    'Change Password',
                  ),

                  // SOS Trigger
                  Column(
                    children: [
                      ListTile(
                        leading: const Icon(
                          Icons.emergency_share,
                          color: Colors.red,
                        ),
                        title: const Text(
                          'SOS Emergencies & Accidents',
                          style: TextStyle(
                            color: Colors.red,
                            fontWeight: FontWeight.bold,
                          ),
                        ),
                        trailing: const Icon(
                          Icons.chevron_right,
                          color: Colors.red,
                        ),
                        onTap: () => showSOSSheet(context),
                      ),
                      const Divider(height: 1, color: Color(0xFFF1F5F9)),
                    ],
                  ),

                  _buildProfileTile(
                    context,
                    Icons.help_outline,
                    'Help & Support',
                  ),
                  _buildProfileTile(context, Icons.info_outline, 'About Us'),

                  // Logout Button
                  ListTile(
                    leading: const Icon(Icons.logout, color: Colors.red),
                    title: const Text(
                      'Logout',
                      style: TextStyle(
                        color: Colors.red,
                        fontWeight: FontWeight.bold,
                      ),
                    ),
                    onTap: onLogout,
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildProfileTile(BuildContext context, IconData icon, String title) {
    return Column(
      children: [
        ListTile(
          leading: Icon(icon, color: const Color(0xFF0056D2)),
          title: Text(
            title,
            style: const TextStyle(fontWeight: FontWeight.bold, fontSize: 14),
          ),
          trailing: const Icon(Icons.chevron_right, color: Colors.grey),
          onTap: () {},
        ),
        const Divider(height: 1, color: Color(0xFFF1F5F9)),
      ],
    );
  }
}

// -------------------------------------------------------------
// 10. NOTIFICATIONS SCREEN
// -------------------------------------------------------------
class NotificationsScreen extends StatefulWidget {
  const NotificationsScreen({super.key});

  @override
  State<NotificationsScreen> createState() => _NotificationsScreenState();
}

class _NotificationsScreenState extends State<NotificationsScreen> {
  int _selectedTab = 0; // 0 = All, 1 = Unread

  final List<Map<String, dynamic>> _mockNotifications = [
    {
      'title': 'New Trip Assigned',
      'body': 'Trip #979082 has been assigned to you.',
      'date': '28 May 2026, 07:30 AM',
      'unread': true,
    },
    {
      'title': 'Expense Approved',
      'body': 'Your expense of ₹2,500 approved.',
      'date': '28 May 2026, 10:45 AM',
      'unread': false,
    },
    {
      'title': 'Status Update Required',
      'body': 'Please update your trip status.',
      'date': '28 May 2026, 11:15 AM',
      'unread': true,
    },
    {
      'title': 'Salary Credited',
      'body': 'Your salary of ₹23,916 credited.',
      'date': '01 May 2026, 09:30 AM',
      'unread': false,
    },
  ];

  @override
  Widget build(BuildContext context) {
    final filtered = _mockNotifications.where((item) {
      if (_selectedTab == 1) return item['unread'] == true;
      return true;
    }).toList();

    return Scaffold(
      appBar: AppBar(
        title: const Text(
          'Notifications',
          style: TextStyle(fontWeight: FontWeight.w900),
        ),
        backgroundColor: Colors.white,
        elevation: 0,
      ),
      body: Column(
        children: [
          // Filter Tabs
          Padding(
            padding: const EdgeInsets.all(16.0),
            child: Container(
              height: 48,
              decoration: BoxDecoration(
                color: const Color(0xFFE2E8F0),
                borderRadius: BorderRadius.circular(10),
              ),
              child: Row(
                children: [
                  Expanded(
                    child: GestureDetector(
                      onTap: () => setState(() => _selectedTab = 0),
                      child: Container(
                        margin: const EdgeInsets.all(4),
                        alignment: Alignment.center,
                        decoration: BoxDecoration(
                          color: _selectedTab == 0
                              ? Colors.white
                              : Colors.transparent,
                          borderRadius: BorderRadius.circular(8),
                        ),
                        child: Text(
                          'All',
                          style: TextStyle(
                            fontWeight: _selectedTab == 0
                                ? FontWeight.bold
                                : FontWeight.normal,
                            color: _selectedTab == 0
                                ? const Color(0xFF0056D2)
                                : const Color(0xFF64748B),
                          ),
                        ),
                      ),
                    ),
                  ),
                  Expanded(
                    child: GestureDetector(
                      onTap: () => setState(() => _selectedTab = 1),
                      child: Container(
                        margin: const EdgeInsets.all(4),
                        alignment: Alignment.center,
                        decoration: BoxDecoration(
                          color: _selectedTab == 1
                              ? Colors.white
                              : Colors.transparent,
                          borderRadius: BorderRadius.circular(8),
                        ),
                        child: Text(
                          'Unread',
                          style: TextStyle(
                            fontWeight: _selectedTab == 1
                                ? FontWeight.bold
                                : FontWeight.normal,
                            color: _selectedTab == 1
                                ? const Color(0xFF0056D2)
                                : const Color(0xFF64748B),
                          ),
                        ),
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),

          Expanded(
            child: filtered.isEmpty
                ? const Center(
                    child: Text(
                      'No notifications found.',
                      style: TextStyle(color: Colors.grey),
                    ),
                  )
                : ListView.builder(
                    itemCount: filtered.length,
                    padding: const EdgeInsets.symmetric(horizontal: 16),
                    itemBuilder: (context, index) {
                      final item = filtered[index];
                      final isUnread = item['unread'] == true;

                      return Container(
                        margin: const EdgeInsets.only(bottom: 12),
                        padding: const EdgeInsets.all(16),
                        decoration: BoxDecoration(
                          color: Colors.white,
                          borderRadius: BorderRadius.circular(12),
                          border: Border.all(color: const Color(0xFFE2E8F0)),
                        ),
                        child: Row(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Container(
                              padding: const EdgeInsets.all(8),
                              decoration: BoxDecoration(
                                color: isUnread
                                    ? const Color(0xFFEFF6FF)
                                    : const Color(0xFFF1F5F9),
                                shape: BoxShape.circle,
                              ),
                              child: Icon(
                                isUnread
                                    ? Icons.mark_email_unread_outlined
                                    : Icons.mark_email_read_outlined,
                                color: isUnread
                                    ? const Color(0xFF0056D2)
                                    : Colors.grey,
                                size: 20,
                              ),
                            ),
                            const SizedBox(width: 14),
                            Expanded(
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  Row(
                                    mainAxisAlignment:
                                        MainAxisAlignment.spaceBetween,
                                    children: [
                                      Text(
                                        item['title'],
                                        style: TextStyle(
                                          fontWeight: isUnread
                                              ? FontWeight.bold
                                              : FontWeight.normal,
                                          fontSize: 14,
                                          color: const Color(0xFF0F172A),
                                        ),
                                      ),
                                      if (isUnread)
                                        Container(
                                          width: 8,
                                          height: 8,
                                          decoration: const BoxDecoration(
                                            color: Color(0xFF0056D2),
                                            shape: BoxShape.circle,
                                          ),
                                        ),
                                    ],
                                  ),
                                  const SizedBox(height: 4),
                                  Text(
                                    item['body'],
                                    style: const TextStyle(
                                      color: Color(0xFF475569),
                                      fontSize: 12,
                                    ),
                                  ),
                                  const SizedBox(height: 8),
                                  Text(
                                    item['date'],
                                    style: TextStyle(
                                      color: Colors.grey[500],
                                      fontSize: 10,
                                    ),
                                  ),
                                ],
                              ),
                            ),
                          ],
                        ),
                      );
                    },
                  ),
          ),
        ],
      ),
    );
  }
}

// -------------------------------------------------------------
// CHECKLIST FUNCTIONS: SOS, REPAIRS, POD UPLOADER
// -------------------------------------------------------------

// SOS Sheet (Police/Legal Support/Command Center)
void showSOSSheet(BuildContext context) {
  showModalBottomSheet<void>(
    context: context,
    showDragHandle: true,
    backgroundColor: Colors.white,
    builder: (context) {
      return Padding(
        padding: const EdgeInsets.fromLTRB(16, 0, 16, 24),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const Row(
              children: [
                Icon(Icons.warning_amber_rounded, color: Colors.red, size: 28),
                SizedBox(width: 8),
                Text(
                  'SOS EMERGENCY SERVICES',
                  style: TextStyle(
                    fontSize: 18,
                    fontWeight: FontWeight.w900,
                    color: Colors.red,
                  ),
                ),
              ],
            ),
            const SizedBox(height: 8),
            const Text(
              'Select a contact below to dial immediately. Ensure you are in a safe location before calling.',
              style: TextStyle(color: Color(0xFF64748B), fontSize: 12),
            ),
            const SizedBox(height: 16),
            _buildSOSListTile(
              context,
              Icons.local_police,
              'Police & Local Authorities',
              'Dial 112 / 100 for accidents, road blockages, or safety issues.',
              '112',
            ),
            _buildSOSListTile(
              context,
              Icons.medical_services,
              'Ambulance & Medical Assistance',
              'Dial 102 / 108 for medical support and emergency treatment.',
              '102',
            ),
            _buildSOSListTile(
              context,
              Icons.admin_panel_settings,
              'VEL Command Center (Admin Hotline)',
              'Dial company admin desk for dispatch help and support coordination.',
              '+91 98866 12345',
            ),
            _buildSOSListTile(
              context,
              Icons.gavel,
              'Highway Patrol & Legal Desk',
              'Dial 1033 for highway breakdowns, towing, or legal issues.',
              '1033',
            ),
          ],
        ),
      );
    },
  );
}

Widget _buildSOSListTile(
  BuildContext context,
  IconData icon,
  String title,
  String subtitle,
  String number,
) {
  return ListTile(
    leading: CircleAvatar(
      backgroundColor: Colors.red.withValues(alpha: 0.1),
      child: Icon(icon, color: Colors.red),
    ),
    title: Text(
      title,
      style: const TextStyle(fontWeight: FontWeight.bold, fontSize: 14),
    ),
    subtitle: Text(subtitle, style: const TextStyle(fontSize: 11)),
    trailing: const Icon(Icons.call, color: Colors.green),
    onTap: () {
      Navigator.pop(context);
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text('Simulating call to emergency service: $number'),
          backgroundColor: Colors.red,
        ),
      );
    },
  );
}

// Service & Repairs Coordinator
void showServiceRequestSheet(BuildContext context, Map<String, dynamic> trip) {
  final odoController = TextEditingController();
  final descController = TextEditingController();
  String issueType = 'Mechanical';
  XFile? issuePhoto;
  final picker = ImagePicker();
  bool submitting = false;

  showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    showDragHandle: true,
    backgroundColor: Colors.white,
    builder: (context) {
      return StatefulBuilder(
        builder: (context, setSheetState) {
          return Padding(
            padding: EdgeInsets.fromLTRB(
              16,
              0,
              16,
              MediaQuery.of(context).viewInsets.bottom + 24,
            ),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const Row(
                  children: [
                    Icon(Icons.build_circle, color: Colors.indigo, size: 28),
                    SizedBox(width: 8),
                    Text(
                      'Request Service & Repairs',
                      style: TextStyle(
                        fontSize: 18,
                        fontWeight: FontWeight.w900,
                        color: Colors.indigo,
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 4),
                Text(
                  'Report vehicle breakdown for Truck: ${trip['vehicle']}',
                  style: const TextStyle(
                    color: Color(0xFF64748B),
                    fontSize: 12,
                  ),
                ),
                const SizedBox(height: 16),

                DropdownButtonFormField<String>(
                  initialValue: issueType,
                  items: const [
                    DropdownMenuItem(
                      value: 'Mechanical',
                      child: Text('Mechanical / Engine Issue'),
                    ),
                    DropdownMenuItem(
                      value: 'Electrical',
                      child: Text('Electrical / Lighting'),
                    ),
                    DropdownMenuItem(
                      value: 'Tire Puncture',
                      child: Text('Tire Puncture / Alignment'),
                    ),
                    DropdownMenuItem(
                      value: 'Engine Overheat',
                      child: Text('Engine Overheat'),
                    ),
                    DropdownMenuItem(
                      value: 'Other',
                      child: Text('Other Issue'),
                    ),
                  ],
                  onChanged: (val) => setSheetState(() => issueType = val!),
                  decoration: const InputDecoration(
                    labelText: 'Issue Type',
                    border: OutlineInputBorder(),
                  ),
                ),
                const SizedBox(height: 12),

                TextField(
                  controller: odoController,
                  keyboardType: TextInputType.number,
                  decoration: const InputDecoration(
                    labelText: 'Current Odometer (km)',
                    border: OutlineInputBorder(),
                  ),
                ),
                const SizedBox(height: 12),

                TextField(
                  controller: descController,
                  maxLines: 2,
                  decoration: const InputDecoration(
                    labelText: 'Provide details about the issue',
                    hintText:
                        'e.g. Engine oil leakage near radiator. Low pressure.',
                    border: OutlineInputBorder(),
                  ),
                ),
                const SizedBox(height: 12),

                // Camera Photo Capture for Issue
                GestureDetector(
                  onTap: () {
                    showModalBottomSheet(
                      context: context,
                      builder: (BuildContext ctx) {
                        return SafeArea(
                          child: Column(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              ListTile(
                                leading: const Icon(Icons.camera_alt),
                                title: const Text('Take Photo'),
                                onTap: () async {
                                  Navigator.pop(ctx);
                                  final img = await picker.pickImage(
                                    source: ImageSource.camera,
                                    imageQuality: 70,
                                  );
                                  if (img != null) {
                                    setSheetState(() => issuePhoto = img);
                                  }
                                },
                              ),
                              ListTile(
                                leading: const Icon(Icons.photo_library),
                                title: const Text('Upload from Gallery'),
                                onTap: () async {
                                  Navigator.pop(ctx);
                                  final img = await picker.pickImage(
                                    source: ImageSource.gallery,
                                    imageQuality: 70,
                                  );
                                  if (img != null) {
                                    setSheetState(() => issuePhoto = img);
                                  }
                                },
                              ),
                            ],
                          ),
                        );
                      },
                    );
                  },
                  child: Container(
                    width: double.infinity,
                    height: 90,
                    decoration: BoxDecoration(
                      color: const Color(0xFFF8FAFC),
                      borderRadius: BorderRadius.circular(10),
                      border: Border.all(color: const Color(0xFFE2E8F0)),
                    ),
                    child: issuePhoto == null
                        ? const Row(
                            mainAxisAlignment: MainAxisAlignment.center,
                            children: [
                              Icon(
                                Icons.add_a_photo_outlined,
                                color: Colors.indigo,
                              ),
                              SizedBox(width: 8),
                              Text(
                                'Capture Breakdown Photo',
                                style: TextStyle(
                                  color: Colors.indigo,
                                  fontWeight: FontWeight.bold,
                                  fontSize: 13,
                                ),
                              ),
                            ],
                          )
                        : Stack(
                            children: [
                              Positioned.fill(
                                child: ClipRRect(
                                  borderRadius: BorderRadius.circular(10),
                                  child: Image.file(
                                    File(issuePhoto!.path),
                                    fit: BoxFit.cover,
                                  ),
                                ),
                              ),
                              Positioned(
                                top: 4,
                                right: 4,
                                child: CircleAvatar(
                                  backgroundColor: Colors.red,
                                  radius: 12,
                                  child: IconButton(
                                    icon: const Icon(
                                      Icons.close,
                                      size: 8,
                                      color: Colors.white,
                                    ),
                                    onPressed: () =>
                                        setSheetState(() => issuePhoto = null),
                                  ),
                                ),
                              ),
                            ],
                          ),
                  ),
                ),
                const SizedBox(height: 20),

                // Submit button
                SizedBox(
                  width: double.infinity,
                  height: 52,
                  child: FilledButton(
                    onPressed: submitting
                        ? null
                        : () async {
                            final odo = odoController.text.trim();
                            final desc = descController.text.trim();
                            if (odo.isEmpty || desc.isEmpty) {
                              ScaffoldMessenger.of(context).showSnackBar(
                                const SnackBar(
                                  content: Text(
                                    'Please fill out odometer and issue details.',
                                  ),
                                ),
                              );
                              return;
                            }

                            setSheetState(() => submitting = true);
                            try {
                              final mockPhotoUrl = issuePhoto != null
                                  ? "https://firebasestorage.googleapis.com/v0/b/veerashiava-express-logistics.appspot.com/o/mock-repairs%2Fissue_${DateTime.now().millisecondsSinceEpoch}.jpg?alt=media"
                                  : "";
                              final timestamp = DateTime.now()
                                  .toIso8601String();

                              await FirebaseFirestore.instance
                                  .collection('service_requests')
                                  .add({
                                    'bookingId': trip['id'],
                                    'trackingId': trip['trackingId'],
                                    'vehicleNumber': trip['vehicle'] ?? '',
                                    'driverName': trip['driver'] ?? '',
                                    'odometer': double.tryParse(odo) ?? 0.0,
                                    'issueType': issueType,
                                    'description': desc,
                                    'photoUrl': mockPhotoUrl,
                                    'createdAt': timestamp,
                                    'status': 'Pending Assistance',
                                  });

                              await FirebaseFirestore.instance
                                  .collection('activity_logs')
                                  .add({
                                    'action': 'service_request_submitted',
                                    'module': 'bookings',
                                    'summary':
                                        '${trip['driver']} submitted mechanical breakdown report for vehicle ${trip['vehicle']}',
                                    'targetId': trip['id'],
                                    'targetType': 'booking',
                                    'createdAt': timestamp,
                                    'actorName': trip['driver'] ?? 'System',
                                    'actorRole': 'driver',
                                  });

                              if (context.mounted) {
                                ScaffoldMessenger.of(context).showSnackBar(
                                  const SnackBar(
                                    content: Text(
                                      'Repair request submitted to VEL Command! Help is on the way. 🛠️',
                                    ),
                                  ),
                                );
                                Navigator.pop(context);
                              }
                            } catch (e) {
                              if (context.mounted) {
                                ScaffoldMessenger.of(context).showSnackBar(
                                  SnackBar(
                                    content: Text(
                                      'Error submitting request: $e',
                                    ),
                                  ),
                                );
                              }
                            } finally {
                              setSheetState(() => submitting = false);
                            }
                          },
                    style: FilledButton.styleFrom(
                      backgroundColor: Colors.indigo,
                    ),
                    child: submitting
                        ? const CircularProgressIndicator(color: Colors.white)
                        : const Text(
                            'Submit Support Request',
                            style: TextStyle(fontWeight: FontWeight.bold),
                          ),
                  ),
                ),
              ],
            ),
          );
        },
      );
    },
  );
}

// Upload POD (Proof of Delivery)
void showPODUploadSheet(BuildContext context, Map<String, dynamic> trip) {
  final receiverController = TextEditingController();
  final remarksController = TextEditingController();
  XFile? podPhoto;
  final picker = ImagePicker();
  bool submitting = false;

  showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    showDragHandle: true,
    backgroundColor: Colors.white,
    builder: (context) {
      return StatefulBuilder(
        builder: (context, setSheetState) {
          return Padding(
            padding: EdgeInsets.fromLTRB(
              16,
              0,
              16,
              MediaQuery.of(context).viewInsets.bottom + 24,
            ),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const Row(
                  children: [
                    Icon(
                      Icons.cloud_upload_outlined,
                      color: Colors.purple,
                      size: 28,
                    ),
                    SizedBox(width: 8),
                    Text(
                      'Upload Proof of Delivery (POD)',
                      style: TextStyle(
                        fontSize: 18,
                        fontWeight: FontWeight.w900,
                        color: Colors.purple,
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 4),
                Text(
                  'Submit receiver signed receipt for Trip: #${trip['trackingId']}',
                  style: const TextStyle(
                    color: Color(0xFF64748B),
                    fontSize: 12,
                  ),
                ),
                const SizedBox(height: 16),

                TextField(
                  controller: receiverController,
                  decoration: const InputDecoration(
                    labelText: 'Receiver / Consignee Name',
                    hintText: 'e.g. Ramesh Kumar',
                    border: OutlineInputBorder(),
                  ),
                ),
                const SizedBox(height: 12),

                TextField(
                  controller: remarksController,
                  decoration: const InputDecoration(
                    labelText: 'Remarks / Material Status',
                    hintText: 'e.g. Delivered OK, no damage.',
                    border: OutlineInputBorder(),
                  ),
                ),
                const SizedBox(height: 12),

                // Photo selector for POD
                GestureDetector(
                  onTap: () {
                    showModalBottomSheet(
                      context: context,
                      builder: (BuildContext ctx) {
                        return SafeArea(
                          child: Column(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              ListTile(
                                leading: const Icon(Icons.camera_alt),
                                title: const Text('Take Photo'),
                                onTap: () async {
                                  Navigator.pop(ctx);
                                  final img = await picker.pickImage(
                                    source: ImageSource.camera,
                                    imageQuality: 80,
                                  );
                                  if (img != null) {
                                    setSheetState(() => podPhoto = img);
                                  }
                                },
                              ),
                              ListTile(
                                leading: const Icon(Icons.photo_library),
                                title: const Text('Upload from Gallery'),
                                onTap: () async {
                                  Navigator.pop(ctx);
                                  final img = await picker.pickImage(
                                    source: ImageSource.gallery,
                                    imageQuality: 80,
                                  );
                                  if (img != null) {
                                    setSheetState(() => podPhoto = img);
                                  }
                                },
                              ),
                            ],
                          ),
                        );
                      },
                    );
                  },
                  child: Container(
                    width: double.infinity,
                    height: 100,
                    decoration: BoxDecoration(
                      color: const Color(0xFFF8FAFC),
                      borderRadius: BorderRadius.circular(10),
                      border: Border.all(color: const Color(0xFFE2E8F0)),
                    ),
                    child: podPhoto == null
                        ? const Row(
                            mainAxisAlignment: MainAxisAlignment.center,
                            children: [
                              Icon(
                                Icons.add_photo_alternate_outlined,
                                color: Colors.purple,
                              ),
                              SizedBox(width: 8),
                              Text(
                                'Select POD Photo',
                                style: TextStyle(
                                  color: Colors.purple,
                                  fontWeight: FontWeight.bold,
                                  fontSize: 13,
                                ),
                              ),
                            ],
                          )
                        : Stack(
                            children: [
                              Positioned.fill(
                                child: ClipRRect(
                                  borderRadius: BorderRadius.circular(10),
                                  child: Image.file(
                                    File(podPhoto!.path),
                                    fit: BoxFit.cover,
                                  ),
                                ),
                              ),
                              Positioned(
                                top: 4,
                                right: 4,
                                child: CircleAvatar(
                                  backgroundColor: Colors.red,
                                  radius: 12,
                                  child: IconButton(
                                    icon: const Icon(
                                      Icons.close,
                                      size: 8,
                                      color: Colors.white,
                                    ),
                                    onPressed: () =>
                                        setSheetState(() => podPhoto = null),
                                  ),
                                ),
                              ),
                            ],
                          ),
                  ),
                ),
                const SizedBox(height: 20),

                // Submit button
                SizedBox(
                  width: double.infinity,
                  height: 52,
                  child: FilledButton(
                    onPressed: submitting
                        ? null
                        : () async {
                            final receiver = receiverController.text.trim();
                            if (receiver.isEmpty || podPhoto == null) {
                              ScaffoldMessenger.of(context).showSnackBar(
                                const SnackBar(
                                  content: Text(
                                    'Please select POD photo and enter receiver name.',
                                  ),
                                ),
                              );
                              return;
                            }

                            setSheetState(() => submitting = true);
                            try {
                              final mockPodUrl =
                                  "https://firebasestorage.googleapis.com/v0/b/veerashiava-express-logistics.appspot.com/o/mock-pods%2Fpod_${DateTime.now().millisecondsSinceEpoch}.jpg?alt=media";
                              final timestamp = DateTime.now()
                                  .toIso8601String();

                              // Update booking document in Firestore
                              await FirebaseFirestore.instance
                                  .collection('bookings')
                                  .doc(trip['id'])
                                  .update({
                                    'podUrl': mockPodUrl,
                                    'podReceiverName': receiver,
                                    'podUploadedAt': timestamp,
                                    'podStatus': 'Uploaded',
                                    'status':
                                        'Booking Completed', // Deliver and complete the booking flow
                                  });

                              await FirebaseFirestore.instance
                                  .collection('activity_logs')
                                  .add({
                                    'action': 'driver_pod_uploaded',
                                    'module': 'bookings',
                                    'summary':
                                        '${trip['driver']} uploaded POD and completed booking #${trip['trackingId']}',
                                    'targetId': trip['id'],
                                    'targetType': 'booking',
                                    'createdAt': timestamp,
                                    'actorName': trip['driver'] ?? 'System',
                                    'actorRole': 'driver',
                                  });

                              if (context.mounted) {
                                ScaffoldMessenger.of(context).showSnackBar(
                                  const SnackBar(
                                    content: Text(
                                      'POD uploaded successfully! Booking completed. ✅',
                                    ),
                                  ),
                                );
                                Navigator.pop(context);
                              }
                            } catch (e) {
                              if (context.mounted) {
                                ScaffoldMessenger.of(context).showSnackBar(
                                  SnackBar(content: Text('Error: $e')),
                                );
                              }
                            } finally {
                              setSheetState(() => submitting = false);
                            }
                          },
                    style: FilledButton.styleFrom(
                      backgroundColor: Colors.purple,
                    ),
                    child: submitting
                        ? const CircularProgressIndicator(color: Colors.white)
                        : const Text(
                            'Upload POD & Complete Trip',
                            style: TextStyle(fontWeight: FontWeight.bold),
                          ),
                  ),
                ),
              ],
            ),
          );
        },
      );
    },
  );
}
