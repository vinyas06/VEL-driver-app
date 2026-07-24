import 'dart:convert';
import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';

class DriverApiException implements Exception {
  DriverApiException(this.message);
  final String message;

  @override
  String toString() => message;
}

class DriverApiClient {
  DriverApiClient._();

  static final DriverApiClient instance = DriverApiClient._();
  static const String baseUrl = String.fromEnvironment(
    'VEL_API_BASE_URL',
    defaultValue: 'https://vel-backend-5l0o.onrender.com',
  );
  static const _tokenKey = 'driverApiAccessToken';
  static const _refreshKey = 'driverApiRefreshToken';

  Future<bool> get hasSession async {
    final prefs = await SharedPreferences.getInstance();
    return (prefs.getString(_tokenKey) ?? '').isNotEmpty &&
        (prefs.getString(_refreshKey) ?? '').isNotEmpty;
  }

  Future<Map<String, dynamic>> login(String username, String password) async {
    final response = await http
        .post(
          Uri.parse('$baseUrl/api/auth/login'),
          headers: const {'Content-Type': 'application/json'},
          body: jsonEncode({
            'companyKey': 'vel',
            'username': username.trim().toLowerCase(),
            'password': password,
          }),
        )
        .timeout(const Duration(seconds: 25));
    final data = Map<String, dynamic>.from(_decode(response) as Map);
    final user = Map<String, dynamic>.from(data['user'] as Map);
    if (user['role'] != 'driver') {
      throw DriverApiException('This account is not a driver account.');
    }
    await _saveTokens(data);
    return user;
  }

  Future<void> logout() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.remove(_tokenKey);
    await prefs.remove(_refreshKey);
  }

  Future<dynamic> getJson(String path, {Map<String, String>? query}) async {
    final uri = Uri.parse('$baseUrl$path').replace(queryParameters: query);
    return _request((headers) => http.get(uri, headers: headers));
  }

  Future<dynamic> postJson(
    String path,
    Map<String, dynamic> body, {
    required String idempotencyKey,
  }) async {
    return _request(
      (headers) => http.post(
        Uri.parse('$baseUrl$path'),
        headers: {...headers, 'Idempotency-Key': idempotencyKey},
        body: jsonEncode(body),
      ),
    );
  }

  Future<Map<String, String>> headers() async {
    final prefs = await SharedPreferences.getInstance();
    return {
      'Content-Type': 'application/json',
      'Authorization': 'Bearer ${prefs.getString(_tokenKey) ?? ''}',
    };
  }

  Future<dynamic> _request(
    Future<http.Response> Function(Map<String, String> headers) request,
  ) async {
    var response = await request(await headers()).timeout(
      const Duration(seconds: 30),
    );
    if (response.statusCode == 401 ||
        (response.statusCode == 403 &&
            response.body.toLowerCase().contains('expired session token'))) {
      await _refresh();
      response = await request(await headers()).timeout(
        const Duration(seconds: 30),
      );
    }
    return _decode(response);
  }

  Future<void> _refresh() async {
    final prefs = await SharedPreferences.getInstance();
    final refreshToken = prefs.getString(_refreshKey) ?? '';
    if (refreshToken.isEmpty) {
      throw DriverApiException('Your session has expired. Sign in again.');
    }
    final response = await http
        .post(
          Uri.parse('$baseUrl/api/auth/refresh'),
          headers: const {'Content-Type': 'application/json'},
          body: jsonEncode({'refreshToken': refreshToken}),
        )
        .timeout(const Duration(seconds: 25));
    final data = Map<String, dynamic>.from(_decode(response) as Map);
    await _saveTokens(data);
  }

  Future<void> _saveTokens(Map<String, dynamic> data) async {
    final token = data['token']?.toString() ?? '';
    final refresh = data['refreshToken']?.toString() ?? '';
    if (token.isEmpty || refresh.isEmpty) {
      throw DriverApiException('The server returned an incomplete session.');
    }
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_tokenKey, token);
    await prefs.setString(_refreshKey, refresh);
  }

  dynamic _decode(http.Response response) {
    dynamic data;
    try {
      data = response.body.isEmpty ? <String, dynamic>{} : jsonDecode(response.body);
    } catch (_) {
      throw DriverApiException('The server returned an unreadable response.');
    }
    if (response.statusCode < 200 || response.statusCode >= 300) {
      final message = data is Map
          ? data['error']?.toString()
          : 'Request failed (${response.statusCode}).';
      throw DriverApiException(message ?? 'Request failed.');
    }
    return data;
  }
}
