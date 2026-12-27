import 'dart:async';
import 'package:dio/dio.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'network/api_constants.dart';

final apiClientProvider = Provider<ApiClient>((ref) {
  return ApiClient();
});

class ApiClient {
  late final Dio _dio;

  static String get baseUrl => ApiConstants.baseUrl;

  ApiClient() {
    _dio = Dio(
      BaseOptions(
        baseUrl: baseUrl,
        connectTimeout: const Duration(seconds: 30),
        receiveTimeout: const Duration(seconds: 30),
        headers: {
          'Accept': 'application/json',
          'Content-Type': 'application/json',
        },
        validateStatus: (status) => status != null && status < 500,
      ),
    );

    _dio.interceptors.add(
      InterceptorsWrapper(
        onRequest: (options, handler) async {
          final currentBaseUrl = ApiConstants.baseUrl;
          options.baseUrl = currentBaseUrl;
          _dio.options.baseUrl = currentBaseUrl;

          // Retrieve token from storage
          final prefs = await SharedPreferences.getInstance();
          final token = prefs.getString('auth_token');
          final isAuthRoute =
              options.path.contains('/auth/login') ||
              options.path == '/auth/login';
          if (token != null) {
            options.headers['Authorization'] = 'Bearer $token';
          } else if (!isAuthRoute) {
            // Cancel request immediately if there's no auth token and it's not an auth route
            return handler.reject(
              DioException(
                requestOptions: options,
                error: 'Unauthorized: No auth token found.',
                type: DioExceptionType.cancel,
              ),
            );
          }
          return handler.next(options);
        },
        onResponse: (response, handler) async {
          final remoteDomain = response.headers.value('x-server-domain');
          if (remoteDomain != null) {
            unawaited(ApiConstants.syncFromBackendDomain(remoteDomain));
          }

          final isGet = response.requestOptions.method.toUpperCase() == 'GET';
          if (isGet && response.statusCode == 429) {
            final extra = Map<String, dynamic>.from(
              response.requestOptions.extra,
            );
            final retryCount = (extra['retry_429_count'] as int?) ?? 0;
            final retryAfterSec = parseRetryAfterSeconds(
              response.headers,
              fallback: 2,
            );
            if (retryCount < 1 && retryAfterSec <= 5) {
              extra['retry_429_count'] = retryCount + 1;
              response.requestOptions.extra = extra;
              final jitterMs = response.requestOptions.path.hashCode.abs() % 400;
              await Future.delayed(
                Duration(milliseconds: (retryAfterSec * 1000) + jitterMs),
              );
              try {
                final retried = await _dio.fetch(response.requestOptions);
                return handler.resolve(retried);
              } catch (_) {
                return handler.next(response);
              }
            }
          }

          return handler.next(response);
        },
        onError: (DioException e, handler) async {
          // Handle 401 Unauthorized globally to protect client session
          // 403 Forbidden means insufficient permissions, but the session is still valid
          if (e.response?.statusCode == 401) {
            final prefs = await SharedPreferences.getInstance();
            await prefs.remove('auth_token');
            await prefs.remove('current_user');
          }

          // Retry logic for safe, idempotent GET requests on timeouts or transient DB/server errors
          final isGet = e.requestOptions.method.toUpperCase() == 'GET';
          final statusCode = e.response?.statusCode;
          final isTimeout = e.type == DioExceptionType.connectionTimeout ||
              e.type == DioExceptionType.receiveTimeout ||
              e.type == DioExceptionType.sendTimeout;
          final isConnectionDrop = e.type == DioExceptionType.connectionError;
          final isTransientServer = statusCode == 502 ||
              statusCode == 503 ||
              statusCode == 504 ||
              (statusCode == 500 && _isTransientDbErrorData(e.response?.data));

          if (isGet && (isTimeout || isConnectionDrop || isTransientServer)) {
            final extra = Map<String, dynamic>.from(e.requestOptions.extra);
            final retryCount = (extra['retry_count'] as int?) ?? 0;
            if (retryCount < 3) {
              extra['retry_count'] = retryCount + 1;
              e.requestOptions.extra = extra;

              // Staggered backoff so concurrent retries do not hit the database simultaneously
              final jitterMs =
                  (e.requestOptions.path.hashCode.abs() + retryCount * 137) %
                  400;
              final delayMs = (600 * (retryCount + 1)) + jitterMs;
              await Future.delayed(Duration(milliseconds: delayMs));
              try {
                final response = await _dio.fetch(e.requestOptions);
                return handler.resolve(response);
              } catch (err) {
                if (err is DioException) {
                  return handler.next(err);
                }
                return handler.next(
                  DioException(requestOptions: e.requestOptions, error: err),
                );
              }
            }
          }

          return handler.next(e);
        },
      ),
    );
  }

  Dio get client => _dio;

  bool _isTransientDbErrorData(dynamic data) {
    final text = data?.toString().toLowerCase() ?? '';
    if (text.isEmpty) return false;
    return text.contains('sqlstate[hy000]') ||
        text.contains('[2002]') ||
        text.contains('[2006]') ||
        text.contains('[1040]') ||
        text.contains('[1203]') ||
        text.contains('[1226]') ||
        text.contains('operation not permitted') ||
        text.contains('too many connections') ||
        text.contains('max_user_connections') ||
        text.contains('server has gone away') ||
        text.contains('connection refused') ||
        text.contains('lost connection') ||
        text.contains('database_unavailable');
  }

  static const String rateLimitMessage =
      'داواکارییەکان زۆرن، تکایە چەند چرکەیەک چاوەڕێ بکە و دووبارە هەوڵبدەرەوە.';

  static int parseRetryAfterSeconds(Headers? headers, {int fallback = 2}) {
    final raw = headers?.value('retry-after')?.trim();
    final parsed = raw != null ? int.tryParse(raw) : null;
    if (parsed == null || parsed <= 0) return fallback;
    return parsed.clamp(1, 60);
  }

  static bool isRateLimitError(Object error) {
    final text = error.toString().toLowerCase();
    return text.contains('429') ||
        text.contains('too many attempts') ||
        text.contains('too many requests') ||
        text.contains('داواکارییەکان زۆرن');
  }

  String formatInvalidStatusError(int? statusCode, dynamic data) {
    if (statusCode == 429) {
      return extractErrorMessage(data, defaultMsg: rateLimitMessage);
    }
    return extractErrorMessage(
      data,
      defaultMsg:
          'سێرڤەر کۆدی نادروستی گەڕاندەوە (Server returned invalid code): $statusCode',
    );
  }

  String _sanitizeMessage(String msg) {
    final lower = msg.toLowerCase();
    if (lower.contains('too many attempts') ||
        lower.contains('too many requests')) {
      return rateLimitMessage;
    }
    if (lower.contains('sqlstate[') ||
        lower.contains('connection: mysql') ||
        lower.contains('personal_access_tokens') ||
        lower.contains('database_unavailable') ||
        lower.contains('operation not permitted')) {
      return 'سێرڤەر لە ئێستادا سەرقاڵە یان پەیوەندی بە بنکەی دراوەوە پچڕاوە. تکایە دووبارە هەوڵبدەرەوە.';
    }
    if (lower.contains('phone') &&
        (lower.contains('taken') ||
            lower.contains('unique') ||
            lower.contains('already'))) {
      return 'ئەم ژمارەی مۆبایلە پێشتر بەکارهاتووە';
    }
    return msg;
  }

  // Helper to extract error message from response data directly
  String extractErrorMessage(
    dynamic data, {
    String defaultMsg = 'ژمارەی مۆبایل یان وشەی نهێنی هەڵەیە',
  }) {
    if (data is Map) {
      if (data['errors'] != null && data['errors'] is Map) {
        final errors = data['errors'] as Map;
        if (errors.isNotEmpty) {
          final firstError = errors.values.first;
          if (firstError is List && firstError.isNotEmpty) {
            return _sanitizeMessage(firstError.first.toString());
          } else if (firstError != null) {
            return _sanitizeMessage(firstError.toString());
          }
        }
      }
      if (data['message'] != null && data['message'].toString().isNotEmpty) {
        return _sanitizeMessage(data['message'].toString());
      }
    }
    return _sanitizeMessage(defaultMsg);
  }

  // Error parser helper
  String parseError(dynamic error) {
    if (error is DioException) {
      if (error.response != null && error.response!.data != null) {
        return extractErrorMessage(
          error.response!.data,
          defaultMsg: error.message ?? 'هەڵەی نادیار',
        );
      }
      switch (error.type) {
        case DioExceptionType.connectionTimeout:
        case DioExceptionType.receiveTimeout:
        case DioExceptionType.sendTimeout:
          return 'پەیوەندی بە سێرڤەرەوە پچڕا. تکایە دووبارە هەوڵ بدەرەوە.';
        case DioExceptionType.connectionError:
          return 'هێڵی ئینتەرنێتت پچڕاوە.';
        default:
          final detail = error.message ?? error.error?.toString();
          return 'هەڵەیەک ڕوویدا: ${detail?.isNotEmpty == true ? detail : error.type.name}';
      }
    } else if (error is Map) {
      return extractErrorMessage(error);
    }
    return error.toString();
  }
}
