import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../../core/router/navigation_tabs_provider.dart';

import '../../../core/components/notification_badge_button.dart';
import '../../../core/components/app_card.dart';
import '../../../core/components/gardi_logo.dart';
import '../../../core/components/status_badge.dart';
import '../../../core/theme/app_colors.dart';
import '../../../core/theme/app_theme_extension.dart';
import '../../../core/theme/app_icons.dart';
import '../../../core/theme/app_radius.dart';
import '../../../core/theme/app_spacing.dart';
import '../../../core/theme/app_text_styles.dart';
import '../../../core/utils/formatters.dart';
import '../../../core/sync/sync_service.dart';
import '../../auth/providers/auth_provider.dart';
import '../../shared/views/customer_selection_dialog.dart';
import '../../shared/views/new_order_creation_dialog.dart';
import '../../shared/models/customer.dart';
import '../../shared/views/customer_form_dialog.dart';
import '../../shared/providers/customer_provider.dart';
import '../../orders/models/order_model.dart';
import '../../orders/providers/orders_provider.dart';
import '../../../core/components/app_text_field.dart';
import '../../../core/components/app_button.dart';
import '../../../core/components/app_snackbar.dart';
import '../../shared/providers/warehouse_provider.dart';
import '../providers/salesman_dashboard_provider.dart';
import 'salesman_my_commissions_screen.dart';
import '../../warehouse/views/stock_list_screen.dart';
import '../../warehouse/providers/warehouse_provider.dart';
import '../../../core/api_client.dart';
import '../../../core/components/camera_barcode_scanner.dart';

class SalesmanDashboardScreen extends ConsumerWidget {
  const SalesmanDashboardScreen({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final user = ref.watch(authProvider).user;
    final theme = Theme.of(context);
    final ordersAsync = ref.watch(ordersListProvider);
    final syncStatus = ref.watch(syncStatusProvider);
    final syncService = ref.watch(syncServiceProvider);
    final dashboardAsync = ref.watch(salesmanDashboardProvider);
    final myVan = ref.watch(myAssignedVanWarehouseProvider);

    return Scaffold(
      appBar: AppBar(
        leadingWidth: 46,
        titleSpacing: 4,
        leading: GardiAppBarLeading(
          logoSize: 34,
          onRefresh: () async {
            ref.invalidate(salesmanDashboardProvider);
            ref.invalidate(ordersListProvider);
            ref.invalidate(myAssignedVanWarehouseProvider);
            await ref.read(salesmanDashboardProvider.future);
          },
        ),
        title: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text('سڵاو، ${user?.name ?? 'مەندوب'}', style: AppTextStyles.h2),
            dashboardAsync.when(
              data: (dashboard) => Text(
                'گەڕەکی ئەمڕۆ: ${dashboard.routeName}',
                style: AppTextStyles.caption.copyWith(
                  color: theme.colorScheme.primary,
                ),
              ),
              loading: () => Text(
                'باردەکرێت...',
                style: AppTextStyles.caption.copyWith(
                  color: theme.colorScheme.primary,
                ),
              ),
              error: (_, _) => Text(
                'گەڕەکی ئەمڕۆ: گشتی',
                style: AppTextStyles.caption.copyWith(
                  color: theme.colorScheme.primary,
                ),
              ),
            ),
          ],
        ),
        actions: [
          Container(
            margin: const EdgeInsets.symmetric(vertical: 8, horizontal: 4),
            decoration: BoxDecoration(
              color: theme.colorScheme.primary.withValues(alpha: 0.12),
              borderRadius: BorderRadius.circular(12),
              border: Border.all(
                color: theme.colorScheme.primary.withValues(alpha: 0.25),
              ),
            ),
            child: IconButton(
              icon: Icon(
                Icons.qr_code_scanner_rounded,
                color: theme.colorScheme.primary,
                size: 22,
              ),
              tooltip: 'سکانی کیو ئاڕ و دروستکردنی پسوڵە',
              onPressed: () => _handleScanCustomerAndCreateOrder(context, ref),
            ),
          ),
          const NotificationBadgeButton(),
        ],
      ),
      body: RefreshIndicator(
        onRefresh: () async {
          await Future.wait([
            ref.read(ordersListProvider.notifier).refreshSilently(),
            ref
                .read(
                  filteredCustomerListProvider(defaultCustomerDirectoryFilters)
                      .notifier,
                )
                .refreshSilently(),
            ref.read(salesmanDashboardProvider.notifier).refreshSilently(),
            syncService.syncPendingOperations(),
          ]);
        },
        child: SingleChildScrollView(
          physics: const AlwaysScrollableScrollPhysics(),
          padding: const EdgeInsets.all(AppSpacing.screenHorizontal),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              _buildSyncStatusBanner(context, syncStatus, syncService),
              // Quick Stats & Chart
              dashboardAsync.when(
                data: (dashboard) => Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    _buildSalesmanDashboardStats(
                      context,
                      ref,
                      dashboard,
                      user,
                      myVan,
                    ),
                    _buildTodayVisitPlan(
                      context,
                      ref,
                      dashboard,
                      ordersAsync.valueOrNull,
                    ),
                  ],
                ),
                loading: () => const Center(
                  child: Padding(
                    padding: EdgeInsets.symmetric(vertical: 32.0),
                    child: CircularProgressIndicator(),
                  ),
                ),
                error: (err, _) => Center(
                  child: Padding(
                    padding: const EdgeInsets.symmetric(vertical: 16.0),
                    child: Text(
                      'هەڵە لە بارکردنی ئامارەکاندا هەیە: ${Formatters.cleanError(err)}',
                      style: AppTextStyles.caption.copyWith(
                        color: AppColors.danger,
                      ),
                    ),
                  ),
                ),
              ),
              const SizedBox(height: AppSpacing.sectionGap),

              // Quick Actions
              Text('کردارە خێراکان', style: AppTextStyles.h2),
              const SizedBox(height: AppSpacing.md),
              GridView.count(
                crossAxisCount: 2,
                shrinkWrap: true,
                physics: const NeverScrollableScrollPhysics(),
                mainAxisSpacing: AppSpacing.md,
                crossAxisSpacing: AppSpacing.md,
                childAspectRatio: 2.5,
                children: [
                  _buildActionCard(
                    context,
                    'فرۆشتن (بە وێنە)',
                    Icons.point_of_sale_rounded,
                    () {
                      ref.read(salesmanTabIndexProvider.notifier).state = 2;
                    },
                  ),
                  _buildActionCard(
                    context,
                    'پسوڵەی نوێ',
                    AppIcons.newOrder,
                    () {
                      NewOrderCreationDialog.show(context);
                    },
                  ),
                  _buildActionCard(
                    context,
                    'سکانی QR کڕیار',
                    Icons.qr_code_scanner_rounded,
                    () => _handleScanCustomerAndCreateOrder(context, ref),
                  ),
                  _buildActionCard(context, 'کۆمسیۆنەکانم', Icons.percent, () {
                    Navigator.push(
                      context,
                      MaterialPageRoute(
                        builder: (_) => const SalesmanMyCommissionsScreen(),
                      ),
                    );
                  }),
                  _buildActionCard(
                    context,
                    'وەرگرتنی پارە',
                    AppIcons.customerDebt,
                    () async {
                      final selectedCustomer =
                          await CustomerSelectionDialog.show(context);
                      if (selectedCustomer != null && context.mounted) {
                        _showPaymentDialog(context, ref, selectedCustomer);
                      }
                    },
                  ),
                  _buildActionCard(
                    context,
                    'داواکاری کاڵا',
                    AppIcons.add,
                    () {},
                  ),
                  _buildActionCard(
                    context,
                    'کڕیاری نوێ',
                    AppIcons.customers,
                    () {
                      showDialog(
                        context: context,
                        barrierDismissible: false,
                        builder: (context) => const CustomerFormDialog(),
                      );
                    },
                  ),
                ],
              ),
              const SizedBox(height: AppSpacing.sectionGap),

              // Recent Orders
              Row(
                mainAxisAlignment: MainAxisAlignment.spaceBetween,
                children: [
                  Text('دوایین پسوڵەکان', style: AppTextStyles.h2),
                  TextButton(
                    onPressed: () {
                      ref.read(salesmanTabIndexProvider.notifier).state =
                          3; // Swaps to the orders tab
                    },
                    child: const Text('هەمووی'),
                  ),
                ],
              ),
              const SizedBox(height: AppSpacing.md),
              ordersAsync.when(
                loading: () => const Center(
                  child: Padding(
                    padding: EdgeInsets.symmetric(vertical: 24.0),
                    child: CircularProgressIndicator(),
                  ),
                ),
                error: (err, stack) => Center(
                  child: Padding(
                    padding: const EdgeInsets.symmetric(vertical: 16.0),
                    child: Text(
                      'هەڵە لە بارکردنی پسوڵەکاندا هەیە: ${Formatters.cleanError(err)}',
                      style: AppTextStyles.caption.copyWith(
                        color: AppColors.danger,
                      ),
                    ),
                  ),
                ),
                data: (orders) {
                  // Fetch the salesman's orders only
                  final salesmanOrders = orders
                      .where(
                        (o) =>
                            o.salesmanId == user?.id &&
                            o.status.toUpperCase() !=
                                OrderModel.statusDelivered,
                      )
                      .toList();

                  if (salesmanOrders.isEmpty) {
                    return const Center(
                      child: Padding(
                        padding: EdgeInsets.symmetric(vertical: 24.0),
                        child: Text(
                          'هیچ پسوڵەیەک نییە بۆ نیشاندان',
                          style: AppTextStyles.caption,
                        ),
                      ),
                    );
                  }

                  // Take top 3 recent orders
                  final recentOrders = salesmanOrders.take(3).toList();

                  return ListView.separated(
                    shrinkWrap: true,
                    physics: const NeverScrollableScrollPhysics(),
                    itemCount: recentOrders.length,
                    separatorBuilder: (context, index) =>
                        const SizedBox(height: AppSpacing.sm),
                    itemBuilder: (context, index) {
                      final order = recentOrders[index];
                      final customerName = order.customer != null
                          ? order.customer['name']
                          : 'نەناسراو';

                      String statusLabel = 'داڕشتن (Draft)';
                      StatusBadgeType statusType = StatusBadgeType.warning;

                      final normalizedStatus = order.status.toUpperCase();
                      switch (normalizedStatus) {
                        case 'DELIVERED':
                          statusLabel = 'گەیشتووە';
                          statusType = StatusBadgeType.success;
                          break;
                        case 'CONFIRMED':
                          statusLabel = 'پشتڕاستکراوەتەوە';
                          statusType = StatusBadgeType.info;
                          break;
                        case 'PACKING':
                          statusLabel = 'لە پاکەتکردندایە';
                          statusType = StatusBadgeType.info;
                          break;
                        case 'READY':
                          statusLabel = 'ئامادەیە بۆ ناردن';
                          statusType = StatusBadgeType.info;
                          break;
                        case 'IN_DELIVERY':
                          statusLabel = 'لە ڕێگەی گەیاندندایە';
                          statusType = StatusBadgeType.warning;
                          break;
                        case 'CANCELLED':
                          statusLabel = 'هەڵوەشاوەتەوە';
                          statusType = StatusBadgeType.danger;
                          break;
                        case 'DRAFT':
                        default:
                          statusLabel = 'داڕشتن (Draft)';
                          statusType = StatusBadgeType.warning;
                          break;
                      }

                      return AppCard(
                        onTap: () {
                          if (order.status == 'PACKING' ||
                              order.status == 'DRAFT') {
                            context.push(
                              '/salesman/create-order',
                              extra: order,
                            );
                          } else {
                            context.push('/order/${order.id}');
                          }
                        },
                        onLongPress: () {
                          if (!order.canBeDeleted) {
                            ScaffoldMessenger.of(context).showSnackBar(
                              const SnackBar(
                                content: Text(
                                  'ناتوانرێت پسوڵەی لە ڕێگەی گەیاندندایە یان گەیشتووە بسڕدرێتەوە.',
                                ),
                              ),
                            );
                            return;
                          }
                          _showDeleteConfirmationDialog(
                            context,
                            ref,
                            order,
                            customerName,
                          );
                        },
                        child: Row(
                          children: [
                            Container(
                              width: 44,
                              height: 44,
                              decoration: BoxDecoration(
                                color: theme.colorScheme.primaryContainer,
                                shape: BoxShape.circle,
                              ),
                              child: Center(
                                child: Icon(
                                  AppIcons.order,
                                  color: theme.colorScheme.primary,
                                ),
                              ),
                            ),
                            const SizedBox(width: AppSpacing.md),
                            Expanded(
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  Text(
                                    customerName,
                                    style: AppTextStyles.bodyBold,
                                  ),
                                  const SizedBox(height: 4),
                                  Text(
                                    'پسوڵەی #${order.orderNumber}',
                                    style: AppTextStyles.caption,
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                  ),
                                ],
                              ),
                            ),
                            Column(
                              crossAxisAlignment: CrossAxisAlignment.end,
                              children: [
                                Text(
                                  Formatters.currency(order.totalAmount),
                                  style: AppTextStyles.price,
                                ),
                                const SizedBox(height: 4),
                                StatusBadge(
                                  label: statusLabel,
                                  type: statusType,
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
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildSyncStatusBanner(
    BuildContext context,
    SyncStatus status,
    SyncService syncService,
  ) {
    Color bgColor = AppColors.success.withValues(alpha: 0.15);
    Color borderColor = AppColors.success;
    IconData icon = Icons.cloud_done;
    Color textColor = AppColors.success;
    String message = 'هەموو داتاکان هاوکات کراون';

    switch (status) {
      case SyncStatus.syncing:
        bgColor = AppColors.info.withValues(alpha: 0.15);
        borderColor = AppColors.info;
        icon = Icons.sync;
        textColor = AppColors.info;
        message = 'داتاکان لە هاوکاتکردندان...';
        break;
      case SyncStatus.pending:
        bgColor = AppColors.warning.withValues(alpha: 0.15);
        borderColor = AppColors.warning;
        icon = Icons.cloud_upload;
        textColor = AppColors.warning;
        message = 'کردەوەی پاشەکەوتکراو هەیە کە چاوەڕێی هاوکاتکردنن';
        break;
      case SyncStatus.error:
      case SyncStatus.failed:
        bgColor = AppColors.danger.withValues(alpha: 0.15);
        borderColor = AppColors.danger;
        icon = Icons.sync_problem;
        textColor = AppColors.danger;
        message = 'هەڵە لە هاوکاتکردنی هەندێک داتادا ڕوویدا';
        break;
      case SyncStatus.offline:
        bgColor = AppColors.warning.withValues(alpha: 0.15);
        borderColor = AppColors.warning;
        icon = Icons.cloud_off;
        textColor = AppColors.warning;
        message = 'ئێستا ئۆفلاینیت؛ داتاکان لۆکاڵی پاشەکەوت دەکرێن';
        break;
      case SyncStatus.synced:
      case SyncStatus.idle:
      case SyncStatus.completed:
        bgColor = AppColors.success.withValues(alpha: 0.15);
        borderColor = AppColors.success;
        icon = Icons.cloud_done;
        textColor = AppColors.success;
        message = 'هەموو داتاکان هاوکات کراون';
        break;
    }

    if (status == SyncStatus.synced ||
        status == SyncStatus.idle ||
        status == SyncStatus.completed) {
      return const SizedBox.shrink();
    }

    return Container(
      margin: const EdgeInsets.only(bottom: AppSpacing.md),
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
      decoration: BoxDecoration(
        color: bgColor,
        borderRadius: AppRadius.radiusMd,
        border: Border.all(color: borderColor),
      ),
      child: Row(
        children: [
          Icon(icon, color: textColor, size: 20),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              message,
              style: AppTextStyles.caption.copyWith(
                color: textColor,
                fontWeight: FontWeight.bold,
              ),
            ),
          ),
          if (status != SyncStatus.syncing)
            IconButton(
              icon: Icon(Icons.refresh, color: textColor, size: 20),
              tooltip: 'هاوکاتکردنەوە',
              padding: EdgeInsets.zero,
              constraints: const BoxConstraints(),
              onPressed: () {
                syncService.syncPendingOperations();
              },
            ),
        ],
      ),
    );
  }

  Future<void> _showPaymentDialog(
    BuildContext context,
    WidgetRef ref,
    Customer customer,
  ) async {
    final formKey = GlobalKey<FormState>();
    final amountController = TextEditingController();
    final notesController = TextEditingController();
    bool isPaying = false;

    await showDialog(
      context: context,
      barrierDismissible: false,
      builder: (context) => StatefulBuilder(
        builder: (context, setStateDialog) {
          return AlertDialog(
            title: const Text('تۆمارکردنی پارەدان', style: AppTextStyles.h2),
            content: Form(
              key: formKey,
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    'کڕیار: ${customer.name}',
                    style: AppTextStyles.bodyBold.copyWith(
                      color: AppColors.primary,
                    ),
                  ),
                  const SizedBox(height: AppSpacing.md),
                  AppTextField(
                    controller: amountController,
                    labelText: 'بڕی پارە (د.ع)',
                    prefixIcon: Icons.money,
                    keyboardType: TextInputType.number,
                    validator: (val) {
                      if (val == null || val.isEmpty) {
                        return 'تکایە بڕی پارە بنووسە';
                      }
                      if (int.tryParse(val) == null) {
                        return 'بڕی پارە نادروستە';
                      }
                      return null;
                    },
                  ),
                  const SizedBox(height: AppSpacing.md),
                  AppTextField(
                    controller: notesController,
                    labelText: 'تێبینی',
                    prefixIcon: Icons.note,
                    maxLines: 2,
                  ),
                ],
              ),
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(context),
                child: const Text(
                  'پاشگەزبوونەوە',
                  style: TextStyle(color: Colors.grey),
                ),
              ),
              AppButton(
                text: 'تۆمارکردن',
                isLoading: isPaying,
                onPressed: () async {
                  if (formKey.currentState!.validate()) {
                    setStateDialog(() => isPaying = true);
                    try {
                      await ref
                          .read(customerActionsProvider)
                          .createPayment(
                            customerId: customer.id,
                            amount: int.parse(amountController.text.trim()),
                            paymentMethod: 'CASH',
                            notes: notesController.text.trim().isEmpty
                                ? null
                                : notesController.text.trim(),
                          );

                      if (context.mounted) {
                        Navigator.pop(context);
                        ScaffoldMessenger.of(context).showSnackBar(
                          const SnackBar(
                            content: Text('پارەدانەکە بە سەرکەوتوویی تۆمارکرا'),
                            backgroundColor: AppColors.success,
                          ),
                        );
                      }
                    } catch (e) {
                      if (context.mounted) {
                        ScaffoldMessenger.of(context).showSnackBar(
                          SnackBar(
                            content: Text('هەڵە ڕوویدا: $e'),
                            backgroundColor: AppColors.danger,
                          ),
                        );
                      }
                    } finally {
                      setStateDialog(() => isPaying = false);
                    }
                  }
                },
              ),
            ],
          );
        },
      ),
    );
  }

  Widget _buildActionCard(
    BuildContext context,
    String title,
    IconData icon,
    VoidCallback onTap, {
    Color? color,
    Color? iconColor,
    String? badge,
  }) {
    final theme = Theme.of(context);
    final effectiveColor = iconColor ?? color ?? theme.colorScheme.primary;
    return InkWell(
      onTap: onTap,
      borderRadius: AppRadius.radiusLg,
      child: Container(
        decoration: BoxDecoration(
          color: color?.withValues(alpha: 0.08),
          border: Border.all(
            color: color != null
                ? color.withValues(alpha: 0.5)
                : theme.colorScheme.outline,
          ),
          borderRadius: AppRadius.radiusLg,
        ),
        padding: const EdgeInsets.symmetric(horizontal: 12),
        child: Row(
          children: [
            Icon(icon, color: effectiveColor, size: 24),
            const SizedBox(width: 8),
            Expanded(
              child: Text(
                title,
                style: AppTextStyles.bodyBold.copyWith(
                  color: color != null ? effectiveColor : null,
                ),
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
              ),
            ),
            if (badge != null) ...[
              const SizedBox(width: 4),
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                decoration: BoxDecoration(
                  color: effectiveColor,
                  borderRadius: BorderRadius.circular(10),
                ),
                child: Text(
                  badge,
                  style: const TextStyle(
                    color: Colors.white,
                    fontSize: 10,
                    fontWeight: FontWeight.bold,
                  ),
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }

  void _showDeleteConfirmationDialog(
    BuildContext context,
    WidgetRef ref,
    OrderModel order,
    String customerName,
  ) {
    showDialog(
      context: context,
      barrierDismissible: false,
      builder: (BuildContext context) {
        return AlertDialog(
          title: const Text(
            'سڕینەوەی پسوڵە',
            style: AppTextStyles.h2,
            textDirection: TextDirection.rtl,
          ),
          content: Text(
            'ئایا دڵنیایت لە سڕینەوەی پسوڵەی #${order.orderNumber} بۆ کڕیار $customerName؟',
            style: AppTextStyles.bodyMedium,
            textDirection: TextDirection.rtl,
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(context),
              child: const Text(
                'پاشگەزبوونەوە',
                style: TextStyle(color: Colors.grey),
              ),
            ),
            TextButton(
              onPressed: () async {
                Navigator.pop(context);
                try {
                  await ref
                      .read(orderActionsProvider)
                      .deleteOrder(order.id.toString());
                  if (context.mounted) {
                    ScaffoldMessenger.of(context).showSnackBar(
                      const SnackBar(
                        content: Text('پسوڵەکە بە سەرکەوتوویی سڕایەوە'),
                        backgroundColor: AppColors.success,
                      ),
                    );
                  }
                } catch (e) {
                  if (context.mounted) {
                    ScaffoldMessenger.of(context).showSnackBar(
                      SnackBar(
                        content: Text('هەڵە ڕوویدا لە سڕینەوە: $e'),
                        backgroundColor: Colors.red,
                      ),
                    );
                  }
                }
              },
              child: const Text(
                'سڕینەوە',
                style: TextStyle(
                  color: AppColors.danger,
                  fontWeight: FontWeight.bold,
                ),
              ),
            ),
          ],
        );
      },
    );
  }

  Widget _buildSalesmanDashboardStats(
    BuildContext context,
    WidgetRef ref,
    SalesmanDashboardData dashboard,
    dynamic user,
    dynamic myVan,
  ) {
    final theme = Theme.of(context);
    final ext = theme.extension<AppThemeExtension>();
    final successColor = ext?.success ?? AppColors.success;
    final warningColor = ext?.warning ?? AppColors.warning;

    final vanWhId = myVan?.id ?? user?.warehouseId;
    final stocksAsync = ref.watch(warehouseStocksProvider);
    final vanStocks =
        stocksAsync.asData?.value
            .where((s) => s.warehouseId == vanWhId)
            .toList() ??
        [];
    final outOfStocks = vanStocks.where((s) => s.quantity <= 0).toList();
    final lowStocks = vanStocks
        .where((s) => s.quantity <= s.minStockLevel)
        .toList();

    final Color vanStockColor;
    final String vanStockSubtitle;
    if (outOfStocks.isNotEmpty) {
      vanStockColor = AppColors.danger;
      vanStockSubtitle = '${outOfStocks.length} تەواوبووە';
    } else if (lowStocks.isNotEmpty) {
      vanStockColor = Colors.orange;
      vanStockSubtitle = '${lowStocks.length} کەمبووە';
    } else {
      vanStockColor = Colors.orange;
      vanStockSubtitle = '${vanStocks.length} جۆر بەردەستە';
    }

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text('ئامارەکانی چالاکی', style: AppTextStyles.h2),
        const SizedBox(height: AppSpacing.md),
        GridView.count(
          crossAxisCount: 2,
          shrinkWrap: true,
          physics: const NeverScrollableScrollPhysics(),
          mainAxisSpacing: AppSpacing.md,
          crossAxisSpacing: AppSpacing.md,
          childAspectRatio: 1.15,
          children: [
            _buildStatCard(
              context,
              title: 'یەکەی ئەمڕۆ',
              value: '${dashboard.todayUnits} یەکە',
              icon: Icons.today_rounded,
              iconColor: successColor,
            ),
            if (user?.isCashVan == true)
              _buildStatCard(
                context,
                title: 'ستۆکی ناو ئۆتۆمبێل',
                value: '${vanStocks.length} جۆر',
                subtitle: vanStockSubtitle,
                icon: Icons.local_shipping_outlined,
                iconColor: vanStockColor,
                onTap: () {
                  Navigator.push(
                    context,
                    MaterialPageRoute(
                      builder: (_) => StockListScreen(
                        customWarehouseId: vanWhId,
                        customTitle: 'ستۆکی ئۆتۆمبێل (کاشڤان)',
                      ),
                    ),
                  );
                },
              ),
            // 3. یەکەکانی مانگ
            _buildStatCard(
              context,
              title: 'یەکەکانی مانگ',
              value:
                  'ئەم مانگە: ${dashboard.monthUnits} | ڕابردوو: ${dashboard.lastMonthUnits}',
              icon: Icons.stars_rounded,
              iconColor: warningColor,
            ),
            // 4. کڕیارە نوێکان
            _buildStatCard(
              context,
              title: 'کڕیارە نوێکان',
              value:
                  'هەفتە: ${dashboard.newCustomersWeek} | مانگ: ${dashboard.newCustomersMonth}',
              icon: AppIcons.customer,
              iconColor: successColor,
            ),
          ],
        ),
      ],
    );
  }

  Widget _buildTodayVisitPlan(
    BuildContext context,
    WidgetRef ref,
    SalesmanDashboardData dashboard,
    List<OrderModel>? orders,
  ) {
    final theme = Theme.of(context);
    final customers = dashboard.todayRouteCustomers;

    if (customers.isEmpty) {
      return const SizedBox.shrink();
    }

    // Build live lookup of active (non-delivered, non-cancelled) orders per customer
    // so the visit card updates smartly without reload and always matches tap behavior.
    final activeOrderByCustomerId = <int, OrderModel>{};
    if (orders != null) {
      for (final o in orders) {
        final st = o.status.toUpperCase();
        if (st == OrderModel.statusDelivered ||
            st == OrderModel.statusCancelled) {
          continue;
        }
        final existing = activeOrderByCustomerId[o.customerId];
        if (existing == null ||
            (st == OrderModel.statusInDelivery &&
                existing.status.toUpperCase() != OrderModel.statusInDelivery)) {
          activeOrderByCustomerId[o.customerId] = o;
        }
      }
    }

    bool resolveIsVisited(DashboardCustomer c) {
      if (c.id == 0) return false;
      return c.visited || activeOrderByCustomerId.containsKey(c.id);
    }

    bool resolveIsInTrip(DashboardCustomer c) {
      if (c.id == 0) return false;
      final liveOrder = activeOrderByCustomerId[c.id];
      final liveStatus = liveOrder?.status.toUpperCase();
      return c.inTrip ||
          c.activeOrderStatus == OrderModel.statusInDelivery ||
          liveStatus == OrderModel.statusInDelivery;
    }

    final visitedCount = customers
        .where((c) => c.id != 0 && resolveIsVisited(c))
        .length;
    final totalCount = customers.where((c) => c.id != 0).length;
    final progress = totalCount > 0 ? visitedCount / totalCount : 0.0;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        const SizedBox(height: AppSpacing.sectionGap),
        Row(
          mainAxisAlignment: MainAxisAlignment.spaceBetween,
          children: [
            Text('پلانی سەردانی ئەمڕۆ', style: AppTextStyles.h2),
            Text(
              '$visitedCount لە $totalCount کڕیار سەردانکراون',
              style: AppTextStyles.caption.copyWith(
                color: theme.colorScheme.primary,
                fontWeight: FontWeight.bold,
              ),
            ),
          ],
        ),
        const SizedBox(height: AppSpacing.xs),

        // Progress Bar
        ClipRRect(
          borderRadius: BorderRadius.circular(10),
          child: LinearProgressIndicator(
            value: progress,
            minHeight: 10,
            backgroundColor: theme.colorScheme.outlineVariant,
            valueColor: const AlwaysStoppedAnimation<Color>(AppColors.success),
          ),
        ),
        const SizedBox(height: AppSpacing.md),

        // Customer visit list
        ListView.separated(
          shrinkWrap: true,
          physics: const NeverScrollableScrollPhysics(),
          itemCount: customers.length,
          separatorBuilder: (context, index) =>
              const SizedBox(height: AppSpacing.sm),
          itemBuilder: (context, index) {
            final customer = customers[index];
            final isTemp = customer.id == 0;
            final isInTrip = resolveIsInTrip(customer);
            final isVisited = resolveIsVisited(customer) || isInTrip;

            return AppCard(
              onTap: () {
                _handleCustomerTap(context, ref, customer);
              },
              onLongPress: isTemp
                  ? null
                  : () {
                      context.push('/customer/${customer.id}');
                    },
              color: isInTrip
                  ? AppColors.warning.withValues(alpha: 0.06)
                  : (isVisited ? Colors.green.withValues(alpha: 0.05) : null),
              child: Row(
                children: [
                  Container(
                    width: 36,
                    height: 36,
                    decoration: BoxDecoration(
                      color: isTemp
                          ? theme.colorScheme.primaryContainer.withValues(
                              alpha: 0.3,
                            )
                          : (isInTrip
                                ? AppColors.warning.withValues(alpha: 0.14)
                                : (isVisited
                                      ? AppColors.success.withValues(alpha: 0.1)
                                      : theme.colorScheme.primaryContainer)),
                      shape: BoxShape.circle,
                      border: isTemp
                          ? Border.all(
                              color: theme.colorScheme.primary.withValues(
                                alpha: 0.4,
                              ),
                              width: 1.5,
                            )
                          : null,
                    ),
                    child: Center(
                      child: isTemp
                          ? Icon(
                              Icons.bolt,
                              color: theme.colorScheme.primary,
                              size: 18,
                            )
                          : (isInTrip
                                ? const Icon(
                                    Icons.local_shipping_outlined,
                                    color: AppColors.warning,
                                    size: 18,
                                  )
                                : (isVisited
                                      ? const Icon(
                                          Icons.check,
                                          color: AppColors.success,
                                          size: 18,
                                        )
                                      : Text(
                                          '${customer.visitOrder > 0 ? customer.visitOrder : index}',
                                          style: AppTextStyles.bodyBold
                                              .copyWith(
                                                color:
                                                    theme.colorScheme.primary,
                                                fontSize: 12,
                                              ),
                                        ))),
                    ),
                  ),
                  const SizedBox(width: AppSpacing.md),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(customer.name, style: AppTextStyles.bodyBold),
                        const SizedBox(height: 2),
                        Text(
                          isTemp
                              ? 'بۆ دروستکردنی خێرای پسوڵە'
                              : (customer.address ?? 'بێ ناونیشان'),
                          style: AppTextStyles.caption,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                        ),
                      ],
                    ),
                  ),
                  const SizedBox(width: AppSpacing.sm),
                  Column(
                    crossAxisAlignment: CrossAxisAlignment.end,
                    children: [
                      if (isTemp) ...[
                        Container(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 8,
                            vertical: 4,
                          ),
                          decoration: BoxDecoration(
                            color: theme.colorScheme.primary.withValues(
                              alpha: 0.1,
                            ),
                            borderRadius: BorderRadius.circular(8),
                          ),
                          child: Text(
                            'پسوڵەی خێرا',
                            style: TextStyle(
                              fontSize: 10,
                              fontWeight: FontWeight.bold,
                              color: theme.colorScheme.primary,
                              fontFamily: 'KJino',
                            ),
                          ),
                        ),
                      ] else ...[
                        if (customer.currentBalance != 0) ...[
                          Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Text(
                                'قەرز : ',
                                style: AppTextStyles.caption.copyWith(
                                  color: AppColors.danger,
                                  fontFamily: 'KJino',
                                ),
                              ),
                              Text(
                                Formatters.currency(customer.currentBalance),
                                style: AppTextStyles.caption.copyWith(
                                  color: AppColors.danger,
                                  fontFamily: 'KJino',
                                ),
                              ),
                            ],
                          ),
                          const SizedBox(height: 4),
                        ],
                        if (isInTrip) ...[
                          Container(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 6,
                              vertical: 2,
                            ),
                            decoration: BoxDecoration(
                              color: AppColors.warning.withValues(alpha: 0.15),
                              borderRadius: BorderRadius.circular(6),
                            ),
                            child: Text(
                              'لە گەشتدایە',
                              style: AppTextStyles.caption.copyWith(
                                color: AppColors.warning,
                                fontSize: 10,
                                fontWeight: FontWeight.bold,
                              ),
                            ),
                          ),
                          const SizedBox(height: 2),
                          Text(
                            'سەردانکراوە',
                            style: AppTextStyles.caption.copyWith(
                              color: AppColors.success,
                              fontSize: 10,
                              fontWeight: FontWeight.bold,
                            ),
                          ),
                        ] else
                          Text(
                            isVisited ? 'سەردانکراوە' : 'سەردان نەکراوە',
                            style: AppTextStyles.caption.copyWith(
                              color: isVisited ? AppColors.success : Colors.grey,
                              fontSize: 10,
                              fontWeight: FontWeight.bold,
                            ),
                          ),
                      ],
                    ],
                  ),
                ],
              ),
            );
          },
        ),
      ],
    );
  }

  Widget _buildStatCard(
    BuildContext context, {
    required String title,
    required String value,
    String? subtitle,
    required IconData icon,
    required Color iconColor,
    VoidCallback? onTap,
  }) {
    return AppCard(
      onTap: onTap,
      padding: const EdgeInsets.symmetric(
        horizontal: AppSpacing.sm,
        vertical: AppSpacing.sm,
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisAlignment: MainAxisAlignment.spaceBetween,
        children: [
          Row(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            children: [
              Container(
                width: 36,
                height: 36,
                decoration: BoxDecoration(
                  color: iconColor.withValues(alpha: 0.15),
                  shape: BoxShape.circle,
                ),
                child: Center(child: Icon(icon, color: iconColor, size: 20)),
              ),
              if (onTap != null)
                Icon(
                  Icons.arrow_forward_ios,
                  size: 13,
                  color: iconColor.withValues(alpha: 0.6),
                ),
            ],
          ),
          const SizedBox(height: 6),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisAlignment: MainAxisAlignment.end,
              children: [
                Text(
                  title,
                  style: AppTextStyles.caption.copyWith(
                    fontWeight: FontWeight.bold,
                    fontSize: 12,
                  ),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
                const SizedBox(height: 2),
                FittedBox(
                  fit: BoxFit.scaleDown,
                  alignment: Alignment.centerRight,
                  child: Text(
                    value,
                    style: AppTextStyles.bodyBold.copyWith(
                      color: iconColor,
                      fontSize: 15,
                      fontWeight: FontWeight.bold,
                    ),
                  ),
                ),
                if (subtitle != null) ...[
                  const SizedBox(height: 2),
                  Text(
                    subtitle,
                    style: AppTextStyles.caption.copyWith(
                      fontSize: 10,
                      color: iconColor.withValues(alpha: 0.8),
                      fontWeight: FontWeight.w600,
                    ),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                ],
              ],
            ),
          ),
        ],
      ),
    );
  }

  Future<void> _handleCustomerTap(
    BuildContext context,
    WidgetRef ref,
    DashboardCustomer customer,
  ) async {
    if (customer.id < 0) {
      AppSnackbar.show(
        context,
        message:
            'ناسنامەی کڕیار نادروستە (Customer ID is invalid: ${customer.id})',
        type: SnackbarType.error,
      );
      return;
    }

    // Check if there is an existing undelivered/non-cancelled order for this customer
    final ordersAsync = ref.read(ordersListProvider);
    final orders = ordersAsync.value;
    OrderModel? existingOrder;
    if (orders != null) {
      try {
        existingOrder = orders.firstWhere(
          (o) =>
              o.customerId == customer.id &&
              o.status.toUpperCase() != 'DELIVERED' &&
              o.status.toUpperCase() != 'CANCELLED',
        );
      } catch (_) {
        existingOrder = null;
      }
    }

    if (existingOrder != null) {
      final normalizedStatus = existingOrder.status.toUpperCase();
      if (normalizedStatus == 'PACKING' || normalizedStatus == 'DRAFT') {
        context.push('/salesman/create-order', extra: existingOrder);
      } else {
        context.push('/order/${existingOrder.id}');
      }
      return;
    }

    // Show progress/loading dialog
    showDialog(
      context: context,
      barrierDismissible: false,
      builder: (context) => const Center(child: CircularProgressIndicator()),
    );

    try {
      final user = ref.read(authProvider).user;
      int? warehouseId = user?.warehouseId;

      if (warehouseId == null) {
        // Fallback: fetch/get warehouses
        final warehousesAsync = ref.read(warehouseListProvider);
        final warehouses = warehousesAsync.value;
        if (warehouses != null && warehouses.isNotEmpty) {
          final mainWh = warehouses.firstWhere(
            (w) => w.isMain,
            orElse: () => warehouses.first,
          );
          warehouseId = mainWh.id;
        } else {
          // If not loaded or empty, try to fetch it asynchronously
          final fetchedWarehouses = await ref.read(
            warehouseListProvider.future,
          );
          if (fetchedWarehouses.isNotEmpty) {
            final mainWh = fetchedWarehouses.firstWhere(
              (w) => w.isMain,
              orElse: () => fetchedWarehouses.first,
            );
            warehouseId = mainWh.id;
          }
        }
      }

      if (warehouseId == null) {
        throw Exception('هیچ کۆگایەک نەدۆزرایەوە بۆ دروستکردنی پسوڵە');
      }

      final payload = {
        'customer_id': customer.id,
        'warehouse_id': warehouseId,
        'status': 'PACKING',
        'discount_type': 'FIXED',
        'discount_percent': 0.0,
        'discount_amount': 0.0,
        'shared_key': 'order_${DateTime.now().microsecondsSinceEpoch}',
        'version': 1,
        'notes': null,
        'items': [],
      };

      final createdOrder = await ref
          .read(orderActionsProvider)
          .createOrder(payload);

      if (context.mounted) {
        // Pop the loading dialog
        Navigator.pop(context);

        AppSnackbar.show(
          context,
          message: 'پسوڵەکە بە سەرکەوتوویی دروستکرا',
          type: SnackbarType.success,
        );

        // Open the newly created order
        context.push('/salesman/create-order', extra: createdOrder);
      }
    } catch (e) {
      if (context.mounted) {
        // Pop the loading dialog
        Navigator.pop(context);

        AppSnackbar.show(
          context,
          message: 'هەڵە لە دروستکردنی پسوڵە: $e',
          type: SnackbarType.error,
        );
      }
    }
  }

  Future<void> _handleScanCustomerAndCreateOrder(
    BuildContext context,
    WidgetRef ref,
  ) async {
    CameraBarcodeScanner.show(context, (scannedCode) async {
      await _processScannedCustomerCode(context, ref, scannedCode);
    }, closeOnScan: true);
  }

  Future<void> _processScannedCustomerCode(
    BuildContext context,
    WidgetRef ref,
    String scannedCode,
  ) async {
    final cleanCode = scannedCode.trim();
    if (cleanCode.isEmpty) return;

    if (!context.mounted) return;
    showDialog<void>(
      context: context,
      barrierDismissible: false,
      useRootNavigator: true,
      builder: (ctx) => Center(
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 24, vertical: 20),
          margin: const EdgeInsets.symmetric(horizontal: 24),
          decoration: BoxDecoration(
            color: Theme.of(ctx).colorScheme.surface,
            borderRadius: BorderRadius.circular(16),
            boxShadow: [
              BoxShadow(
                color: Colors.black.withValues(alpha: 0.25),
                blurRadius: 20,
              ),
            ],
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: const [
              SizedBox(
                width: 24,
                height: 24,
                child: CircularProgressIndicator(strokeWidth: 2.5),
              ),
              SizedBox(width: 16),
              Text(
                'پشکنینی کیو ئاڕ و دروستکردنی پسوڵە...',
                style: TextStyle(
                  fontFamily: 'KJino',
                  fontWeight: FontWeight.bold,
                  fontSize: 14,
                ),
              ),
            ],
          ),
        ),
      ),
    );

    try {
      int? customerId;
      final prefixMatch = RegExp(
        r'^(?:CUST|CUSTOMER)[-:](\d+)$',
        caseSensitive: false,
      ).firstMatch(cleanCode);
      if (prefixMatch != null) {
        customerId = int.tryParse(prefixMatch.group(1)!);
      } else {
        customerId = int.tryParse(cleanCode);
      }

      Customer? targetCustomer;

      final customerList = ref.read(customerListProvider).valueOrNull ?? [];
      if (customerId != null) {
        if (customerId == 0) {
          targetCustomer = Customer.temporary;
        } else {
          targetCustomer = customerList
              .where((c) => c.id == customerId)
              .firstOrNull;
        }
      }

      if (targetCustomer == null && customerId != null && customerId > 0) {
        try {
          final api = ref.read(apiClientProvider);
          final res = await api.client.get('/customers/$customerId');
          if (res.statusCode == 200 && res.data != null) {
            final data = res.data['data'] ?? res.data;
            if (data is Map<String, dynamic>) {
              targetCustomer = Customer.fromJson(data);
            }
          }
        } catch (_) {}
      }

      targetCustomer ??= customerList
          .where(
            (c) =>
                c.phone != null &&
                (c.phone == cleanCode ||
                    c.phone!.replaceAll(RegExp(r'\D'), '') ==
                        cleanCode.replaceAll(RegExp(r'\D'), '')),
          )
          .firstOrNull;

      if (targetCustomer == null) {
        try {
          final api = ref.read(apiClientProvider);
          final res = await api.client.get(
            '/customers',
            queryParameters: {'search': cleanCode},
          );
          if (res.statusCode == 200 && res.data != null) {
            final resData = res.data['data'];
            List items = [];
            if (resData is Map && resData['data'] is List) {
              items = resData['data'];
            } else if (resData is List) {
              items = resData;
            }
            if (items.isNotEmpty && items.first is Map) {
              targetCustomer = Customer.fromJson(
                Map<String, dynamic>.from(items.first),
              );
            }
          }
        } catch (_) {}
      }

      if (targetCustomer == null) {
        if (context.mounted) {
          Navigator.of(context, rootNavigator: true).pop();
          AppSnackbar.show(
            context,
            message: 'هیچ کڕیارێک بەم کیو ئاڕ کۆدە نەدۆزرایەوە: $cleanCode',
            type: SnackbarType.error,
          );
        }
        return;
      }

      // Check if there is already an open PACKING/DRAFT order for this customer
      final orders = ref.read(ordersListProvider).valueOrNull;
      OrderModel? existingOrder;
      if (orders != null) {
        try {
          existingOrder = orders.firstWhere(
            (o) =>
                o.customerId == targetCustomer!.id &&
                (o.status.toUpperCase() == 'PACKING' ||
                    o.status.toUpperCase() == 'DRAFT'),
          );
        } catch (_) {
          existingOrder = null;
        }
      }

      if (existingOrder != null) {
        if (context.mounted) {
          Navigator.of(context, rootNavigator: true).pop();
          AppSnackbar.show(
            context,
            message:
                'پسوڵەی چالاکی "${targetCustomer.name}" کرایەوە، کاڵاکان زیادبکە',
            type: SnackbarType.info,
          );
          context.push('/salesman/create-order', extra: existingOrder);
        }
        return;
      }

      // Create new order
      final user = ref.read(authProvider).user;
      int? warehouseId = user?.warehouseId;
      if (warehouseId == null) {
        final warehouses =
            ref.read(warehouseListProvider).valueOrNull ??
            await ref.read(warehouseListProvider.future);
        if (warehouses != null && warehouses.isNotEmpty) {
          final nonNullWarehouses = warehouses;
          final mainWh = nonNullWarehouses.firstWhere(
            (w) => w.isMain,
            orElse: () => nonNullWarehouses.first,
          );
          warehouseId = mainWh.id;
        }
      }

      if (warehouseId == null) {
        throw Exception('هیچ کۆگایەک نەدۆزرایەوە بۆ دروستکردنی پسوڵە');
      }

      final payload = {
        'customer_id': targetCustomer.id,
        'warehouse_id': warehouseId,
        'status': 'PACKING',
        'discount_type': 'FIXED',
        'discount_percent': 0.0,
        'discount_amount': 0.0,
        'shared_key': 'order_${DateTime.now().microsecondsSinceEpoch}',
        'version': 1,
        'notes': null,
        'items': [],
      };

      final createdOrder = await ref
          .read(orderActionsProvider)
          .createOrder(payload);

      if (context.mounted) {
        Navigator.of(context, rootNavigator: true).pop();
        AppSnackbar.show(
          context,
          message:
              'پسوڵە بۆ "${targetCustomer.name}" دروستکرا، کاڵاکان دیاریبکە',
          type: SnackbarType.success,
        );
        context.push('/salesman/create-order', extra: createdOrder);
      }
    } catch (e) {
      if (context.mounted) {
        Navigator.of(context, rootNavigator: true).pop();
        AppSnackbar.show(
          context,
          message: 'هەڵە لە دروستکردنی پسوڵە: $e',
          type: SnackbarType.error,
        );
      }
    }
  }
}
