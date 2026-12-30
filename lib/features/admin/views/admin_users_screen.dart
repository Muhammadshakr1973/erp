import 'dart:async';
import 'package:cached_network_image/cached_network_image.dart';
import 'package:flutter/foundation.dart';
import 'package:image_picker/image_picker.dart';
import 'package:pos_app/core/utils/formatters.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'dart:math';

import '../../../core/components/app_card.dart';
import '../../../core/components/app_button.dart';
import '../../../core/components/app_text_field.dart';
import '../../../core/components/app_snackbar.dart';
import '../../../core/components/error_state.dart';
import '../../../core/components/gardi_logo.dart';
import '../../../core/components/customer_avatar.dart';
import '../../../core/theme/app_colors.dart';
import '../../../core/theme/app_spacing.dart';
import '../../../core/theme/app_text_styles.dart';
import '../../auth/models/user_model.dart';
import '../../auth/providers/auth_provider.dart';
import '../../shared/providers/warehouse_provider.dart';
import '../../shared/providers/route_provider.dart';
import '../../shared/models/route_model.dart';
import '../../shared/views/user_qr_dialog.dart';
import 'providers/user_provider.dart';

class AdminUsersScreen extends ConsumerStatefulWidget {
  const AdminUsersScreen({super.key});

  @override
  ConsumerState<AdminUsersScreen> createState() => _AdminUsersScreenState();
}

class _AdminUsersScreenState extends ConsumerState<AdminUsersScreen> {
  final TextEditingController _searchController = TextEditingController();
  String _searchQuery = '';
  String _selectedRoleFilter = 'salesman';

  @override
  void initState() {
    super.initState();
    _searchController.addListener(() {
      setState(() {
        _searchQuery = _searchController.text.trim().toLowerCase();
      });
    });
  }

  @override
  void dispose() {
    _searchController.dispose();
    super.dispose();
  }

  String _getFilterDisplayName(String filter) {
    switch (filter.toLowerCase()) {
      case 'salesman':
        return 'تەنها مەندوبەکان';
      case 'all':
        return 'هەموو بەکارهێنەران';
      case 'admin':
        return 'بەڕێوەبەران';
      case 'warehouse':
        return 'کۆگاداران';
      case 'driver':
        return 'شۆفێران';
      case 'owner':
        return 'خاوەن کار';
      default:
        return filter;
    }
  }

  String _getRoleDisplayName(String role) {
    switch (role.toLowerCase()) {
      case 'owner':
        return 'خاوەن کار';
      case 'admin':
        return 'بەڕێوەبەر';
      case 'salesman':
        return 'مەندوب';
      case 'warehouse':
        return 'کۆگادار';
      case 'driver':
        return 'شۆفێر';
      default:
        return role;
    }
  }

  static String _formatRoleForQr(String role) {
    switch (role.toLowerCase()) {
      case 'salesman':
        return 'مەندوب';
      case 'driver':
        return 'شۆفێر';
      case 'warehouse':
        return 'کارمەندی کۆگا';
      case 'admin':
        return 'بەڕێوەبەر';
      case 'owner':
        return 'خاوەن کار';
      default:
        if (role.contains('مەندوب')) return 'مەندوب';
        if (role.contains('شۆفێر')) return 'شۆفێر';
        if (role.contains('کۆگا')) return 'کارمەندی کۆگا';
        if (role.contains('بەڕێوەبەر')) return 'بەڕێوەبەر';
        if (role.contains('خاوەن کار')) return 'خاوەن کار';
        return role.isNotEmpty ? role : 'کارمەند';
    }
  }

  Color _getRoleColor(String role, ThemeData theme) {
    switch (role.toLowerCase()) {
      case 'owner':
        return Colors.red;
      case 'admin':
        return theme.colorScheme.primary;
      case 'salesman':
        return Colors.orange;
      case 'warehouse':
        return Colors.brown;
      case 'driver':
        return Colors.teal;
      default:
        return Colors.grey;
    }
  }

  void _showUserFormDialog(
    BuildContext context, [
    UserModel? user,
    List<dynamic>? roles,
  ]) {
    showDialog(
      context: context,
      barrierDismissible: false,
      builder: (context) => UserFormDialog(user: user, roles: roles),
    );
  }

  void _showDeleteUserDialog(BuildContext context, UserModel user) {
    final currentUser = ref.read(authProvider).user;
    if (currentUser != null && currentUser.id == user.id) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('⚠️ ناتوانیت هەژماری خۆت بسڕیتەوە!')),
      );
      return;
    }

    showDialog(
      context: context,
      barrierDismissible: false,
      builder: (context) => AlertDialog(
        title: Row(
          mainAxisAlignment: MainAxisAlignment.spaceBetween,
          children: [
            const Expanded(
              child: Text('سڕینەوەی بەکارهێنەر', style: AppTextStyles.h3),
            ),
            IconButton(
              icon: const Icon(Icons.close),
              onPressed: () => Navigator.pop(context),
              padding: EdgeInsets.zero,
              constraints: const BoxConstraints(),
            ),
          ],
        ),
        content: Text('دڵنیایت لە سڕینەوەی بەکارهێنەر "${user.name}"؟'),
        actions: [
          TextButton(
            style: TextButton.styleFrom(
              foregroundColor: AppColors.danger,
            ),
            onPressed: () async {
              try {
                await ref.read(userActionsProvider).deleteUser(user.id);
                if (context.mounted) {
                  Navigator.pop(context);
                  ScaffoldMessenger.of(context).showSnackBar(
                    const SnackBar(
                      content: Text('بەکارهێنەر بە سەرکەوتوویی سڕایەوە'),
                    ),
                  );
                }
              } catch (e) {
                if (context.mounted) {
                  ScaffoldMessenger.of(context)
                      .showSnackBar(SnackBar(content: Text('کێشە: $e')));
                }
              }
            },
            child: const Text('بسڕەوە', style: TextStyle(fontFamily: 'KJino')),
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final usersAsync = ref.watch(userAdminProvider);

    return Scaffold(
      appBar: AppBar(
        leading: GardiAppBarLeading(
          onRefresh: () async {
            ref.invalidate(userAdminProvider);
            ref.invalidate(warehouseListProvider);
            ref.invalidate(routeListProvider);
            await ref.read(userAdminProvider.future);
          },
        ),
        title: const Text('بەکارهێنەرانی سیستەم', style: AppTextStyles.h1),
        actions: [
          usersAsync.when(
            data: (data) {
              final roles = data['roles'] as List<dynamic>?;
              return IconButton(
                icon: const Icon(Icons.add),
                tooltip: 'بەکارهێنەری نوێ',
                onPressed: () => _showUserFormDialog(context, null, roles),
              );
            },
            loading: () => const SizedBox.shrink(),
            error: (err, stack) => const SizedBox.shrink(),
          ),
        ],
      ),

      body: Column(
        children: [
          // Search Bar & Role Filter
          Padding(
            padding: const EdgeInsets.all(AppSpacing.screenHorizontal),
            child: Row(
              children: [
                Expanded(
                  child: AppTextField(
                    controller: _searchController,
                    hintText:
                        'گەڕان بەدوای بەکارهێنەر (ناو، مۆبایل، ئیمەیڵ)...',
                    prefixIcon: Icons.search,
                  ),
                ),
                const SizedBox(width: AppSpacing.sm),
                PopupMenuButton<String>(
                  initialValue: _selectedRoleFilter,
                  onSelected: (value) {
                    setState(() {
                      _selectedRoleFilter = value;
                    });
                  },
                  tooltip: 'فلتەرکردنی بەکارهێنەران',
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(14),
                  ),
                  elevation: 4,
                  child: Container(
                    height: 48,
                    padding: const EdgeInsets.symmetric(horizontal: 12),
                    decoration: BoxDecoration(
                      color: _selectedRoleFilter != 'all'
                          ? theme.colorScheme.primaryContainer.withValues(alpha: 0.7)
                          : theme.colorScheme.surfaceContainerHigh,
                      borderRadius: BorderRadius.circular(12),
                      border: Border.all(
                        color: _selectedRoleFilter != 'all'
                            ? theme.colorScheme.primary.withValues(alpha: 0.5)
                            : theme.colorScheme.outline.withValues(alpha: 0.3),
                      ),
                    ),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Icon(
                          Icons.filter_list_rounded,
                          size: 20,
                          color: _selectedRoleFilter != 'all'
                              ? theme.colorScheme.primary
                              : theme.colorScheme.onSurfaceVariant,
                        ),
                        const SizedBox(width: 6),
                        Text(
                          _getFilterDisplayName(_selectedRoleFilter),
                          style: AppTextStyles.bodyMedium.copyWith(
                            fontWeight: FontWeight.bold,
                            fontSize: 13,
                            color: _selectedRoleFilter != 'all'
                                ? theme.colorScheme.primary
                                : theme.colorScheme.onSurfaceVariant,
                          ),
                        ),
                        const SizedBox(width: 4),
                        Icon(
                          Icons.arrow_drop_down,
                          size: 20,
                          color: _selectedRoleFilter != 'all'
                              ? theme.colorScheme.primary
                              : theme.colorScheme.onSurfaceVariant,
                        ),
                      ],
                    ),
                  ),
                  itemBuilder: (context) => [
                    PopupMenuItem<String>(
                      value: 'salesman',
                      child: Row(
                        children: [
                          const Icon(
                            Icons.badge_outlined,
                            size: 20,
                            color: Colors.orange,
                          ),
                          const SizedBox(width: 10),
                          Expanded(
                            child: Text(
                              'تەنها مەندوبەکان',
                              style: TextStyle(
                                fontFamily: 'KJino',
                                fontWeight: _selectedRoleFilter == 'salesman'
                                    ? FontWeight.bold
                                    : FontWeight.normal,
                              ),
                            ),
                          ),
                          if (_selectedRoleFilter == 'salesman')
                            Icon(
                              Icons.check,
                              size: 18,
                              color: theme.colorScheme.primary,
                            ),
                        ],
                      ),
                    ),
                    PopupMenuItem<String>(
                      value: 'all',
                      child: Row(
                        children: [
                          Icon(
                            Icons.people_alt_outlined,
                            size: 20,
                            color: theme.colorScheme.primary,
                          ),
                          const SizedBox(width: 10),
                          Expanded(
                            child: Text(
                              'هەموو بەکارهێنەران',
                              style: TextStyle(
                                fontFamily: 'KJino',
                                fontWeight: _selectedRoleFilter == 'all'
                                    ? FontWeight.bold
                                    : FontWeight.normal,
                              ),
                            ),
                          ),
                          if (_selectedRoleFilter == 'all')
                            Icon(
                              Icons.check,
                              size: 18,
                              color: theme.colorScheme.primary,
                            ),
                        ],
                      ),
                    ),
                    const PopupMenuDivider(),
                    PopupMenuItem<String>(
                      value: 'admin',
                      child: Row(
                        children: [
                          const Icon(
                            Icons.admin_panel_settings_outlined,
                            size: 20,
                            color: Colors.blue,
                          ),
                          const SizedBox(width: 10),
                          Expanded(
                            child: Text(
                              'بەڕێوەبەران (Admin)',
                              style: TextStyle(
                                fontFamily: 'KJino',
                                fontWeight: _selectedRoleFilter == 'admin'
                                    ? FontWeight.bold
                                    : FontWeight.normal,
                              ),
                            ),
                          ),
                          if (_selectedRoleFilter == 'admin')
                            Icon(
                              Icons.check,
                              size: 18,
                              color: theme.colorScheme.primary,
                            ),
                        ],
                      ),
                    ),
                    PopupMenuItem<String>(
                      value: 'warehouse',
                      child: Row(
                        children: [
                          const Icon(
                            Icons.inventory_2_outlined,
                            size: 20,
                            color: Colors.brown,
                          ),
                          const SizedBox(width: 10),
                          Expanded(
                            child: Text(
                              'کۆگاداران (Warehouse)',
                              style: TextStyle(
                                fontFamily: 'KJino',
                                fontWeight: _selectedRoleFilter == 'warehouse'
                                    ? FontWeight.bold
                                    : FontWeight.normal,
                              ),
                            ),
                          ),
                          if (_selectedRoleFilter == 'warehouse')
                            Icon(
                              Icons.check,
                              size: 18,
                              color: theme.colorScheme.primary,
                            ),
                        ],
                      ),
                    ),
                    PopupMenuItem<String>(
                      value: 'driver',
                      child: Row(
                        children: [
                          const Icon(
                            Icons.local_shipping_outlined,
                            size: 20,
                            color: Colors.teal,
                          ),
                          const SizedBox(width: 10),
                          Expanded(
                            child: Text(
                              'شۆفێران (Driver)',
                              style: TextStyle(
                                fontFamily: 'KJino',
                                fontWeight: _selectedRoleFilter == 'driver'
                                    ? FontWeight.bold
                                    : FontWeight.normal,
                              ),
                            ),
                          ),
                          if (_selectedRoleFilter == 'driver')
                            Icon(
                              Icons.check,
                              size: 18,
                              color: theme.colorScheme.primary,
                            ),
                        ],
                      ),
                    ),
                    PopupMenuItem<String>(
                      value: 'owner',
                      child: Row(
                        children: [
                          const Icon(
                            Icons.security_outlined,
                            size: 20,
                            color: Colors.red,
                          ),
                          const SizedBox(width: 10),
                          Expanded(
                            child: Text(
                              'خاوەن کار (Owner)',
                              style: TextStyle(
                                fontFamily: 'KJino',
                                fontWeight: _selectedRoleFilter == 'owner'
                                    ? FontWeight.bold
                                    : FontWeight.normal,
                              ),
                            ),
                          ),
                          if (_selectedRoleFilter == 'owner')
                            Icon(
                              Icons.check,
                              size: 18,
                              color: theme.colorScheme.primary,
                            ),
                        ],
                      ),
                    ),
                  ],
                ),
              ],
            ),
          ),

          // User Grid / List
          Expanded(
            child: usersAsync.when(
              loading: () => const Center(child: CircularProgressIndicator()),
              error: (err, stack) => Center(
                child: ErrorState(
                  title: 'هەڵەیەک ڕوویدا',
                  message: Formatters.cleanError(err),
                  retryText: 'دووبارە هەوڵبدەرەوە',
                  onRetry: () => ref.invalidate(userAdminProvider),
                ),
              ),
              data: (data) {
                final List<UserModel> users = data['users'] ?? [];
                final List<dynamic> roles = data['roles'] ?? [];

                final filteredUsers = users.where((u) {
                  // Role Filter
                  if (_selectedRoleFilter != 'all') {
                    if (u.role.toLowerCase() != _selectedRoleFilter.toLowerCase()) {
                      return false;
                    }
                  }

                  // Search Filter
                  if (_searchQuery.isNotEmpty) {
                    final nameMatch = u.name.toLowerCase().contains(_searchQuery);
                    final phoneMatch = u.phone.toLowerCase().contains(_searchQuery);
                    return nameMatch || phoneMatch;
                  }

                  return true;
                }).toList();

                if (filteredUsers.isEmpty) {
                  return Center(
                    child: Column(
                      mainAxisAlignment: MainAxisAlignment.center,
                      children: [
                        const Icon(
                          Icons.people_outline,
                          size: 64,
                          color: Colors.grey,
                        ),
                        const SizedBox(height: AppSpacing.sm),
                        Text(
                          _selectedRoleFilter == 'salesman'
                              ? 'هیچ مەندوبێک نەدۆزرایەوە'
                              : 'هیچ بەکارهێنەرێک نەدۆزرایەوە',
                          style: AppTextStyles.bodyBold,
                        ),
                      ],
                    ),
                  );
                }

                final screenWidth = MediaQuery.of(context).size.width;
                int crossAxisCount = 1;
                if (screenWidth >= 1024) {
                  crossAxisCount = 3;
                } else if (screenWidth >= 600) {
                  crossAxisCount = 2;
                }

                return GridView.builder(
                  padding: const EdgeInsets.symmetric(
                    horizontal: AppSpacing.screenHorizontal,
                    vertical: AppSpacing.sm,
                  ),
                  gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
                    crossAxisCount: crossAxisCount,
                    crossAxisSpacing: AppSpacing.md,
                    mainAxisSpacing: AppSpacing.sm,
                    mainAxisExtent: 92,
                  ),
                  itemCount: filteredUsers.length,
                  itemBuilder: (context, index) {
                    final user = filteredUsers[index];
                    final roleColor = _getRoleColor(user.role, theme);

                    return AppCard(
                      onTap: () => _showUserFormDialog(context, user, roles),
                      onLongPress: () => _showDeleteUserDialog(context, user),
                      padding: const EdgeInsets.symmetric(
                        horizontal: 12.0,
                        vertical: 8.0,
                      ),
                      child: Row(
                        children: [
                          CustomerAvatar(
                            imageUrl: user.imageUrl,
                            size: 48,
                            borderRadius: 14,
                            placeholderIcon: user.role.toLowerCase() == 'salesman'
                                ? Icons.badge_outlined
                                : user.role.toLowerCase() == 'admin' ||
                                      user.role.toLowerCase() == 'owner'
                                ? Icons.admin_panel_settings_outlined
                                : Icons.person_outline,
                            backgroundColor: roleColor.withValues(alpha: 0.1),
                            iconColor: roleColor,
                            iconSize: 26,
                          ),
                          const SizedBox(width: AppSpacing.md),
                          Expanded(
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              mainAxisAlignment: MainAxisAlignment.center,
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                Row(
                                  mainAxisSize: MainAxisSize.min,
                                  children: [
                                    Flexible(
                                      child: Text(
                                        user.name,
                                        style: AppTextStyles.bodyBold.copyWith(
                                          fontSize: 14,
                                        ),
                                        maxLines: 1,
                                        overflow: TextOverflow.ellipsis,
                                      ),
                                    ),
                                    if (user.role.toLowerCase() == 'salesman') ...[
                                      const SizedBox(width: 6),
                                      Builder(
                                        builder: (context) {
                                          final isVan = user.isCashVan || user.isCashVanSalesman;
                                          final isDark = theme.brightness == Brightness.dark;
                                          final badgeColor = isVan ? Colors.teal : Colors.blue;
                                          return Container(
                                            padding: const EdgeInsets.symmetric(
                                              horizontal: 6,
                                              vertical: 1.5,
                                            ),
                                            decoration: BoxDecoration(
                                              color: badgeColor.withValues(
                                                alpha: isDark ? 0.2 : 0.1,
                                              ),
                                              borderRadius: BorderRadius.circular(6),
                                              border: Border.all(
                                                color: badgeColor.withValues(
                                                  alpha: isDark ? 0.45 : 0.35,
                                                ),
                                                width: 0.8,
                                              ),
                                            ),
                                            child: Row(
                                              mainAxisSize: MainAxisSize.min,
                                              children: [
                                                Icon(
                                                  isVan
                                                      ? Icons.local_shipping_outlined
                                                      : Icons.storefront_outlined,
                                                  size: 11,
                                                  color: isDark
                                                      ? (isVan ? Colors.tealAccent : Colors.lightBlueAccent)
                                                      : (isVan ? Colors.teal.shade800 : Colors.blue.shade800),
                                                ),
                                                const SizedBox(width: 3),
                                                Text(
                                                  isVan ? 'کاشڤان (Cash Van)' : 'ئاسایی (Pre-Sell)',
                                                  style: TextStyle(
                                                    fontFamily: 'KJino',
                                                    fontSize: 9.5,
                                                    fontWeight: FontWeight.bold,
                                                    color: isDark
                                                        ? (isVan ? Colors.tealAccent : Colors.lightBlueAccent)
                                                        : (isVan ? Colors.teal.shade800 : Colors.blue.shade800),
                                                  ),
                                                ),
                                              ],
                                            ),
                                          );
                                        },
                                      ),
                                    ],
                                  ],
                                ),
                                const SizedBox(height: 2),
                                Text(
                                  'تەلەفۆن: ${user.phone}',
                                  style: AppTextStyles.caption.copyWith(
                                    color: theme.colorScheme.onSurfaceVariant,
                                    fontSize: 11,
                                  ),
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                ),
                                if (user.role.toLowerCase() == 'salesman') ...[
                                  const SizedBox(height: 2),
                                  Wrap(
                                    spacing: 8,
                                    children: [
                                      if ((user.fixedSalary ?? 0) > 0)
                                        Text(
                                          'سابت: ${Formatters.currency(user.fixedSalary ?? 0)}',
                                          style: AppTextStyles.caption.copyWith(
                                            color: theme.colorScheme.primary,
                                            fontWeight: FontWeight.bold,
                                            fontSize: 10,
                                          ),
                                        ),
                                      if (user.commissionRate != null &&
                                          user.commissionRate! > 0)
                                        Text(
                                          'کۆمسیۆن: ${user.commissionRate}%',
                                          style: AppTextStyles.caption.copyWith(
                                            color: Colors.orange,
                                            fontWeight: FontWeight.bold,
                                            fontSize: 10,
                                          ),
                                        ),
                                    ],
                                  ),
                                ] else if ((user.fixedSalary ?? 0) > 0) ...[
                                  const SizedBox(height: 2),
                                  Text(
                                    'مووچەی سابت: ${Formatters.currency(user.fixedSalary ?? 0)}',
                                    style: AppTextStyles.caption.copyWith(
                                      color: theme.colorScheme.primary,
                                      fontWeight: FontWeight.bold,
                                      fontSize: 10,
                                    ),
                                  ),
                                ],
                              ],
                            ),
                          ),
                          if (user.barcode != null &&
                              user.barcode!.trim().isNotEmpty) ...[
                            IconButton(
                              icon: const Icon(Icons.qr_code_2_rounded),
                              color: theme.colorScheme.primary,
                              iconSize: 22,
                              tooltip: 'کیو ئاڕ کۆدی بەکارهێنەر',
                              padding: EdgeInsets.zero,
                              constraints: const BoxConstraints(),
                              onPressed: () {
                                UserQrDialog.show(
                                  context,
                                  barcode: user.barcode!.trim(),
                                  userName: user.name,
                                  userRole: _formatRoleForQr(user.role),
                                  userPhone: user.phone,
                                  user: user,
                                );
                              },
                            ),
                          ],
                          const SizedBox(width: AppSpacing.sm),
                          Column(
                            crossAxisAlignment: CrossAxisAlignment.end,
                            mainAxisAlignment: MainAxisAlignment.center,
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Container(
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 8,
                                  vertical: 2,
                                ),
                                decoration: BoxDecoration(
                                  color: roleColor.withValues(alpha: 0.1),
                                  borderRadius: BorderRadius.circular(10),
                                  border: Border.all(
                                    color: roleColor.withValues(alpha: 0.3),
                                  ),
                                ),
                                child: Text(
                                  _getRoleDisplayName(user.role),
                                  style: TextStyle(
                                    color: roleColor,
                                    fontWeight: FontWeight.bold,
                                    fontSize: 10,
                                    fontFamily: 'KJino',
                                  ),
                                ),
                              ),
                              const SizedBox(height: 4),
                              Container(
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 6,
                                  vertical: 2,
                                ),
                                decoration: BoxDecoration(
                                  color: (user.isActive ?? true)
                                      ? Colors.green.withValues(alpha: 0.1)
                                      : Colors.red.withValues(alpha: 0.1),
                                  borderRadius: BorderRadius.circular(6),
                                ),
                                child: Text(
                                  (user.isActive ?? true)
                                      ? 'چالاک'
                                      : 'ناچالاک',
                                  style: TextStyle(
                                    color: (user.isActive ?? true)
                                        ? Colors.green
                                        : Colors.red,
                                    fontSize: 9,
                                    fontWeight: FontWeight.bold,
                                    fontFamily: 'KJino',
                                  ),
                                ),
                              ),
                            ],
                          ),
                        ],
                      ),
                    );
                  },
                );
              },
            ),
          ),
        ],
      ),
    );
  }
}

class UserFormDialog extends ConsumerStatefulWidget {
  final UserModel? user;
  final List<dynamic>? roles;

  const UserFormDialog({super.key, this.user, this.roles});

  @override
  ConsumerState<UserFormDialog> createState() => _UserFormDialogState();
}

class _UserFormDialogState extends ConsumerState<UserFormDialog> {
  final _formKey = GlobalKey<FormState>();
  final ScrollController _scrollController = ScrollController();

  final GlobalKey _nameKey = GlobalKey();
  final GlobalKey _phoneKey = GlobalKey();
  final GlobalKey _passwordKey = GlobalKey();
  final GlobalKey _roleKey = GlobalKey();
  final GlobalKey _salaryKey = GlobalKey();
  final GlobalKey _commissionKey = GlobalKey();
  final GlobalKey _warehouseKey = GlobalKey();

  late final TextEditingController _nameController;
  late final TextEditingController _phoneController;
  late final TextEditingController _passwordController;
  late final TextEditingController _commissionRateController;
  late final TextEditingController _fixedSalaryController;
  late final TextEditingController _barcodeController;
  late final TextEditingController _imageUrlController;

  int? _selectedRoleId;
  int? _selectedWarehouseId;
  bool _isCashVan = false;
  bool _isActive = true;
  bool _isLoading = false;
  bool _obscurePassword = true;
  String? _phoneError;

  final ImagePicker _imagePicker = ImagePicker();
  late final UserActions _userActions;
  String? _initialImageUrl;
  final Set<String> _sessionUploadedUrls = {};
  bool _didSaveSuccessfully = false;
  bool _isUploadingImage = false;
  Uint8List? _localImagePreviewBytes;

  String _selectedRoutingCycle = '1_week';
  Map<String, int?> _routeAssignments = {}; // Key: 'weekNumber_dayOfWeek', Value: routeId

  String _generateRandomString(int length) {
    const chars = 'abcdefghijklmnopqrstuvwxyz0123456789';
    final rnd = Random();
    return String.fromCharCodes(
      Iterable.generate(
        length,
        (_) => chars.codeUnitAt(rnd.nextInt(chars.length)),
      ),
    );
  }

  @override
  void initState() {
    super.initState();
    _userActions = ref.read(userActionsProvider);
    _initialImageUrl = widget.user?.imageUrl?.trim();
    _nameController = TextEditingController(text: widget.user?.name);
    _phoneController = TextEditingController(text: widget.user?.phone);
    _passwordController = TextEditingController();
    _commissionRateController = TextEditingController(
      text: widget.user?.commissionRate != null
          ? Formatters.cleanNumberString(widget.user!.commissionRate)
          : '',
    );
    _fixedSalaryController = TextEditingController(
      text: widget.user?.fixedSalary != null && widget.user!.fixedSalary != 0
          ? Formatters.cleanNumberString(widget.user!.fixedSalary)
          : '',
    );
    _barcodeController = TextEditingController(text: widget.user?.barcode);
    _imageUrlController = TextEditingController(text: widget.user?.imageUrl);
    _imageUrlController.addListener(() {
      if (mounted) setState(() {});
    });

    _selectedRoleId = widget.user?.roleId;
    if (_selectedRoleId == null &&
        widget.roles != null &&
        widget.roles!.isNotEmpty) {
      // Find matching role by name if roleId is null
      if (widget.user != null) {
        final matched = widget.roles!.firstWhere(
          (r) =>
              r['name'].toString().toLowerCase() ==
              widget.user!.role.toLowerCase(),
          orElse: () => null,
        );
        if (matched != null) {
          _selectedRoleId = matched['id'];
        }
      }
    }

    _isActive = widget.user?.isActive ?? true;
    _isCashVan = widget.user?.isCashVan ?? false;
    _selectedWarehouseId = widget.user?.warehouseId;

    _selectedRoutingCycle = widget.user?.routingCycle ?? '1_week';
    _routeAssignments = {};
    if (widget.user != null) {
      for (var plan in widget.user!.routePlans) {
        final key = '${plan.weekNumber}_${plan.dayOfWeek}';
        _routeAssignments[key] = plan.routeId;
      }
    }
  }

  @override
  void dispose() {
    _scrollController.dispose();
    _nameController.dispose();
    _phoneController.dispose();
    _passwordController.dispose();
    _commissionRateController.dispose();
    _fixedSalaryController.dispose();
    _barcodeController.dispose();
    _imageUrlController.dispose();
    if (!_didSaveSuccessfully && _sessionUploadedUrls.isNotEmpty) {
      for (final tempUrl in _sessionUploadedUrls) {
        if (tempUrl != _initialImageUrl) {
          unawaited(_userActions.deleteUnusedUserImage(tempUrl));
        }
      }
      _sessionUploadedUrls.clear();
    }
    super.dispose();
  }

  bool _isValidImageUrl(String url) {
    final trimmed = url.trim();
    if (trimmed.isEmpty) return false;
    final uri = Uri.tryParse(trimmed);
    return uri != null && (uri.scheme == 'http' || uri.scheme == 'https');
  }

  Future<void> _pickAndUploadImage(ImageSource source) async {
    if (_isUploadingImage) return;
    try {
      final XFile? picked = await _imagePicker.pickImage(
        source: source,
        maxWidth: 1600,
        maxHeight: 1600,
        imageQuality: 85,
      );
      if (picked == null || !mounted) return;

      final bytes = await picked.readAsBytes();
      if (!mounted) return;

      if (bytes.isEmpty) {
        AppSnackbar.error(context, 'فایلی وێنەکە بەتاڵە.');
        return;
      }

      const maxBytes = 5 * 1024 * 1024;
      if (bytes.length > maxBytes) {
        AppSnackbar.error(context, 'قەبارەی وێنە نابێت لە 5 مێگابایت زیاتر بێت.');
        return;
      }

      final allowedExtensions = {'jpg', 'jpeg', 'png', 'webp', 'gif'};
      final rawName = picked.name.trim();
      final ext =
          rawName.contains('.') ? rawName.split('.').last.toLowerCase() : '';
      if (ext.isNotEmpty && !allowedExtensions.contains(ext)) {
        AppSnackbar.error(
          context,
          'تەنها فۆرماتەکانی JPG, PNG, WEBP, GIF قبووڵ دەکرێن.',
        );
        return;
      }

      setState(() {
        _localImagePreviewBytes = bytes;
        _isUploadingImage = true;
      });

      final currentUrl = _imageUrlController.text.trim();
      final replaceableTempUrl =
          currentUrl.isNotEmpty && _sessionUploadedUrls.contains(currentUrl)
              ? currentUrl
              : null;

      final uploadedUrl = await _userActions.uploadUserImage(
        bytes: bytes,
        fileName: rawName.isNotEmpty ? rawName : 'user.jpg',
        previousUrl: replaceableTempUrl,
      );

      if (replaceableTempUrl != null && replaceableTempUrl != uploadedUrl) {
        _sessionUploadedUrls.remove(replaceableTempUrl);
      }
      _sessionUploadedUrls.add(uploadedUrl);

      if (!mounted) {
        if (!_didSaveSuccessfully && uploadedUrl != _initialImageUrl) {
          unawaited(_userActions.deleteUnusedUserImage(uploadedUrl));
        }
        return;
      }
      setState(() {
        _imageUrlController.text = uploadedUrl;
        _localImagePreviewBytes = null;
        _isUploadingImage = false;
      });
      AppSnackbar.success(context, 'وێنەکە بە سەرکەوتوویی ئەپڵۆد کرا');
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _localImagePreviewBytes = null;
        _isUploadingImage = false;
      });
      final message = e.toString().replaceFirst('Exception: ', '');
      AppSnackbar.error(context, message);
    }
  }

  Widget _buildImageUploadSection(ThemeData theme, bool isMobile) {
    final hasValidUrl = _isValidImageUrl(_imageUrlController.text);
    final hasPreview = _localImagePreviewBytes != null || hasValidUrl;

    return Container(
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: theme.colorScheme.surfaceContainerLow,
        borderRadius: BorderRadius.circular(18),
        border: Border.all(
          color: theme.colorScheme.outlineVariant,
        ),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Stack(
            children: [
              InkWell(
                onTap: _isUploadingImage
                    ? null
                    : () => _pickAndUploadImage(ImageSource.gallery),
                borderRadius: BorderRadius.circular(14),
                child: Container(
                  width: isMobile ? 84 : 96,
                  height: isMobile ? 84 : 96,
                  decoration: BoxDecoration(
                    color: theme.colorScheme.surfaceContainerHighest
                        .withValues(alpha: 0.45),
                    borderRadius: BorderRadius.circular(14),
                    border: Border.all(
                      color: theme.colorScheme.outline.withValues(alpha: 0.35),
                    ),
                  ),
                  clipBehavior: Clip.antiAlias,
                  child: _localImagePreviewBytes != null
                      ? Image.memory(
                          _localImagePreviewBytes!,
                          fit: BoxFit.cover,
                        )
                      : hasValidUrl
                          ? CachedNetworkImage(
                              imageUrl: _imageUrlController.text.trim(),
                              fit: BoxFit.cover,
                              errorWidget: (context, url, error) => const Icon(
                                Icons.image_not_supported_outlined,
                                color: Colors.grey,
                                size: 30,
                              ),
                            )
                          : Column(
                              mainAxisAlignment: MainAxisAlignment.center,
                              children: [
                                Icon(
                                  Icons.add_photo_alternate_outlined,
                                  color: theme.colorScheme.primary,
                                  size: 28,
                                ),
                                const SizedBox(height: 4),
                                Text(
                                  'وێنە',
                                  style: AppTextStyles.caption.copyWith(
                                    color: theme.colorScheme.onSurfaceVariant,
                                    fontWeight: FontWeight.w600,
                                  ),
                                ),
                              ],
                            ),
                ),
              ),
              if (_isUploadingImage)
                Positioned.fill(
                  child: Container(
                    decoration: BoxDecoration(
                      color: Colors.black.withValues(alpha: 0.45),
                      borderRadius: BorderRadius.circular(14),
                    ),
                    child: const Center(
                      child: SizedBox(
                        width: 26,
                        height: 26,
                        child: CircularProgressIndicator(
                          strokeWidth: 2.5,
                          color: Colors.white,
                        ),
                      ),
                    ),
                  ),
                ),
              if (hasPreview && !_isUploadingImage)
                Positioned(
                  top: 4,
                  left: 4,
                  child: Material(
                    color: Colors.black.withValues(alpha: 0.6),
                    shape: const CircleBorder(),
                    child: InkWell(
                      customBorder: const CircleBorder(),
                      onTap: () {
                        final removedUrl = _imageUrlController.text.trim();
                        setState(() {
                          _imageUrlController.clear();
                          _localImagePreviewBytes = null;
                        });
                        if (removedUrl.isNotEmpty &&
                            _sessionUploadedUrls.remove(removedUrl) &&
                            removedUrl != _initialImageUrl) {
                          unawaited(
                            _userActions.deleteUnusedUserImage(removedUrl),
                          );
                        }
                      },
                      child: const Padding(
                        padding: EdgeInsets.all(4),
                        child: Icon(
                          Icons.close,
                          size: 14,
                          color: Colors.white,
                        ),
                      ),
                    ),
                  ),
                ),
            ],
          ),
          const SizedBox(width: AppSpacing.md),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Wrap(
                  spacing: 8,
                  runSpacing: 8,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: [
                    FilledButton.tonalIcon(
                      onPressed: _isUploadingImage
                          ? null
                          : () => _pickAndUploadImage(ImageSource.gallery),
                      icon: _isUploadingImage
                          ? const SizedBox(
                              width: 16,
                              height: 16,
                              child: CircularProgressIndicator(strokeWidth: 2),
                            )
                          : const Icon(Icons.upload_rounded, size: 18),
                      label: Text(
                        _isUploadingImage
                            ? 'ئەپڵۆد دەکرێت...'
                            : 'ئەپڵۆدکردنی وێنە',
                        style: const TextStyle(fontFamily: 'KJino'),
                      ),
                    ),
                    if (!kIsWeb)
                      OutlinedButton.icon(
                        onPressed: _isUploadingImage
                            ? null
                            : () => _pickAndUploadImage(ImageSource.camera),
                        icon: const Icon(Icons.camera_alt_outlined, size: 17),
                        label: const Text(
                          'کامێرا',
                          style: TextStyle(fontFamily: 'KJino'),
                        ),
                      ),
                  ],
                ),
                const SizedBox(height: 8),
                AppTextField(
                  controller: _imageUrlController,
                  labelText: 'بەستەری وێنەی بەکارهێنەر (ئارەزوومەندانە)',
                  hintText: 'https://ik.imagekit.io/gardi/...',
                  prefixIcon: Icons.image_outlined,
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  String _getRoleDisplayName(String name) {
    switch (name.toLowerCase()) {
      case 'owner':
        return 'خاوەن کار (Owner)';
      case 'admin':
        return 'بەڕێوەبەر (Admin)';
      case 'salesman':
        return 'مەندوب (Salesman)';
      case 'warehouse':
        return 'کۆگادار (Warehouse)';
      case 'driver':
        return 'شۆفێر (Driver)';
      default:
        return name;
    }
  }

  Future<void> _save() async {
    if (_isUploadingImage) return;
    final isFormValid = _formKey.currentState!.validate();

    final List<GlobalKey> invalidKeys = [];

    if (_nameController.text.trim().isEmpty) {
      invalidKeys.add(_nameKey);
    }

    if (_phoneController.text.trim().isEmpty) {
      invalidKeys.add(_phoneKey);
    }

    final isEditing = widget.user != null;
    final pass = _passwordController.text;
    if ((!isEditing && pass.isEmpty) || (pass.isNotEmpty && pass.length < 4)) {
      invalidKeys.add(_passwordKey);
    }

    if (_selectedRoleId == null) {
      invalidKeys.add(_roleKey);
    }

    // Find if selected role is salesman or warehouse
    bool isSalesmanSelected = false;
    bool isWarehouseSelected = false;
    final roles = widget.roles ?? [];
    if (_selectedRoleId != null && roles.isNotEmpty) {
      final matched = roles.firstWhere(
        (r) => r['id'] == _selectedRoleId,
        orElse: () => null,
      );
      if (matched != null) {
        final rName = matched['name'].toString().toLowerCase();
        if (rName == 'salesman') isSalesmanSelected = true;
        if (rName == 'warehouse') isWarehouseSelected = true;
      }
    }

    final salaryText = _fixedSalaryController.text.trim();
    if (salaryText.isNotEmpty) {
      final parsed = int.tryParse(salaryText);
      if (parsed == null || parsed < 0) {
        invalidKeys.add(_salaryKey);
      }
    }

    if (isSalesmanSelected) {
      final commText = _commissionRateController.text.trim();
      if (commText.isNotEmpty) {
        final parsed = double.tryParse(commText);
        if (parsed == null || parsed < 0 || parsed > 100) {
          invalidKeys.add(_commissionKey);
        }
      }
    }

    if ((isWarehouseSelected || isSalesmanSelected) && _selectedWarehouseId == null) {
      invalidKeys.add(_warehouseKey);
    }

    if (invalidKeys.isNotEmpty || !isFormValid) {
      if (invalidKeys.length == 1) {
        final key = invalidKeys.first;
        if (key.currentContext != null) {
          Scrollable.ensureVisible(
            key.currentContext!,
            duration: const Duration(milliseconds: 300),
            curve: Curves.easeOut,
            alignment: 0.1,
          );
        }
      } else {
        _scrollController.animateTo(
          0.0,
          duration: const Duration(milliseconds: 300),
          curve: Curves.easeOut,
        );
      }

      if (_selectedRoleId == null) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('⚠️ تکایە ڕۆڵی بەکارهێنەر دیاری بکە')),
        );
      }
      return;
    }

    setState(() {
      _isLoading = true;
      _phoneError = null;
    });

    try {
      final name = _nameController.text.trim();
      final phone = _phoneController.text.trim();
      final password = _passwordController.text;

      // Find if selected role is salesman or warehouse
      bool isSalesmanSelected = false;
      bool isWarehouseSelected = false;
      final roles = widget.roles ?? [];
      if (_selectedRoleId != null && roles.isNotEmpty) {
        final matched = roles.firstWhere(
          (r) => r['id'] == _selectedRoleId,
          orElse: () => null,
        );
        if (matched != null) {
          final rName = matched['name'].toString().toLowerCase();
          if (rName == 'salesman') isSalesmanSelected = true;
          if (rName == 'warehouse') isWarehouseSelected = true;
        }
      }

      final commissionRate = isSalesmanSelected
          ? (double.tryParse(_commissionRateController.text) ?? 0.0)
          : 0.0;
      final fixedSalary =
          int.tryParse(_fixedSalaryController.text.trim()) ?? 0;
      final barcode = _barcodeController.text.trim();
      final imageUrl = _imageUrlController.text.trim();

      final warehouseId = (isWarehouseSelected || isSalesmanSelected) ? _selectedWarehouseId : null;

      final List<Map<String, dynamic>> routePlansPayload = [];
      if (isSalesmanSelected) {
        _routeAssignments.forEach((key, routeId) {
          final parts = key.split('_');
          final week = int.parse(parts[0]);
          final day = parts[1];
          
          if (_selectedRoutingCycle == '1_week' && week > 1) {
            // If cycle is 1_week, clear any Week 2 assignments so they are deleted from the DB
            routePlansPayload.add({
              'day_of_week': day,
              'week_number': week,
              'route_id': null,
            });
          } else {
            routePlansPayload.add({
              'day_of_week': day,
              'week_number': week,
              'route_id': routeId, // nullable
            });
          }
        });
      }

      if (widget.user == null) {
        // Add
        await ref
            .read(userActionsProvider)
            .addUser(
              name: name,
              phone: phone,
              password: password,
              roleId: _selectedRoleId!,
              commissionRate: commissionRate,
              fixedSalary: fixedSalary,
              barcode: barcode,
              isActive: _isActive,
              isCashVan: isSalesmanSelected ? _isCashVan : false,
              warehouseId: warehouseId,
              imageUrl: imageUrl.isNotEmpty ? imageUrl : null,
              routingCycle: isSalesmanSelected ? _selectedRoutingCycle : null,
              routePlans: isSalesmanSelected ? routePlansPayload : null,
            );
        if (mounted) {
          AppSnackbar.show(
            context,
            message: 'بەکارهێنەر بە سەرکەوتوویی زیادکرا',
            type: SnackbarType.success,
          );
        }
      } else {
        // Update
        await ref
            .read(userActionsProvider)
            .updateUser(
              widget.user!.id,
              name: name,
              phone: phone,
              password: password.isNotEmpty ? password : null,
              roleId: _selectedRoleId!,
              commissionRate: commissionRate,
              fixedSalary: fixedSalary,
              barcode: barcode,
              isActive: _isActive,
              isCashVan: isSalesmanSelected ? _isCashVan : false,
              warehouseId: warehouseId,
              imageUrl: imageUrl.isNotEmpty ? imageUrl : null,
              routingCycle: isSalesmanSelected ? _selectedRoutingCycle : null,
              routePlans: isSalesmanSelected ? routePlansPayload : null,
            );
        if (mounted) {
          AppSnackbar.show(
            context,
            message: 'زانیاری بەکارهێنەر بە سەرکەوتوویی نوێکرایەوە',
            type: SnackbarType.success,
          );
        }
      }
      _didSaveSuccessfully = true;
      _sessionUploadedUrls.remove(imageUrl);
      if (_sessionUploadedUrls.isNotEmpty) {
        for (final tempUrl in _sessionUploadedUrls) {
          if (tempUrl != _initialImageUrl) {
            unawaited(_userActions.deleteUnusedUserImage(tempUrl));
          }
        }
        _sessionUploadedUrls.clear();
      }
      if (mounted) Navigator.pop(context);
    } catch (e) {
      final errStr = e.toString();
      final isPhoneError = errStr.contains('ئەم ژمارەی مۆبایلە پێشتر بەکارهاتووە') ||
          (errStr.toLowerCase().contains('phone') &&
              (errStr.toLowerCase().contains('unique') ||
                  errStr.toLowerCase().contains('taken') ||
                  errStr.toLowerCase().contains('already')));

      if (isPhoneError) {
        setState(() {
          _phoneError = 'ئەم ژمارەی مۆبایلە پێشتر بەکارهاتووە';
        });
        _formKey.currentState?.validate();
        if (_phoneKey.currentContext != null) {
          Scrollable.ensureVisible(
            _phoneKey.currentContext!,
            duration: const Duration(milliseconds: 300),
            curve: Curves.easeOut,
            alignment: 0.1,
          );
        }
      }

      if (mounted) {
        AppSnackbar.show(
          context,
          message: isPhoneError
              ? 'ئەم ژمارەی مۆبایلە پێشتر بەکارهاتووە، تکایە ژمارەیەکی تر بنووسە'
              : 'هەڵە: $e',
          type: SnackbarType.error,
        );
      }
    } finally {
      if (mounted) setState(() => _isLoading = false);
    }
  }

  List<Widget> _buildRoutingScheduleEditor(BuildContext context) {
    final routesAsync = ref.watch(routeListProvider);
    final userAdminAsync = ref.watch(userAdminProvider);
    final theme = Theme.of(context);
    
    return routesAsync.maybeWhen(
      data: (routes) {
        final List<Map<String, String>> days = [
          {'key': 'Saturday', 'label': 'شەممە'},
          {'key': 'Sunday', 'label': 'یەکشەممە'},
          {'key': 'Monday', 'label': 'دووشەممە'},
          {'key': 'Tuesday', 'label': 'سێشەممە'},
          {'key': 'Wednesday', 'label': 'چوارشەممە'},
          {'key': 'Thursday', 'label': 'پێنجشەممە'},
          {'key': 'Friday', 'label': 'هەینی (پشوو - نەگۆڕ)'},
        ];

        // Gather route plans of ALL other salesmen from userAdminAsync
        final List<UserModel> allUsers = userAdminAsync.maybeWhen(
          data: (data) => (data['users'] as List<dynamic>?)?.cast<UserModel>() ?? [],
          orElse: () => <UserModel>[],
        );

        // Find route IDs assigned in plans of ALL other salesmen
        final Set<int> otherSalesmenAssignedRouteIds = {};
        for (final u in allUsers) {
          if (u.id != widget.user?.id && u.role.toLowerCase() == 'salesman') {
            for (final plan in u.routePlans) {
              if (plan.routeId > 0) {
                otherSalesmenAssignedRouteIds.add(plan.routeId);
              }
            }
          }
        }

        Widget buildDayRow(int weekNum, Map<String, String> day) {
          final isFriday = (day['key'] == 'Friday');
          final assignmentKey = '${weekNum}_${day['key']}';
          final selectedRouteId = _routeAssignments[assignmentKey];

          // Collect route IDs assigned to THIS salesman on OTHER days/weeks in current dialog state
          final Set<int> currentSalesmanOtherDaysRouteIds = {};
          _routeAssignments.forEach((k, v) {
            if (k != assignmentKey && v != null) {
              currentSalesmanOtherDaysRouteIds.add(v);
            }
          });

          // Filter out routes already assigned to other salesmen OR to this salesman on another day in the plan
          final filteredRoutes = routes.where((r) {
            // Always keep the currently selected route for this specific day row so dropdown is valid
            if (selectedRouteId != null && r.id == selectedRouteId) {
              return true;
            }
            if (otherSalesmenAssignedRouteIds.contains(r.id)) {
              return false;
            }
            if (currentSalesmanOtherDaysRouteIds.contains(r.id)) {
              return false;
            }
            return true;
          }).toList();

          return Padding(
            padding: const EdgeInsets.symmetric(vertical: 4.0),
            child: Row(
              children: [
                SizedBox(
                  width: 90,
                  child: Text(
                    day['label']!,
                    style: AppTextStyles.bodyBold.copyWith(
                      color: isFriday ? Colors.grey : theme.colorScheme.primary,
                      fontSize: 12,
                    ),
                  ),
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: isFriday
                      ? Container(
                          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
                          decoration: BoxDecoration(
                            color: Colors.grey.withValues(alpha: 0.1),
                            borderRadius: BorderRadius.circular(8),
                          ),
                          child: const Text(
                            'پشوو (نەگۆڕ)',
                            style: TextStyle(color: Colors.grey, fontSize: 12, fontFamily: 'KJino'),
                          ),
                        )
                      : Builder(
                          builder: (context) {
                            final Map<int, RouteModel> uniqueRouteMap = {};
                            for (final r in filteredRoutes) {
                              uniqueRouteMap[r.id] = r;
                            }

                            if (selectedRouteId != null &&
                                !uniqueRouteMap.containsKey(selectedRouteId)) {
                              final matched = routes
                                  .where((r) => r.id == selectedRouteId)
                                  .firstOrNull;
                              if (matched != null) {
                                uniqueRouteMap[selectedRouteId] = matched;
                              }
                            }

                            final effectiveRouteId = (selectedRouteId != null &&
                                    uniqueRouteMap.containsKey(selectedRouteId))
                                ? selectedRouteId
                                : null;

                            return DropdownButtonFormField<int>(
                              initialValue: effectiveRouteId,
                              isDense: true,
                              decoration: InputDecoration(
                                contentPadding: const EdgeInsets.symmetric(
                                    horizontal: 12, vertical: 8),
                                border: OutlineInputBorder(
                                  borderRadius: BorderRadius.circular(8),
                                ),
                              ),
                              hint: const Text('پشوو / بێ ڕاوت',
                                  style: TextStyle(
                                      fontSize: 12,
                                      fontFamily: 'KJino',
                                      color: Colors.grey)),
                              items: [
                                const DropdownMenuItem<int>(
                                  value: null,
                                  child: Text('پشوو / بێ ڕاوت',
                                      style: TextStyle(
                                          fontSize: 12,
                                          fontFamily: 'KJino',
                                          color: Colors.grey)),
                                ),
                                ...uniqueRouteMap.values.map((r) {
                                  return DropdownMenuItem<int>(
                                    value: r.id,
                                    child: Text(r.name,
                                        style: const TextStyle(
                                            fontSize: 12, fontFamily: 'KJino')),
                                  );
                                }),
                              ],
                              onChanged: (val) {
                                setState(() {
                                  _routeAssignments[assignmentKey] = val;
                                });
                              },
                            );
                          },
                        ),
                ),
              ],
            ),
          );
        }

        if (_selectedRoutingCycle == '2_weeks') {
          return [
            const Text('هەفتەی یەکەم (Week 1)', style: AppTextStyles.bodyBold),
            const SizedBox(height: 4),
            ...days.map((day) => buildDayRow(1, day)),
            const SizedBox(height: AppSpacing.md),
            const Divider(),
            const SizedBox(height: AppSpacing.xs),
            const Text('هەفتەی دووەم (Week 2)', style: AppTextStyles.bodyBold),
            const SizedBox(height: 4),
            ...days.map((day) => buildDayRow(2, day)),
          ];
        }

        // 1 week
        return [
          ...days.map((day) => buildDayRow(1, day)),
        ];
      },
      orElse: () => [
        const Center(
          child: Padding(
            padding: EdgeInsets.all(16.0),
            child: CircularProgressIndicator(),
          ),
        ),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final isEditing = widget.user != null;
    final rolesList = widget.roles ?? [];

    // Find if selected role is salesman
    bool isSalesmanSelected = false;
    if (_selectedRoleId != null && rolesList.isNotEmpty) {
      final matched = rolesList.firstWhere(
        (r) => r['id'] == _selectedRoleId,
        orElse: () => null,
      );
      if (matched != null &&
          matched['name'].toString().toLowerCase() == 'salesman') {
        isSalesmanSelected = true;
      }
    }

    // Find if selected role is warehouse
    bool isWarehouseSelected = false;
    if (_selectedRoleId != null && rolesList.isNotEmpty) {
      final matched = rolesList.firstWhere(
        (r) => r['id'] == _selectedRoleId,
        orElse: () => null,
      );
      if (matched != null &&
          matched['name'].toString().toLowerCase() == 'warehouse') {
        isWarehouseSelected = true;
      }
    }

    final warehousesAsync = ref.watch(warehouseListProvider);
    final screenWidth = MediaQuery.of(context).size.width;
    final bool isMobile = screenWidth < 600;

    return Dialog(
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
      insetPadding: EdgeInsets.symmetric(
        horizontal: isMobile ? 16 : 40,
        vertical: 24,
      ),
      child: Container(
        width: isMobile ? double.infinity : 500,
        constraints: const BoxConstraints(maxWidth: 500),
        padding: EdgeInsets.all(isMobile ? AppSpacing.md : AppSpacing.lg),
        child: SingleChildScrollView(
          controller: _scrollController,
          child: Form(
            key: _formKey,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Row(
                  children: [
                    Icon(
                      isEditing
                          ? Icons.edit_outlined
                          : Icons.person_add_alt_1_outlined,
                      color: Theme.of(context).colorScheme.primary,
                      size: 28,
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        isEditing
                            ? 'نوێکردنەوەی بەکارهێنەر'
                            : 'تۆمارکردنی بەکارهێنەری نوێ',
                        style: AppTextStyles.h2,
                      ),
                    ),
                    IconButton(
                      icon: const Icon(Icons.close),
                      onPressed: () => Navigator.pop(context),
                      padding: EdgeInsets.zero,
                      constraints: const BoxConstraints(),
                    ),
                  ],
                ),
                const Divider(height: 24),

                Center(
                  child: Padding(
                    padding: const EdgeInsets.symmetric(vertical: AppSpacing.sm),
                    child: CustomerAvatar(
                      imageUrl: _imageUrlController.text.trim(),
                      size: 72,
                      borderRadius: 20,
                      placeholderIcon: Icons.person_outline,
                    ),
                  ),
                ),
                const SizedBox(height: AppSpacing.sm),

                AppTextField(
                  key: _nameKey,
                  controller: _nameController,
                  labelText: 'ناوی تەواو',
                  prefixIcon: Icons.person_outline,
                  validator: (val) =>
                      val == null || val.isEmpty ? 'تکایە ناو بنووسە' : null,
                ),
                const SizedBox(height: AppSpacing.md),

                AppTextField(
                  key: _phoneKey,
                  controller: _phoneController,
                  labelText: 'ژمارەی مۆبایل',
                  prefixIcon: Icons.phone_outlined,
                  keyboardType: TextInputType.phone,
                  errorText: _phoneError,
                  onChanged: (val) {
                    if (_phoneError != null) {
                      setState(() {
                        _phoneError = null;
                      });
                    }
                  },
                  validator: (val) {
                    if (val == null || val.trim().isEmpty) {
                      return 'تکایە ژمارەی مۆبایل بنووسە';
                    }
                    if (_phoneError != null) {
                      return _phoneError;
                    }
                    return null;
                  },
                ),
                const SizedBox(height: AppSpacing.md),

                AppTextField(
                  key: _passwordKey,
                  controller: _passwordController,
                  labelText: isEditing
                      ? 'وشەی تێپەڕی نوێ (ئەگەر دەتەوێت بیگۆڕیت)'
                      : 'وشەی تێپەڕ (لانی کەم ٤ پیت)',
                  obscureText: _obscurePassword,
                  prefixIcon: Icons.lock_outline,
                  keyboardType: TextInputType.number,
                  suffixIcon: IconButton(
                    icon: Icon(
                      _obscurePassword
                          ? Icons.visibility
                          : Icons.visibility_off,
                      color: theme.colorScheme.primary,
                    ),
                    onPressed: () {
                      setState(() {
                        _obscurePassword = !_obscurePassword;
                      });
                    },
                  ),
                  validator: (val) {
                    if (!isEditing && (val == null || val.isEmpty)) {
                      return 'تکایە وشەی تێپەڕ بنووسە';
                    }
                    if (val != null && val.isNotEmpty && val.length < 4) {
                      return 'پێویستە لانی کەم ٤ پیت بێت';
                    }
                    return null;
                  },
                ),
                const SizedBox(height: AppSpacing.md),

                Builder(
                  builder: (context) {
                    final Map<int, dynamic> uniqueRoles = {};
                    for (final r in rolesList) {
                      final rId = (r['id'] as num?)?.toInt();
                      if (rId != null) {
                        uniqueRoles[rId] = r;
                      }
                    }

                    final effectiveRoleId = (_selectedRoleId != null &&
                            uniqueRoles.containsKey(_selectedRoleId))
                        ? _selectedRoleId
                        : (uniqueRoles.isNotEmpty ? uniqueRoles.keys.first : null);

                    return DropdownButtonFormField<int>(
                      key: _roleKey,
                      initialValue: effectiveRoleId,
                      isExpanded: true,
                      decoration: InputDecoration(
                        labelText: 'ڕۆڵی بەکارهێنەر',
                        prefixIcon: const Icon(Icons.badge_outlined),
                        border: OutlineInputBorder(
                          borderRadius: BorderRadius.circular(12),
                        ),
                      ),
                      items: uniqueRoles.values.map((r) {
                        return DropdownMenuItem<int>(
                          value: (r['id'] as num).toInt(),
                          child: Text(
                            _getRoleDisplayName(r['name']?.toString() ?? ''),
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(fontFamily: 'KJino'),
                          ),
                        );
                      }).toList(),
                      onChanged: (val) {
                        setState(() {
                          _selectedRoleId = val;
                        });
                      },
                    );
                  },
                ),
                const SizedBox(height: AppSpacing.md),

                if (isSalesmanSelected) ...[
                  Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Expanded(
                        child: AppTextField(
                          key: _salaryKey,
                          controller: _fixedSalaryController,
                          labelText: 'مووچەی سابتی مانگانە (د.ع)',
                          prefixIcon: Icons.attach_money_outlined,
                          keyboardType: TextInputType.number,
                          validator: (val) {
                            if (val == null || val.isEmpty) {
                              return null;
                            }
                            final parsed = int.tryParse(val.trim());
                            if (parsed == null || parsed < 0) {
                              return 'ژمارەی دروست بنووسە';
                            }
                            return null;
                          },
                        ),
                      ),
                      const SizedBox(width: AppSpacing.sm),
                      Expanded(
                        child: AppTextField(
                          key: _commissionKey,
                          controller: _commissionRateController,
                          labelText: 'ڕێژەی کۆمسیۆن (%)',
                          prefixIcon: Icons.percent_outlined,
                          keyboardType: const TextInputType.numberWithOptions(
                            decimal: true,
                          ),
                          validator: (val) {
                            if (val == null || val.isEmpty) {
                              return null; // Empty is allowed, defaults to 0.0
                            }
                            final parsed = double.tryParse(val.trim());
                            if (parsed == null || parsed < 0 || parsed > 100) {
                              return 'لەنێوان 0 بۆ 100 بێت';
                            }
                            return null;
                          },
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: AppSpacing.md),
                ] else ...[
                  AppTextField(
                    key: _salaryKey,
                    controller: _fixedSalaryController,
                    labelText: 'مووچەی سابتی مانگانە (د.ع)',
                    prefixIcon: Icons.attach_money_outlined,
                    keyboardType: TextInputType.number,
                    validator: (val) {
                      if (val == null || val.isEmpty) {
                        return null;
                      }
                      final parsed = int.tryParse(val.trim());
                      if (parsed == null || parsed < 0) {
                        return 'ژمارەی دروست بنووسە';
                      }
                      return null;
                    },
                  ),
                  const SizedBox(height: AppSpacing.md),
                ],

                if (isSalesmanSelected) ...[
                  const Text('جۆری مەندوب:', style: AppTextStyles.bodyBold),
                  const SizedBox(height: 6),
                  SegmentedButton<bool>(
                    segments: const [
                      ButtonSegment<bool>(
                        value: false,
                        label: Text('مەندوبی ئاسایی (Pre-Sell)'),
                        icon: Icon(Icons.person_pin_outlined),
                      ),
                      ButtonSegment<bool>(
                        value: true,
                        label: Text('کاشڤان (Cash Van)'),
                        icon: Icon(Icons.local_shipping_outlined),
                      ),
                    ],
                    selected: {_isCashVan},
                    onSelectionChanged: (newSelection) {
                      setState(() {
                        _isCashVan = newSelection.first;
                      });
                    },
                  ),
                  const SizedBox(height: AppSpacing.sm),
                  Container(
                    padding: const EdgeInsets.all(AppSpacing.sm),
                    decoration: BoxDecoration(
                      color: (_isCashVan ? Colors.orange : theme.colorScheme.primary)
                          .withValues(alpha: 0.08),
                      borderRadius: BorderRadius.circular(8),
                      border: Border.all(
                        color: (_isCashVan ? Colors.orange : theme.colorScheme.primary)
                            .withValues(alpha: 0.25),
                      ),
                    ),
                    child: Row(
                      children: [
                        Icon(
                          _isCashVan
                              ? Icons.local_shipping_outlined
                              : Icons.info_outline,
                          size: 18,
                          color: _isCashVan ? Colors.orange : theme.colorScheme.primary,
                        ),
                        const SizedBox(width: 8),
                        Expanded(
                          child: Text(
                            _isCashVan
                                ? 'کاشڤان ئۆتۆمبێلەکەی کۆگای ئەوە و تەنها ئەو کاڵایانە دەبینێت و دەفرۆشێت کە دراوە پێی.'
                                : 'مەندوبی ئاسایی لە کۆگای سەرەکی/لق داواکاری تۆمار دەکات.',
                            style: AppTextStyles.caption.copyWith(
                              fontSize: 11,
                              color: _isCashVan ? Colors.orange.shade800 : null,
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                  const SizedBox(height: AppSpacing.md),
                ],

                if (isWarehouseSelected || isSalesmanSelected) ...[
                  warehousesAsync.when(
                    data: (warehouses) {
                      final Map<int, WarehouseModel> uniqueMap = {};
                      for (final w in warehouses) {
                        uniqueMap[w.id] = w;
                      }

                      // If user has a selected warehouse missing from current list, add it as fallback so dropdown doesn't crash
                      if (_selectedWarehouseId != null &&
                          !uniqueMap.containsKey(_selectedWarehouseId)) {
                        uniqueMap[_selectedWarehouseId!] = WarehouseModel(
                          id: _selectedWarehouseId!,
                          name: widget.user?.warehouseName ??
                              'کۆگا #$_selectedWarehouseId',
                          isMain: false,
                          isActive: true,
                        );
                      }

                      final effectiveWarehouseId = (_selectedWarehouseId != null &&
                              uniqueMap.containsKey(_selectedWarehouseId))
                          ? _selectedWarehouseId
                          : (_isCashVan
                              ? null
                              : (uniqueMap.isNotEmpty
                                  ? uniqueMap.keys.first
                                  : null));

                      return DropdownButtonFormField<int>(
                        key: _warehouseKey,
                        initialValue: effectiveWarehouseId,
                        isExpanded: true,
                        decoration: InputDecoration(
                          labelText: _isCashVan
                              ? 'کۆگای ئۆتۆمبێلی کاشڤان (هەڵبژاردن یان دروستکردنی خۆکار)'
                              : 'کۆگای سەرچاوەی فرۆشتن',
                          prefixIcon: Icon(_isCashVan
                              ? Icons.local_shipping_outlined
                              : Icons.warehouse_outlined),
                          border: OutlineInputBorder(
                            borderRadius: BorderRadius.circular(12),
                          ),
                        ),
                        items: [
                          if (_isCashVan)
                            const DropdownMenuItem<int>(
                              value: null,
                              child: Text(
                                '✨ دروستکردنی کۆگای تایبەت بە خۆی بە خۆکار',
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(
                                  color: Colors.orange,
                                  fontWeight: FontWeight.bold,
                                  fontFamily: 'KJino',
                                ),
                              ),
                            ),
                          if (!_isCashVan && effectiveWarehouseId == null)
                            const DropdownMenuItem<int>(
                              value: null,
                              child: Text(
                                'دیاریکردنی کۆگا...',
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(
                                  color: Colors.grey,
                                  fontFamily: 'KJino',
                                ),
                              ),
                            ),
                          ...uniqueMap.values.map((w) {
                            return DropdownMenuItem<int>(
                              value: w.id,
                              child: Text(
                                '${w.name} ${w.isVan ? "(کاشڤان)" : ""}',
                                overflow: TextOverflow.ellipsis,
                                style: const TextStyle(fontFamily: 'KJino'),
                              ),
                            );
                          }),
                        ],
                        onChanged: (val) {
                          setState(() {
                            _selectedWarehouseId = val;
                          });
                        },
                        validator: (val) {
                          if (_isCashVan) return null; // Can auto-create
                          return val == null ? 'تکایە کۆگایەک دیاری بکە' : null;
                        },
                      );
                    },
                    loading: () => const Center(
                      child: Padding(
                        padding: EdgeInsets.all(8.0),
                        child: CircularProgressIndicator(),
                      ),
                    ),
                    error: (err, _) => Padding(
                      padding: const EdgeInsets.all(8.0),
                      child: Text(
                        'کێشە لە بارکردنی کۆگاکان: $err',
                        style: const TextStyle(color: Colors.red),
                      ),
                    ),
                  ),
                  const SizedBox(height: AppSpacing.md),
                ],

                 AppTextField(
                  controller: _barcodeController,
                  labelText: 'بارکۆدی ناسنامە (ئارەزوومەندانە)',
                  suffixIcon: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Tooltip(
                        message: 'دروستکردنی کۆدی هەڕەمەکی',
                        child: InkResponse(
                          radius: 20,
                          highlightShape: BoxShape.circle,
                          onTap: () {
                            AppSnackbar.info(
                              context,
                              'ئەم بەتنە بە لۆنگ پرێس کار دەکات',
                            );
                          },
                          onLongPress: () {
                            setState(() {
                              _barcodeController.text =
                                  _generateRandomString(12);
                            });
                          },
                          child: Padding(
                            padding: const EdgeInsets.all(8.0),
                            child: Icon(
                              Icons.autorenew,
                              color: theme.colorScheme.primary,
                            ),
                          ),
                        ),
                      ),
                      const SizedBox(width: 8),
                    ],
                  ),
                ),
                const SizedBox(height: AppSpacing.md),

                _buildImageUploadSection(theme, isMobile),
                const SizedBox(height: AppSpacing.md),

                SwitchListTile(
                  contentPadding: EdgeInsets.zero,
                  title: const Text(
                    'باری بەکارهێنەر (چالاک بێت؟)',
                    style: TextStyle(fontFamily: 'KJino'),
                  ),
                  value: _isActive,
                  onChanged: (val) => setState(() => _isActive = val),
                  activeThumbColor: theme.colorScheme.primary,
                  activeTrackColor: theme.colorScheme.primary.withValues(alpha: 0.5),
                ),
                const SizedBox(height: AppSpacing.md),

                if (isSalesmanSelected) ...[
                  const Divider(height: 32),
                  const Text('ڕێکخستنی پلانی ڕێڕەو (ڕاوتەکان)', style: AppTextStyles.h2),
                  const SizedBox(height: AppSpacing.sm),
                  
                  DropdownButtonFormField<String>(
                    initialValue: _selectedRoutingCycle,
                    decoration: InputDecoration(
                      labelText: 'خولی دیاریکردنی ڕاوت',
                      prefixIcon: const Icon(Icons.loop_outlined),
                      border: OutlineInputBorder(
                        borderRadius: BorderRadius.circular(12),
                      ),
                    ),
                    items: const [
                      DropdownMenuItem(
                        value: '1_week',
                        child: Text('یەک هەفتەیی (1-Week)', style: TextStyle(fontFamily: 'KJino')),
                      ),
                      DropdownMenuItem(
                        value: '2_weeks',
                        child: Text('دوو هەفتەیی (2-Weeks)', style: TextStyle(fontFamily: 'KJino')),
                      ),
                    ],
                    onChanged: (val) {
                      if (val != null) {
                        setState(() => _selectedRoutingCycle = val);
                      }
                    },
                  ),
                  const SizedBox(height: AppSpacing.md),

                  ..._buildRoutingScheduleEditor(context),
                ],
                const SizedBox(height: AppSpacing.lg),

                SizedBox(
                  width: double.infinity,
                  child: AppButton(
                    text: isEditing ? 'پاشەکەوتکردن' : 'تۆمارکردن',
                    isLoading: _isLoading,
                    onPressed: _isUploadingImage ? null : _save,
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

