import 'package:pos_app/core/utils/formatters.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../../core/components/notification_badge_button.dart';
import '../../../core/components/app_card.dart';
import '../../../core/components/error_state.dart';
import '../../../core/components/gardi_logo.dart';
// import '../../../core/components/status_badge.dart';
import '../../../core/components/customer_avatar.dart';
import '../../../core/theme/app_colors.dart';
import '../../../core/theme/app_icons.dart';
import '../../../core/theme/app_radius.dart';
import '../../../core/theme/app_spacing.dart';
import '../../../core/theme/app_text_styles.dart';
import '../../auth/providers/auth_provider.dart';
// import '../../orders/providers/orders_provider.dart';
import '../../shared/providers/route_provider.dart';
import '../../shared/models/report_models.dart';
import '../models/dashboard_model.dart';
import 'providers/dashboard_provider.dart';
import 'providers/reports_provider.dart';
import 'admin_suppliers_dialog.dart';
import '../../products/providers/products_provider.dart';
import '../../../core/router/navigation_tabs_provider.dart';

class AdminDashboardScreen extends ConsumerStatefulWidget {
  const AdminDashboardScreen({super.key});

  @override
  ConsumerState<AdminDashboardScreen> createState() => _AdminDashboardScreenState();
}

class _AdminDashboardScreenState extends ConsumerState<AdminDashboardScreen> {
  int? _activeSalesmanTooltipId;
  int? _activeCustomerChartTooltipId;
  bool _showAllSpecialPriceAlerts = false;
  final GlobalKey _todayPlanKey = GlobalKey();

  @override
  Widget build(BuildContext context) {
    final user = ref.watch(authProvider).user;
    final theme = Theme.of(context);
    final dashboardAsync = ref.watch(dashboardProvider);
    final salesmenReportAsync = ref.watch(salesBySalesmanReportProvider(const {}));
    final todayAssignmentsAsync = ref.watch(todayRouteAssignmentsProvider);

    return Scaffold(
      appBar: AppBar(
        leadingWidth: 46,
        titleSpacing: 4,
        leading: GardiAppBarLeading(
          logoSize: 34,
          onRefresh: () async {
            ref.invalidate(dashboardProvider);
            ref.invalidate(salesBySalesmanReportProvider(const {}));
            ref.invalidate(todayRouteAssignmentsProvider);
            ref.invalidate(routeListProvider);
            await ref.read(dashboardProvider.future);
          },
        ),
        title: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              'سڵاو، ${user?.name ?? 'خاوەندارێت'}',
              style: AppTextStyles.h2,
            ),
            Text(
              'داشبۆردی سەرەکی',
              style: AppTextStyles.caption.copyWith(
                color: theme.colorScheme.primary,
              ),
            ),
          ],
        ),
        actions: [
          IconButton(
            icon: const Icon(Icons.warehouse_outlined),
            tooltip: 'بەڕێوەبردنی کۆگاکان و کاشڤان',
            onPressed: () {
              context.push('/admin-warehouses');
            },
          ),
          IconButton(
            icon: const Icon(Icons.history_toggle_off),
            tooltip: 'تۆماری کردارەکان (Audit Logs)',
            onPressed: () {
              context.push('/admin-audit-logs');
            },
          ),
          const NotificationBadgeButton(),
          GestureDetector(
            onTap: () {
              context.push('/profile');
            },
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 12.0, vertical: 8.0),
              child: CustomerAvatar(
                imageUrl: user?.imageUrl,
                size: 34,
                borderRadius: 10,
                placeholderIcon: AppIcons.profile,
                backgroundColor: theme.colorScheme.primaryContainer,
                iconColor: theme.colorScheme.primary,
                iconSize: 20,
              ),
            ),
          ),
          const SizedBox(width: 8),
        ],
      ),
      body: RefreshIndicator(
        onRefresh: () async {
          ref.invalidate(dashboardProvider);
          ref.invalidate(salesBySalesmanReportProvider(const {}));
          ref.invalidate(todayRouteAssignmentsProvider);
          ref.invalidate(routeListProvider);
        },
        child: SingleChildScrollView(
          physics: const AlwaysScrollableScrollPhysics(),
          padding: const EdgeInsets.all(AppSpacing.screenHorizontal),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              // Top Stats Grid
              dashboardAsync.when(
                loading: () => const Center(child: CircularProgressIndicator()),
                error: (error, stack) => Center(
                  child: ErrorState(
                    title: 'هەڵەیەک ڕوویدا',
                    message: Formatters.cleanError(error),
                    retryText: 'دووبارە هەوڵبدەرەوە',
                    onRetry: () => ref.invalidate(dashboardProvider),
                  ),
                ),
                data: (dashboard) => LayoutBuilder(
                  builder: (context, constraints) {
                    int crossAxisCount = 2;
                    if (constraints.maxWidth >= 1200) {
                      crossAxisCount = 4;
                    } else if (constraints.maxWidth >= 900) {
                      crossAxisCount = 4;
                    } else if (constraints.maxWidth >= 600) {
                      crossAxisCount = 2;
                    }

                    return GridView.count(
                      crossAxisCount: crossAxisCount,
                      shrinkWrap: true,
                      physics: const NeverScrollableScrollPhysics(),
                      crossAxisSpacing: AppSpacing.md,
                      mainAxisSpacing: AppSpacing.md,
                      childAspectRatio: 1.1,
                      children: [
                        _buildStatCard(
                          context: context,
                          title: 'فرۆشتنی ئەم مانگە',
                          value: dashboard.monthlySales.toInt().toString(),
                          currency: 'د.ع',
                          icon: AppIcons.order,
                          color: theme.colorScheme.primary,
                          subText: 'مانگی پێشوو: ${Formatters.currency(dashboard.lastMonthSales)}',
                        ),
                        _buildStatCard(
                          context: context,
                          title: 'قازانجی مانگ',
                          value: dashboard.monthlyProfit.toInt().toString(),
                          currency: 'د.ع',
                          icon: Icons.trending_up,
                          color: theme.brightness == Brightness.dark ? AppColors.successDark : AppColors.success,
                          subText: 'مانگی پێشوو: ${Formatters.currency(dashboard.lastMonthProfit)}',
                        ),
                        _buildStatCard(
                          context: context,
                          title: 'کۆی قەرزی بازاڕ',
                          value: dashboard.totalReceivables.toInt().toString(),
                          currency: 'د.ع',
                          icon: AppIcons.customerDebt,
                          color: theme.brightness == Brightness.dark ? AppColors.dangerDark : AppColors.danger,
                          subText: 'کۆی قەرزی کڕیار: ${Formatters.currency(dashboard.totalCustomerDebts)}',
                          onTap: () {
                            AdminSuppliersFullscreenDialog.show(context);
                          },
                        ),
                        _buildStatCard(
                          context: context,
                          title: 'پارەی لای شۆفێر',
                          value: dashboard.driversRemainingCash.toInt().toString(),
                          currency: 'د.ع',
                          icon: Icons.monetization_on_outlined,
                          color: theme.brightness == Brightness.dark ? AppColors.infoDark : AppColors.info,
                          subText: dashboard.lastCollectionDriver != null
                              ? 'کۆتا ڕادەستکردن (${dashboard.lastCollectionDriver}): ${Formatters.currency(dashboard.lastCollectionAmount)}'
                              : 'کۆتا ڕادەستکردن: ${Formatters.currency(dashboard.lastCollectionAmount)}',
                          onTap: () {
                            context.push('/admin-driver-collections');
                          },
                        ),
                      ],
                    );
                  },
                ),
              ),
              const SizedBox(height: AppSpacing.sectionGap),

              // Alert Banner for Products Missing Prices (N1, N2, N3)
              _buildMissingPricesAlertBanner(context, ref),

              if ((dashboardAsync.valueOrNull?.lowMarginSpecialPriceAlerts ?? const []).isNotEmpty) ...[
                const SizedBox(height: AppSpacing.md),
                _buildLowMarginSpecialPriceAlertsSection(
                  context,
                  dashboardAsync.valueOrNull!.lowMarginSpecialPriceAlerts,
                ),
              ],

              const SizedBox(height: AppSpacing.sectionGap),

              // Today's Salesmen Plan Section (Authoritative Server-Calculated)
              todayAssignmentsAsync.when(
                loading: () => dashboardAsync.maybeWhen(
                  data: (dashboard) => _buildTodaySalesmenPlanList(
                    context,
                    dashboard.todaySalesmenPlan.map((p) => _TodayAssignment(
                      salesmanName: p.salesmanName,
                      salesmanPhone: p.salesmanPhone,
                      routeName: p.routeName,
                      routeColor: p.routeColor,
                      customersCount: p.customersCount,
                    )).toList(),
                  ),
                  orElse: () => const Center(child: CircularProgressIndicator()),
                ),
                error: (error, stack) => dashboardAsync.maybeWhen(
                  data: (dashboard) => _buildTodaySalesmenPlanList(
                    context,
                    dashboard.todaySalesmenPlan.map((p) => _TodayAssignment(
                      salesmanName: p.salesmanName,
                      salesmanPhone: p.salesmanPhone,
                      routeName: p.routeName,
                      routeColor: p.routeColor,
                      customersCount: p.customersCount,
                    )).toList(),
                  ),
                  orElse: () => Container(
                    key: _todayPlanKey,
                    child: Center(
                      child: Text(
                        'هەڵەیەک لە بارکردنی پلانی مەندوبەکاندا هەیە: ${Formatters.cleanError(error)}',
                        style: AppTextStyles.caption.copyWith(color: AppColors.danger),
                      ),
                    ),
                  ),
                ),
                data: (rawList) {
                  final assignments = rawList.map((item) {
                    return _TodayAssignment(
                      salesmanName: item['salesman_name']?.toString() ?? '',
                      salesmanPhone: item['salesman_phone']?.toString(),
                      routeName: item['route_name']?.toString() ?? '',
                      routeColor: item['route_color']?.toString(),
                      customersCount: (item['customers_count'] is num)
                          ? (item['customers_count'] as num).toInt()
                          : (int.tryParse(item['customers_count']?.toString() ?? '0') ?? 0),
                    );
                  }).toList();
                  return _buildTodaySalesmenPlanList(context, assignments);
                },
              ),
              const SizedBox(height: AppSpacing.sectionGap),

              // Salesmen Profit Bar Chart & New Customers Bar Chart
              salesmenReportAsync.when(
                loading: () => const Center(child: CircularProgressIndicator()),
                error: (error, stack) => const SizedBox.shrink(),
                data: (reportData) => Column(
                  children: [
                    _buildSalesmanProfitChart(context, reportData.salesmen),
                    _buildSalesmanNewCustomersChart(context, reportData.salesmen),
                  ],
                ),
              ),
              const SizedBox(height: AppSpacing.sectionGap),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildStatCard({
    required BuildContext context,
    required String title,
    required String value,
    String? currency,
    required IconData icon,
    required Color color,
    String? subText,
    VoidCallback? onTap,
  }) {
    final theme = Theme.of(context);
    return InkWell(
      onTap: onTap,
      borderRadius: AppRadius.radiusMd,
      child: AppCard(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              mainAxisAlignment: MainAxisAlignment.spaceBetween,
              children: [
                Icon(icon, color: color, size: 24),
                Container(
                  padding: const EdgeInsets.all(4),
                  decoration: BoxDecoration(
                    color: color.withValues(alpha: 0.1),
                    borderRadius: AppRadius.radiusSm,
                  ),
                  child: Icon(
                    onTap != null ? Icons.arrow_downward : Icons.arrow_upward,
                    color: color,
                    size: 16,
                  ),
                ),
              ],
            ),
            const SizedBox(height: 12),
            Text(title, style: AppTextStyles.caption, maxLines: 1, overflow: TextOverflow.ellipsis),
            const SizedBox(height: 4),
            Row(
              crossAxisAlignment: CrossAxisAlignment.end,
              children: [
                Flexible(
                  child: FittedBox(
                    fit: BoxFit.scaleDown,
                    alignment: Alignment.centerLeft,
                    child: Text(value, style: AppTextStyles.h2),
                  ),
                ),
                if (currency != null) ...[
                  const SizedBox(width: 4),
                  Padding(
                    padding: const EdgeInsets.only(bottom: 2),
                    child: Text(currency, style: AppTextStyles.caption),
                  ),
                ],
              ],
            ),
            if (subText != null) ...[
              const SizedBox(height: 6),
              Text(
                subText,
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: AppTextStyles.caption.copyWith(
                  color: theme.colorScheme.onSurfaceVariant.withValues(alpha: 0.7),
                  fontSize: 10,
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }

  Widget _buildMissingPricesAlertBanner(BuildContext context, WidgetRef ref) {
    final theme = Theme.of(context);
    final products = ref.watch(productsListProvider).valueOrNull ?? [];

    final missingPriceCount = products.where((p) =>
        p.costPrice <= 0 || p.priceN1 <= 0 || p.priceN2 <= 0 || p.priceN3 <= 0
    ).length;

    if (missingPriceCount == 0) {
      return const SizedBox.shrink();
    }

    final isDark = theme.brightness == Brightness.dark;
    final warningColor = isDark ? const Color(0xFFF59E0B) : const Color(0xFFD97706);
    final bgColor = isDark
        ? const Color(0xFF78350F).withValues(alpha: 0.3)
        : const Color(0xFFFEF3C7);
    final borderColor = isDark
        ? const Color(0xFFF59E0B).withValues(alpha: 0.45)
        : const Color(0xFFFDE68A);

    return InkWell(
      onTap: () {
        ref.read(productStatusFilterProvider.notifier).state = 'missing_price';
        ref.read(adminTabIndexProvider.notifier).state = 7;
      },
      borderRadius: AppRadius.radiusMd,
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 16.0, vertical: 12.0),
        decoration: BoxDecoration(
          color: bgColor,
          borderRadius: AppRadius.radiusMd,
          border: Border.all(color: borderColor, width: 1.2),
          boxShadow: [
            BoxShadow(
              color: Colors.black.withValues(alpha: 0.05),
              blurRadius: 6,
              offset: const Offset(0, 2),
            ),
          ],
        ),
        child: Row(
          children: [
            Container(
              padding: const EdgeInsets.all(8.0),
              decoration: BoxDecoration(
                color: warningColor.withValues(alpha: 0.15),
                shape: BoxShape.circle,
              ),
              child: Icon(
                Icons.monetization_on_outlined,
                color: warningColor,
                size: 22,
              ),
            ),
            const SizedBox(width: 12),
            Expanded(
              child: Row(
                children: [
                  Text(
                    'ئاگاداری نرخەکان',
                    style: AppTextStyles.bodyBold.copyWith(
                      color: isDark ? const Color(0xFFFDE68A) : const Color(0xFF92400E),
                      fontSize: 14,
                    ),
                  ),
                  const SizedBox(width: 8),
                  Container(
                    padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
                    decoration: BoxDecoration(
                      color: AppColors.danger,
                      borderRadius: BorderRadius.circular(12),
                    ),
                    child: Text(
                      '$missingPriceCount کاڵا',
                      style: const TextStyle(
                        color: Colors.white,
                        fontSize: 11,
                        fontWeight: FontWeight.bold,
                        fontFamily: 'KJino',
                      ),
                    ),
                  ),
                ],
              ),
            ),
            const SizedBox(width: 8),
            Icon(
              Icons.arrow_forward_ios_rounded,
              color: warningColor,
              size: 16,
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildLowMarginSpecialPriceAlertsSection(
    BuildContext context,
    List<LowMarginSpecialPriceAlert> alerts,
  ) {
    if (alerts.isEmpty) {
      return const SizedBox.shrink();
    }

    final theme = Theme.of(context);
    final isDark = theme.brightness == Brightness.dark;
    final dangerColor = isDark ? AppColors.dangerDark : AppColors.danger;
    final bgColor = isDark
        ? const Color(0xFF450A0A).withValues(alpha: 0.35)
        : const Color(0xFFFEF2F2);
    final borderColor = isDark
        ? dangerColor.withValues(alpha: 0.45)
        : const Color(0xFFFECACA);
    final titleColor = isDark ? const Color(0xFFFCA5A5) : const Color(0xFF991B1B);
    final itemBgColor = isDark
        ? theme.colorScheme.surface.withValues(alpha: 0.65)
        : Colors.white.withValues(alpha: 0.9);

    final visibleAlerts =
        _showAllSpecialPriceAlerts ? alerts : alerts.take(3).toList();

    return Container(
      padding: const EdgeInsets.all(14.0),
      decoration: BoxDecoration(
        color: bgColor,
        borderRadius: AppRadius.radiusMd,
        border: Border.all(color: borderColor, width: 1.2),
        boxShadow: [
          BoxShadow(
            color: Colors.black.withValues(alpha: 0.05),
            blurRadius: 6,
            offset: const Offset(0, 2),
          ),
        ],
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Container(
                padding: const EdgeInsets.all(8.0),
                decoration: BoxDecoration(
                  color: dangerColor.withValues(alpha: 0.15),
                  shape: BoxShape.circle,
                ),
                child: Icon(
                  Icons.warning_amber_rounded,
                  color: dangerColor,
                  size: 22,
                ),
              ),
              const SizedBox(width: 10),
              Expanded(
                child: Row(
                  children: [
                    Flexible(
                      child: Text(
                        'ئاگاداری نرخی تایبەت',
                        style: AppTextStyles.bodyBold.copyWith(
                          color: titleColor,
                          fontSize: 14,
                        ),
                      ),
                    ),
                    const SizedBox(width: 8),
                    Container(
                      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
                      decoration: BoxDecoration(
                        color: dangerColor,
                        borderRadius: BorderRadius.circular(12),
                      ),
                      child: Text(
                        '${alerts.length} ئاگاداری',
                        style: const TextStyle(
                          color: Colors.white,
                          fontSize: 11,
                          fontWeight: FontWeight.bold,
                          fontFamily: 'KJino',
                        ),
                      ),
                    ),
                  ],
                ),
              ),
              if (alerts.length > 3)
                TextButton(
                  onPressed: () {
                    setState(() {
                      _showAllSpecialPriceAlerts = !_showAllSpecialPriceAlerts;
                    });
                  },
                  style: TextButton.styleFrom(
                    padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                    minimumSize: Size.zero,
                    tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                  ),
                  child: Text(
                    _showAllSpecialPriceAlerts ? 'کەمکردنەوە' : 'هەموو ببینە',
                    style: AppTextStyles.caption.copyWith(
                      color: titleColor,
                      fontWeight: FontWeight.bold,
                    ),
                  ),
                ),
            ],
          ),
          const SizedBox(height: 10),
          ListView.separated(
            shrinkWrap: true,
            physics: const NeverScrollableScrollPhysics(),
            itemCount: visibleAlerts.length,
            separatorBuilder: (_, __) => const SizedBox(height: 8),
            itemBuilder: (context, index) {
              final alert = visibleAlerts[index];
              final roleLabel = alert.isCashVan ? 'کاشڤانە' : 'مەندوبە';
              final baseTextStyle = AppTextStyles.bodyMedium.copyWith(
                fontSize: 13,
                height: 1.6,
                color: theme.colorScheme.onSurface,
              );
              final boldTextStyle = baseTextStyle.copyWith(
                fontWeight: FontWeight.bold,
              );

              return Container(
                padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
                decoration: BoxDecoration(
                  color: itemBgColor,
                  borderRadius: AppRadius.radiusSm,
                  border: Border.all(
                    color: borderColor.withValues(alpha: 0.7),
                    width: 1,
                  ),
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text.rich(
                      TextSpan(
                        style: baseTextStyle,
                        children: [
                          TextSpan(text: 'ئەم $roleLabel ('),
                          TextSpan(text: alert.salesmanName, style: boldTextStyle),
                          const TextSpan(text: ') بۆ کڕیار ('),
                          TextSpan(text: alert.customerName, style: boldTextStyle),
                          const TextSpan(text: ') لە پسوڵەی '),
                          WidgetSpan(
                            alignment: PlaceholderAlignment.middle,
                            child: Material(
                              color: Colors.transparent,
                              child: InkWell(
                                onTap: () {
                                  context.push('/order/${alert.orderId}');
                                },
                                borderRadius: BorderRadius.circular(6),
                                child: Container(
                                  margin: const EdgeInsets.symmetric(horizontal: 2),
                                  padding: const EdgeInsets.symmetric(
                                    horizontal: 7,
                                    vertical: 2,
                                  ),
                                  decoration: BoxDecoration(
                                    color: theme.colorScheme.primary.withValues(alpha: 0.12),
                                    borderRadius: BorderRadius.circular(6),
                                    border: Border.all(
                                      color: theme.colorScheme.primary.withValues(alpha: 0.45),
                                    ),
                                  ),
                                  child: Row(
                                    mainAxisSize: MainAxisSize.min,
                                    children: [
                                      Icon(
                                        Icons.receipt_long_outlined,
                                        size: 13,
                                        color: theme.colorScheme.primary,
                                      ),
                                      const SizedBox(width: 4),
                                      Text(
                                        '#${alert.orderNumber}',
                                        style: baseTextStyle.copyWith(
                                          color: theme.colorScheme.primary,
                                          fontWeight: FontWeight.bold,
                                          decoration: TextDecoration.underline,
                                          decorationColor: theme.colorScheme.primary,
                                          height: 1.2,
                                        ),
                                      ),
                                    ],
                                  ),
                                ),
                              ),
                            ),
                          ),
                          const TextSpan(text: ' کاڵای ('),
                          TextSpan(text: alert.productName, style: boldTextStyle),
                          const TextSpan(text: ') بە '),
                          TextSpan(
                            text: Formatters.currency(alert.unitPrice),
                            style: boldTextStyle.copyWith(color: dangerColor),
                          ),
                          const TextSpan(text: ' داناوە و نرخی تێچووش '),
                          TextSpan(
                            text: Formatters.currency(alert.costPrice),
                            style: boldTextStyle,
                          ),
                          const TextSpan(text: 'ـە'),
                        ],
                      ),
                    ),
                    const SizedBox(height: 6),
                    Row(
                      mainAxisAlignment: MainAxisAlignment.spaceBetween,
                      children: [
                        Text(
                          'قازانج: ${Formatters.currency(alert.profitMargin)}',
                          style: AppTextStyles.caption.copyWith(
                            color: dangerColor,
                            fontWeight: FontWeight.bold,
                          ),
                        ),
                        if (alert.orderDate != null && alert.orderDate!.isNotEmpty)
                          Text(
                            alert.orderDate!,
                            style: AppTextStyles.caption.copyWith(
                              color: theme.colorScheme.onSurfaceVariant,
                            ),
                          ),
                      ],
                    ),
                  ],
                ),
              );
            },
          ),
        ],
      ),
    );
  }

  Widget _buildSalesmanProfitChart(BuildContext context, List<SalesmanPerformanceItem> salesmen) {
    final theme = Theme.of(context);
    
    // Filter salesmen with profit > 0 in either this month or last month
    final chartSalesmen = salesmen.where((s) => s.totalProfit > 0 || s.lastMonthProfit > 0).toList();
    
    if (chartSalesmen.isEmpty) {
      return Padding(
        padding: const EdgeInsets.only(top: AppSpacing.md),
        child: AppCard(
          child: Padding(
            padding: const EdgeInsets.all(AppSpacing.md),
            child: Row(
              children: [
                Icon(Icons.bar_chart_rounded, color: theme.colorScheme.primary, size: 24),
                const SizedBox(width: 8),
                const Text('قازانجی پسوڵەی مەندوبەکان: زانیاری نییە', style: AppTextStyles.bodyBold),
              ],
            ),
          ),
        ),
      );
    }
    
    // Find maximum profit across both this month and last month
    num maxProfit = 0;
    for (final s in chartSalesmen) {
      if (s.totalProfit > maxProfit) maxProfit = s.totalProfit;
      if (s.lastMonthProfit > maxProfit) maxProfit = s.lastMonthProfit;
    }
    
    final double yMax = maxProfit == 0 
        ? 100000 
        : ((maxProfit / 20000).ceil() * 20000).toDouble();
        
    final yInterval = yMax / 4;
    final yLabels = List.generate(5, (index) => yMax - (index * yInterval));

    final thisMonthColor = theme.brightness == Brightness.dark ? AppColors.successDark : AppColors.success;
    final lastMonthColor = theme.colorScheme.primary;
    
    return AppCard(
      child: Padding(
        padding: const EdgeInsets.all(AppSpacing.md),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              mainAxisAlignment: MainAxisAlignment.spaceBetween,
              children: [
                Row(
                  children: [
                    Icon(Icons.bar_chart_rounded, color: theme.colorScheme.primary, size: 24),
                    const SizedBox(width: 8),
                    const Text(
                      'قازانجی پسوڵەی مەندوبەکان',
                      style: AppTextStyles.bodyBold,
                    ),
                  ],
                ),
                Text(
                  'دیناری عێراقی',
                  style: AppTextStyles.caption.copyWith(
                    color: theme.colorScheme.onSurfaceVariant,
                  ),
                ),
              ],
            ),
            const SizedBox(height: 8),
              
              // Legend
              Wrap(
                spacing: 16,
                runSpacing: 4,
                children: [
                  Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Container(width: 12, height: 12, decoration: BoxDecoration(color: thisMonthColor, borderRadius: BorderRadius.circular(3))),
                      const SizedBox(width: 6),
                      Text('ئەم مانگە', style: AppTextStyles.caption.copyWith(fontWeight: FontWeight.bold)),
                    ],
                  ),
                  Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Container(width: 12, height: 12, decoration: BoxDecoration(color: lastMonthColor, borderRadius: BorderRadius.circular(3))),
                      const SizedBox(width: 6),
                      Text('مانگی ڕابردوو', style: AppTextStyles.caption.copyWith(fontWeight: FontWeight.bold)),
                    ],
                  ),
                ],
              ),
              const SizedBox(height: AppSpacing.md),
              
              // Interactive Tooltip Info Box
              if (_activeSalesmanTooltipId != null) () {
                SalesmanPerformanceItem? activeSalesman;
                for (final s in chartSalesmen) {
                  if (s.salesmanId == _activeSalesmanTooltipId) {
                    activeSalesman = s;
                    break;
                  }
                }
                if (activeSalesman == null) return const SizedBox.shrink();
                return Container(
                  margin: const EdgeInsets.only(bottom: AppSpacing.md),
                  padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
                  decoration: BoxDecoration(
                    color: theme.colorScheme.surface,
                    borderRadius: BorderRadius.circular(10),
                    border: Border.all(color: theme.colorScheme.primary.withValues(alpha: 0.5)),
                    boxShadow: [
                      BoxShadow(
                        color: Colors.black.withValues(alpha: 0.1),
                        blurRadius: 4,
                        offset: const Offset(0, 2),
                      )
                    ],
                  ),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Row(
                        mainAxisAlignment: MainAxisAlignment.spaceBetween,
                        children: [
                          Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Icon(Icons.person, size: 16, color: theme.colorScheme.primary),
                              const SizedBox(width: 6),
                              Text(
                                activeSalesman.salesmanName,
                                style: AppTextStyles.bodyBold.copyWith(color: theme.colorScheme.primary),
                              ),
                            ],
                          ),
                          InkWell(
                            onTap: () {
                              setState(() {
                                _activeSalesmanTooltipId = null;
                              });
                            },
                            borderRadius: BorderRadius.circular(12),
                            child: Padding(
                              padding: const EdgeInsets.all(2.0),
                              child: Icon(
                                Icons.close,
                                size: 16,
                                color: theme.colorScheme.onSurfaceVariant,
                              ),
                            ),
                          ),
                        ],
                      ),
                      const SizedBox(height: 8),
                      Wrap(
                        spacing: 16,
                        runSpacing: 6,
                        children: [
                          Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Container(width: 8, height: 8, decoration: BoxDecoration(color: thisMonthColor, shape: BoxShape.circle)),
                              const SizedBox(width: 6),
                              Text(
                                'ئەم مانگە: ${Formatters.currency(activeSalesman.totalProfit)}',
                                style: AppTextStyles.bodyMedium.copyWith(fontWeight: FontWeight.bold),
                              ),
                            ],
                          ),
                          Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Container(width: 8, height: 8, decoration: BoxDecoration(color: lastMonthColor, shape: BoxShape.circle)),
                              const SizedBox(width: 6),
                              Text(
                                'مانگی ڕابردوو: ${Formatters.currency(activeSalesman.lastMonthProfit)}',
                                style: AppTextStyles.bodyMedium.copyWith(fontWeight: FontWeight.bold),
                              ),
                            ],
                          ),
                        ],
                      ),
                    ],
                  ),
                );
              }(),
            
            // The Bar Chart Row
            SizedBox(
              height: 200,
              child: Row(
                children: [
                  // Y-Axis Labels Column
                  Column(
                    mainAxisAlignment: MainAxisAlignment.spaceBetween,
                    crossAxisAlignment: CrossAxisAlignment.end,
                    children: yLabels.map((val) {
                      return SizedBox(
                        width: 70,
                        child: Padding(
                          padding: const EdgeInsets.only(right: 8.0),
                          child: Text(
                            Formatters.number(val),
                            textAlign: TextAlign.end,
                            style: AppTextStyles.caption.copyWith(
                              fontSize: 10,
                              fontWeight: FontWeight.bold,
                            ),
                          ),
                        ),
                      );
                    }).toList(),
                  ),
                  
                  const SizedBox(width: 8),
                  
                  // Grid and Bars Viewport (wrapped in horizontal scroll in case of many salesmen)
                  Expanded(
                    child: SingleChildScrollView(
                      scrollDirection: Axis.horizontal,
                      child: IntrinsicWidth(
                        child: Stack(
                          children: [
                            // 1. Gridlines
                            Column(
                              mainAxisAlignment: MainAxisAlignment.spaceBetween,
                              children: List.generate(5, (index) {
                                return Expanded(
                                  child: Container(
                                    width: (chartSalesmen.length * 72.0 + 32.0).clamp(200.0, 1000.0),
                                    decoration: BoxDecoration(
                                      border: Border(
                                        bottom: BorderSide(
                                          color: Colors.grey.withValues(alpha: 0.15),
                                          width: 1,
                                        ),
                                      ),
                                    ),
                                  ),
                                );
                              }),
                            ),
                            
                            // 2. Bars Row
                             Padding(
                                padding: const EdgeInsets.symmetric(horizontal: 16.0),
                                child: Row(
                                  crossAxisAlignment: CrossAxisAlignment.end,
                                  children: chartSalesmen.map((s) {
                                    final double thisMonthPct = (s.totalProfit / yMax).clamp(0.01, 1.0);
                                    final double lastMonthPct = (s.lastMonthProfit / yMax).clamp(0.01, 1.0);
                                    final isSelected = s.salesmanId == _activeSalesmanTooltipId;
                                    
                                    return GestureDetector(
                                      onTap: () {
                                        setState(() {
                                          if (_activeSalesmanTooltipId == s.salesmanId) {
                                            _activeSalesmanTooltipId = null;
                                          } else {
                                            _activeSalesmanTooltipId = s.salesmanId;
                                          }
                                        });
                                      },
                                      child: Container(
                                        margin: const EdgeInsets.symmetric(horizontal: 10.0),
                                        width: 60,
                                        child: Column(
                                          mainAxisAlignment: MainAxisAlignment.end,
                                          children: [
                                            Expanded(
                                              child: Row(
                                                crossAxisAlignment: CrossAxisAlignment.end,
                                                mainAxisAlignment: MainAxisAlignment.center,
                                                children: [
                                                  // This Month Bar
                                                  Expanded(
                                                    child: FractionallySizedBox(
                                                      heightFactor: thisMonthPct,
                                                      child: Container(
                                                        decoration: BoxDecoration(
                                                          color: thisMonthColor,
                                                          borderRadius: const BorderRadius.only(
                                                            topLeft: Radius.circular(4),
                                                            topRight: Radius.circular(4),
                                                          ),
                                                          border: isSelected ? Border.all(color: Colors.white, width: 1.5) : null,
                                                        ),
                                                      ),
                                                    ),
                                                  ),
                                                  const SizedBox(width: 4),
                                                  // Last Month Bar
                                                  Expanded(
                                                    child: FractionallySizedBox(
                                                      heightFactor: lastMonthPct,
                                                      child: Container(
                                                        decoration: BoxDecoration(
                                                          color: lastMonthColor,
                                                          borderRadius: const BorderRadius.only(
                                                            topLeft: Radius.circular(4),
                                                            topRight: Radius.circular(4),
                                                          ),
                                                          border: isSelected ? Border.all(color: Colors.white, width: 1.5) : null,
                                                        ),
                                                      ),
                                                    ),
                                                  ),
                                                ],
                                              ),
                                            ),
                                            const SizedBox(height: 8),
                                            Text(
                                              s.salesmanName,
                                              textAlign: TextAlign.center,
                                              maxLines: 1,
                                              overflow: TextOverflow.ellipsis,
                                              style: AppTextStyles.caption.copyWith(
                                                fontSize: 10,
                                                fontWeight: isSelected ? FontWeight.bold : FontWeight.normal,
                                                color: isSelected ? theme.colorScheme.primary : null,
                                              ),
                                            ),
                                          ],
                                        ),
                                      ),
                                    );
                                  }).toList(),
                                ),
                              ),
                          ],
                        ),
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildSalesmanNewCustomersChart(BuildContext context, List<SalesmanPerformanceItem> salesmen) {
    final theme = Theme.of(context);
    
    // Filter salesmen with new customers > 0 in either this month or last month
    final chartSalesmen = salesmen.where((s) => s.newCustomersThisMonth > 0 || s.newCustomersLastMonth > 0).toList();
    
    if (chartSalesmen.isEmpty) {
      return Padding(
        padding: const EdgeInsets.only(top: AppSpacing.md),
        child: AppCard(
          child: Padding(
            padding: const EdgeInsets.all(AppSpacing.md),
            child: Row(
              children: [
                Icon(Icons.person_add_alt_1_rounded, color: theme.colorScheme.primary, size: 24),
                const SizedBox(width: 8),
                const Text('کڕیارە نوێیەکانی مەندوبەکان: هیچ کڕیارێکی نوێ ڕانەگەیەندراوە', style: AppTextStyles.bodyBold),
              ],
            ),
          ),
        ),
      );
    }
    
    // Find maximum customers across both this month and last month
    num maxCust = 0;
    for (final s in chartSalesmen) {
      if (s.newCustomersThisMonth > maxCust) maxCust = s.newCustomersThisMonth;
      if (s.newCustomersLastMonth > maxCust) maxCust = s.newCustomersLastMonth;
    }
    
    final double yMax = maxCust == 0 
        ? 10 
        : ((maxCust / 5).ceil() * 5).toDouble();
        
    final yInterval = yMax / 4;
    final yLabels = List.generate(5, (index) => (yMax - (index * yInterval)).round());

    final thisMonthColor = theme.brightness == Brightness.dark ? AppColors.infoDark : AppColors.info;
    final lastMonthColor = theme.brightness == Brightness.dark ? AppColors.purpleDark : AppColors.purple;
    
    return Padding(
      padding: const EdgeInsets.only(top: AppSpacing.md),
      child: AppCard(
        child: Padding(
          padding: const EdgeInsets.all(AppSpacing.md),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                mainAxisAlignment: MainAxisAlignment.spaceBetween,
                children: [
                  Row(
                    children: [
                      Icon(Icons.person_add_alt_1_rounded, color: theme.colorScheme.primary, size: 24),
                      const SizedBox(width: 8),
                      const Text(
                        'کڕیارە نوێیەکانی مەندوبەکان',
                        style: AppTextStyles.bodyBold,
                      ),
                    ],
                  ),
                  Text(
                    'ژمارەی کڕیار',
                    style: AppTextStyles.caption.copyWith(
                      color: theme.colorScheme.onSurfaceVariant,
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 8),
              
              // Legend
              Wrap(
                spacing: 16,
                runSpacing: 4,
                children: [
                  Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Container(width: 12, height: 12, decoration: BoxDecoration(color: thisMonthColor, borderRadius: BorderRadius.circular(3))),
                      const SizedBox(width: 6),
                      Text('ئەم مانگە', style: AppTextStyles.caption.copyWith(fontWeight: FontWeight.bold)),
                    ],
                  ),
                  Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Container(width: 12, height: 12, decoration: BoxDecoration(color: lastMonthColor, borderRadius: BorderRadius.circular(3))),
                      const SizedBox(width: 6),
                      Text('مانگی ڕابردوو', style: AppTextStyles.caption.copyWith(fontWeight: FontWeight.bold)),
                    ],
                  ),
                ],
              ),
              const SizedBox(height: AppSpacing.md),
              
              // Interactive Tooltip Info Box
              if (_activeCustomerChartTooltipId != null) () {
                SalesmanPerformanceItem? activeSalesman;
                for (final s in chartSalesmen) {
                  if (s.salesmanId == _activeCustomerChartTooltipId) {
                    activeSalesman = s;
                    break;
                  }
                }
                if (activeSalesman == null) return const SizedBox.shrink();
                return Container(
                  margin: const EdgeInsets.only(bottom: AppSpacing.md),
                  padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
                  decoration: BoxDecoration(
                    color: theme.colorScheme.surface,
                    borderRadius: BorderRadius.circular(10),
                    border: Border.all(color: theme.colorScheme.primary.withValues(alpha: 0.5)),
                    boxShadow: [
                      BoxShadow(
                        color: Colors.black.withValues(alpha: 0.1),
                        blurRadius: 4,
                        offset: const Offset(0, 2),
                      )
                    ],
                  ),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Row(
                        mainAxisAlignment: MainAxisAlignment.spaceBetween,
                        children: [
                          Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Icon(Icons.person, size: 16, color: theme.colorScheme.primary),
                              const SizedBox(width: 6),
                              Text(
                                activeSalesman.salesmanName,
                                style: AppTextStyles.bodyBold.copyWith(color: theme.colorScheme.primary),
                              ),
                            ],
                          ),
                          InkWell(
                            onTap: () {
                              setState(() {
                                _activeCustomerChartTooltipId = null;
                              });
                            },
                            borderRadius: BorderRadius.circular(12),
                            child: Padding(
                              padding: const EdgeInsets.all(2.0),
                              child: Icon(
                                Icons.close,
                                size: 16,
                                color: theme.colorScheme.onSurfaceVariant,
                              ),
                            ),
                          ),
                        ],
                      ),
                      const SizedBox(height: 8),
                      Wrap(
                        spacing: 16,
                        runSpacing: 6,
                        children: [
                          Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Container(width: 8, height: 8, decoration: BoxDecoration(color: thisMonthColor, shape: BoxShape.circle)),
                              const SizedBox(width: 6),
                              Text(
                                'ئەم مانگە: ${activeSalesman.newCustomersThisMonth} کڕیار',
                                style: AppTextStyles.bodyMedium.copyWith(fontWeight: FontWeight.bold),
                              ),
                            ],
                          ),
                          Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Container(width: 8, height: 8, decoration: BoxDecoration(color: lastMonthColor, shape: BoxShape.circle)),
                              const SizedBox(width: 6),
                              Text(
                                'مانگی ڕابردوو: ${activeSalesman.newCustomersLastMonth} کڕیار',
                                style: AppTextStyles.bodyMedium.copyWith(fontWeight: FontWeight.bold),
                              ),
                            ],
                          ),
                        ],
                      ),
                    ],
                  ),
                );
              }(),
              
              // The Bar Chart Row
              SizedBox(
                height: 200,
                child: Row(
                  children: [
                    // Y-Axis Labels Column
                    Column(
                      mainAxisAlignment: MainAxisAlignment.spaceBetween,
                      crossAxisAlignment: CrossAxisAlignment.end,
                      children: yLabels.map((val) {
                        return SizedBox(
                          width: 40,
                          child: Padding(
                            padding: const EdgeInsets.only(right: 8.0),
                            child: Text(
                              val.toString(),
                              textAlign: TextAlign.end,
                              style: AppTextStyles.caption.copyWith(
                                fontSize: 10,
                                fontWeight: FontWeight.bold,
                              ),
                            ),
                          ),
                        );
                      }).toList(),
                    ),
                    
                    const SizedBox(width: 8),
                    
                    // Grid and Bars Viewport
                    Expanded(
                      child: SingleChildScrollView(
                        scrollDirection: Axis.horizontal,
                        child: IntrinsicWidth(
                          child: Stack(
                            children: [
                              // Gridlines
                              Column(
                                mainAxisAlignment: MainAxisAlignment.spaceBetween,
                                children: List.generate(5, (index) {
                                  return Expanded(
                                    child: Container(
                                      width: (chartSalesmen.length * 84.0 + 32.0).clamp(200.0, 1000.0),
                                      decoration: BoxDecoration(
                                        border: Border(
                                          bottom: BorderSide(
                                            color: Colors.grey.withValues(alpha: 0.15),
                                            width: 1,
                                          ),
                                        ),
                                      ),
                                    ),
                                  );
                                }),
                              ),
                              
                              // Grouped Bars Row
                              Padding(
                                padding: const EdgeInsets.symmetric(horizontal: 16.0),
                                child: Row(
                                  crossAxisAlignment: CrossAxisAlignment.end,
                                  children: chartSalesmen.map((s) {
                                    final double thisMonthPct = (s.newCustomersThisMonth / yMax).clamp(0.01, 1.0);
                                    final double lastMonthPct = (s.newCustomersLastMonth / yMax).clamp(0.01, 1.0);
                                    final isSelected = s.salesmanId == _activeCustomerChartTooltipId;
                                    
                                    return GestureDetector(
                                      onTap: () {
                                        setState(() {
                                          if (_activeCustomerChartTooltipId == s.salesmanId) {
                                            _activeCustomerChartTooltipId = null;
                                          } else {
                                            _activeCustomerChartTooltipId = s.salesmanId;
                                          }
                                        });
                                      },
                                      child: Container(
                                        margin: const EdgeInsets.symmetric(horizontal: 10.0),
                                        width: 60,
                                        child: Column(
                                          mainAxisAlignment: MainAxisAlignment.end,
                                          children: [
                                            Expanded(
                                              child: Row(
                                                crossAxisAlignment: CrossAxisAlignment.end,
                                                mainAxisAlignment: MainAxisAlignment.center,
                                                children: [
                                                  // This Month Bar
                                                  Expanded(
                                                    child: FractionallySizedBox(
                                                      heightFactor: thisMonthPct,
                                                      child: Container(
                                                        decoration: BoxDecoration(
                                                          color: thisMonthColor,
                                                          borderRadius: const BorderRadius.only(
                                                            topLeft: Radius.circular(4),
                                                            topRight: Radius.circular(4),
                                                          ),
                                                          border: isSelected ? Border.all(color: Colors.white, width: 1.5) : null,
                                                        ),
                                                      ),
                                                    ),
                                                  ),
                                                  const SizedBox(width: 4),
                                                  // Last Month Bar
                                                  Expanded(
                                                    child: FractionallySizedBox(
                                                      heightFactor: lastMonthPct,
                                                      child: Container(
                                                        decoration: BoxDecoration(
                                                          color: lastMonthColor,
                                                          borderRadius: const BorderRadius.only(
                                                            topLeft: Radius.circular(4),
                                                            topRight: Radius.circular(4),
                                                          ),
                                                          border: isSelected ? Border.all(color: Colors.white, width: 1.5) : null,
                                                        ),
                                                      ),
                                                    ),
                                                  ),
                                                ],
                                              ),
                                            ),
                                            const SizedBox(height: 8),
                                            Text(
                                              s.salesmanName,
                                              textAlign: TextAlign.center,
                                              maxLines: 1,
                                              overflow: TextOverflow.ellipsis,
                                              style: AppTextStyles.caption.copyWith(
                                                fontSize: 10,
                                                fontWeight: isSelected ? FontWeight.bold : FontWeight.normal,
                                                color: isSelected ? theme.colorScheme.primary : null,
                                              ),
                                            ),
                                          ],
                                        ),
                                      ),
                                    );
                                  }).toList(),
                                ),
                              ),
                            ],
                          ),
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildTodaySalesmenPlanList(BuildContext context, List<_TodayAssignment> assignments) {
    final theme = Theme.of(context);
    return Container(
      key: _todayPlanKey,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            children: [
              Row(
                children: [
                  Icon(Icons.assignment_outlined, color: theme.colorScheme.primary, size: 24),
                  const SizedBox(width: 8),
                  Text(
                    'پلانی ئەمڕۆی مەندوب',
                    style: AppTextStyles.h2,
                  ),
                ],
              ),
              if (assignments.isNotEmpty)
                Text(
                  '${assignments.length} ڕێڕەوی چالاک',
                  style: AppTextStyles.caption.copyWith(
                    color: theme.colorScheme.primary,
                    fontWeight: FontWeight.bold,
                  ),
                ),
            ],
          ),
          const SizedBox(height: AppSpacing.md),
          if (assignments.isEmpty)
            AppCard(
              child: Padding(
                padding: const EdgeInsets.all(AppSpacing.lg),
                child: Center(
                  child: Column(
                    children: [
                      Icon(
                        Icons.calendar_today_outlined,
                        size: 36,
                        color: theme.colorScheme.onSurfaceVariant.withValues(alpha: 0.5),
                      ),
                      const SizedBox(height: AppSpacing.sm),
                      Text(
                        'هیچ مەندوبێک بۆ ئەمڕۆ ڕانەسپیراوە',
                        style: AppTextStyles.bodyMedium.copyWith(
                          color: theme.colorScheme.onSurfaceVariant,
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            )
          else
            ListView.separated(
              shrinkWrap: true,
              physics: const NeverScrollableScrollPhysics(),
              itemCount: assignments.length,
              separatorBuilder: (context, index) => const SizedBox(height: AppSpacing.sm),
              itemBuilder: (context, index) {
                final assignment = assignments[index];
                
                Color? routeColor;
                if (assignment.routeColor != null && assignment.routeColor!.isNotEmpty) {
                  try {
                    final hexStr = assignment.routeColor!.replaceAll('#', '');
                    routeColor = Color(int.parse('FF$hexStr', radix: 16));
                  } catch (_) {
                    routeColor = theme.colorScheme.primary;
                  }
                } else {
                  routeColor = theme.colorScheme.primary;
                }

                return AppCard(
                  child: Row(
                    children: [
                      Container(
                        width: 6,
                        height: 36,
                        decoration: BoxDecoration(
                          color: routeColor,
                          borderRadius: AppRadius.radiusSm,
                        ),
                      ),
                      const SizedBox(width: AppSpacing.md),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              assignment.salesmanName,
                              style: AppTextStyles.bodyBold,
                            ),
                            const SizedBox(height: 4),
                            SingleChildScrollView(
                              scrollDirection: Axis.horizontal,
                              child: Row(
                                children: [
                                  Text(
                                    'ڕێڕەو: ${assignment.routeName}',
                                    style: AppTextStyles.caption,
                                  ),
                                  const SizedBox(width: 8),
                                  Text(
                                    '·',
                                    style: AppTextStyles.caption.copyWith(fontWeight: FontWeight.bold),
                                  ),
                                  const SizedBox(width: 8),
                                  Text(
                                    'کڕیاران: ${assignment.customersCount}',
                                    style: AppTextStyles.caption.copyWith(
                                      fontFamily: 'KJino',
                                    ),
                                  ),
                                  if (assignment.salesmanPhone != null && assignment.salesmanPhone!.isNotEmpty) ...[
                                    const SizedBox(width: 8),
                                    Text(
                                      '·',
                                      style: AppTextStyles.caption.copyWith(fontWeight: FontWeight.bold),
                                    ),
                                    const SizedBox(width: 8),
                                    Text(
                                      assignment.salesmanPhone!,
                                      style: AppTextStyles.caption,
                                    ),
                                  ],
                                ],
                              ),
                            ),
                          ],
                        ),
                      ),
                      if (assignment.salesmanPhone != null && assignment.salesmanPhone!.isNotEmpty)
                        IconButton(
                          icon: const Icon(Icons.phone_outlined, size: 20),
                          color: theme.colorScheme.primary,
                          onPressed: () {
                            Clipboard.setData(ClipboardData(text: assignment.salesmanPhone!));
                            ScaffoldMessenger.of(context).showSnackBar(
                              SnackBar(
                                content: Text('ژمارەی تەلەفۆن کۆپیکرا: ${assignment.salesmanPhone}'),
                                backgroundColor: AppColors.success,
                              ),
                            );
                          },
                        ),
                    ],
                  ),
                );
              },
            ),
        ],
      ),
    );
  }
}

class _TodayAssignment {
  final String salesmanName;
  final String? salesmanPhone;
  final String routeName;
  final String? routeColor;
  final int customersCount;

  _TodayAssignment({
    required this.salesmanName,
    this.salesmanPhone,
    required this.routeName,
    this.routeColor,
    required this.customersCount,
  });
}
