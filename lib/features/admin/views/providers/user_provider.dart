import 'dart:async';
import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../../core/api_client.dart';
import '../../../../core/sync/pusher_service.dart';
import '../../../auth/models/user_model.dart';
import '../../../auth/providers/auth_provider.dart';

class UserAdminNotifier extends AsyncNotifier<Map<String, dynamic>> {
  bool _isRefreshing = false;
  bool _pendingRefresh = false;

  @override
  FutureOr<Map<String, dynamic>> build() async {
    final user = ref.watch(authProvider.select((state) => state.user));
    if (user == null) {
      return {'users': <UserModel>[], 'roles': []};
    }
    final role = user.role.toLowerCase();
    if (role != 'admin' && role != 'owner') {
      return {'users': <UserModel>[], 'roles': []};
    }
    final api = ref.watch(apiClientProvider);
    final pusher = ref.watch(pusherServiceProvider);

    void onUsersEvent(Map<String, dynamic> eventData) {
      debugPrint("Realtime update received for userAdminProvider: $eventData");
      unawaited(refreshSilently());
    }

    pusher.subscribeToChannel('private-users', onUsersEvent);
    pusher.subscribeToChannel('private-routes', onUsersEvent);
    pusher.subscribeToChannel('private-warehouses', onUsersEvent);
    final reconnectSub = pusher.onReconnected.listen((_) {
      unawaited(refreshSilently());
    });

    ref.onDispose(() {
      reconnectSub.cancel();
      pusher.unsubscribeFromChannel('private-users', onUsersEvent);
      pusher.unsubscribeFromChannel('private-routes', onUsersEvent);
      pusher.unsubscribeFromChannel('private-warehouses', onUsersEvent);
    });

    return _fetchUsersAndRoles(api);
  }

  Future<Map<String, dynamic>> _fetchUsersAndRoles(ApiClient api) async {
    try {
      final response = await api.client.get('/users');
      if (response.statusCode == 200) {
        final resData = response.data;
        if (resData is! Map || resData['data'] is! Map) {
          throw FormatException(
            'داتای وەڵامدانەوەی سێرڤەر نادروستە (Malformed user admin response payload)',
          );
        }
        final rawData = resData['data'] as Map;
        if (rawData['users'] is! List || rawData['roles'] is! List) {
          throw FormatException(
            'داتای وەڵامدانەوەی سێرڤەر نادروستە (Users or roles list missing or malformed)',
          );
        }
        final List usersList = rawData['users'] as List;
        final List rolesList = rawData['roles'] as List;
        return {
          'users': usersList.map((json) => UserModel.fromJson(json)).toList(),
          'roles': rolesList,
        };
      }
      throw Exception(
        'سێرڤەر کۆدی نادروستی گەڕاندەوە (Server returned invalid code): ${response.statusCode}',
      );
    } catch (e) {
      throw Exception(api.parseError(e));
    }
  }

  Future<void> refreshSilently() async {
    final user = ref.read(authProvider).user;
    if (user == null) return;
    final role = user.role.toLowerCase();
    if (role != 'admin' && role != 'owner') return;

    if (_isRefreshing) {
      _pendingRefresh = true;
      return;
    }
    _isRefreshing = true;
    try {
      final api = ref.read(apiClientProvider);
      final fresh = await _fetchUsersAndRoles(api);
      state = AsyncData(fresh);
    } catch (_) {
      // Preserve current user list on transient errors
    } finally {
      _isRefreshing = false;
      if (_pendingRefresh) {
        _pendingRefresh = false;
        unawaited(refreshSilently());
      }
    }
  }
}

final userAdminProvider =
    AsyncNotifierProvider<UserAdminNotifier, Map<String, dynamic>>(
      UserAdminNotifier.new,
    );

final salesmenListProvider = FutureProvider<List<UserModel>>((ref) async {
  final userData = await ref.watch(userAdminProvider.future);
  final List<UserModel> allUsers =
      (userData['users'] as List<dynamic>?)?.cast<UserModel>() ?? [];
  return allUsers.where((u) => u.role.toLowerCase() == 'salesman').toList();
});

final warehouseKeepersListProvider = FutureProvider<List<UserModel>>((
  ref,
) async {
  final userData = await ref.watch(userAdminProvider.future);
  final List<UserModel> allUsers =
      (userData['users'] as List<dynamic>?)?.cast<UserModel>() ?? [];
  return allUsers.where((u) => u.role.toLowerCase() == 'warehouse').toList();
});

final cashVanSalesmenListProvider = FutureProvider<List<UserModel>>((
  ref,
) async {
  final userData = await ref.watch(userAdminProvider.future);
  final List<UserModel> allUsers =
      (userData['users'] as List<dynamic>?)?.cast<UserModel>() ?? [];
  return allUsers
      .where((u) => u.role.toLowerCase() == 'salesman' && u.isCashVan)
      .toList();
});

final presellSalesmenListProvider = FutureProvider<List<UserModel>>((
  ref,
) async {
  final userData = await ref.watch(userAdminProvider.future);
  final List<UserModel> allUsers =
      (userData['users'] as List<dynamic>?)?.cast<UserModel>() ?? [];
  return allUsers
      .where((u) => u.role.toLowerCase() == 'salesman' && !u.isCashVan)
      .toList();
});

final userActionsProvider = Provider<UserActions>((ref) {
  final api = ref.watch(apiClientProvider);
  return UserActions(api, ref);
});

class UserActions {
  final ApiClient api;
  final Ref ref;

  UserActions(this.api, this.ref);

  Future<void> addUser({
    required String name,
    required String phone,
    required String password,
    required int roleId,
    double? commissionRate,
    int? fixedSalary,
    String? barcode,
    bool? isActive,
    bool? isCashVan,
    int? warehouseId,
    String? imageUrl,
    String? routingCycle,
    List<Map<String, dynamic>>? routePlans,
  }) async {
    try {
      final response = await api.client.post(
        '/users',
        data: {
          'name': name,
          'phone': phone,
          'password': password,
          'role_id': roleId,
          if (commissionRate != null) 'commission_rate': commissionRate,
          if (fixedSalary != null) 'fixed_salary': fixedSalary,
          if (barcode != null && barcode.isNotEmpty) 'barcode': barcode,
          if (isActive != null) 'is_active': isActive,
          if (isCashVan != null) 'is_cash_van': isCashVan,
          if (warehouseId != null) 'warehouse_id': warehouseId,
          if (imageUrl != null) 'image_url': imageUrl,
          if (routingCycle != null) 'routing_cycle': routingCycle,
          if (routePlans != null) 'route_plans': routePlans,
        },
      );
      if (response.statusCode != null && response.statusCode! >= 400) {
        throw Exception(
          api.extractErrorMessage(
            response.data,
            defaultMsg: 'کێشەیەک لە زانیارییەکاندا هەیە',
          ),
        );
      }
      if (ref.exists(userAdminProvider)) {
        unawaited(ref.read(userAdminProvider.notifier).refreshSilently());
      }
    } catch (e) {
      throw Exception(api.parseError(e));
    }
  }

  Future<void> updateUser(
    int id, {
    required String name,
    required String phone,
    String? password,
    required int roleId,
    double? commissionRate,
    int? fixedSalary,
    String? barcode,
    bool? isActive,
    bool? isCashVan,
    int? warehouseId,
    String? imageUrl,
    String? routingCycle,
    List<Map<String, dynamic>>? routePlans,
  }) async {
    try {
      final response = await api.client.put(
        '/users/$id',
        data: {
          'name': name,
          'phone': phone,
          if (password != null && password.isNotEmpty) 'password': password,
          'role_id': roleId,
          if (commissionRate != null) 'commission_rate': commissionRate,
          if (fixedSalary != null) 'fixed_salary': fixedSalary,
          if (barcode != null && barcode.isNotEmpty) 'barcode': barcode,
          if (isActive != null) 'is_active': isActive,
          if (isCashVan != null) 'is_cash_van': isCashVan,
          'warehouse_id': warehouseId,
          'image_url': imageUrl,
          if (routingCycle != null) 'routing_cycle': routingCycle,
          if (routePlans != null) 'route_plans': routePlans,
        },
      );
      if (response.statusCode != null && response.statusCode! >= 400) {
        throw Exception(
          api.extractErrorMessage(
            response.data,
            defaultMsg: 'کێشەیەک لە زانیارییەکاندا هەیە',
          ),
        );
      }
      if (ref.exists(userAdminProvider)) {
        unawaited(ref.read(userAdminProvider.notifier).refreshSilently());
      }
    } catch (e) {
      throw Exception(api.parseError(e));
    }
  }

  Future<void> deleteUser(int id) async {
    try {
      await api.client.delete('/users/$id');
      if (ref.exists(userAdminProvider)) {
        unawaited(ref.read(userAdminProvider.notifier).refreshSilently());
      }
    } catch (e) {
      throw Exception(api.parseError(e));
    }
  }

  Future<String> uploadUserImage({
    required Uint8List bytes,
    required String fileName,
    String? previousUrl,
  }) async {
    try {
      final fields = <String, dynamic>{
        'image': MultipartFile.fromBytes(
          bytes,
          filename: fileName.trim().isEmpty ? 'user.jpg' : fileName.trim(),
        ),
      };
      if (previousUrl != null && previousUrl.trim().isNotEmpty) {
        fields['previous_url'] = previousUrl.trim();
      }
      final formData = FormData.fromMap(fields);
      final response = await api.client.post(
        '/users/upload-image',
        data: formData,
        options: Options(
          contentType: 'multipart/form-data',
          sendTimeout: const Duration(seconds: 60),
          receiveTimeout: const Duration(seconds: 60),
        ),
      );
      if (response.statusCode != null &&
          response.statusCode! >= 200 &&
          response.statusCode! < 300 &&
          response.data is Map) {
        final data = response.data['data'];
        final rawUrl = (data is Map ? data['url'] : response.data['url'])
            ?.toString()
            .trim();
        if (rawUrl != null && rawUrl.isNotEmpty) {
          final uri = Uri.tryParse(rawUrl);
          if (uri != null && (uri.scheme == 'https' || uri.scheme == 'http')) {
            return rawUrl;
          }
        }
      }
      throw Exception(
        api.formatInvalidStatusError(response.statusCode, response.data),
      );
    } on DioException catch (e) {
      throw Exception(api.parseError(e));
    }
  }

  Future<void> deleteUnusedUserImage(String url) async {
    final trimmed = url.trim();
    if (trimmed.isEmpty) return;
    try {
      await api.client.post(
        '/users/delete-image',
        data: {'url': trimmed},
      );
    } catch (_) {
      // Best-effort cleanup of abandoned temp upload
    }
  }
}
