import 'package:pos_app/core/utils/formatters.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:flutter_map/flutter_map.dart';
import 'package:latlong2/latlong.dart';
import 'package:geolocator/geolocator.dart';

import '../../../core/components/app_button.dart';
import '../../../core/components/app_card.dart';
import '../../../core/components/app_text_field.dart';
import '../../../core/components/app_snackbar.dart';
import '../../../core/components/error_state.dart';
import '../../../core/components/gardi_logo.dart';
import '../../../core/components/status_badge.dart';
import '../../../core/components/customer_avatar.dart';
import '../../../core/theme/app_colors.dart';
import '../../../core/theme/app_icons.dart';
import '../../../core/theme/app_spacing.dart';
import '../../../core/theme/app_text_styles.dart';
import '../providers/customer_provider.dart';
import '../providers/route_provider.dart';
import '../models/customer.dart';
import '../models/receipt_data.dart';
import '../services/receipt_print_service.dart';
import '../views/customer_form_dialog.dart';
import '../views/customer_reconciliation_dialog.dart';
import '../views/customer_qr_dialog.dart';
import '../../orders/providers/orders_provider.dart';
import '../../auth/providers/auth_provider.dart';

class CustomerDetailScreen extends ConsumerStatefulWidget {
  final String customerId;

  const CustomerDetailScreen({super.key, required this.customerId});

  @override
  ConsumerState<CustomerDetailScreen> createState() =>
      _CustomerDetailScreenState();
}

class _CustomerDetailScreenState extends ConsumerState<CustomerDetailScreen> {
  String? _ledgerEntryType;
  DateTime? _ledgerStartDate;
  DateTime? _ledgerEndDate;
  Map<String, dynamic> _ledgerFilters = {};

  final _paymentFormKey = GlobalKey<FormState>();
  final _paymentAmountController = TextEditingController();
  final _paymentNotesController = TextEditingController();
  bool _isPaying = false;
  LatLng? _driverLocation;
  bool _isLocatingDriver = false;

  @override
  void initState() {
    super.initState();
    _ledgerFilters = {'customer_id': widget.customerId};
  }

  Future<void> _fetchDriverLocation() async {
    setState(() {
      _isLocatingDriver = true;
    });

    try {
      bool serviceEnabled = await Geolocator.isLocationServiceEnabled();
      if (!serviceEnabled) {
        throw Exception('Location services are disabled.');
      }

      LocationPermission permission = await Geolocator.checkPermission();
      if (permission == LocationPermission.denied) {
        permission = await Geolocator.requestPermission();
        if (permission == LocationPermission.denied) {
          throw Exception('Location permissions are denied');
        }
      }

      if (permission == LocationPermission.deniedForever) {
        throw Exception(
          'Location permissions are permanently denied, we cannot request permissions.',
        );
      }

      // 1. Immediately try last known position for instant update
      Position? lastKnown;
      try {
        lastKnown = await Geolocator.getLastKnownPosition();
        if (lastKnown != null && mounted) {
          final known = lastKnown;
          setState(() {
            _driverLocation = LatLng(known.latitude, known.longitude);
          });
        }
      } catch (_) {}

      // 2. Fetch fresh high accuracy position with extended timeout (20s)
      Position? position;
      try {
        position = await Geolocator.getCurrentPosition(
          desiredAccuracy: LocationAccuracy.high,
          timeLimit: const Duration(seconds: 20),
        );
      } catch (e) {
        if (lastKnown == null) rethrow;
      }

      if (position != null && mounted) {
        final pos = position;
        setState(() {
          _driverLocation = LatLng(pos.latitude, pos.longitude);
        });
      }
    } catch (e) {
      if (mounted) {
        AppSnackbar.show(
          context,
          message: 'نەتوانرا شوێنی ئێستات دیاری بکرێت: $e',
          type: SnackbarType.error,
        );
      }
    } finally {
      if (mounted) {
        setState(() {
          _isLocatingDriver = false;
        });
      }
    }
  }

  void _applyLedgerFilters() {
    setState(() {
      _ledgerFilters = {
        'customer_id': widget.customerId,
        if (_ledgerEntryType != null && _ledgerEntryType != 'ALL')
          'entry_type': _ledgerEntryType,
        if (_ledgerStartDate != null)
          'start_date': _ledgerStartDate!.toIso8601String().split('T').first,
        if (_ledgerEndDate != null)
          'end_date': _ledgerEndDate!.toIso8601String().split('T').first,
      };
    });
  }

  void _clearLedgerFilters() {
    setState(() {
      _ledgerEntryType = null;
      _ledgerStartDate = null;
      _ledgerEndDate = null;
      _ledgerFilters = {'customer_id': widget.customerId};
    });
  }

  Future<void> _selectLedgerDate(BuildContext context, bool isStart) async {
    final picked = await showDatePicker(
      context: context,
      initialDate: DateTime.now(),
      firstDate: DateTime(2020),
      lastDate: DateTime(2030),
    );
    if (picked != null) {
      setState(() {
        if (isStart) {
          _ledgerStartDate = picked;
        } else {
          _ledgerEndDate = picked;
        }
      });
    }
  }

  String _formatCurrency(num amount) {
    return Formatters.currency(amount);
  }

  void _showQrCodeDialog(BuildContext context, Customer customer) {
    CustomerQrDialog.show(context, customer);
  }

  Future<void> _showPaymentDialog(
    BuildContext context,
    Customer customer,
  ) async {
    _paymentAmountController.clear();
    _paymentNotesController.clear();

    await showDialog(
      context: context,
      barrierDismissible: false,
      builder: (context) => StatefulBuilder(
        builder: (context, setStateDialog) {
          return AlertDialog(
            title: const Text('تۆمارکردنی پارەدان', style: AppTextStyles.h2),
            content: Form(
              key: _paymentFormKey,
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  AppTextField(
                    controller: _paymentAmountController,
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
                    controller: _paymentNotesController,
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
                child: Text(
                  'پاشگەزبوونەوە',
                  style: TextStyle(
                    color: Theme.of(context).colorScheme.onSurfaceVariant,
                  ),
                ),
              ),
              AppButton(
                text: 'تۆمارکردن',
                isLoading: _isPaying,
                onPressed: () async {
                  if (_paymentFormKey.currentState!.validate()) {
                    setStateDialog(() => _isPaying = true);
                    try {
                      await ref
                          .read(customerActionsProvider)
                          .createPayment(
                            customerId: customer.id,
                            amount: int.parse(
                              _paymentAmountController.text.trim(),
                            ),
                            paymentMethod: 'CASH',
                            notes: _paymentNotesController.text.trim().isEmpty
                                ? null
                                : _paymentNotesController.text.trim(),
                          );

                      ref
                          .read(customerLedgerProvider(_ledgerFilters).notifier)
                          .refreshSilently();

                      if (context.mounted) {
                        Navigator.pop(context);
                        AppSnackbar.show(
                          context,
                          message: 'پارەدانەکە بە سەرکەوتوویی تۆمارکرا',
                          type: SnackbarType.success,
                        );
                      }
                    } catch (e) {
                      if (context.mounted) {
                        AppSnackbar.show(
                          context,
                          message: 'هەڵە ڕوویدا: $e',
                          type: SnackbarType.error,
                        );
                      }
                    } finally {
                      setStateDialog(() => _isPaying = false);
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

  @override
  Widget build(BuildContext context) {
    final customerIdInt = int.tryParse(widget.customerId) ?? 0;
    final customerAsync = ref.watch(singleCustomerProvider(customerIdInt));
    final currentUser = ref.watch(authProvider).user;
    final canViewReconciliation =
        currentUser?.hasPermission('users.manage') ?? false;

    return DefaultTabController(
      length: 3,
      child: Scaffold(
        appBar: AppBar(
          leadingWidth: GardiAppBarLeading.backWithLogoWidth,
          leading: GardiAppBarLeading(
            showBackButton: true,
            onRefresh: () async {
              ref.invalidate(singleCustomerProvider(customerIdInt));
              await ref
                  .read(customerLedgerProvider(_ledgerFilters).notifier)
                  .refreshSilently();
              await ref.read(ordersListProvider.notifier).refreshSilently();
              await ref.read(singleCustomerProvider(customerIdInt).future);
            },
          ),
          title: const Text('زانیاری کڕیار', style: AppTextStyles.h2),
          actions: [
            customerAsync.maybeWhen(
              data: (customer) => Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  if (canViewReconciliation)
                    IconButton(
                      icon: const Icon(Icons.account_balance_wallet_outlined),
                      tooltip: 'هاوتاکردنەوەی بالانس',
                      onPressed: () {
                        showDialog(
                          context: context,
                          barrierDismissible: false,
                          builder: (context) =>
                              CustomerReconciliationDialog(customer: customer),
                        );
                      },
                    ),
                  IconButton(
                    icon: const Icon(Icons.edit_outlined),
                    tooltip: 'دەستکاریکردنی کڕیار',
                    onPressed: () {
                      showDialog<dynamic>(
                        context: context,
                        barrierDismissible: false,
                        builder: (context) =>
                            CustomerFormDialog(customer: customer),
                      );
                    },
                  ),
                  if (currentUser?.isAdmin ?? false)
                    IconButton(
                      icon: const Icon(
                        Icons.delete_outline,
                        color: AppColors.danger,
                      ),
                      tooltip: 'سڕینەوەی کڕیار',
                      onPressed: () {
                        showDialog(
                          context: context,
                          barrierDismissible: false,
                          builder: (ctx) => AlertDialog(
                            title: const Text(
                              'سڕینەوەی کڕیار',
                              style: AppTextStyles.h3,
                            ),
                            content: Column(
                              mainAxisSize: MainAxisSize.min,
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Text(
                                  'دڵنیایت لە سڕینەوەی کڕیاری "${customer.name}"؟',
                                ),
                                if (customer.balance > 0) ...[
                                  const SizedBox(height: AppSpacing.sm),
                                  Container(
                                    padding: const EdgeInsets.all(
                                      AppSpacing.sm,
                                    ),
                                    decoration: BoxDecoration(
                                      color: AppColors.danger.withValues(
                                        alpha: 0.1,
                                      ),
                                      borderRadius: BorderRadius.circular(8),
                                      border: Border.all(
                                        color: AppColors.danger.withValues(
                                          alpha: 0.3,
                                        ),
                                      ),
                                    ),
                                    child: Row(
                                      children: [
                                        const Icon(
                                          Icons.warning_amber_rounded,
                                          color: AppColors.danger,
                                          size: 20,
                                        ),
                                        const SizedBox(width: 8),
                                        Expanded(
                                          child: Text(
                                            'ئاگاداربە: ئەم کڕیارە بڕی ${Formatters.currency(customer.balance)} قەرزی لەسەرە!',
                                            style: AppTextStyles.caption
                                                .copyWith(
                                                  color: AppColors.danger,
                                                  fontWeight: FontWeight.bold,
                                                ),
                                          ),
                                        ),
                                      ],
                                    ),
                                  ),
                                ],
                              ],
                            ),
                            actions: [
                              TextButton(
                                onPressed: () => Navigator.pop(ctx),
                                child: const Text('پاشگەزبوونەوە'),
                              ),
                              TextButton(
                                style: TextButton.styleFrom(
                                  foregroundColor: AppColors.danger,
                                ),
                                onPressed: () async {
                                  Navigator.pop(ctx);
                                  try {
                                    await ref
                                        .read(customerActionsProvider)
                                        .deleteCustomer(customer.id);
                                    if (context.mounted) {
                                      AppSnackbar.show(
                                        context,
                                        message: 'کڕیار بە سەرکەوتوویی سڕایەوە',
                                        type: SnackbarType.success,
                                      );
                                      Navigator.pop(context);
                                    }
                                  } catch (e) {
                                    if (context.mounted) {
                                      AppSnackbar.show(
                                        context,
                                        message: 'هەڵە لە سڕینەوە: $e',
                                        type: SnackbarType.error,
                                      );
                                    }
                                  }
                                },
                                child: const Text('سڕینەوە'),
                              ),
                            ],
                          ),
                        );
                      },
                    ),
                ],
              ),
              orElse: () => const SizedBox.shrink(),
            ),
          ],
          bottom: const TabBar(
            tabs: [
              Tab(text: 'زانیاری'),
              Tab(text: 'قەرز (Ledger)'),
              Tab(text: 'پسوڵەکان'),
            ],
            labelStyle: AppTextStyles.bodyBold,
          ),
        ),
        body: customerAsync.when(
          loading: () => const Center(child: CircularProgressIndicator()),
          error: (e, st) => Center(child: Text('هەڵە ڕوویدا: $e')),
          data: (customer) => TabBarView(
            children: [
              _buildInfoTab(context, customer, canViewReconciliation),
              _buildLedgerTab(context, customer),
              _buildOrdersTab(context, customer),
            ],
          ),
        ),
        floatingActionButton: customerAsync.maybeWhen(
          data: (customer) => FloatingActionButton.extended(
            onPressed: () => _showPaymentDialog(context, customer),
            icon: const Icon(Icons.payment),
            label: const Text('پارەدان'),
            backgroundColor: AppColors.primary,
          ),
          orElse: () => null,
        ),
      ),
    );
  }

  Widget _buildInfoTab(
    BuildContext context,
    Customer customer,
    bool canViewReconciliation,
  ) {
    final routesAsync = ref.watch(routeListProvider);
    String routeName = 'بێ گەڕەک / ڕاوت';
    routesAsync.whenData((routes) {
      for (final r in routes) {
        if (r.id == customer.routeId) {
          routeName = r.name;
          break;
        }
      }
    });

    return SingleChildScrollView(
      padding: const EdgeInsets.all(AppSpacing.md),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Center(
            child: CustomerAvatar(
              imageUrl: customer.imageUrl,
              size: 80,
              borderRadius: 40,
              iconSize: 40,
              placeholderIcon: AppIcons.customer,
            ),
          ),
          const SizedBox(height: AppSpacing.md),
          Center(
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(customer.name, style: AppTextStyles.displayMedium),
                const SizedBox(width: AppSpacing.sm),
                IconButton(
                  icon: const Icon(Icons.qr_code, color: Colors.blueGrey),
                  tooltip: 'پیشاندانی QR',
                  onPressed: () => _showQrCodeDialog(context, customer),
                ),
              ],
            ),
          ),
          const SizedBox(height: AppSpacing.sectionGap),
          AppCard(
            child: Column(
              children: [
                if (customer.customerName != null &&
                    customer.customerName!.isNotEmpty) ...[
                  _buildInfoRow(
                    context,
                    Icons.person_outline,
                    'کڕیار / خاوەن: ${customer.customerName!}',
                  ),
                  const Divider(),
                ],
                _buildInfoRow(
                  context,
                  Icons.phone,
                  customer.phone ?? 'بێ ژمارە',
                ),
                const Divider(),
                _buildInfoRow(
                  context,
                  Icons.location_on,
                  customer.address ?? 'بێ ناونیشان',
                ),
                const Divider(),
                _buildInfoRow(context, Icons.alt_route, routeName),
                if ((ref.watch(authProvider).user?.isAdmin ?? false) &&
                    customer.canLogin) ...[
                  const Divider(),
                  _buildInfoRow(
                    context,
                    Icons.pin_outlined,
                    'کۆدی چوونەژوورەوەی کڕیار: ${customer.loginCode ?? "---"} (${customer.allowedCategoryIds.length} کاتیگۆری)',
                  ),
                ],
                if (customer.latitude != null &&
                    customer.longitude != null) ...[
                  const Divider(),
                  const SizedBox(height: AppSpacing.sm),
                  Row(
                    mainAxisAlignment: MainAxisAlignment.spaceBetween,
                    children: [
                      const Text(
                        'شوێنی کڕیار لەسەر نەخشە',
                        style: AppTextStyles.bodyBold,
                      ),
                      TextButton.icon(
                        onPressed: _isLocatingDriver
                            ? null
                            : _fetchDriverLocation,
                        icon: _isLocatingDriver
                            ? const SizedBox(
                                width: 16,
                                height: 16,
                                child: CircularProgressIndicator(
                                  strokeWidth: 2,
                                ),
                              )
                            : const Icon(Icons.my_location, size: 18),
                        label: const Text(
                          'شوێنی من',
                          style: TextStyle(fontFamily: 'KJino'),
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: AppSpacing.sm),
                  SizedBox(
                    height: 200,
                    width: double.infinity,
                    child: ClipRRect(
                      borderRadius: BorderRadius.circular(12),
                      child: FlutterMap(
                        options: MapOptions(
                          initialCenter: LatLng(
                            customer.latitude!,
                            customer.longitude!,
                          ),
                          initialZoom: 13.0,
                          interactionOptions: const InteractionOptions(
                            flags: InteractiveFlag.all,
                          ),
                        ),
                        children: [
                          TileLayer(
                            urlTemplate: 'https://mt1.google.com/vt/lyrs=m&x={x}&y={y}&z={z}',
                            userAgentPackageName: 'com.gardipos.app',
                            maxZoom: 20,
                            maxNativeZoom: 20,
                          ),
                          MarkerLayer(
                            markers: [
                              Marker(
                                point: LatLng(
                                  customer.latitude!,
                                  customer.longitude!,
                                ),
                                width: 40,
                                height: 40,
                                alignment: Alignment.topCenter,
                                child: const Icon(
                                  Icons.location_on,
                                  color: Colors.red,
                                  size: 30,
                                ),
                              ),
                              if (_driverLocation != null)
                                Marker(
                                  point: _driverLocation!,
                                  width: 40,
                                  height: 40,
                                  alignment: Alignment.topCenter,
                                  child: const Icon(
                                    Icons.directions_car,
                                    color: Colors.blue,
                                    size: 30,
                                  ),
                                ),
                            ],
                          ),
                        ],
                      ),
                    ),
                  ),
                ],
              ],
            ),
          ),
          const SizedBox(height: AppSpacing.md),
          AppCard(
            child: Column(
              children: [
                Row(
                  mainAxisAlignment: MainAxisAlignment.spaceBetween,
                  children: [
                    const Text(
                      'کۆی قەرزی ئێستا',
                      style: AppTextStyles.bodyLarge,
                    ),
                    Text(
                      _formatCurrency(customer.balance),
                      style: AppTextStyles.priceLarge.copyWith(
                        color: customer.balance > 0
                            ? AppColors.danger
                            : AppColors.success,
                      ),
                    ),
                  ],
                ),
                const Divider(height: AppSpacing.lg),
                if (canViewReconciliation)
                  AppButton(
                    text: 'هاوتاکردنەوەی بالانس',
                    type: AppButtonType.outline,
                    onPressed: () {
                      showDialog(
                        context: context,
                        barrierDismissible: false,
                        builder: (context) =>
                            CustomerReconciliationDialog(customer: customer),
                      );
                    },
                  ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildInfoRow(BuildContext context, IconData icon, String text) {
    final theme = Theme.of(context);
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: AppSpacing.sm),
      child: Row(
        children: [
          Icon(icon, color: theme.colorScheme.primary, size: 20),
          const SizedBox(width: AppSpacing.md),
          Expanded(child: Text(text, style: AppTextStyles.bodyMedium)),
        ],
      ),
    );
  }

  Widget _buildLedgerTab(BuildContext context, Customer customer) {
    final ledgerAsync = ref.watch(customerLedgerProvider(_ledgerFilters));

    return Column(
      children: [
        const SizedBox(height: AppSpacing.md),
        // Filter UI
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: AppSpacing.md),
          child: Container(
            padding: const EdgeInsets.all(AppSpacing.sm),
            decoration: BoxDecoration(
              color: Theme.of(context).colorScheme.surfaceContainerHighest,
              borderRadius: BorderRadius.circular(12),
            ),
            child: LayoutBuilder(
              builder: (context, constraints) {
                final isMobile = constraints.maxWidth < 600;

                final entryTypeDropdown = DropdownButtonFormField<String?>(
                  initialValue: _ledgerEntryType,
                  isExpanded: true,
                  decoration: const InputDecoration(
                    labelText: 'جۆری جوڵە',
                    border: OutlineInputBorder(),
                    contentPadding: EdgeInsets.symmetric(
                      horizontal: 10,
                      vertical: 12,
                    ),
                  ),
                  items: const [
                    DropdownMenuItem(
                      value: 'ALL',
                      child: Text(
                        'گشتی',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                    DropdownMenuItem(
                      value: 'PAYMENT',
                      child: Text(
                        'پارەدان',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                    DropdownMenuItem(
                      value: 'SALE',
                      child: Text(
                        'فرۆشتن',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                    DropdownMenuItem(
                      value: 'RETURN',
                      child: Text(
                        'گەڕانەوە',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                    DropdownMenuItem(
                      value: 'ADJUSTMENT',
                      child: Text(
                        'ڕاستکردنەوە',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                  ],
                  onChanged: (val) => setState(() => _ledgerEntryType = val),
                );

                final startDatePicker = InkWell(
                  onTap: () => _selectLedgerDate(context, true),
                  child: InputDecorator(
                    decoration: const InputDecoration(
                      labelText: 'لە بەرواری',
                      border: OutlineInputBorder(),
                      contentPadding: EdgeInsets.symmetric(
                        horizontal: 10,
                        vertical: 12,
                      ),
                    ),
                    child: Text(
                      _ledgerStartDate != null
                          ? _ledgerStartDate!.toIso8601String().split('T').first
                          : 'دیارینەکراوە',
                      style: AppTextStyles.caption,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                );

                final endDatePicker = InkWell(
                  onTap: () => _selectLedgerDate(context, false),
                  child: InputDecorator(
                    decoration: const InputDecoration(
                      labelText: 'تا بەرواری',
                      border: OutlineInputBorder(),
                      contentPadding: EdgeInsets.symmetric(
                        horizontal: 10,
                        vertical: 12,
                      ),
                    ),
                    child: Text(
                      _ledgerEndDate != null
                          ? _ledgerEndDate!.toIso8601String().split('T').first
                          : 'دیارینەکراوە',
                      style: AppTextStyles.caption,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                );

                return Column(
                  children: [
                    if (isMobile) ...[
                      entryTypeDropdown,
                      const SizedBox(height: AppSpacing.sm),
                      Row(
                        children: [
                          Expanded(child: startDatePicker),
                          const SizedBox(width: AppSpacing.sm),
                          Expanded(child: endDatePicker),
                        ],
                      ),
                    ] else ...[
                      Row(
                        children: [
                          Expanded(child: entryTypeDropdown),
                          const SizedBox(width: AppSpacing.sm),
                          Expanded(child: startDatePicker),
                          const SizedBox(width: AppSpacing.sm),
                          Expanded(child: endDatePicker),
                        ],
                      ),
                    ],
                    const SizedBox(height: AppSpacing.sm),
                    Row(
                      mainAxisAlignment: MainAxisAlignment.spaceBetween,
                      children: [
                        TextButton(
                          onPressed: _clearLedgerFilters,
                          child: const Text(
                            'پاککردنەوە',
                            style: TextStyle(color: AppColors.danger),
                          ),
                        ),
                        SizedBox(
                          width: 120,
                          child: AppButton(
                            text: 'فلتەر',
                            onPressed: _applyLedgerFilters,
                          ),
                        ),
                      ],
                    ),
                  ],
                );
              },
            ),
          ),
        ),
        const SizedBox(height: AppSpacing.md),
        Expanded(
          child: ledgerAsync.when(
            data: (ledgerList) {
              if (ledgerList.isEmpty) {
                return const Center(child: Text('هیچ مێژوویەک نییە'));
              }
              return ListView.separated(
                padding: const EdgeInsets.symmetric(
                  horizontal: AppSpacing.md,
                  vertical: AppSpacing.sm,
                ),
                itemCount: ledgerList.length,
                separatorBuilder: (context, index) => const Divider(),
                itemBuilder: (context, index) {
                  final entry = ledgerList[index];
                  final isCredit = entry.type == 'credit';
                  final amountColor = isCredit
                      ? AppColors.success
                      : AppColors.danger;

                  String entryTypeLabel = entry.entryType;
                  if (entryTypeLabel == 'PAYMENT') {
                    entryTypeLabel = 'پارەدان';
                  }
                  if (entryTypeLabel == 'SALE') {
                    entryTypeLabel = 'فرۆشتن';
                  }
                  if (entryTypeLabel == 'RETURN') {
                    entryTypeLabel = 'گەڕانەوە';
                  }
                  if (entryTypeLabel == 'ADJUSTMENT') {
                    entryTypeLabel = 'ڕاستکردنەوە/قەرزی سەرەتا';
                  }

                  return ListTile(
                    contentPadding: EdgeInsets.zero,
                    title: Text(
                      entry.description ?? entryTypeLabel,
                      style: AppTextStyles.bodyBold,
                    ),
                    subtitle: Text(
                      '${entry.createdAt?.split('T').first ?? ''} • $entryTypeLabel',
                      style: AppTextStyles.caption,
                    ),
                    leading: IconButton(
                      icon: const Icon(Icons.image_outlined),
                      tooltip: 'دروستکردنی وێنەی پسوڵە',
                      onPressed: () => ReceiptPrintService.show(
                        context,
                        ReceiptData.fromCustomerLedger(
                          entry,
                          customer: customer,
                          employee: ref.read(authProvider).user,
                        ),
                      ),
                    ),
                    trailing: Column(
                      mainAxisAlignment: MainAxisAlignment.center,
                      crossAxisAlignment: CrossAxisAlignment.end,
                      children: [
                        Text(
                          '${isCredit ? '+' : '-'}${_formatCurrency(entry.amount)}',
                          style: AppTextStyles.bodyBold.copyWith(
                            color: amountColor,
                          ),
                          textDirection: TextDirection.ltr,
                        ),
                        Text(
                          'قەرز: ${_formatCurrency(entry.balanceAfter)}',
                          style: AppTextStyles.caption,
                          textDirection: TextDirection.ltr,
                        ),
                      ],
                    ),
                  );
                },
              );
            },
            loading: () => const Center(child: CircularProgressIndicator()),
            error: (e, st) => Center(
              child: Padding(
                padding: const EdgeInsets.all(AppSpacing.md),
                child: ErrorState(
                  title: 'هەڵەیەک ڕوویدا',
                  message: Formatters.cleanError(e),
                  retryText: 'دووبارە هەوڵبدەرەوە',
                  onRetry: () =>
                      ref.invalidate(customerLedgerProvider(_ledgerFilters)),
                ),
              ),
            ),
          ),
        ),
      ],
    );
  }

  Widget _buildOrdersTab(BuildContext context, Customer customer) {
    final orders = ref.watch(customerOrdersProvider(customer.id));
    final theme = Theme.of(context);

    return RefreshIndicator(
      onRefresh: () => ref.read(ordersListProvider.notifier).refreshSilently(),
      child: orders.isEmpty
          ? const Center(child: Text('هیچ پسوڵەیەکی کڕین بۆ ئەم کڕیارە نییە'))
          : ListView.separated(
              padding: const EdgeInsets.all(AppSpacing.md),
              itemCount: orders.length,
              separatorBuilder: (context, index) =>
                  const SizedBox(height: AppSpacing.sm),
              itemBuilder: (context, index) {
                final order = orders[index];
                final salesmanName = order.salesman != null
                    ? order.salesman['name']
                    : 'نەناسراو';

                String statusLabel = 'ئامادەکردن';
                StatusBadgeType statusType = StatusBadgeType.warning;

                if (order.status == 'DELIVERED') {
                  statusLabel = 'گەیشتووە';
                  statusType = StatusBadgeType.success;
                } else if (order.status == 'IN_DELIVERY') {
                  statusLabel = 'لە ڕێگایە';
                  statusType = StatusBadgeType.info;
                } else if (order.status == 'CANCELLED' ||
                    order.status == 'RETURNED') {
                  statusLabel = 'گەڕاوە';
                  statusType = StatusBadgeType.danger;
                }

                return AppCard(
                  onTap: () {
                    context.push('/order/${order.id}');
                  },
                  child: Padding(
                    padding: const EdgeInsets.all(AppSpacing.sm),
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
                                'پسوڵەی #${order.orderNumber}',
                                style: AppTextStyles.bodyBold,
                              ),
                              const SizedBox(height: 4),
                              Text(
                                'مەندوب: $salesmanName • ${Formatters.kurdishDayAndDate(order.createdAt)}',
                                style: AppTextStyles.caption,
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
                            StatusBadge(label: statusLabel, type: statusType),
                          ],
                        ),
                      ],
                    ),
                  ),
                );
              },
            ),
    );
  }
}
