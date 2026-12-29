import 'dart:async';

import 'package:cached_network_image/cached_network_image.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../../core/api_client.dart';
import '../../../core/components/app_snackbar.dart';
import '../../../core/components/global_numeric_keyboard.dart';
import '../../../core/components/numeric_keyboard_manager.dart';
import '../../../core/sync/pusher_service.dart';
import '../../../core/theme/app_colors.dart';
import '../../../core/theme/app_spacing.dart';
import '../../../core/theme/app_text_styles.dart';
import '../../../core/utils/formatters.dart';
import '../../auth/providers/auth_provider.dart';
import '../../orders/models/order_model.dart';
import '../../orders/providers/orders_provider.dart';
import '../../products/models/category_model.dart';
import '../../products/models/product_model.dart';
import '../../products/providers/categories_provider.dart';
import '../../products/providers/products_provider.dart';
import '../../products/views/variant_selector_dialog.dart';
import '../../shared/models/customer.dart';
import '../../shared/providers/customer_provider.dart';
import '../../shared/providers/warehouse_provider.dart';
import '../../shared/views/customer_form_dialog.dart';
import '../../shared/views/customer_selection_dialog.dart';

class SalesCatalogScreen extends ConsumerStatefulWidget {
  const SalesCatalogScreen({super.key});

  @override
  ConsumerState<SalesCatalogScreen> createState() => _SalesCatalogScreenState();
}

class _SalesCatalogScreenState extends ConsumerState<SalesCatalogScreen> {
  // Selected Order and Price tier
  OrderModel? _selectedOrder;
  String _selectedPriceTier = 'N3'; // Default 'N3' ('ن٣') as requested
  bool _isManualPriceTierOverride = false;
  Map<int, double> _customerSpecialPrices = {};
  static const int _outOfStockCategoryId = -2;
  static const String _outOfStockCategoryName = 'بەردەست نین';
  static const int _progressiveBatchSize = 6;
  static const Duration _progressiveStepDelay = Duration(milliseconds: 30);

  // null override -> defaults to whether category has any product in stock
  final Map<int, bool> _categoryExpandedOverrides = {};
  // Tracks in-progress card count per category key (absent => fully loaded)
  final Map<int, int> _categoryLoadedCounts = {};
  final Map<int, Timer> _categoryLoadTimers = {};
  // Memoized catalog grouping/sorting/stock snapshot so expand/collapse
  // toggles don't re-sort, re-group, or re-scan warehouse stock for every item.
  _CatalogViewData? _cachedCatalogData;
  List<ProductModel>? _cachedProducts;
  List<CategoryModel>? _cachedCategories;
  String? _cachedSearchQuery;
  int? _cachedTargetWarehouseId;
  int? _cachedOrderId;
  List<OrderItemModel>? _cachedOrderItems;
  int _cachedOrderItemsLength = -1;
  String _searchQuery = '';
  final TextEditingController _searchController = TextEditingController();
  final MenuController _orderMenuController = MenuController();

  // Local cart map: productId -> quantity in active order
  final Map<int, double> _orderCart = {};
  final Map<int, String> _orderCartNotes = {};

  // 10-second countdown batch sync engine
  Timer? _debounceTimer;
  Timer? _countdownTimer;
  int _secondsRemaining = 0;
  bool _isSavingBatch = false;
  bool _isManualRefreshing = false;
  DateTime? _lastManualRefreshAt;
  DateTime? _manualRefreshCooldownUntil;
  static const Duration _manualRefreshMinInterval = Duration(seconds: 3);
  bool _pendingRemoteOrderSync = false;
  bool _pendingSaveAfterCurrent = false;
  String? _pendingSaveActionDesc;
  int _localMutationSeq = 0;

  // Direct Pusher subscription for currently selected order
  late final PusherService _pusherService;
  StreamSubscription<void>? _pusherReconnectSub;
  int? _subscribedOrderId;

  // Track failed actions for persistent retry
  Map<String, dynamic>? _lastFailedBatch;

  @override
  void initState() {
    super.initState();
    _pusherService = ref.read(pusherServiceProvider);
    _pusherReconnectSub = _pusherService.onReconnected.listen((_) {
      final activeOrderId = _selectedOrder?.id;
      if (mounted && activeOrderId != null && activeOrderId > 0) {
        unawaited(
          ref
              .read(ordersListProvider.notifier)
              .refreshSingleOrder(activeOrderId),
        );
      }
    });
    _searchController.addListener(() {
      setState(() {
        _searchQuery = _searchController.text.trim().toLowerCase();
      });
    });
  }

  @override
  void dispose() {
    _debounceTimer?.cancel();
    _countdownTimer?.cancel();
    _cancelAllCategoryProgressiveLoads();
    _pusherReconnectSub?.cancel();
    if (_subscribedOrderId != null) {
      unawaited(
        _pusherService.unsubscribeFromOrder(
          _subscribedOrderId!,
          _onActiveOrderEvent,
        ),
      );
      _subscribedOrderId = null;
    }
    _searchController.dispose();
    super.dispose();
  }

  void _syncActiveOrderPusherSubscription(int? nextOrderId) {
    final normalizedNext =
        (nextOrderId != null && nextOrderId > 0) ? nextOrderId : null;
    if (_subscribedOrderId == normalizedNext) return;

    if (_subscribedOrderId != null) {
      unawaited(
        _pusherService.unsubscribeFromOrder(
          _subscribedOrderId!,
          _onActiveOrderEvent,
        ),
      );
      _subscribedOrderId = null;
    }

    if (normalizedNext != null) {
      _subscribedOrderId = normalizedNext;
      unawaited(
        _pusherService.subscribeToOrder(normalizedNext, _onActiveOrderEvent),
      );
    }
  }

  void _onActiveOrderEvent(Map<String, dynamic> eventData) {
    if (!mounted) return;
    final activeOrder = _selectedOrder;
    if (activeOrder == null || activeOrder.id <= 0) return;

    final eventOrderId = int.tryParse(
      (eventData['sales_order_id'] ?? eventData['order_id'] ?? eventData['id'])
              ?.toString() ??
          '',
    );
    if (eventOrderId != null && eventOrderId != activeOrder.id) {
      return;
    }

    final eventType = eventData['event_type']?.toString();
    if (eventType == 'delete') {
      ref.read(ordersListProvider.notifier).removeOrderLocally(
        activeOrder.id.toString(),
      );
      if (!mounted) return;
      _setActiveOrder(null);
      AppSnackbar.show(
        context,
        message: 'ئەم پسوڵەیە لە ئامێرێکی ترەوە سڕاوەتەوە',
        type: SnackbarType.info,
      );
      return;
    }

    final rawOrder = eventData['order'];
    if (rawOrder is Map) {
      try {
        final remoteOrder = OrderModel.fromJson(
          Map<String, dynamic>.from(rawOrder),
        );
        if (remoteOrder.id == activeOrder.id) {
          ref.read(ordersListProvider.notifier).upsertOrderLocally(remoteOrder);
          _handleIncomingRemoteOrder(remoteOrder);
          return;
        }
      } catch (e) {
        debugPrint("SalesCatalogScreen active order patch fallback: $e");
      }
    }

    unawaited(
      ref.read(ordersListProvider.notifier).refreshSingleOrder(activeOrder.id),
    );
  }

  bool _hasOrderChanged(OrderModel selectedOrder, OrderModel matchingOrder) {
    final prevItemsByPid = {
      for (final it in selectedOrder.items) it.productId: it,
    };
    final nextItemsByPid = {
      for (final it in matchingOrder.items) it.productId: it,
    };
    final itemsChanged =
        prevItemsByPid.length != nextItemsByPid.length ||
        nextItemsByPid.entries.any((entry) {
          final b = prevItemsByPid[entry.key];
          final a = entry.value;
          return b == null ||
              a.id != b.id ||
              a.quantity != b.quantity ||
              a.unitPrice != b.unitPrice ||
              a.isPacked != b.isPacked ||
              a.notes != b.notes;
        });

    final existingCust = selectedOrder.customer is Map
        ? selectedOrder.customer as Map
        : null;
    final nextCust = matchingOrder.customer is Map
        ? matchingOrder.customer as Map
        : null;
    final customerDetailsChanged =
        existingCust?['name']?.toString() != nextCust?['name']?.toString() ||
        existingCust?['current_balance']?.toString() !=
            nextCust?['current_balance']?.toString() ||
        existingCust?['price_type']?.toString() !=
            nextCust?['price_type']?.toString();

    return matchingOrder.version != selectedOrder.version ||
        matchingOrder.sharedKey != selectedOrder.sharedKey ||
        matchingOrder.status != selectedOrder.status ||
        matchingOrder.customerId != selectedOrder.customerId ||
        matchingOrder.warehouseId != selectedOrder.warehouseId ||
        matchingOrder.priceType != selectedOrder.priceType ||
        matchingOrder.notes != selectedOrder.notes ||
        matchingOrder.discountType != selectedOrder.discountType ||
        matchingOrder.discountPercent != selectedOrder.discountPercent ||
        matchingOrder.discountAmount != selectedOrder.discountAmount ||
        matchingOrder.permanentDiscountAmount !=
            selectedOrder.permanentDiscountAmount ||
        matchingOrder.totalAmount != selectedOrder.totalAmount ||
        matchingOrder.returnedItems.length !=
            selectedOrder.returnedItems.length ||
        customerDetailsChanged ||
        itemsChanged;
  }

  void _handleIncomingRemoteOrder(OrderModel matchingOrder) {
    if (!mounted) return;
    final selectedOrder = _selectedOrder;
    if (selectedOrder == null || selectedOrder.id != matchingOrder.id) return;

    final status = matchingOrder.status.toUpperCase();
    if (status == OrderModel.statusDelivered ||
        status == OrderModel.statusCancelled) {
      _setActiveOrder(null);
      return;
    }

    if (_isSavingBatch) {
      _pendingRemoteOrderSync = true;
      return;
    }

    if (matchingOrder.version < selectedOrder.version) {
      return;
    }

    if (_hasOrderChanged(selectedOrder, matchingOrder)) {
      final hasPendingLocalEdits =
          _debounceTimer != null ||
          _lastFailedBatch?['orderId'] == selectedOrder.id;
      final clampedNames = <String>[];
      _applyRemoteOrderSafely(
        matchingOrder,
        mergePendingLocalChanges: hasPendingLocalEdits,
        outClampedProductNames: clampedNames,
      );
      if (clampedNames.isNotEmpty) {
        AppSnackbar.show(
          context,
          message:
              'بڕی ${clampedNames.join("، ")} بەپێی ستۆکی بەردەست ڕێکخرایەوە',
          type: SnackbarType.warning,
        );
      }
    }
  }

  void _flushPendingRemoteOrderSyncIfNeeded(int orderId) {
    if (!_pendingRemoteOrderSync || !mounted) return;
    _pendingRemoteOrderSync = false;
    final latestOrder = ref
        .read(ordersListProvider)
        .asData
        ?.value
        .where((o) => o.id == orderId)
        .firstOrNull;
    if (latestOrder != null) {
      _handleIncomingRemoteOrder(latestOrder);
    }
  }

  /// Sets or switches the currently active order
  void _setActiveOrder(OrderModel? order, {bool isManualOverride = false}) {
    final previousWarehouseId = _selectedOrder?.warehouseId;
    _localMutationSeq++;
    _pendingRemoteOrderSync = false;
    _pendingSaveAfterCurrent = false;
    _pendingSaveActionDesc = null;
    _debounceTimer?.cancel();
    _debounceTimer = null;
    _countdownTimer?.cancel();
    _countdownTimer = null;
    _syncActiveOrderPusherSubscription(order?.id);

    final Map<int, double> initialSpecialPrices = {};
    if (order != null && order.customer is Map) {
      final custMap = order.customer as Map;
      final rawSpecial = custMap['special_prices'] ?? custMap['specialPrices'];
      if (rawSpecial is List) {
        for (final sp in rawSpecial) {
          if (sp is Map) {
            final pid = int.tryParse(sp['product_id']?.toString() ?? '');
            final pr = double.tryParse(sp['price']?.toString() ?? '');
            if (pid != null && pr != null) {
              initialSpecialPrices[pid] = pr;
            }
          }
        }
      }
    }

    setState(() {
      _selectedOrder = order;
      if (order?.warehouseId != previousWarehouseId) {
        _categoryExpandedOverrides.clear();
        _cancelAllCategoryProgressiveLoads();
      }
      _secondsRemaining = 0;
      _orderCart.clear();
      _orderCartNotes.clear();
      if (order == null ||
          (_lastFailedBatch != null &&
              _lastFailedBatch?['orderId'] != order.id)) {
        _lastFailedBatch = null;
      }
      _isManualPriceTierOverride = isManualOverride;
      _customerSpecialPrices = initialSpecialPrices;

      if (order != null) {
        // Load items from this order
        for (final item in order.items) {
          _orderCart[item.productId] = item.quantity;
          if (item.notes != null) {
            _orderCartNotes[item.productId] = item.notes!;
          }
        }

        // Set default price tier:
        // By default N3, but if order or customer has a specific price tier, adapt to it
        if (!isManualOverride) {
          if (order.customerId == 0) {
            final orderPriceType = order.priceType?.toUpperCase();
            _selectedPriceTier =
                const ['N1', 'N2', 'N3'].contains(orderPriceType)
                ? orderPriceType!
                : 'N3';
          } else if (order.customer is Map &&
              order.customer['price_type'] != null) {
            _selectedPriceTier = order.customer['price_type']
                .toString()
                .toUpperCase();
          } else if (order.priceType != null &&
              order.priceType!.isNotEmpty &&
              order.priceType != 'SPECIAL') {
            _selectedPriceTier = order.priceType!.toUpperCase();
          } else {
            _selectedPriceTier = 'N3';
          }
        }
        if (!const ['N1', 'N2', 'N3'].contains(_selectedPriceTier)) {
          _selectedPriceTier = 'N3';
        }
      } else {
        _selectedPriceTier = 'N3';
      }
    });

    // Fresh fetch customer special prices if not loaded
    if (order != null && order.customerId > 0) {
      ref
          .read(customerActionsProvider)
          .fetchSpecialPrices(order.customerId)
          .then((prices) {
            if (mounted && _selectedOrder?.id == order.id) {
              setState(() {
                _customerSpecialPrices = prices;
              });
            }
          })
          .catchError((_) {});
    }
  }

  /// Localized name of price tier
  String _tierDisplayName(String tier) {
    switch (tier) {
      case 'N1':
        return 'ن١';
      case 'N2':
        return 'ن٢';
      case 'N3':
      default:
        return 'ن٣';
    }
  }

  /// Calculate unit price for a product according to current price tier or customer special price
  double _getProductPrice(ProductModel product) {
    // If the salesman/cash van manually picked a price tier, it overrides ALL products
    if (_isManualPriceTierOverride) {
      switch (_selectedPriceTier) {
        case 'N1':
          return product.priceN1;
        case 'N2':
          return product.priceN2;
        case 'N3':
        default:
          return product.priceN3;
      }
    }

    // Default / Automatic mode: First check customer special price
    if (_customerSpecialPrices.containsKey(product.id)) {
      final sp = _customerSpecialPrices[product.id]!;
      if (sp >= 0) return sp;
    }

    // Otherwise use selected price tier (which is set to customer's tier)
    switch (_selectedPriceTier) {
      case 'N1':
        return product.priceN1;
      case 'N2':
        return product.priceN2;
      case 'N3':
      default:
        return product.priceN3;
    }
  }

  int _resolveTargetWarehouseId({
    required int? orderWarehouseId,
    required int? myVanWarehouseId,
    required int? userWarehouseId,
    required List<WarehouseModel> warehouses,
  }) {
    final defaultWarehouseId =
        warehouses.where((w) => w.canSell && w.isMain).firstOrNull?.id ??
        warehouses.where((w) => w.canSell).firstOrNull?.id ??
        1;

    return orderWarehouseId ??
        myVanWarehouseId ??
        userWarehouseId ??
        defaultWarehouseId;
  }

  /// Resolves the warehouse ID for sales operations
  int _getTargetWarehouseId() {
    final currentUser = ref.read(authProvider).user;
    final myVanWarehouse = ref.read(myAssignedVanWarehouseProvider);
    final warehouses =
        ref.read(warehouseListProvider).asData?.value ??
        const <WarehouseModel>[];

    return _resolveTargetWarehouseId(
      orderWarehouseId: _selectedOrder?.warehouseId,
      myVanWarehouseId: myVanWarehouse?.id,
      userWarehouseId: currentUser?.warehouseId,
      warehouses: warehouses,
    );
  }

  /// Calculates total available stock of product for current active order
  double _getProductAvailableStock(ProductModel product) {
    final targetWarehouseId = _getTargetWarehouseId();
    final double warehouseStock = product.getStockForWarehouse(targetWarehouseId);

    // If active order was already saved with some quantity of this product on the server,
    // that quantity was deducted on the server, so it is part of this order's available pool:
    double savedInThisOrder = 0.0;
    if (_selectedOrder != null) {
      final savedItem = _selectedOrder!.items
          .where((it) => it.productId == product.id)
          .firstOrNull;
      if (savedItem != null) {
        savedInThisOrder = savedItem.quantity;
      }
    }

    return warehouseStock + savedInThisOrder;
  }

  /// Increment product quantity in active order
  void _incrementProduct(ProductModel product) {
    if (_selectedOrder == null) {
      _showNoOrderWarning();
      return;
    }

    final totalAvailable = _getProductAvailableStock(product);
    final currentQty = _orderCart[product.id] ?? 0.0;

    if (totalAvailable <= 0) {
      AppSnackbar.show(
        context,
        message: 'ئەم کاڵایە زیاد نابێت لەبەر ئەوەی لە ستۆک تەواو بووە',
        type: SnackbarType.warning,
      );
      return;
    }

    if (currentQty + 1 > totalAvailable) {
      AppSnackbar.show(
        context,
        message:
            'تەنها ${Formatters.quantityWithUnit(totalAvailable, unit: product.unit, unitsPerCarton: product.unitsPerCarton)} لە ستۆک بەردەستە و ناتوانی زیاتر زیاد بکەیت',
        type: SnackbarType.warning,
      );
      return;
    }

    setState(() {
      _orderCart[product.id] = currentQty + 1.0;
    });

    _startOrRestart10SecondDebounce(
      actionDesc: 'زیادکردنی ${product.name} بۆ $_selectedOrderCustomerName',
    );
  }

  /// Opens variant selector modal when salesman interacts with a parent product card
  Future<void> _openVariantSelector(
    ProductModel parentProduct,
    List<ProductModel> variants,
  ) async {
    if (_selectedOrder == null) {
      _showNoOrderWarning();
      return;
    }

    if (variants.isEmpty) {
      AppSnackbar.show(
        context,
        message: 'هیچ جۆرێکی چالاک بۆ ئەم کاڵایە بەردەست نییە',
        type: SnackbarType.warning,
      );
      return;
    }

    final initialQuantities = <int, double>{
      for (final v in variants) v.id: _orderCart[v.id] ?? 0.0,
    };

    final activeOrderId = _selectedOrder!.id;
    await VariantSelectorDialog.show(
      context,
      parentProduct: parentProduct,
      variants: variants,
      initialQuantities: initialQuantities,
      getPrice: _getProductPrice,
      getAvailableStock: _getProductAvailableStock,
      enforceStockLimit: true,
      initialQuery: _searchQuery,
      onQuantityChanged: (variant, qty) {
        if (!mounted || _selectedOrder?.id != activeOrderId) return;
        final currentQty = _orderCart[variant.id] ?? 0.0;
        if ((qty - currentQty).abs() <= 1e-9) return;

        setState(() {
          if (qty > 0) {
            _orderCart[variant.id] = qty;
          } else {
            _orderCart.remove(variant.id);
            _orderCartNotes.remove(variant.id);
          }
        });

        _startOrRestart10SecondDebounce(
          actionDesc: qty > currentQty
              ? 'زیادکردنی ${variant.name} بۆ $_selectedOrderCustomerName'
              : 'کەمکردنی ${variant.name} بۆ $_selectedOrderCustomerName',
        );
      },
    );
  }

  /// Decrement product quantity in active order
  void _decrementProduct(ProductModel product) {
    if (_selectedOrder == null) {
      _showNoOrderWarning();
      return;
    }

    final currentQty = _orderCart[product.id] ?? 0.0;
    if (currentQty <= 0) return;

    setState(() {
      if (currentQty > 1.0) {
        _orderCart[product.id] = currentQty - 1.0;
      } else {
        _orderCart.remove(product.id);
        _orderCartNotes.remove(product.id);
      }
    });

    _startOrRestart10SecondDebounce(
      actionDesc: 'کەمکردنی ${product.name} بۆ $_selectedOrderCustomerName',
    );
  }

  /// Directly edit quantity via numeric keyboard dialog
  Future<void> _editQuantityDirectly(ProductModel product) async {
    if (_selectedOrder == null) {
      _showNoOrderWarning();
      return;
    }

    final totalAvailable = _getProductAvailableStock(product);
    if (totalAvailable <= 0) {
      AppSnackbar.show(
        context,
        message: 'ئەم کاڵایە زیاد نابێت لەبەر ئەوەی لە ستۆک تەواو بووە',
        type: SnackbarType.warning,
      );
      return;
    }

    final currentQty = _orderCart[product.id] ?? 0.0;
    final controller = TextEditingController(
      text: Formatters.cleanNumberString(currentQty),
    );
    final focusNode = FocusNode();

    FocusManager.instance.primaryFocus?.unfocus();
    ref.read(numericKeyboardProvider.notifier).register(
          controller: controller,
          focusNode: focusNode,
          decimal: true,
          signed: false,
        );

    double? newQty;
    try {
      newQty = await showDialog<double>(
        context: context,
        barrierDismissible: false,
        useRootNavigator: true,
        builder: (ctx) {
          return NumericKeyboardDialog(
            controller: controller,
            labelText: 'بڕ (${Formatters.productUnit(product.unit)})',
            subtitleText:
                '${product.name} • ستۆکی بەردەست: ${Formatters.quantityWithUnit(totalAvailable, unit: product.unit, unitsPerCarton: product.unitsPerCarton)}',
            onDone: () {
              final raw = controller.text.trim();
              if (raw.isEmpty) {
                Navigator.of(ctx).pop();
                return;
              }
              final parsed = double.tryParse(raw);
              if (parsed == null || parsed < 0) {
                AppSnackbar.show(
                  ctx,
                  message: 'تکایە ژمارەیەکی دروست بنووسە',
                  type: SnackbarType.warning,
                );
                return;
              }
              if (parsed > totalAvailable) {
                AppSnackbar.show(
                  ctx,
                  message:
                      'تەنها ${Formatters.quantityWithUnit(totalAvailable, unit: product.unit, unitsPerCarton: product.unitsPerCarton)} لە ستۆک بەردەستە و ناتوانی زیاتر بنووسیت',
                  type: SnackbarType.warning,
                );
                return;
              }
              Navigator.of(ctx).pop(parsed);
            },
          );
        },
      );
    } finally {
      if (mounted) {
        ref.read(numericKeyboardProvider.notifier).hideKeyboardOnly();
      }
      focusNode.dispose();
      controller.dispose();
    }

    if (newQty != null && mounted) {
      final double resolvedQty = newQty;
      if ((resolvedQty - currentQty).abs() <= 1e-9) {
        return;
      }

      if (resolvedQty > totalAvailable) {
        AppSnackbar.show(
          context,
          message:
              'ناتوانی لە ستۆکی بەردەست (${Formatters.quantityWithUnit(totalAvailable, unit: product.unit, unitsPerCarton: product.unitsPerCarton)}) زیاتر دیاری بکەیت',
          type: SnackbarType.warning,
        );
        return;
      }

      setState(() {
        if (resolvedQty > 0) {
          _orderCart[product.id] = resolvedQty;
        } else {
          _orderCart.remove(product.id);
          _orderCartNotes.remove(product.id);
        }
      });

      _startOrRestart10SecondDebounce(
        actionDesc:
            'نوێکردنەوەی بڕی ${product.name} بۆ $_selectedOrderCustomerName',
      );
    }
  }

  /// Warn the user if no order is selected
  void _showNoOrderWarning() {
    AppSnackbar.show(
      context,
      message: 'تکایە سەرەتا پسوڵەیەک لە سەرەوە هەڵبژێرە، یان بەتنی (+) دابگرە بۆ دروستکردنی پسوڵەی نوێ!',
      type: SnackbarType.warning,
    );
    _showCreateOrderDialog(showExistingOrders: true);
  }

  /// 10-Second Debounce Timer
  void _startOrRestart10SecondDebounce({required String actionDesc}) {
    _localMutationSeq++;
    _debounceTimer?.cancel();
    _debounceTimer = null;
    _countdownTimer?.cancel();
    _countdownTimer = null;

    if (mounted) {
      setState(() {
        _secondsRemaining = 10;
      });
    }

    _countdownTimer = Timer.periodic(const Duration(seconds: 1), (timer) {
      if (!mounted) {
        timer.cancel();
        if (identical(_countdownTimer, timer)) {
          _countdownTimer = null;
        }
        return;
      }
      setState(() {
        if (_secondsRemaining > 1) {
          _secondsRemaining--;
        } else {
          _secondsRemaining = 0;
          timer.cancel();
          if (identical(_countdownTimer, timer)) {
            _countdownTimer = null;
          }
        }
      });
    });

    _debounceTimer = Timer(const Duration(seconds: 10), () {
      _debounceTimer = null;
      _countdownTimer?.cancel();
      _countdownTimer = null;
      if (mounted) {
        setState(() {
          _secondsRemaining = 0;
        });
      }
      _executeBatchSave(actionDesc: actionDesc);
    });
  }

  /// Save changes immediately without waiting for 10 seconds
  void _saveImmediately() {
    _debounceTimer?.cancel();
    _debounceTimer = null;
    _countdownTimer?.cancel();
    _countdownTimer = null;
    if (mounted) {
      setState(() {
        _secondsRemaining = 0;
      });
    }
    _executeBatchSave(actionDesc: 'پاشەکەوتکردنی دەستبەجێ');
  }

  bool _isConcurrencyConflictError(Object e) {
    if (e is OrderConcurrencyConflictException) return true;
    final msg = e.toString().toLowerCase();
    return msg.contains('409') ||
        msg.contains('conflict_version') ||
        msg.contains('هاوکاتی') ||
        msg.contains('دەستکاری کراون') ||
        msg.contains('نوێ بکەرەوە') ||
        msg.contains('نوێکراوەتەوە');
  }

  bool _isStockInsufficientError(Object e) {
    final msg = e.toString().toLowerCase();
    return msg.contains('ستۆک') ||
        msg.contains('بڕی پێویست') ||
        msg.contains('stock') ||
        msg.contains('insufficient');
  }

  double? _getMaxAllowedQtyForOrder(
    int productId,
    OrderModel targetOrder,
    List<ProductModel> products,
  ) {
    final product = products.where((p) => p.id == productId).firstOrNull;
    if (product == null) return null;

    final targetWarehouseId = targetOrder.warehouseId ?? _getTargetWarehouseId();
    final double warehouseStock = product.getStockForWarehouse(targetWarehouseId);
    final double savedInTargetOrder =
        targetOrder.items
            .where((it) => it.productId == productId)
            .firstOrNull
            ?.quantity ??
        0.0;
    final maxAllowed = warehouseStock + savedInTargetOrder;
    return maxAllowed < 0 ? 0.0 : maxAllowed;
  }

  Future<void> _refreshMissingOrderProductStocks(
    OrderModel baseOrder,
    OrderModel targetOrder,
  ) async {
    final targetItemPids = targetOrder.items.map((it) => it.productId).toSet();
    final missingPids = <int>{
      ..._orderCart.keys,
      ...baseOrder.items.map((it) => it.productId),
    }.where((pid) => !targetItemPids.contains(pid)).toList();

    if (missingPids.isEmpty) return;
    await Future.wait(
      missingPids.map(
        (pid) => ref.read(productsListProvider.notifier).refreshSingleProduct(pid),
      ),
    );
  }

  void _discardFailedLocalChanges() {
    _debounceTimer?.cancel();
    _debounceTimer = null;
    _countdownTimer?.cancel();
    _countdownTimer = null;
    _pendingSaveAfterCurrent = false;
    _pendingSaveActionDesc = null;
    setState(() {
      _secondsRemaining = 0;
      _lastFailedBatch = null;
      _orderCart.clear();
      _orderCartNotes.clear();
      final order = _selectedOrder;
      if (order != null) {
        for (final item in order.items) {
          _orderCart[item.productId] = item.quantity;
          if (item.notes != null && item.notes!.isNotEmpty) {
            _orderCartNotes[item.productId] = item.notes!;
          }
        }
      }
    });
  }

  Future<void> _clampCartToAvailableStockAndRetry({
    required String actionDesc,
  }) async {
    final activeOrder = _selectedOrder;
    if (activeOrder == null || !mounted) return;

    await ref.read(ordersListProvider.notifier).refreshSingleOrder(activeOrder.id);
    if (!mounted) return;

    final refreshedOrder = ref
        .read(ordersListProvider)
        .asData
        ?.value
        .where((o) => o.id == activeOrder.id)
        .firstOrNull;
    final targetOrder = refreshedOrder ?? activeOrder;
    await _refreshMissingOrderProductStocks(activeOrder, targetOrder);
    if (!mounted || _selectedOrder?.id != activeOrder.id) return;

    if (refreshedOrder != null && _hasOrderChanged(activeOrder, refreshedOrder)) {
      _applyRemoteOrderSafely(
        refreshedOrder,
        baseOrderOverride: activeOrder,
        mergePendingLocalChanges: true,
      );
      _pendingRemoteOrderSync = false;
    }

    final products =
        ref.read(productsListProvider).asData?.value ?? <ProductModel>[];
    final currentTarget = _selectedOrder ?? targetOrder;
    setState(() {
      for (final entry in _orderCart.entries.toList()) {
        final maxAllowed = _getMaxAllowedQtyForOrder(
          entry.key,
          currentTarget,
          products,
        );
        if (maxAllowed != null) {
          if (maxAllowed <= 0) {
            _orderCart.remove(entry.key);
            _orderCartNotes.remove(entry.key);
          } else if (entry.value > maxAllowed) {
            _orderCart[entry.key] = maxAllowed;
          }
        }
      }
      _lastFailedBatch = null;
    });

    await _executeBatchSave(actionDesc: actionDesc);
  }

  /// Applies a newer remote order version while optionally preserving unsaved local cart/note deltas
  void _applyRemoteOrderSafely(
    OrderModel matchingOrder, {
    OrderModel? baseOrderOverride,
    required bool mergePendingLocalChanges,
    List<String>? outClampedProductNames,
  }) {
    if (!mounted) return;
    final prevOrder = baseOrderOverride ?? _selectedOrder;
    final customerChanged =
        prevOrder != null && matchingOrder.customerId != prevOrder.customerId;
    final products =
        ref.read(productsListProvider).asData?.value ?? <ProductModel>[];

    final Map<int, double> nextCart = {};
    final Map<int, String> nextNotes = {};

    for (final it in matchingOrder.items) {
      nextCart[it.productId] = it.quantity;
      if (it.notes != null && it.notes!.isNotEmpty) {
        nextNotes[it.productId] = it.notes!;
      }
    }

    if (mergePendingLocalChanges && prevOrder != null) {
      final prevServerMap = <int, double>{
        for (final it in prevOrder.items) it.productId: it.quantity,
      };
      final prevServerNotes = <int, String>{
        for (final it in prevOrder.items)
          if (it.notes != null) it.productId: it.notes!,
      };

      final allProductIds = <int>{...prevServerMap.keys, ..._orderCart.keys};
      for (final pid in allProductIds) {
        final oldQty = prevServerMap[pid] ?? 0.0;
        final localQty = _orderCart[pid] ?? 0.0;
        final delta = localQty - oldQty;
        if (delta.abs() > 1e-6) {
          double updatedQty = (nextCart[pid] ?? 0.0) + delta;
          if (updatedQty > 0 && delta > 0) {
            final maxAllowed = _getMaxAllowedQtyForOrder(
              pid,
              matchingOrder,
              products,
            );
            if (maxAllowed != null && updatedQty > maxAllowed) {
              updatedQty = maxAllowed;
              final prod = products.where((p) => p.id == pid).firstOrNull;
              outClampedProductNames?.add(prod?.name ?? 'کاڵا #$pid');
            }
          }
          if (updatedQty > 0) {
            nextCart[pid] = updatedQty;
          } else {
            nextCart.remove(pid);
            nextNotes.remove(pid);
          }
        }

        final oldNote = prevServerNotes[pid] ?? '';
        final localNote = _orderCartNotes[pid] ?? '';
        if (localNote != oldNote) {
          if (localNote.isNotEmpty) {
            nextNotes[pid] = localNote;
          } else {
            nextNotes.remove(pid);
          }
        }
      }
    }

    setState(() {
      _selectedOrder = matchingOrder;
      if (customerChanged) {
        _customerSpecialPrices = {};
      }
      _orderCart
        ..clear()
        ..addAll(nextCart);
      _orderCartNotes
        ..clear()
        ..addAll(nextNotes);
      if (!_isManualPriceTierOverride) {
        final custPriceType = matchingOrder.customer is Map
            ? matchingOrder.customer['price_type']?.toString().toUpperCase()
            : null;
        final orderTier = matchingOrder.priceType?.toUpperCase();
        final resolvedTier = matchingOrder.customerId == 0
            ? (const ['N1', 'N2', 'N3'].contains(orderTier)
                ? orderTier!
                : _selectedPriceTier)
            : (const ['N1', 'N2', 'N3'].contains(custPriceType)
                ? custPriceType!
                : (const ['N1', 'N2', 'N3'].contains(orderTier)
                    ? orderTier!
                    : _selectedPriceTier));
        _selectedPriceTier = resolvedTier;
      }
    });

    if (customerChanged && matchingOrder.customerId > 0) {
      ref
          .read(customerActionsProvider)
          .fetchSpecialPrices(matchingOrder.customerId)
          .then((prices) {
            if (mounted && _selectedOrder?.id == matchingOrder.id) {
              setState(() {
                _customerSpecialPrices = prices;
              });
            }
          })
          .catchError((_) {});
    }
  }

  /// Executes batch sync to server in a single connection / database transaction
  Future<void> _executeBatchSave({
    required String actionDesc,
    int remainingConflictRetries = 3,
    bool isInternalRetry = false,
  }) async {
    if (_selectedOrder == null) return;

    if (_isSavingBatch && !isInternalRetry) {
      _pendingSaveAfterCurrent = true;
      _pendingSaveActionDesc = actionDesc;
      return;
    }

    final baseOrder = _selectedOrder!;
    final orderId = baseOrder.id;
    final int mutationSeqAtStart = _localMutationSeq;
    final itemsList = <Map<String, dynamic>>[];
    _orderCart.forEach((productId, qty) {
      if (qty > 0) {
        itemsList.add({
          'product_id': productId,
          'quantity': qty,
          'notes': _orderCartNotes[productId],
        });
      }
    });

    final currentUser = ref.read(authProvider).user;
    final myVanWarehouse = ref.read(myAssignedVanWarehouseProvider);
    final targetWarehouseId =
        baseOrder.warehouseId ?? myVanWarehouse?.id ?? currentUser?.warehouseId ?? 1;

    final payload = {
      'customer_id': baseOrder.customerId,
      'warehouse_id': targetWarehouseId,
      'status': baseOrder.status,
      'price_type': _selectedPriceTier,
      'is_manual_price_type': _isManualPriceTierOverride,
      'discount_type': baseOrder.discountType,
      'discount_percent': baseOrder.discountPercent,
      'discount_amount': baseOrder.discountAmount,
      'shared_key': baseOrder.sharedKey,
      'version': baseOrder.version,
      'notes': baseOrder.notes,
      'items': itemsList,
    };

    bool didRetry = false;
    setState(() {
      _isSavingBatch = true;
      _pendingRemoteOrderSync = false;
    });

    try {
      final updatedOrder = await ref
          .read(orderActionsProvider)
          .updateOrder(orderId, payload);
      if (mounted) {
        final isStillSelected = _selectedOrder?.id == orderId;
        final editedMidFlight = _localMutationSeq != mutationSeqAtStart;
        final shouldFollowUpImmediately =
            isStillSelected && _pendingSaveAfterCurrent;
        final followUpActionDesc = _pendingSaveActionDesc ?? actionDesc;
        _pendingSaveAfterCurrent = false;
        _pendingSaveActionDesc = null;

        setState(() {
          if (isStillSelected && updatedOrder.id > 0) {
            _selectedOrder = updatedOrder;
            _lastFailedBatch = null;
          }
          _isSavingBatch = false;
        });
        if (isStillSelected) {
          _flushPendingRemoteOrderSyncIfNeeded(orderId);
        }
        if (shouldFollowUpImmediately) {
          unawaited(_executeBatchSave(actionDesc: followUpActionDesc));
        } else if (isStillSelected && editedMidFlight && _debounceTimer == null) {
          _startOrRestart10SecondDebounce(actionDesc: actionDesc);
        }
      }
    } catch (e) {
      final isConflict = _isConcurrencyConflictError(e);
      final isStockError = !isConflict && _isStockInsufficientError(e);

      if (isConflict || isStockError) {
        try {
          await ref.read(ordersListProvider.notifier).refreshSingleOrder(orderId);
          final refreshedOrders = ref.read(ordersListProvider).asData?.value;
          final refreshedOrder = refreshedOrders
              ?.where((o) => o.id == orderId)
              .firstOrNull;

          if (refreshedOrder == null) {
            if (mounted && _selectedOrder?.id == orderId) {
              _setActiveOrder(null);
              AppSnackbar.show(
                context,
                message: 'ئەم پسوڵەیە لە ئامێرێکی ترەوە سڕاوەتەوە',
                type: SnackbarType.warning,
              );
            }
            return;
          }

          final nextStatus = refreshedOrder.status.toUpperCase();
          if (nextStatus == OrderModel.statusDelivered ||
              nextStatus == OrderModel.statusCancelled) {
            if (mounted && _selectedOrder?.id == orderId) {
              _setActiveOrder(null);
              AppSnackbar.show(
                context,
                message:
                    'ئەم پسوڵەیە لە ئامێرێکی ترەوە تەواو کراوە یان هەڵوەشاوەتەوە',
                type: SnackbarType.warning,
              );
            }
            return;
          }

          await _refreshMissingOrderProductStocks(baseOrder, refreshedOrder);

          if (mounted && _selectedOrder?.id == orderId) {
            final hasRemoteVersionAdvance = refreshedOrder.version > baseOrder.version;
            if (isConflict || hasRemoteVersionAdvance) {
              final clampedNames = <String>[];
              _applyRemoteOrderSafely(
                refreshedOrder,
                baseOrderOverride: baseOrder,
                mergePendingLocalChanges: true,
                outClampedProductNames: clampedNames,
              );
              _pendingRemoteOrderSync = false;

              if (clampedNames.isNotEmpty) {
                AppSnackbar.show(
                  context,
                  message:
                      'بڕی ${clampedNames.join("، ")} بەپێی ستۆکی بەردەست ڕێکخرایەوە',
                  type: SnackbarType.warning,
                );
              }

              if (remainingConflictRetries > 0 && hasRemoteVersionAdvance) {
                didRetry = true;
                await _executeBatchSave(
                  actionDesc: actionDesc,
                  remainingConflictRetries: remainingConflictRetries - 1,
                  isInternalRetry: true,
                );
                return;
              }
            }
          }
        } catch (_) {}
      }

      final errorMsg = e.toString().replaceAll('Exception:', '').trim();
      if (mounted) {
        final isStillSelected = _selectedOrder?.id == orderId;
        _pendingSaveAfterCurrent = false;
        _pendingSaveActionDesc = null;
        setState(() {
          _isSavingBatch = false;
          if (isStillSelected) {
            _lastFailedBatch = {
              'orderId': orderId,
              'customerName': _selectedOrderCustomerName,
              'actionDesc': actionDesc,
              'error': errorMsg,
              'payload': payload,
              'cart': Map<int, double>.from(_orderCart),
            };
          }
        });

        if (isStillSelected) {
          _flushPendingRemoteOrderSyncIfNeeded(orderId);
          _showFailedActionPersistentDialog();
        }
      }
    } finally {
      if (!didRetry && mounted && _isSavingBatch) {
        setState(() {
          _isSavingBatch = false;
        });
      }
    }
  }

  /// Persistent Failure Dialog
  void _showFailedActionPersistentDialog() {
    if (_lastFailedBatch == null || !mounted) return;

    final failedInfo = _lastFailedBatch!;
    final customerName = failedInfo['customerName'] ?? 'کڕیار';
    final actionDesc = failedInfo['actionDesc'] ?? 'کرداری کاڵا';
    final errorMsg = failedInfo['error'] ?? 'هەڵەی سێرڤەر';

    showDialog(
      context: context,
      barrierDismissible: false,
      builder: (ctx) {
        bool isRetrying = false;
        return StatefulBuilder(
          builder: (dialogCtx, setModalState) {
            final theme = Theme.of(context);

            return Dialog(
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(20),
              ),
              child: Container(
                constraints: const BoxConstraints(maxWidth: 480),
                padding: const EdgeInsets.all(AppSpacing.lg),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    // Top-Left Close Button rule
                    Row(
                      children: [
                        IconButton(
                          icon: const Icon(Icons.close),
                          onPressed: () => Navigator.pop(dialogCtx),
                          tooltip: 'داخستن',
                        ),
                        const SizedBox(width: 8),
                        Expanded(
                          child: Text(
                            'هەڵە لە پاشەکەوتکردنی کاڵا',
                            style: AppTextStyles.h3.copyWith(
                              color: AppColors.danger,
                            ),
                          ),
                        ),
                        const Icon(
                          Icons.error_outline_rounded,
                          color: AppColors.danger,
                          size: 28,
                        ),
                      ],
                    ),
                    const SizedBox(height: AppSpacing.md),

                    // Failure description
                    Container(
                      padding: const EdgeInsets.all(12),
                      decoration: BoxDecoration(
                        color: AppColors.danger.withValues(alpha: 0.1),
                        borderRadius: BorderRadius.circular(12),
                        border: Border.all(
                          color: AppColors.danger.withValues(alpha: 0.3),
                        ),
                      ),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            'فەشەل لە ئەنجامدانی: $actionDesc',
                            style: AppTextStyles.bodyBold.copyWith(
                              color: AppColors.danger,
                            ),
                          ),
                          const SizedBox(height: 6),
                          Text(
                            'بۆ کڕیار: $customerName',
                            style: AppTextStyles.bodyMedium,
                          ),
                          const SizedBox(height: 6),
                          Text(
                            'هۆکاری هەڵە: $errorMsg',
                            style: AppTextStyles.caption.copyWith(
                              color: Colors.red.shade900,
                            ),
                          ),
                        ],
                      ),
                    ),
                    const SizedBox(height: AppSpacing.md),
                    Text(
                      'ئەم کردارە پارێزراوە و نافەوتێت تاوەکو خۆت چارەسەری نەکەیت یان نەیەسڕیتەوە.',
                      style: AppTextStyles.caption.copyWith(
                        color: theme.colorScheme.onSurfaceVariant,
                      ),
                    ),
                    const SizedBox(height: AppSpacing.lg),

                    // Action buttons
                    if (_isStockInsufficientError(errorMsg)) ...[
                      ElevatedButton.icon(
                        style: ElevatedButton.styleFrom(
                          backgroundColor: AppColors.warning,
                          foregroundColor: Colors.white,
                          padding: const EdgeInsets.symmetric(vertical: 12),
                          shape: RoundedRectangleBorder(
                            borderRadius: BorderRadius.circular(10),
                          ),
                        ),
                        icon: const Icon(Icons.auto_fix_high_rounded, size: 20),
                        label: const Text(
                          'ڕێکخستنەوەی بڕ بەپێی ستۆکی بەردەست',
                          style: TextStyle(
                            fontFamily: 'KJino',
                            fontWeight: FontWeight.bold,
                          ),
                        ),
                        onPressed: isRetrying
                            ? null
                            : () async {
                                setModalState(() => isRetrying = true);
                                Navigator.pop(dialogCtx);
                                await _clampCartToAvailableStockAndRetry(
                                  actionDesc: actionDesc,
                                );
                              },
                      ),
                      const SizedBox(height: AppSpacing.sm),
                    ],
                    Row(
                      children: [
                        Expanded(
                          child: ElevatedButton.icon(
                            style: ElevatedButton.styleFrom(
                              backgroundColor: AppColors.primary,
                              foregroundColor: Colors.white,
                              padding: const EdgeInsets.symmetric(vertical: 12),
                              shape: RoundedRectangleBorder(
                                borderRadius: BorderRadius.circular(10),
                              ),
                            ),
                            icon: isRetrying
                                ? const SizedBox(
                                    width: 18,
                                    height: 18,
                                    child: CircularProgressIndicator(
                                      strokeWidth: 2,
                                      color: Colors.white,
                                    ),
                                  )
                                : const Icon(Icons.refresh_rounded, size: 20),
                            label: const Text(
                              'دووبارە هەوڵدانەوە',
                              style: TextStyle(
                                fontFamily: 'KJino',
                                fontWeight: FontWeight.bold,
                              ),
                            ),
                            onPressed: isRetrying
                                ? null
                                : () async {
                                    setModalState(() => isRetrying = true);
                                    Navigator.pop(dialogCtx);
                                    await _executeBatchSave(
                                      actionDesc: actionDesc,
                                    );
                                  },
                          ),
                        ),
                        const SizedBox(width: AppSpacing.sm),
                        OutlinedButton.icon(
                          style: OutlinedButton.styleFrom(
                            foregroundColor: AppColors.danger,
                            side: const BorderSide(color: AppColors.danger),
                            padding: const EdgeInsets.symmetric(
                              vertical: 12,
                              horizontal: 14,
                            ),
                            shape: RoundedRectangleBorder(
                              borderRadius: BorderRadius.circular(10),
                            ),
                          ),
                          icon: const Icon(Icons.delete_outline, size: 20),
                          label: const Text(
                            'سڕینەوەی کردار',
                            style: TextStyle(fontFamily: 'KJino'),
                          ),
                          onPressed: () {
                            _discardFailedLocalChanges();
                            Navigator.pop(dialogCtx);
                            AppSnackbar.show(
                              context,
                              message:
                                  'کردارە فەشەلهێناوەکە سڕایەوە و گەڕێندرایەوە بۆ دۆخی سێرڤەر',
                              type: SnackbarType.info,
                            );
                          },
                        ),
                      ],
                    ),
                  ],
                ),
              ),
            );
          },
        );
      },
    );
  }

  /// Create New Order Dialog (+) or Select Existing / Create Order Dialog
  Future<void> _showCreateOrderDialog({
    bool showExistingOrders = false,
  }) async {
    await showDialog(
      context: context,
      barrierDismissible: false,
      builder: (dialogCtx) {
        final theme = Theme.of(context);
        final isDark = theme.brightness == Brightness.dark;
        final maxDialogHeight = MediaQuery.of(context).size.height * 0.85;

        return Consumer(
          builder: (ctx, dialogRef, _) {
            final allOrders = showExistingOrders
                ? (dialogRef.watch(ordersListProvider).asData?.value ?? [])
                : const <OrderModel>[];
            final existingOrders = allOrders.where((o) {
              if (o.id <= 0 || o.orderNumber.isEmpty) return false;
              final status = o.status.toUpperCase();
              return status != OrderModel.statusDelivered &&
                  status != OrderModel.statusCancelled;
            }).toList();
            final hasExistingOrders =
                showExistingOrders && existingOrders.isNotEmpty;

            return Dialog(
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(20),
              ),
              child: Container(
                constraints: BoxConstraints(
                  maxWidth: 520,
                  maxHeight: maxDialogHeight < 680 ? maxDialogHeight : 680,
                ),
                padding: const EdgeInsets.all(AppSpacing.lg),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    // Top-Left Close Button rule
                    Row(
                      children: [
                        IconButton(
                          icon: const Icon(Icons.close),
                          onPressed: () => Navigator.pop(dialogCtx),
                        ),
                        const SizedBox(width: 8),
                        Expanded(
                          child: Text(
                            hasExistingOrders
                                ? 'هەڵبژاردن یان دروستکردنی پسوڵە'
                                : 'دروستکردنی پسوڵەی نوێ',
                            style: AppTextStyles.h2,
                          ),
                        ),
                        const Icon(
                          Icons.receipt_long_rounded,
                          color: AppColors.primary,
                        ),
                      ],
                    ),
                    const SizedBox(height: AppSpacing.md),

                    if (hasExistingOrders) ...[
                      Text(
                        'پسوڵەکانی بەردەست (${existingOrders.length})',
                        style: AppTextStyles.bodyBold.copyWith(
                          color: theme.colorScheme.onSurfaceVariant,
                          fontSize: 13,
                        ),
                      ),
                      const SizedBox(height: AppSpacing.sm),
                      Flexible(
                        child: ConstrainedBox(
                          constraints: const BoxConstraints(maxHeight: 240),
                          child: ListView.separated(
                            shrinkWrap: true,
                            itemCount: existingOrders.length,
                            separatorBuilder: (_, _) =>
                                const SizedBox(height: 8),
                            itemBuilder: (_, index) {
                              final order = existingOrders[index];
                              final isTemp = order.customerId == 0;
                              final customerName = order.customerName;
                              final itemCount = order.items.length;
                              final accentColor = isTemp
                                  ? Colors.amber.shade700
                                  : AppColors.primary;

                              return InkWell(
                                onTap: () {
                                  Navigator.pop(dialogCtx);
                                  _setActiveOrder(order);
                                  AppSnackbar.show(
                                    context,
                                    message:
                                        'پسوڵەی (${order.orderNumber}) هەڵبژێردرا',
                                    type: SnackbarType.success,
                                  );
                                },
                                borderRadius: BorderRadius.circular(12),
                                child: Container(
                                  padding: const EdgeInsets.symmetric(
                                    horizontal: 12,
                                    vertical: 10,
                                  ),
                                  decoration: BoxDecoration(
                                    color: isDark
                                        ? const Color(0xFF232C38)
                                        : theme
                                              .colorScheme
                                              .surfaceContainerHighest
                                              .withValues(alpha: 0.45),
                                    borderRadius: BorderRadius.circular(12),
                                    border: Border.all(
                                      color: isDark
                                          ? const Color(0xFF334052)
                                          : theme.dividerColor.withValues(
                                              alpha: 0.35,
                                            ),
                                    ),
                                  ),
                                  child: Row(
                                    children: [
                                      Container(
                                        padding: const EdgeInsets.all(8),
                                        decoration: BoxDecoration(
                                          color: accentColor.withValues(
                                            alpha: 0.14,
                                          ),
                                          borderRadius: BorderRadius.circular(
                                            10,
                                          ),
                                        ),
                                        child: Icon(
                                          isTemp
                                              ? Icons.flash_on_rounded
                                              : Icons.receipt_long_rounded,
                                          color: accentColor,
                                          size: 18,
                                        ),
                                      ),
                                      const SizedBox(width: 10),
                                      Expanded(
                                        child: Column(
                                          crossAxisAlignment:
                                              CrossAxisAlignment.start,
                                          children: [
                                            Text(
                                              '\u202A${order.orderNumber}\u202C • $customerName',
                                              style: AppTextStyles.bodyBold
                                                  .copyWith(fontSize: 13),
                                              maxLines: 1,
                                              overflow: TextOverflow.ellipsis,
                                            ),
                                            const SizedBox(height: 2),
                                            Text(
                                              '${order.localizedStatus} • $itemCount کاڵا${order.totalAmount > 0 ? ' • ${Formatters.currency(order.totalAmount)}' : ''}',
                                              style: AppTextStyles.caption
                                                  .copyWith(
                                                    color: theme
                                                        .colorScheme
                                                        .onSurfaceVariant,
                                                  ),
                                              maxLines: 1,
                                              overflow: TextOverflow.ellipsis,
                                            ),
                                          ],
                                        ),
                                      ),
                                      const SizedBox(width: 6),
                                      Icon(
                                        Icons.arrow_forward_ios_rounded,
                                        size: 14,
                                        color:
                                            theme.colorScheme.onSurfaceVariant,
                                      ),
                                    ],
                                  ),
                                ),
                              );
                            },
                          ),
                        ),
                      ),
                      const SizedBox(height: AppSpacing.md),
                      Row(
                        children: [
                          Expanded(
                            child: Divider(
                              color: theme.dividerColor.withValues(alpha: 0.4),
                            ),
                          ),
                          Padding(
                            padding: const EdgeInsets.symmetric(horizontal: 10),
                            child: Text(
                              'یان دروستکردنی پسوڵەی نوێ',
                              style: AppTextStyles.caption.copyWith(
                                color: theme.colorScheme.onSurfaceVariant,
                              ),
                            ),
                          ),
                          Expanded(
                            child: Divider(
                              color: theme.dividerColor.withValues(alpha: 0.4),
                            ),
                          ),
                        ],
                      ),
                      const SizedBox(height: AppSpacing.md),
                    ],

                    // 1. Quick Temporary Customer Option
                    InkWell(
                      onTap: () {
                        Navigator.pop(dialogCtx);
                        _createOrderForCustomer(Customer.temporary);
                      },
                      borderRadius: BorderRadius.circular(14),
                      child: Container(
                        padding: const EdgeInsets.all(14),
                        decoration: BoxDecoration(
                          color: Colors.amber.withValues(alpha: 0.12),
                          borderRadius: BorderRadius.circular(14),
                          border: Border.all(
                            color: Colors.amber.withValues(alpha: 0.4),
                          ),
                        ),
                        child: Row(
                          children: [
                            Container(
                              padding: const EdgeInsets.all(10),
                              decoration: BoxDecoration(
                                color: Colors.amber.shade700,
                                shape: BoxShape.circle,
                              ),
                              child: const Icon(
                                Icons.flash_on_rounded,
                                color: Colors.white,
                                size: 22,
                              ),
                            ),
                            const SizedBox(width: 12),
                            Expanded(
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  Text(
                                    'کڕیاری کاتی (بێ ناو)',
                                    style: AppTextStyles.bodyBold.copyWith(
                                      color: Colors.amber.shade900,
                                    ),
                                  ),
                                  const SizedBox(height: 2),
                                  Text(
                                    'دروستکردنی خێرای پسوڵە؛ دەتوانی دواتر بیگۆڕیت بۆ کڕیاری ڕاستەقینە',
                                    style: AppTextStyles.caption.copyWith(
                                      color: theme.colorScheme.onSurfaceVariant,
                                    ),
                                  ),
                                ],
                              ),
                            ),
                            const Icon(
                              Icons.arrow_forward_ios_rounded,
                              size: 16,
                              color: Colors.amber,
                            ),
                          ],
                        ),
                      ),
                    ),
                    const SizedBox(height: AppSpacing.md),

                    // 2. Select Registered Customer Option
                    OutlinedButton.icon(
                      style: OutlinedButton.styleFrom(
                        padding: const EdgeInsets.symmetric(vertical: 14),
                        shape: RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(12),
                        ),
                      ),
                      icon: const Icon(Icons.people_alt_outlined),
                      label: const Text(
                        'هەڵبژاردنی کڕیار لە لیستەکەدا',
                        style: TextStyle(
                          fontFamily: 'KJino',
                          fontWeight: FontWeight.bold,
                        ),
                      ),
                      onPressed: () async {
                        Navigator.pop(dialogCtx);
                        final selectedCust = await CustomerSelectionDialog.show(
                          context,
                        );
                        if (selectedCust != null && mounted) {
                          _createOrderForCustomer(selectedCust);
                        }
                      },
                    ),
                    const SizedBox(height: AppSpacing.sm),

                    // 3. Register New Customer Option
                    TextButton.icon(
                      style: TextButton.styleFrom(
                        foregroundColor: AppColors.primary,
                        padding: const EdgeInsets.symmetric(vertical: 12),
                      ),
                      icon: const Icon(Icons.person_add_alt_1_rounded),
                      label: const Text(
                        'تۆمارکردنی کڕیاری نوێ لە سیستەمدا',
                        style: TextStyle(
                          fontFamily: 'KJino',
                          fontWeight: FontWeight.bold,
                        ),
                      ),
                      onPressed: () async {
                        Navigator.pop(dialogCtx);
                        final newCust = await showDialog<dynamic>(
                          context: context,
                          barrierDismissible: false,
                          builder: (ctx) => const CustomerFormDialog(),
                        );
                        if (newCust != null && newCust is Customer && mounted) {
                          _createOrderForCustomer(newCust);
                        }
                      },
                    ),
                  ],
                ),
              ),
            );
          },
        );
      },
    );
  }

  /// Create order for customer and activate it
  Future<void> _createOrderForCustomer(Customer customer) async {
    final warehousesAsync = ref.read(warehouseListProvider);
    final rawWarehouses = warehousesAsync.asData?.value ?? [];
    final warehouses = rawWarehouses.where((w) => w.canSell).toList();

    final myVanWarehouse = ref.read(myAssignedVanWarehouseProvider);
    final int warehouseId =
        myVanWarehouse?.id ??
        (warehouses.any((w) => w.isMain)
            ? warehouses.firstWhere((w) => w.isMain).id
            : (warehouses.isNotEmpty ? warehouses.first.id : 1));

    final String initialPriceTier = customer.priceType?.toUpperCase() ?? 'N3';

    final payload = {
      'customer_id': customer.id,
      'warehouse_id': warehouseId,
      'status': 'PACKING',
      'price_type': initialPriceTier,
      'is_manual_price_type': false,
      'shared_key': 'order_${DateTime.now().microsecondsSinceEpoch}',
      'version': 1,
      'items': [],
    };

    try {
      final newOrder = await ref
          .read(orderActionsProvider)
          .createOrder(payload);
      if (mounted) {
        _setActiveOrder(newOrder);
        AppSnackbar.show(
          context,
          message:
              'پسوڵەی نوێ (${newOrder.orderNumber}) بە سەرکەوتوویی دروستکرا بۆ ${customer.name}',
          type: SnackbarType.success,
        );
      }
    } catch (e) {
      if (mounted) {
        AppSnackbar.show(
          context,
          message: 'هەڵە لە دروستکردنی پسوڵە: $e',
          type: SnackbarType.error,
        );
      }
    }
  }

  /// Convert Temporary Customer to a Real Customer
  Future<void> _changeOrderCustomer() async {
    if (_selectedOrder == null) return;

    final selectedCust = await CustomerSelectionDialog.show(context);
    if (selectedCust == null || !mounted || _selectedOrder == null) return;

    if (selectedCust.id == 0) {
      AppSnackbar.show(
        context,
        message: 'ئەم پسوڵەیە خۆی بۆ کڕیاری کاتییە',
        type: SnackbarType.warning,
      );
      return;
    }

    Future<void> submitCustomerChange({bool allowRetry = true}) async {
      final currentOrder = _selectedOrder;
      if (currentOrder == null) return;

      final payload = {
        'customer_id': selectedCust.id,
        'warehouse_id': currentOrder.warehouseId,
        'status': currentOrder.status,
        'price_type': selectedCust.priceType?.toUpperCase() ?? _selectedPriceTier,
        'is_manual_price_type': false,
        'discount_type': currentOrder.discountType,
        'discount_percent': currentOrder.discountPercent,
        'discount_amount': currentOrder.discountAmount,
        'shared_key': currentOrder.sharedKey,
        'version': currentOrder.version,
        'notes': currentOrder.notes,
        'items': _orderCart.entries
            .where((e) => e.value > 0)
            .map((e) => {
                  'product_id': e.key,
                  'quantity': e.value,
                  'notes': _orderCartNotes[e.key],
                })
            .toList(),
      };

      try {
        final updated = await ref
            .read(orderActionsProvider)
            .updateOrder(currentOrder.id, payload);
        if (mounted) {
          _setActiveOrder(updated);
          AppSnackbar.show(
            context,
            message:
                'کڕیاری پسوڵەکە بە سەرکەوتوویی گۆڕدرا بۆ ${selectedCust.name}',
            type: SnackbarType.success,
          );
        }
      } catch (e) {
        if (allowRetry && _isConcurrencyConflictError(e)) {
          await ref
              .read(ordersListProvider.notifier)
              .refreshSingleOrder(currentOrder.id);
          final refreshed = ref
              .read(ordersListProvider)
              .asData
              ?.value
              .where((o) => o.id == currentOrder.id)
              .firstOrNull;
          if (refreshed != null && mounted) {
            _applyRemoteOrderSafely(
              refreshed,
              baseOrderOverride: currentOrder,
              mergePendingLocalChanges: true,
            );
            return submitCustomerChange(allowRetry: false);
          }
        }
        rethrow;
      }
    }

    try {
      await submitCustomerChange();
    } catch (e) {
      if (mounted) {
        AppSnackbar.show(
          context,
          message: 'هەڵە لە گۆڕینی کڕیار: $e',
          type: SnackbarType.error,
        );
      }
    }
  }

  String get _selectedOrderCustomerName {
    if (_selectedOrder == null) return '';
    if (_selectedOrder!.customerId == 0) return 'کڕیاری کاتی';
    if (_selectedOrder!.customer is Map &&
        _selectedOrder!.customer['name'] != null) {
      return _selectedOrder!.customer['name'].toString();
    }
    return 'کڕیار #${_selectedOrder!.customerId}';
  }

  bool get _isSelectedOrderTemporary {
    return _selectedOrder != null &&
        (_selectedOrder!.customerId == 0 ||
            _selectedOrderCustomerName.contains('کاتی'));
  }

  /// Distinct color palette for category frames
  Color _getCategoryColor(int? categoryId, int index, bool isDark) {
    const colors = [
      Color(0xFF2563EB), // Vibrant Blue
      Color(0xFF10B981), // Emerald Green
      Color(0xFF8B5CF6), // Purple
      Color(0xFFF59E0B), // Amber / Gold
      Color(0xFFEC4899), // Rose / Pink
      Color(0xFF06B6D4), // Cyan
      Color(0xFFEF4444), // Coral Red
      Color(0xFF6366F1), // Indigo
      Color(0xFF84CC16), // Lime Green
      Color(0xFFD97706), // Orange
      Color(0xFF14B8A6), // Teal
      Color(0xFFA855F7), // Light Purple
    ];
    if (categoryId == _outOfStockCategoryId) {
      return isDark ? const Color(0xFFEF4444) : const Color(0xFFDC2626);
    }
    if (categoryId == null || categoryId <= 0) {
      return isDark ? const Color(0xFF64748B) : const Color(0xFF94A3B8);
    }
    final colorIndex = (categoryId * 3 + index) % colors.length;
    return colors[colorIndex];
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final isDark = theme.brightness == Brightness.dark;
    final productsAsync = ref.watch(productsListProvider);
    final categoriesAsync = ref.watch(categoriesListProvider);
    final ordersAsync = ref.watch(ordersListProvider);
    final authUser = ref.watch(authProvider).user;
    ref.listen<AsyncValue<List<OrderModel>>>(ordersListProvider, (_, next) {
      final selectedOrder = _selectedOrder;
      final refreshedOrders = next.asData?.value;
      if (selectedOrder == null || refreshedOrders == null) return;

      final matchingOrder = refreshedOrders
          .where((order) => order.id == selectedOrder.id)
          .firstOrNull;
      if (matchingOrder != null) {
        _handleIncomingRemoteOrder(matchingOrder);
      } else if (!_isSavingBatch &&
          _debounceTimer == null &&
          next.hasValue &&
          !next.isLoading) {
        _setActiveOrder(null);
        if (mounted) {
          AppSnackbar.show(
            context,
            message: 'ئەم پسوڵەیە لە ئامێرێکی ترەوە سڕاوەتەوە',
            type: SnackbarType.info,
          );
        }
      }
    });
    ref.listen<AsyncValue<List<Customer>>>(customerListProvider, (_, next) {
      final selectedOrder = _selectedOrder;
      if (selectedOrder == null || selectedOrder.customerId <= 0) return;
      final customers = next.asData?.value;
      if (customers == null) return;
      final updatedCustomer = customers
          .where((c) => c.id == selectedOrder.customerId)
          .firstOrNull;
      if (updatedCustomer == null || !mounted) return;

      final existingCustMap = selectedOrder.customer is Map
          ? Map<String, dynamic>.from(selectedOrder.customer as Map)
          : <String, dynamic>{};
      final mergedCustMap = {
        ...existingCustMap,
        ...updatedCustomer.toJson(),
      };
      final newPriceTier = updatedCustomer.priceType?.toUpperCase();
      final resolvedTier =
          (!_isManualPriceTierOverride &&
              const ['N1', 'N2', 'N3'].contains(newPriceTier))
          ? newPriceTier!
          : _selectedPriceTier;

      final customerMetaChanged =
          existingCustMap['name']?.toString() != updatedCustomer.name ||
          existingCustMap['phone']?.toString() != updatedCustomer.phone ||
          existingCustMap['address']?.toString() != updatedCustomer.address ||
          existingCustMap['price_type']?.toString() != updatedCustomer.priceType ||
          existingCustMap['current_balance']?.toString() !=
              updatedCustomer.balance.toString() ||
          existingCustMap['permanent_discount']?.toString() !=
              updatedCustomer.permanentDiscount.toString();

      final specialChanged =
          updatedCustomer.specialPrices.length != _customerSpecialPrices.length ||
          updatedCustomer.specialPrices.entries.any(
            (e) => _customerSpecialPrices[e.key] != e.value,
          );

      if (!customerMetaChanged &&
          !specialChanged &&
          resolvedTier == _selectedPriceTier) {
        return;
      }

      setState(() {
        _selectedOrder = selectedOrder.copyWith(customer: mergedCustMap);
        _selectedPriceTier = resolvedTier;
        if (specialChanged) {
          _customerSpecialPrices = updatedCustomer.specialPrices.isNotEmpty
              ? Map<int, double>.from(updatedCustomer.specialPrices)
              : {};
        }
      });

      if (specialChanged && updatedCustomer.specialPrices.isEmpty) {
        ref
            .read(customerActionsProvider)
            .fetchSpecialPrices(updatedCustomer.id)
            .then((prices) {
              if (mounted && _selectedOrder?.customerId == updatedCustomer.id) {
                setState(() {
                  _customerSpecialPrices = prices;
                });
              }
            })
            .catchError((_) {});
      }
    });
    final myVanWarehouse = ref.watch(myAssignedVanWarehouseProvider);
    final warehouses =
        ref.watch(warehouseListProvider).asData?.value ??
        const <WarehouseModel>[];
    final salesWarehouseId =
        authUser?.warehouseId ?? myVanWarehouse?.id;
    final targetWarehouseId = _resolveTargetWarehouseId(
      orderWarehouseId: _selectedOrder?.warehouseId,
      myVanWarehouseId: myVanWarehouse?.id,
      userWarehouseId: authUser?.warehouseId,
      warehouses: warehouses,
    );

    // Show available orders in the selector, excluding delivered or cancelled orders.
    final allOrders = ordersAsync.asData?.value ?? [];
    final Map<int, OrderModel> orderMap = {};

    for (final o in allOrders) {
      if (o.id <= 0 || o.orderNumber.isEmpty) continue;
      final status = o.status.toUpperCase();
      final isUnavailable =
          status == OrderModel.statusDelivered ||
          status == OrderModel.statusCancelled;
      if (!isUnavailable) {
        orderMap[o.id] = o;
      }
    }

    // Keep the active order in sync with the latest list snapshot without inserting phantom orders
    if (_selectedOrder != null && _selectedOrder!.id > 0 && _selectedOrder!.orderNumber.isNotEmpty) {
      if (orderMap.containsKey(_selectedOrder!.id)) {
        final matching = orderMap[_selectedOrder!.id]!;
        if (!_isSavingBatch) {
          orderMap[_selectedOrder!.id] = matching;
        } else {
          orderMap[_selectedOrder!.id] = _selectedOrder!;
        }
      } else if (_isSavingBatch || !ordersAsync.hasValue) {
        final status = _selectedOrder!.status.toUpperCase();
        if (status != OrderModel.statusDelivered &&
            status != OrderModel.statusCancelled) {
          orderMap[_selectedOrder!.id] = _selectedOrder!;
        }
      }
    }

    final availableOrders = orderMap.values.toList();
    final allProducts = productsAsync.asData?.value ?? const <ProductModel>[];
    final categories =
        categoriesAsync.asData?.value ?? const <CategoryModel>[];
    final catalogData = _getCatalogViewData(
      allProducts: allProducts,
      categories: categories,
      targetWarehouseId: targetWarehouseId,
    );
    final categoryMap = catalogData.categoryMap;
    final variantsByParent = catalogData.variantsByParent;
    final displayableProducts = catalogData.displayableProducts;
    final groupedByCat = catalogData.groupedByCat;
    final sortedCatKeys = catalogData.sortedCatKeys;
    final categoryHasStockMap = catalogData.categoryHasStockMap;
    final availableStockByProductId = catalogData.availableStockByProductId;

    return Directionality(
      textDirection: TextDirection.ltr,
      child: Scaffold(
        backgroundColor: isDark
            ? const Color(0xFF13171F)
            : const Color(0xFFF4F6F9),
        body: SafeArea(
          child: Column(
            children: [
              // 1. TOP BAR (Matching image 8.png in LTR)
              _buildTopBar(context, availableOrders),

              // 2. 10-SECOND BATCH COUNTDOWN & PERSISTENT FAILURE BAR
              _buildSyncCountdownBanner(context),

              // 3. CATEGORY HEADER & MULTI-SELECT CHECKBOX FILTER BAR
              _buildCategoryBar(
                context,
                categories: categories,
                categoryMap: categoryMap,
                groupedByCat: groupedByCat,
                sortedCatKeys: sortedCatKeys,
                categoryHasStockMap: categoryHasStockMap,
              ),

              // 4. PRODUCT CARDS GRID (Grouped by Category & Collapsible like Dropdowns)
              Expanded(
                child: productsAsync.when(
                  loading: () =>
                      const Center(child: CircularProgressIndicator()),
                  error: (err, stack) => Center(
                    child: Text(
                      'هەڵە لە هێنانی کاڵاکان: $err',
                      style: AppTextStyles.bodyMedium,
                    ),
                  ),
                  data: (_) {
                    if (displayableProducts.isEmpty) {
                      return Center(
                        child: Column(
                          mainAxisAlignment: MainAxisAlignment.center,
                          children: [
                            Icon(
                              Icons.inventory_2_outlined,
                              size: 64,
                              color: theme.colorScheme.outlineVariant,
                            ),
                            const SizedBox(height: AppSpacing.md),
                            const Text(
                              'هیچ کاڵایەک نەدۆزرایەوە',
                              style: AppTextStyles.h3,
                            ),
                            if (_searchQuery.isNotEmpty)
                              TextButton(
                                onPressed: () {
                                  _searchController.clear();
                                },
                                child: const Text(
                                  'سڕینەوەی گەڕان',
                                  style: TextStyle(fontFamily: 'KJino'),
                                ),
                              ),
                          ],
                        ),
                      );
                    }

                    return LayoutBuilder(
                      builder: (context, constraints) {
                        final crossAxisCount = constraints.maxWidth < 600
                            ? 2
                            : constraints.maxWidth < 950
                            ? 3
                            : 4;

                        final dpr = MediaQuery.devicePixelRatioOf(context);
                        final cardWidth = ((constraints.maxWidth -
                                    44 -
                                    (crossAxisCount - 1) * 10) /
                                crossAxisCount)
                            .clamp(80.0, 600.0);
                        final imageCacheWidth =
                            (cardWidth * dpr).round().clamp(160, 800);

                        return ListView.builder(
                          padding: const EdgeInsets.only(top: 8, bottom: 24),
                          itemCount: sortedCatKeys.length,
                          itemBuilder: (context, catIndex) {
                            final catId = sortedCatKeys[catIndex];
                            final catKey = _categoryKey(catId);
                            final productsInGroup = groupedByCat[catId]!;
                            final totalCount = productsInGroup.length;
                            final catName = _getCategoryDisplayName(catId, categoryMap);
                            final frameColor = _getCategoryColor(catId, catIndex, isDark);
                            final isExpanded = _isCategoryExpanded(catId, categoryHasStockMap);
                            final hasStock = categoryHasStockMap[catKey] ?? true;
                            final double categoryOpacity = hasStock ? 1.0 : 0.75;
                            final int? rawLoadedCount = _categoryLoadedCounts[catKey];
                            final bool isLoadingCategory = isExpanded &&
                                rawLoadedCount != null &&
                                rawLoadedCount < totalCount;
                            final int visibleCount =
                                isLoadingCategory ? rawLoadedCount : totalCount;
                            final double loadProgress =
                                (isLoadingCategory && totalCount > 0)
                                    ? (visibleCount / totalCount).clamp(0.0, 1.0)
                                    : 1.0;

                            return RepaintBoundary(
                              child: Container(
                                margin: const EdgeInsets.symmetric(
                                  horizontal: 10,
                                  vertical: 8,
                                ),
                              decoration: BoxDecoration(
                                color: frameColor.withValues(
                                  alpha: (isDark ? 0.08 : 0.04) * categoryOpacity,
                                ),
                                borderRadius: BorderRadius.circular(16),
                                border: Border.all(
                                  color: frameColor.withValues(
                                    alpha: (isDark ? 0.85 : 0.75) * categoryOpacity,
                                  ),
                                  width: 2,
                                ),
                                boxShadow: [
                                  BoxShadow(
                                    color: frameColor.withValues(
                                      alpha: (isDark ? 0.18 : 0.1) * categoryOpacity,
                                    ),
                                    blurRadius: 10,
                                    offset: const Offset(0, 4),
                                  ),
                                ],
                              ),
                              child: ClipRRect(
                                borderRadius: BorderRadius.circular(14),
                                child: Column(
                                  crossAxisAlignment: CrossAxisAlignment.stretch,
                                  children: [
                                    // Collapsible Category Frame Header (dimmed to 75% when category has no stock)
                                    AnimatedOpacity(
                                      opacity: categoryOpacity,
                                      duration: const Duration(milliseconds: 200),
                                      child: Material(
                                        color: Colors.transparent,
                                        child: InkWell(
                                          onTap: () => _toggleCategoryExpanded(
                                            catId,
                                            categoryHasStockMap,
                                            totalCount,
                                          ),
                                          borderRadius: isExpanded
                                              ? const BorderRadius.vertical(
                                                  top: Radius.circular(14),
                                                )
                                              : BorderRadius.circular(14),
                                          child: Container(
                                            decoration: BoxDecoration(
                                              color: frameColor.withValues(
                                                alpha: isExpanded
                                                    ? (isDark ? 0.24 : 0.14)
                                                    : (isDark ? 0.16 : 0.09),
                                              ),
                                              border: isExpanded
                                                  ? Border(
                                                      bottom: BorderSide(
                                                        color: frameColor.withValues(
                                                          alpha: isDark ? 0.45 : 0.35,
                                                        ),
                                                        width: 1.5,
                                                      ),
                                                    )
                                                  : null,
                                            ),
                                            child: Stack(
                                              children: [
                                                if (isLoadingCategory)
                                                  Positioned.fill(
                                                    child: FractionallySizedBox(
                                                      alignment:
                                                          AlignmentDirectional.centerStart,
                                                      widthFactor: loadProgress,
                                                      child: Container(
                                                        color: frameColor.withValues(
                                                          alpha: isDark ? 0.38 : 0.28,
                                                        ),
                                                      ),
                                                    ),
                                                  ),
                                                Padding(
                                                  padding: const EdgeInsets.symmetric(
                                                    horizontal: 14,
                                                    vertical: 10,
                                                  ),
                                                  child: Row(
                                                    children: [
                                                      Container(
                                                        padding: const EdgeInsets.all(6),
                                                        decoration: BoxDecoration(
                                                          color: frameColor.withValues(alpha: 0.2),
                                                          shape: BoxShape.circle,
                                                        ),
                                                        child: isLoadingCategory
                                                            ? SizedBox(
                                                                width: 18,
                                                                height: 18,
                                                                child: CircularProgressIndicator(
                                                                  value: loadProgress,
                                                                  strokeWidth: 2.4,
                                                                  color: frameColor,
                                                                  backgroundColor: frameColor
                                                                      .withValues(alpha: 0.2),
                                                                ),
                                                              )
                                                            : Icon(
                                                                catId == _outOfStockCategoryId
                                                                    ? Icons.inventory_2_outlined
                                                                    : Icons.category_rounded,
                                                                size: 18,
                                                                color: frameColor,
                                                              ),
                                                      ),
                                                      const SizedBox(width: 10),
                                                      Expanded(
                                                        child: Text(
                                                          catName,
                                                          style: TextStyle(
                                                            fontFamily: 'KJino',
                                                            fontSize: 15,
                                                            fontWeight: FontWeight.bold,
                                                            color: isDark
                                                                ? Colors.white
                                                                : Colors.black87,
                                                          ),
                                                        ),
                                                      ),
                                                      Container(
                                                        padding: const EdgeInsets.symmetric(
                                                          horizontal: 10,
                                                          vertical: 4,
                                                        ),
                                                        decoration: BoxDecoration(
                                                          color: frameColor,
                                                          borderRadius: BorderRadius.circular(20),
                                                        ),
                                                        child: Text(
                                                          isLoadingCategory
                                                              ? '$visibleCount / $totalCount کاڵا'
                                                              : '$totalCount کاڵا',
                                                          style: const TextStyle(
                                                            fontFamily: 'KJino',
                                                            fontSize: 11,
                                                            fontWeight: FontWeight.bold,
                                                            color: Colors.white,
                                                          ),
                                                        ),
                                                      ),
                                                      const SizedBox(width: 8),
                                                      AnimatedRotation(
                                                        turns: isExpanded ? 0.5 : 0.0,
                                                        duration: const Duration(milliseconds: 220),
                                                        curve: Curves.easeInOut,
                                                        child: Icon(
                                                          Icons.keyboard_arrow_down_rounded,
                                                          size: 22,
                                                          color: isDark
                                                              ? Colors.white70
                                                              : Colors.black87,
                                                        ),
                                                      ),
                                                    ],
                                                  ),
                                                ),
                                                if (isLoadingCategory)
                                                  Positioned(
                                                    left: 0,
                                                    right: 0,
                                                    bottom: 0,
                                                    child: LinearProgressIndicator(
                                                      value: loadProgress,
                                                      minHeight: 3,
                                                      backgroundColor: Colors.transparent,
                                                      valueColor: AlwaysStoppedAnimation<Color>(
                                                        frameColor,
                                                      ),
                                                    ),
                                                  ),
                                              ],
                                            ),
                                          ),
                                        ),
                                      ),
                                    ),

                                    // Product Grid inside category frame (always 100% opacity)
                                    if (isExpanded)
                                      Padding(
                                        padding: const EdgeInsets.all(10),
                                        child: _buildCategoryProductGrid(
                                          context,
                                          productsInGroup: productsInGroup,
                                          visibleCount: visibleCount,
                                          crossAxisCount: crossAxisCount,
                                          variantsByParent: variantsByParent,
                                          authUser: authUser,
                                          salesWarehouseId: salesWarehouseId,
                                          availableStockByProductId:
                                              availableStockByProductId,
                                          imageCacheWidth: imageCacheWidth,
                                        ),
                                      ),
                                  ],
                                ),
                              ),
                              ),
                            );
                          },
                        );
                      },
                    );
                  },
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  /// Top Bar matching design in 8.png
  Future<void> _openSelectedOrder() async {
    final order = _selectedOrder;
    if (order == null) return;

    await context.push('/order/${order.id}');
    if (!mounted || _selectedOrder?.id != order.id) return;

    final updatedOrder = ref
        .read(ordersListProvider)
        .valueOrNull
        ?.where((current) => current.id == order.id)
        .firstOrNull;
    if (updatedOrder?.status.toUpperCase() == OrderModel.statusDelivered) {
      _setActiveOrder(null);
    }
  }

  Widget _buildTopBar(BuildContext context, List<OrderModel> availableOrders) {
    final theme = Theme.of(context);
    final isDark = theme.brightness == Brightness.dark;

    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
      decoration: BoxDecoration(
        color: isDark ? const Color(0xFF1E242E) : Colors.white,
        border: Border(
          bottom: BorderSide(
            color: isDark
                ? const Color(0xFF2E3846)
                : theme.dividerColor.withValues(alpha: 0.3),
            width: 1,
          ),
        ),
      ),
      child: Row(
        children: [
          // Open the selected order in its detail view
          Container(
            height: 38,
            width: 38,
            decoration: BoxDecoration(
              color: isDark ? const Color(0xFF2A3442) : Colors.grey.shade200,
              borderRadius: BorderRadius.circular(8),
            ),
            child: IconButton(
              padding: EdgeInsets.zero,
              icon: const Icon(Icons.receipt_long_rounded, size: 20),
              tooltip: 'کردنەوەی پسوڵە',
              onPressed: _selectedOrder == null ? null : _openSelectedOrder,
            ),
          ),
          const SizedBox(width: 6),

          // Price Tier Dropdown: ن١, ن٢, ن٣
          Container(
            height: 38,
            padding: const EdgeInsets.symmetric(horizontal: 8),
            decoration: BoxDecoration(
              color: isDark ? const Color(0xFF2A3442) : Colors.grey.shade200,
              borderRadius: BorderRadius.circular(8),
            ),
            child: DropdownButtonHideUnderline(
              child: DropdownButton<String>(
                value: const ['N1', 'N2', 'N3'].contains(_selectedPriceTier)
                    ? _selectedPriceTier
                    : 'N3',
                dropdownColor: isDark ? const Color(0xFF2A3442) : Colors.white,
                icon: const Icon(Icons.arrow_drop_down, size: 18),
                style: const TextStyle(
                  fontFamily: 'KJino',
                  fontWeight: FontWeight.bold,
                  fontSize: 13,
                ),
                items: const [
                  DropdownMenuItem(value: 'N1', child: Text('ن١')),
                  DropdownMenuItem(value: 'N2', child: Text('ن٢')),
                  DropdownMenuItem(value: 'N3', child: Text('ن٣')),
                ],
                onChanged: (newTier) {
                  if (newTier != null) {
                    setState(() {
                      _selectedPriceTier = newTier;
                      _isManualPriceTierOverride = true;
                    });

                    // ئەگەر پسوڵە هەڵبژێردرابێت، دەستبەجێ باکێند نوێ بکەرەوە بۆ ئەم جۆری نرخە تا هەموو کاڵاکانی پسوڵەکە بەو نرخە بن
                    if (_selectedOrder != null) {
                      _startOrRestart10SecondDebounce(
                        actionDesc: 'گۆڕینی جۆری نرخ بۆ ${_tierDisplayName(newTier)} بۆ $_selectedOrderCustomerName',
                      );
                    }
                  }
                },
              ),
            ),
          ),
          const SizedBox(width: 6),

          // Order Selection Menu (live-reactive even while open)
          Expanded(
            child: LayoutBuilder(
              builder: (context, constraints) {
                final selectedValidOrder =
                    (_selectedOrder != null &&
                            _selectedOrder!.id > 0 &&
                            availableOrders.any(
                              (o) => o.id == _selectedOrder!.id,
                            ))
                        ? availableOrders
                              .where((o) => o.id == _selectedOrder!.id)
                              .firstOrNull
                        : null;

                String orderLabel(OrderModel order) {
                  final custName =
                      (order.customer is Map &&
                          order.customer['name'] != null)
                      ? order.customer['name'].toString()
                      : (order.customerId == 0
                            ? 'کڕیاری کاتی (بێ ناو)'
                            : 'کڕیار #${order.customerId}');
                  return '\u202A${order.orderNumber}\u202C • $custName';
                }

                final displayOrders = availableOrders
                    .where((o) => o.id > 0 && o.orderNumber.isNotEmpty)
                    .toList();

                return MenuAnchor(
                  controller: _orderMenuController,
                  alignmentOffset: const Offset(0, 4),
                  style: MenuStyle(
                    backgroundColor: WidgetStatePropertyAll(
                      isDark ? const Color(0xFF2A3442) : Colors.white,
                    ),
                    minimumSize: WidgetStatePropertyAll(
                      Size(constraints.maxWidth, 0),
                    ),
                    maximumSize: WidgetStatePropertyAll(
                      Size(
                        constraints.maxWidth < 260
                            ? 260
                            : constraints.maxWidth,
                        360,
                      ),
                    ),
                    shape: WidgetStatePropertyAll(
                      RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(10),
                      ),
                    ),
                  ),
                  menuChildren: [
                    MenuItemButton(
                      onPressed: () {
                        _orderMenuController.close();
                        _setActiveOrder(null);
                      },
                      child: Text(
                        'هیچ پسوڵەیەک هەڵنەبژێردراوە',
                        style: TextStyle(
                          fontFamily: 'KJino',
                          fontSize: 12,
                          fontWeight: selectedValidOrder == null
                              ? FontWeight.bold
                              : FontWeight.normal,
                          color: selectedValidOrder == null
                              ? theme.colorScheme.primary
                              : null,
                        ),
                      ),
                    ),
                    ...displayOrders.map((order) {
                      final isSelected = selectedValidOrder?.id == order.id;
                      return MenuItemButton(
                        onPressed: () {
                          _orderMenuController.close();
                          _setActiveOrder(order);
                        },
                        child: Text(
                          orderLabel(order),
                          style: TextStyle(
                            fontFamily: 'KJino',
                            fontSize: 12,
                            fontWeight: FontWeight.bold,
                            color: isSelected
                                ? theme.colorScheme.primary
                                : null,
                          ),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                        ),
                      );
                    }),
                  ],
                  builder: (context, controller, child) {
                    return InkWell(
                      onTap: () {
                        if (controller.isOpen) {
                          controller.close();
                        } else {
                          controller.open();
                        }
                      },
                      borderRadius: BorderRadius.circular(8),
                      child: Container(
                        height: 38,
                        padding: const EdgeInsets.symmetric(horizontal: 8),
                        decoration: BoxDecoration(
                          color: isDark
                              ? const Color(0xFF2A3442)
                              : Colors.grey.shade200,
                          borderRadius: BorderRadius.circular(8),
                        ),
                        child: Row(
                          children: [
                            Expanded(
                              child: Text(
                                selectedValidOrder != null
                                    ? orderLabel(selectedValidOrder)
                                    : 'هیچ پسوڵەیەک هەڵنەبژێردراوە',
                                style: TextStyle(
                                  fontFamily: 'KJino',
                                  fontSize: 12,
                                  fontWeight: selectedValidOrder != null
                                      ? FontWeight.bold
                                      : FontWeight.w600,
                                  color: isDark ? Colors.white : Colors.black87,
                                ),
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                              ),
                            ),
                            const Icon(Icons.arrow_drop_down, size: 20),
                          ],
                        ),
                      ),
                    );
                  },
                );
              },
            ),
          ),
          const SizedBox(width: 6),

          // (+) Button next to dropdown for creating order
          Container(
            height: 38,
            width: 38,
            decoration: BoxDecoration(
              color: AppColors.success,
              borderRadius: BorderRadius.circular(8),
            ),
            child: IconButton(
              padding: EdgeInsets.zero,
              icon: const Icon(Icons.add, color: Colors.white, size: 22),
              tooltip: 'دروستکردنی پسوڵەی نوێ',
              onPressed: () => _showCreateOrderDialog(),
            ),
          ),
          const SizedBox(width: 6),

          // If current order is temporary, show quick convert icon
          if (_isSelectedOrderTemporary)
            Padding(
              padding: const EdgeInsets.only(right: 4),
              child: SizedBox(
                width: 34,
                height: 38,
                child: IconButton(
                  padding: EdgeInsets.zero,
                  constraints: const BoxConstraints(),
                  icon: const Icon(
                    Icons.person_pin_rounded,
                    color: Colors.amber,
                    size: 22,
                  ),
                  tooltip: 'گۆڕینی کڕیاری کاتی بۆ کڕیاری ڕاستەقینە',
                  onPressed: _changeOrderCustomer,
                ),
              ),
            ),

          // Logo image — tap to silently refresh only items that changed on the server
          Tooltip(
            message: 'نوێکردنەوەی گۆڕانکارییەکان',
            child: Material(
              color: Colors.transparent,
              child: InkWell(
                onTap: _isManualRefreshing ? null : _refreshChangedDataOnly,
                borderRadius: BorderRadius.circular(8),
                child: Padding(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 2,
                    vertical: 1,
                  ),
                  child: SizedBox(
                    width: 36,
                    height: 36,
                    child: Stack(
                      alignment: Alignment.center,
                      children: [
                        AnimatedOpacity(
                          opacity: _isManualRefreshing ? 0.35 : 1.0,
                          duration: const Duration(milliseconds: 180),
                          child: Image.asset(
                            'assets/images/1.png',
                            width: 36,
                            height: 36,
                            fit: BoxFit.contain,
                            errorBuilder: (context, error, stackTrace) {
                              return Icon(
                                Icons.apartment_rounded,
                                size: 24,
                                color: isDark
                                    ? Colors.white70
                                    : Colors.blueGrey.shade700,
                              );
                            },
                          ),
                        ),
                        if (_isManualRefreshing)
                          const SizedBox(
                            width: 18,
                            height: 18,
                            child: CircularProgressIndicator(strokeWidth: 2.2),
                          ),
                      ],
                    ),
                  ),
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }

  bool _sameSpecialPrices(Map<int, double> a, Map<int, double> b) {
    if (a.length != b.length) return false;
    for (final entry in a.entries) {
      if (b[entry.key] != entry.value) return false;
    }
    return true;
  }

  Future<void> _refreshChangedDataOnly() async {
    if (_isManualRefreshing) return;

    final now = DateTime.now();
    if (_manualRefreshCooldownUntil != null &&
        now.isBefore(_manualRefreshCooldownUntil!)) {
      final waitSec = _manualRefreshCooldownUntil!
          .difference(now)
          .inSeconds
          .clamp(1, 60);
      AppSnackbar.show(
        context,
        message:
            'تکایە $waitSec چرکە چاوەڕێ بکە پێش دووبارە نوێکردنەوەی داتاکان.',
        type: SnackbarType.info,
      );
      return;
    }

    if (_lastManualRefreshAt != null &&
        now.difference(_lastManualRefreshAt!) < _manualRefreshMinInterval) {
      AppSnackbar.show(
        context,
        message: 'داتاکان تازە نوێکراونەتەوە',
        type: SnackbarType.info,
      );
      return;
    }

    _lastManualRefreshAt = now;
    setState(() {
      _isManualRefreshing = true;
    });

    final prevProducts = ref.read(productsListProvider).valueOrNull;
    final prevCategories = ref.read(categoriesListProvider).valueOrNull;
    final prevOrders = ref.read(ordersListProvider).valueOrNull;
    final prevCustomers = ref
        .read(
          filteredCustomerListProvider(defaultCustomerDirectoryFilters),
        )
        .valueOrNull
        ?.data;
    final prevWarehouses = ref.read(warehouseListProvider).valueOrNull;
    final activeOrder = _selectedOrder;
    final prevSpecialPrices = Map<int, double>.from(_customerSpecialPrices);
    final role = ref.read(authProvider).user?.role.toLowerCase() ?? '';

    try {
      bool specialPricesChanged = false;

      // Wave 1: core catalog & orders data
      await Future.wait([
        ref
            .read(productsListProvider.notifier)
            .refreshProductsSilently(rethrowOnError: true),
        ref
            .read(categoriesListProvider.notifier)
            .refreshSilently(rethrowOnError: true),
        ref
            .read(ordersListProvider.notifier)
            .refreshSilently(rethrowOnError: true),
      ]);
      if (!mounted) return;

      // Wave 2: supporting data staggered slightly to prevent request bursts / HTTP 429
      final secondaryFutures = <Future<void>>[
        ref.read(warehouseListProvider.notifier).refreshSilently(),
      ];

      if (role == 'admin' || role == 'owner' || role == 'salesman') {
        secondaryFutures.add(
          ref
              .read(
                filteredCustomerListProvider(
                  defaultCustomerDirectoryFilters,
                ).notifier,
              )
              .refreshSilently(),
        );
      }

      if (activeOrder != null && activeOrder.id > 0) {
        if (activeOrder.status.toUpperCase() == OrderModel.statusDraft) {
          secondaryFutures.add(
            ref
                .read(ordersListProvider.notifier)
                .refreshSingleOrder(activeOrder.id),
          );
        }
        if (activeOrder.customerId > 0) {
          secondaryFutures.add(
            ref
                .read(customerActionsProvider)
                .fetchSpecialPrices(activeOrder.customerId)
                .then((prices) {
                  if (!mounted || _selectedOrder?.id != activeOrder.id) return;
                  if (!_sameSpecialPrices(_customerSpecialPrices, prices)) {
                    specialPricesChanged = true;
                    setState(() {
                      _customerSpecialPrices = prices;
                    });
                  }
                })
                .catchError((_) {}),
          );
        }
      }

      await Future.wait(secondaryFutures);
      if (!mounted) return;

      final nextProducts = ref.read(productsListProvider).valueOrNull;
      final nextCategories = ref.read(categoriesListProvider).valueOrNull;
      final nextOrders = ref.read(ordersListProvider).valueOrNull;
      final nextCustomers = ref
          .read(
            filteredCustomerListProvider(defaultCustomerDirectoryFilters),
          )
          .valueOrNull
          ?.data;
      final nextWarehouses = ref.read(warehouseListProvider).valueOrNull;

      final hasChanges =
          !identical(prevProducts, nextProducts) ||
          !identical(prevCategories, nextCategories) ||
          !identical(prevOrders, nextOrders) ||
          !identical(prevCustomers, nextCustomers) ||
          !identical(prevWarehouses, nextWarehouses) ||
          specialPricesChanged ||
          !_sameSpecialPrices(prevSpecialPrices, _customerSpecialPrices);

      AppSnackbar.show(
        context,
        message: hasChanges
            ? 'گۆڕانکارییەکان بەبێ ڕیلۆد نوێکرانەوە'
            : 'هیچ گۆڕانکارییەک نییە، هەموو داتاکان نوێن',
        type: hasChanges ? SnackbarType.success : SnackbarType.info,
      );
    } catch (e) {
      final isRateLimited = ApiClient.isRateLimitError(e);
      if (isRateLimited) {
        _manualRefreshCooldownUntil = DateTime.now().add(
          const Duration(seconds: 10),
        );
      }
      if (mounted) {
        AppSnackbar.show(
          context,
          message: isRateLimited
              ? ApiClient.rateLimitMessage
              : 'نەتوانرا گۆڕانکارییەکان بپشکنرێن: ${e.toString().replaceAll('Exception:', '').trim()}',
          type: SnackbarType.warning,
        );
      }
    } finally {
      if (mounted) {
        setState(() {
          _isManualRefreshing = false;
        });
      }
    }
  }

  /// 10-Second Countdown & Sync Status Banner
  Widget _buildSyncCountdownBanner(BuildContext context) {
    const double bannerHeight = 36.0;

    if (_lastFailedBatch != null) {
      return Container(
        height: bannerHeight,
        color: AppColors.danger.withValues(alpha: 0.15),
        padding: const EdgeInsets.symmetric(horizontal: 12),
        alignment: Alignment.center,
        child: Row(
          children: [
            const Icon(
              Icons.warning_amber_rounded,
              color: AppColors.danger,
              size: 18,
            ),
            const SizedBox(width: 8),
            Expanded(
              child: Text(
                'فەشەل لە پاشەکەوتکردنی کاڵاکان بۆ ${_lastFailedBatch!['customerName']}',
                style: const TextStyle(
                  fontFamily: 'KJino',
                  fontWeight: FontWeight.bold,
                  fontSize: 11,
                  color: AppColors.danger,
                ),
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
              ),
            ),
            TextButton(
              style: TextButton.styleFrom(
                foregroundColor: AppColors.danger,
                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
                minimumSize: Size.zero,
                tapTargetSize: MaterialTapTargetSize.shrinkWrap,
              ),
              onPressed: _showFailedActionPersistentDialog,
              child: const Text(
                'چارەسەرکردن',
                style: TextStyle(
                  fontFamily: 'KJino',
                  fontWeight: FontWeight.bold,
                  fontSize: 11,
                ),
              ),
            ),
          ],
        ),
      );
    }

    return const SizedBox.shrink();
  }

  int _categoryKey(int? categoryId) {
    if (categoryId == _outOfStockCategoryId) return _outOfStockCategoryId;
    return (categoryId != null && categoryId > 0) ? categoryId : -1;
  }

  String _getCategoryDisplayName(
    int? categoryId,
    Map<int, String> categoryMap,
  ) {
    if (categoryId == _outOfStockCategoryId) return _outOfStockCategoryName;
    if (categoryId != null && categoryMap.containsKey(categoryId)) {
      return categoryMap[categoryId]!;
    }
    return 'بێ جۆر';
  }

  _CatalogViewData _getCatalogViewData({
    required List<ProductModel> allProducts,
    required List<CategoryModel> categories,
    required int targetWarehouseId,
  }) {
    final selectedOrder = _selectedOrder;
    final selectedOrderId = selectedOrder?.id;
    final selectedOrderItems = selectedOrder?.items;
    final selectedOrderItemsLength = selectedOrderItems?.length ?? 0;

    final cached = _cachedCatalogData;
    if (cached != null &&
        identical(_cachedProducts, allProducts) &&
        identical(_cachedCategories, categories) &&
        _cachedSearchQuery == _searchQuery &&
        _cachedTargetWarehouseId == targetWarehouseId &&
        _cachedOrderId == selectedOrderId &&
        identical(_cachedOrderItems, selectedOrderItems) &&
        _cachedOrderItemsLength == selectedOrderItemsLength) {
      return cached;
    }

    final categoryMap = {for (final c in categories) c.id: c.name};

    // Precompute saved quantities in the active order once (O(I) instead of O(P*I))
    final Map<int, double> savedQtyByProductId = {};
    if (selectedOrderItems != null) {
      for (final item in selectedOrderItems) {
        savedQtyByProductId.putIfAbsent(item.productId, () => item.quantity);
      }
    }

    // Group active variants and compute available stock once per active product
    final Map<int, List<ProductModel>> variantsByParent = {};
    final Map<int, double> availableStockByProductId = {};
    for (final p in allProducts) {
      if (!p.isActive) continue;
      availableStockByProductId[p.id] =
          p.getStockForWarehouse(targetWarehouseId) +
          (savedQtyByProductId[p.id] ?? 0.0);
      if (p.parentId != null) {
        variantsByParent.putIfAbsent(p.parentId!, () => []).add(p);
      }
    }
    for (final list in variantsByParent.values) {
      list.sort((a, b) => a.id.compareTo(b.id));
    }

    // Active top-level products matching search query (including child variant match)
    final displayableProducts = allProducts.where((p) {
      if (!p.isActive || p.isVariant) return false;
      final children = p.isParent
          ? (variantsByParent[p.id] ?? const <ProductModel>[])
          : const <ProductModel>[];
      if (p.isParent && children.isEmpty) return false;

      if (_searchQuery.isNotEmpty) {
        bool matchesItem(ProductModel item) {
          return item.name.toLowerCase().contains(_searchQuery) ||
              (item.variantName != null &&
                  item.variantName!.toLowerCase().contains(_searchQuery)) ||
              item.barcode.toLowerCase().contains(_searchQuery) ||
              (item.sku ?? '').toLowerCase().contains(_searchQuery);
        }

        return matchesItem(p) || children.any(matchesItem);
      }
      return true;
    }).toList();

    bool hasAvailableStock(ProductModel product) {
      if (product.isParent) {
        final variants = variantsByParent[product.id] ?? const <ProductModel>[];
        return variants.any((v) => (availableStockByProductId[v.id] ?? 0.0) > 0);
      }
      return (availableStockByProductId[product.id] ?? 0.0) > 0;
    }

    // Group available products by Category ID, and unavailable products into the bottom category
    final Map<int?, List<ProductModel>> groupedByCat = {};
    final Map<int, bool> categoryHasStockMap = {};
    for (final p in displayableProducts) {
      final bool isAvailable = hasAvailableStock(p);
      final normalizedCatId = !isAvailable
          ? _outOfStockCategoryId
          : (p.categoryId != null &&
                  p.categoryId! > 0 &&
                  (categories.isEmpty || categoryMap.containsKey(p.categoryId)))
              ? p.categoryId
              : null;
      groupedByCat.putIfAbsent(normalizedCatId, () => []).add(p);
      final int catKey = _categoryKey(normalizedCatId);
      if (normalizedCatId != _outOfStockCategoryId && isAvailable) {
        categoryHasStockMap[catKey] = true;
      } else {
        categoryHasStockMap.putIfAbsent(catKey, () => false);
      }
    }

    // Sort items within each category alphabetically by Product Name (ناوی کاڵا)
    for (final catId in groupedByCat.keys) {
      groupedByCat[catId]!.sort(
        (a, b) => a.name.toLowerCase().compareTo(b.name.toLowerCase()),
      );
    }

    // Sort category groups by category name (uncategorized near bottom, out-of-stock always last)
    final sortedCatKeys = groupedByCat.keys.toList()
      ..sort((a, b) {
        if (a == b) return 0;
        if (a == _outOfStockCategoryId) return 1;
        if (b == _outOfStockCategoryId) return -1;
        if (a == null || a <= 0) return 1;
        if (b == null || b <= 0) return -1;
        final nameA = categoryMap[a] ?? '';
        final nameB = categoryMap[b] ?? '';
        return nameA.compareTo(nameB);
      });

    final result = _CatalogViewData(
      categoryMap: categoryMap,
      variantsByParent: variantsByParent,
      displayableProducts: displayableProducts,
      groupedByCat: groupedByCat,
      sortedCatKeys: sortedCatKeys,
      categoryHasStockMap: categoryHasStockMap,
      availableStockByProductId: availableStockByProductId,
    );

    _cachedCatalogData = result;
    _cachedProducts = allProducts;
    _cachedCategories = categories;
    _cachedSearchQuery = _searchQuery;
    _cachedTargetWarehouseId = targetWarehouseId;
    _cachedOrderId = selectedOrderId;
    _cachedOrderItems = selectedOrderItems;
    _cachedOrderItemsLength = selectedOrderItemsLength;
    return result;
  }

  bool _isCategoryExpanded(
    int? categoryId,
    Map<int, bool> categoryHasStockMap,
  ) {
    final key = _categoryKey(categoryId);
    return _categoryExpandedOverrides[key] ?? (categoryHasStockMap[key] ?? true);
  }

  void _cancelCategoryProgressiveLoad(int key) {
    _categoryLoadTimers.remove(key)?.cancel();
    _categoryLoadedCounts.remove(key);
  }

  void _cancelAllCategoryProgressiveLoads() {
    for (final timer in _categoryLoadTimers.values) {
      timer.cancel();
    }
    _categoryLoadTimers.clear();
    _categoryLoadedCounts.clear();
  }

  void _startCategoryProgressiveLoad(int key, int totalCount) {
    _cancelCategoryProgressiveLoad(key);
    if (totalCount <= _progressiveBatchSize) return;

    _categoryLoadedCounts[key] = _progressiveBatchSize;
    _categoryLoadTimers[key] = Timer.periodic(_progressiveStepDelay, (timer) {
      if (!mounted) {
        timer.cancel();
        _categoryLoadTimers.remove(key);
        return;
      }
      final current = _categoryLoadedCounts[key];
      if (current == null) {
        timer.cancel();
        _categoryLoadTimers.remove(key);
        return;
      }
      final next = current + _progressiveBatchSize;
      setState(() {
        if (next >= totalCount) {
          timer.cancel();
          _categoryLoadTimers.remove(key);
          _categoryLoadedCounts.remove(key);
        } else {
          _categoryLoadedCounts[key] = next;
        }
      });
    });
  }

  void _toggleCategoryExpanded(
    int? categoryId,
    Map<int, bool> categoryHasStockMap,
    int totalItems,
  ) {
    final key = _categoryKey(categoryId);
    final currentExpanded = _isCategoryExpanded(categoryId, categoryHasStockMap);
    final nextExpanded = !currentExpanded;
    setState(() {
      _categoryExpandedOverrides[key] = nextExpanded;
      if (nextExpanded) {
        _startCategoryProgressiveLoad(key, totalItems);
      } else {
        _cancelCategoryProgressiveLoad(key);
      }
    });
  }

  /// Category Header & Multi-Select Checkbox Filters (excluding empty categories)
  Widget _buildCategoryBar(
    BuildContext context, {
    required List<CategoryModel> categories,
    required Map<int, String> categoryMap,
    required Map<int?, List<ProductModel>> groupedByCat,
    required List<int?> sortedCatKeys,
    required Map<int, bool> categoryHasStockMap,
  }) {
    final theme = Theme.of(context);
    final isDark = theme.brightness == Brightness.dark;

    // Only include categories that have at least one product
    final nonEmptyCategories = categories
        .where((cat) => (groupedByCat[cat.id]?.isNotEmpty ?? false))
        .toList();
    final bool hasUncategorized = groupedByCat[null]?.isNotEmpty ?? false;
    final bool hasOutOfStock =
        groupedByCat[_outOfStockCategoryId]?.isNotEmpty ?? false;

    final visibleCategoryKeys = sortedCatKeys.map(_categoryKey).toList();
    final bool allChecked = visibleCategoryKeys.isNotEmpty &&
        visibleCategoryKeys.every(
          (k) => _categoryExpandedOverrides[k] ?? (categoryHasStockMap[k] ?? true),
        );
    final int checkedCatCount = visibleCategoryKeys
        .where(
          (k) => _categoryExpandedOverrides[k] ?? (categoryHasStockMap[k] ?? true),
        )
        .length;

    int itemCount = 0;
    for (final catId in sortedCatKeys) {
      if (_isCategoryExpanded(catId, categoryHasStockMap)) {
        itemCount += groupedByCat[catId]?.length ?? 0;
      }
    }

    String currentCategoryName = 'هەموو کاڵاکان';
    if (sortedCatKeys.isNotEmpty && !allChecked) {
      if (checkedCatCount == 0) {
        currentCategoryName = 'هیچ کاتیگۆریەک دیاری نەکراوە';
      } else if (checkedCatCount == 1) {
        final activeCatId = sortedCatKeys.firstWhere(
          (catId) => _isCategoryExpanded(catId, categoryHasStockMap),
          orElse: () => null,
        );
        currentCategoryName = _getCategoryDisplayName(activeCatId, categoryMap);
      } else {
        currentCategoryName = '$checkedCatCount کاتیگۆری دیاریکراو';
      }
    }

    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
      decoration: BoxDecoration(
        color: isDark ? const Color(0xFF19202B) : Colors.grey.shade100,
      ),
      child: Column(
        children: [
          Row(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            children: [
              if (_isSavingBatch)
                Tooltip(
                  message: 'پاشەکەوتکردن بە یەک کۆنێکشن لە داتابەیس...',
                  child: Container(
                    width: 54,
                    height: 24,
                    alignment: Alignment.center,
                    decoration: BoxDecoration(
                      color: AppColors.primary.withValues(alpha: 0.15),
                      borderRadius: BorderRadius.circular(8),
                    ),
                    child: const SizedBox(
                      width: 16,
                      height: 16,
                      child: CircularProgressIndicator(
                        strokeWidth: 2,
                        color: AppColors.primary,
                      ),
                    ),
                  ),
                )
              else
                Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 8,
                    vertical: 2,
                  ),
                  decoration: BoxDecoration(
                    color: theme.colorScheme.primary.withValues(alpha: 0.15),
                    borderRadius: BorderRadius.circular(8),
                  ),
                  child: Text(
                    'item $itemCount',
                    style: TextStyle(
                      fontFamily: 'KJino',
                      fontWeight: FontWeight.bold,
                      fontSize: 12,
                      color: theme.colorScheme.primary,
                    ),
                  ),
                ),
              if (_secondsRemaining > 0 &&
                  _lastFailedBatch == null &&
                  !_isSavingBatch)
                Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    const Icon(
                      Icons.timer_outlined,
                      size: 16,
                      color: Colors.blue,
                    ),
                    const SizedBox(width: 4),
                    Text(
                      '$_secondsRemaining چرکە',
                      style: const TextStyle(
                        fontFamily: 'KJino',
                        fontWeight: FontWeight.w600,
                        fontSize: 11,
                        color: Colors.blue,
                      ),
                    ),
                    const SizedBox(width: 6),
                    InkWell(
                      onTap: _saveImmediately,
                      borderRadius: BorderRadius.circular(6),
                      child: Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 8,
                          vertical: 4,
                        ),
                        decoration: BoxDecoration(
                          color: Colors.blue,
                          borderRadius: BorderRadius.circular(6),
                        ),
                        child: const Text(
                          'ئێستا پاشەکەوت بکە',
                          style: TextStyle(
                            fontFamily: 'KJino',
                            fontWeight: FontWeight.bold,
                            fontSize: 11,
                            color: Colors.white,
                          ),
                        ),
                      ),
                    ),
                  ],
                )
              else
                Flexible(
                  child: Text(
                    currentCategoryName,
                    style: AppTextStyles.h3.copyWith(
                      fontSize: 16,
                      color: isDark ? Colors.white : Colors.black87,
                    ),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
            ],
          ),
          const SizedBox(height: 6),

          // Horizontal category checkbox filters (non-empty categories only)
          SizedBox(
            height: 34,
            child: ListView(
              scrollDirection: Axis.horizontal,
              children: [
                if (visibleCategoryKeys.isNotEmpty)
                  _buildCategoryCheckboxChip(
                    context,
                    label: 'هەموو',
                    isChecked: allChecked,
                    onTap: () {
                      setState(() {
                        final targetValue = !allChecked;
                        if (targetValue) {
                          for (final catId in sortedCatKeys) {
                            final k = _categoryKey(catId);
                            final wasExpanded =
                                _isCategoryExpanded(catId, categoryHasStockMap);
                            _categoryExpandedOverrides[k] = true;
                            if (!wasExpanded) {
                              _startCategoryProgressiveLoad(
                                k,
                                groupedByCat[catId]?.length ?? 0,
                              );
                            }
                          }
                        } else {
                          for (final k in visibleCategoryKeys) {
                            _categoryExpandedOverrides[k] = false;
                          }
                          _cancelAllCategoryProgressiveLoads();
                        }
                      });
                    },
                  ),
                ...nonEmptyCategories.map((cat) {
                  return _buildCategoryCheckboxChip(
                    context,
                    label: cat.name,
                    isChecked: _isCategoryExpanded(cat.id, categoryHasStockMap),
                    onTap: () => _toggleCategoryExpanded(
                      cat.id,
                      categoryHasStockMap,
                      groupedByCat[cat.id]?.length ?? 0,
                    ),
                  );
                }),
                if (hasUncategorized)
                  _buildCategoryCheckboxChip(
                    context,
                    label: 'بێ جۆر',
                    isChecked: _isCategoryExpanded(null, categoryHasStockMap),
                    onTap: () => _toggleCategoryExpanded(
                      null,
                      categoryHasStockMap,
                      groupedByCat[null]?.length ?? 0,
                    ),
                  ),
                if (hasOutOfStock)
                  _buildCategoryCheckboxChip(
                    context,
                    label: _outOfStockCategoryName,
                    isChecked: _isCategoryExpanded(
                      _outOfStockCategoryId,
                      categoryHasStockMap,
                    ),
                    onTap: () => _toggleCategoryExpanded(
                      _outOfStockCategoryId,
                      categoryHasStockMap,
                      groupedByCat[_outOfStockCategoryId]?.length ?? 0,
                    ),
                  ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildCategoryCheckboxChip(
    BuildContext context, {
    required String label,
    required bool isChecked,
    required VoidCallback onTap,
  }) {
    final isDark = Theme.of(context).brightness == Brightness.dark;

    return Padding(
      padding: const EdgeInsets.only(left: 6),
      child: Material(
        color: Colors.transparent,
        child: InkWell(
          onTap: onTap,
          borderRadius: BorderRadius.circular(18),
          child: AnimatedContainer(
            duration: const Duration(milliseconds: 180),
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
            decoration: BoxDecoration(
              color: isChecked
                  ? AppColors.primary
                  : (isDark ? const Color(0xFF242C38) : Colors.white),
              borderRadius: BorderRadius.circular(18),
              border: Border.all(
                color: isChecked
                    ? AppColors.primary
                    : (isDark ? const Color(0xFF3A4659) : Colors.grey.shade300),
                width: 1.2,
              ),
            ),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                AnimatedContainer(
                  duration: const Duration(milliseconds: 180),
                  width: 16,
                  height: 16,
                  decoration: BoxDecoration(
                    color: isChecked ? Colors.white : Colors.transparent,
                    borderRadius: BorderRadius.circular(4),
                    border: Border.all(
                      color: isChecked
                          ? Colors.white
                          : (isDark ? Colors.white54 : Colors.grey.shade500),
                      width: 1.5,
                    ),
                  ),
                  child: isChecked
                      ? const Icon(
                          Icons.check_rounded,
                          size: 13,
                          color: AppColors.primary,
                        )
                      : null,
                ),
                const SizedBox(width: 6),
                Text(
                  label,
                  style: TextStyle(
                    fontFamily: 'KJino',
                    fontSize: 11,
                    fontWeight: isChecked ? FontWeight.bold : FontWeight.w500,
                    color: isChecked
                        ? Colors.white
                        : (isDark ? Colors.white70 : Colors.black87),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildCategoryProductGrid(
    BuildContext context, {
    required List<ProductModel> productsInGroup,
    required int visibleCount,
    required int crossAxisCount,
    required Map<int, List<ProductModel>> variantsByParent,
    required dynamic authUser,
    required int? salesWarehouseId,
    required Map<int, double> availableStockByProductId,
    required int imageCacheWidth,
  }) {
    final int rowCount = (visibleCount + crossAxisCount - 1) ~/ crossAxisCount;
    final List<Widget> rows = [];

    for (int rowIndex = 0; rowIndex < rowCount; rowIndex++) {
      if (rowIndex > 0) {
        rows.add(const SizedBox(height: 10));
      }
      final List<Widget> rowChildren = [];
      for (int colIndex = 0; colIndex < crossAxisCount; colIndex++) {
        if (colIndex > 0) {
          rowChildren.add(const SizedBox(width: 10));
        }
        final int itemIndex = rowIndex * crossAxisCount + colIndex;
        if (itemIndex >= visibleCount) {
          rowChildren.add(const Expanded(child: SizedBox.shrink()));
          continue;
        }
        final product = productsInGroup[itemIndex];
        final variants = product.isParent
            ? (variantsByParent[product.id] ?? const <ProductModel>[])
            : const <ProductModel>[];
        final qtyInCart = product.isParent
            ? variants.fold<double>(
                0.0,
                (sum, v) => sum + (_orderCart[v.id] ?? 0.0),
              )
            : (_orderCart[product.id] ?? 0.0);

        rowChildren.add(
          Expanded(
            child: AspectRatio(
              aspectRatio: 0.68,
              child: _buildProductCard(
                context,
                key: ValueKey(product.id),
                product: product,
                variants: variants,
                quantity: qtyInCart,
                user: authUser,
                warehouseId: salesWarehouseId,
                availableStockByProductId: availableStockByProductId,
                imageCacheWidth: imageCacheWidth,
              ),
            ),
          ),
        );
      }
      rows.add(
        Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: rowChildren,
        ),
      );
    }

    return Column(children: rows);
  }

  /// Product Card matching image 8.png
  Widget _buildProductCard(
    BuildContext context, {
    required Key key,
    required ProductModel product,
    List<ProductModel> variants = const [],
    required double quantity,
    required dynamic user,
    required int? warehouseId,
    required Map<int, double> availableStockByProductId,
    required int imageCacheWidth,
  }) {
    final theme = Theme.of(context);
    final isDark = theme.brightness == Brightness.dark;
    final bool isParentCard = product.isParent && variants.isNotEmpty;

    double unitPrice = _getProductPrice(product);
    double? minVariantPrice;
    double? maxVariantPrice;
    if (isParentCard) {
      final prices = variants.map(_getProductPrice).toList();
      prices.sort();
      minVariantPrice = prices.first;
      maxVariantPrice = prices.last;
      unitPrice = minVariantPrice;
    }

    // Stock calculation using precomputed per-product stock snapshot
    final double totalAvailable = isParentCard
        ? variants.fold<double>(
            0.0,
            (s, v) => s + (availableStockByProductId[v.id] ?? 0.0),
          )
        : (availableStockByProductId[product.id] ?? 0.0);
    final double remainingStock = isParentCard
        ? variants.fold<double>(0.0, (s, v) {
            final rem =
                (availableStockByProductId[v.id] ?? 0.0) -
                (_orderCart[v.id] ?? 0.0);
            return s + (rem < 0 ? 0.0 : rem);
          })
        : ((totalAvailable - quantity) < 0 ? 0.0 : (totalAvailable - quantity));
    final bool isOutOfStock = totalAvailable <= 0;
    final bool isLimitReached = remainingStock <= 0;
    final bool canIncrement = remainingStock > 0;
    final bool canDecrement = quantity > 0;
    final bool isInSelectedOrder = _selectedOrder != null && quantity > 0;

    final bool isStockDepleted = isOutOfStock || isLimitReached;

    final Color borderColor = isStockDepleted
        ? (isDark ? const Color(0xFFFE3F30) : const Color(0xFFE53935))
        : (isInSelectedOrder
            ? (isDark ? const Color(0xFF00E676) : const Color(0xFF10B981))
            : (quantity > 0
                ? AppColors.primary
                : (isDark ? const Color(0xFF333E4F) : Colors.grey.shade300)));

    final double borderWidth = (isStockDepleted || isInSelectedOrder)
        ? 2.5
        : (quantity > 0 ? 1.5 : 1.0);

    return RepaintBoundary(
      key: key,
      child: Container(
        decoration: BoxDecoration(
        color: isDark ? const Color(0xFF242C38) : Colors.white,
        borderRadius: BorderRadius.circular(16),
        border: Border.all(
          color: borderColor,
          width: borderWidth,
        ),
        boxShadow: [
          if (isStockDepleted)
            BoxShadow(
              color: (isDark ? const Color(0xFFFE3F30) : const Color(0xFFE53935))
                  .withValues(alpha: 0.25),
              blurRadius: 6,
              offset: const Offset(0, 2),
            )
          else if (isInSelectedOrder)
            BoxShadow(
              color: (isDark ? const Color(0xFF00E676) : const Color(0xFF10B981))
                  .withValues(alpha: 0.25),
              blurRadius: 6,
              offset: const Offset(0, 2),
            )
          else
            BoxShadow(
              color: Colors.black.withValues(alpha: 0.05),
              blurRadius: 4,
              offset: const Offset(0, 2),
            ),
        ],
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
            // 1. PRODUCT IMAGE
            Expanded(
              child: ClipRRect(
                borderRadius: const BorderRadius.vertical(
                  top: Radius.circular(15),
                ),
                child: Stack(
                  fit: StackFit.expand,
                  children: [
                    (product.imagePath != null &&
                            product.imagePath!.trim().isNotEmpty)
                        ? MouseRegion(
                            cursor: SystemMouseCursors.click,
                            child: GestureDetector(
                              behavior: HitTestBehavior.opaque,
                              onTap: () => _showProductImageFullScreen(
                                context,
                                product,
                              ),
                              child: CachedNetworkImage(
                                imageUrl: product.imagePath!,
                                fit: BoxFit.cover,
                                memCacheWidth: imageCacheWidth,
                                useOldImageOnUrlChange: true,
                                fadeInDuration: const Duration(milliseconds: 120),
                                placeholder: (context, url) =>
                                    _buildPlaceholderImage(),
                                errorWidget: (context, url, error) =>
                                    _buildPlaceholderImage(),
                              ),
                            ),
                          )
                        : _buildPlaceholderImage(),

                    // In-order badge at top-left
                    if (isInSelectedOrder)
                      Positioned(
                        top: 6,
                        left: 6,
                        child: Container(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 6,
                            vertical: 2,
                          ),
                          decoration: BoxDecoration(
                            color: (isDark
                                    ? const Color(0xFF00E676)
                                    : const Color(0xFF0A9C6E))
                                .withValues(alpha: 0.9),
                            borderRadius: BorderRadius.circular(6),
                          ),
                          child: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Icon(
                                Icons.check_circle_rounded,
                                size: 12,
                                color: isDark ? Colors.black : Colors.white,
                              ),
                              const SizedBox(width: 3),
                              Text(
                                'لە پسوڵەدایە',
                                style: TextStyle(
                                  fontFamily: 'KJino',
                                  fontSize: 9,
                                  fontWeight: FontWeight.bold,
                                  color: isDark ? Colors.black : Colors.white,
                                ),
                              ),
                            ],
                          ),
                        ),
                      ),

                    // Variant count badge at bottom-right
                    if (isParentCard)
                      Positioned(
                        bottom: 6,
                        right: 6,
                        child: Container(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 7,
                            vertical: 3,
                          ),
                          decoration: BoxDecoration(
                            color: AppColors.primary.withValues(alpha: 0.92),
                            borderRadius: BorderRadius.circular(8),
                          ),
                          child: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              const Icon(
                                Icons.layers_outlined,
                                size: 12,
                                color: Colors.white,
                              ),
                              const SizedBox(width: 3),
                              Text(
                                '${variants.length} جۆر',
                                style: const TextStyle(
                                  fontFamily: 'KJino',
                                  color: Colors.white,
                                  fontSize: 10,
                                  fontWeight: FontWeight.bold,
                                ),
                              ),
                            ],
                          ),
                        ),
                      ),

                    // Stock badge at top-right
                    Positioned(
                      top: 6,
                      right: 6,
                      child: Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 6,
                          vertical: 2,
                        ),
                        decoration: BoxDecoration(
                          color: (isOutOfStock || isLimitReached)
                              ? const Color(0xFFB71C1C).withValues(alpha: 0.85)
                              : Colors.black.withValues(alpha: 0.65),
                          borderRadius: BorderRadius.circular(6),
                          border: (isOutOfStock || isLimitReached)
                              ? Border.all(color: Colors.red.shade400, width: 0.8)
                              : null,
                        ),
                        child: Text(
                          'ستۆک: ${Formatters.cleanNumberString(remainingStock)}',
                          style: const TextStyle(
                            fontFamily: 'KJino',
                            color: Colors.white,
                            fontSize: 10,
                            fontWeight: FontWeight.bold,
                          ),
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ),

            // 2. PRODUCT NAME & PRICE
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.center,
                children: [
                  Text(
                    product.name,
                    style: AppTextStyles.bodyBold.copyWith(
                      fontSize: 13,
                      fontFamily: 'KJino',
                    ),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    textAlign: TextAlign.center,
                  ),
                  const SizedBox(height: 2),
                  Row(
                    mainAxisSize: MainAxisSize.min,
                    mainAxisAlignment: MainAxisAlignment.center,
                    children: [
                      Flexible(
                        child: Text(
                          (isParentCard &&
                                  minVariantPrice != null &&
                                  maxVariantPrice != null &&
                                  minVariantPrice != maxVariantPrice)
                              ? '${Formatters.currency(minVariantPrice)} - ${Formatters.currency(maxVariantPrice)}'
                              : Formatters.currency(unitPrice),
                          style: TextStyle(
                            fontFamily: 'KJino',
                            fontSize: 12,
                            fontWeight: FontWeight.bold,
                            color: isDark
                                ? const Color(0xFF60A5FA)
                                : AppColors.primary,
                          ),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                      if (!isParentCard &&
                          !_isManualPriceTierOverride &&
                          _customerSpecialPrices.containsKey(product.id)) ...[
                        const SizedBox(width: 4),
                        Container(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 4,
                            vertical: 1,
                          ),
                          decoration: BoxDecoration(
                            color: Colors.amber.withValues(alpha: 0.2),
                            borderRadius: BorderRadius.circular(4),
                            border: Border.all(
                              color: Colors.amber.shade700,
                              width: 0.8,
                            ),
                          ),
                          child: Text(
                            'تایبەت',
                            style: TextStyle(
                              fontFamily: 'KJino',
                              fontSize: 9,
                              fontWeight: FontWeight.bold,
                              color: isDark
                                  ? Colors.amber.shade300
                                  : Colors.amber.shade900,
                            ),
                          ),
                        ),
                      ],
                    ],
                  ),
                ],
              ),
            ),

            // 3. QUANTITY COUNTER BAR (Matching 8.png: [-] [ 0 ] [+])
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 6),
              decoration: BoxDecoration(
                color: isDark ? const Color(0xFF1B212B) : Colors.grey.shade100,
                borderRadius: const BorderRadius.vertical(
                  bottom: Radius.circular(15),
                ),
              ),
              child: Row(
                children: [
                  // [-] Red Button
                  SizedBox(
                    width: 36,
                    height: 36,
                    child: ElevatedButton(
                      style: ElevatedButton.styleFrom(
                        backgroundColor: canDecrement
                            ? const Color(0xFFE53935)
                            : (isDark ? const Color(0xFF2E3846) : Colors.grey.shade300),
                        foregroundColor: canDecrement
                            ? Colors.white
                            : (isDark ? Colors.white38 : Colors.grey.shade500),
                        padding: EdgeInsets.zero,
                        shape: RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(8),
                        ),
                        elevation: 0,
                      ),
                      onPressed: canDecrement
                          ? () => isParentCard
                              ? _openVariantSelector(product, variants)
                              : _decrementProduct(product)
                          : null,
                      child: const Icon(Icons.remove, size: 20),
                    ),
                  ),
                  const SizedBox(width: 6),

                  // Center Quantity Box (Tap to type custom number)
                  Expanded(
                    child: InkWell(
                      onTap: isParentCard
                          ? () => _openVariantSelector(product, variants)
                          : (isOutOfStock
                              ? () {
                                  AppSnackbar.show(
                                    context,
                                    message: 'ئەم کاڵایە لە ستۆک بەردەست نییە',
                                    type: SnackbarType.warning,
                                  );
                                }
                              : () => _editQuantityDirectly(product)),
                      borderRadius: BorderRadius.circular(8),
                      child: Container(
                        height: 36,
                        decoration: BoxDecoration(
                          color: isDark
                              ? const Color(0xFF2E3846)
                              : Colors.white,
                          borderRadius: BorderRadius.circular(8),
                          border: Border.all(
                            color: isDark
                                ? const Color(0xFF435064)
                                : Colors.grey.shade300,
                          ),
                        ),
                        alignment: Alignment.center,
                        child: Text(
                          Formatters.cleanNumberString(quantity),
                          style: TextStyle(
                            fontFamily: 'KJino',
                            fontWeight: FontWeight.bold,
                            fontSize: 15,
                            color: quantity > 0
                                ? (isDark ? Colors.white : AppColors.primary)
                                : (isDark ? Colors.white54 : Colors.grey),
                          ),
                        ),
                      ),
                    ),
                  ),
                  const SizedBox(width: 6),

                  // [+] Green Button
                  SizedBox(
                    width: 36,
                    height: 36,
                    child: ElevatedButton(
                      style: ElevatedButton.styleFrom(
                        backgroundColor: canIncrement
                            ? const Color(0xFF10B981)
                            : (isDark ? const Color(0xFF2E3846) : Colors.grey.shade300),
                        foregroundColor: canIncrement
                            ? Colors.white
                            : (isDark ? Colors.white38 : Colors.grey.shade500),
                        padding: EdgeInsets.zero,
                        shape: RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(8),
                        ),
                        elevation: 0,
                      ),
                      onPressed: canIncrement
                          ? () => isParentCard
                              ? _openVariantSelector(product, variants)
                              : _incrementProduct(product)
                          : (isParentCard && quantity > 0
                              ? () => _openVariantSelector(product, variants)
                              : null),
                      child: const Icon(Icons.add, size: 20),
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

  void _showProductImageFullScreen(
    BuildContext context,
    ProductModel product,
  ) {
    final imagePath = product.imagePath?.trim();
    if (imagePath == null || imagePath.isEmpty) return;

    showDialog(
      context: context,
      barrierDismissible: true,
      barrierColor: Colors.black.withValues(alpha: 0.92),
      builder: (dialogContext) {
        return Dialog.fullscreen(
          backgroundColor: Colors.black.withValues(alpha: 0.95),
          child: SafeArea(
            child: GestureDetector(
              behavior: HitTestBehavior.opaque,
              onTap: () => Navigator.of(dialogContext).pop(),
              child: Stack(
                children: [
                  Center(
                    child: InteractiveViewer(
                      panEnabled: true,
                      minScale: 0.5,
                      maxScale: 4.0,
                      child: CachedNetworkImage(
                        imageUrl: imagePath,
                        fit: BoxFit.contain,
                        width: double.infinity,
                        height: double.infinity,
                        progressIndicatorBuilder:
                            (context, url, downloadProgress) {
                          return Center(
                            child: CircularProgressIndicator(
                              value: downloadProgress.progress,
                              color: Colors.white,
                            ),
                          );
                        },
                        errorWidget: (context, url, error) {
                          return const Column(
                            mainAxisAlignment: MainAxisAlignment.center,
                            children: [
                              Icon(
                                Icons.broken_image_outlined,
                                size: 72,
                                color: Colors.white54,
                              ),
                              SizedBox(height: 12),
                              Text(
                                'وێنەکە بارنەبوو',
                                style: TextStyle(
                                  color: Colors.white70,
                                  fontSize: 14,
                                  fontFamily: 'KJino',
                                ),
                              ),
                            ],
                          );
                        },
                      ),
                    ),
                  ),
                  Positioned(
                    top: 12,
                    left: 12,
                    child: IconButton(
                      icon: const Icon(
                        Icons.close,
                        color: Colors.white,
                        size: 28,
                      ),
                      tooltip: 'داخستن',
                      onPressed: () => Navigator.of(dialogContext).pop(),
                    ),
                  ),
                  Positioned(
                    bottom: 16,
                    left: 16,
                    right: 16,
                    child: IgnorePointer(
                      child: Text(
                        product.name,
                        textAlign: TextAlign.center,
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(
                          color: Colors.white,
                          fontSize: 15,
                          fontWeight: FontWeight.bold,
                          fontFamily: 'KJino',
                        ),
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
        );
      },
    );
  }

  Widget _buildPlaceholderImage() {
    return Container(
      color: Colors.grey.withValues(alpha: 0.15),
      child: const Center(
        child: Icon(Icons.inventory_2_outlined, size: 40, color: Colors.grey),
      ),
    );
  }
}

class _CatalogViewData {
  final Map<int, String> categoryMap;
  final Map<int, List<ProductModel>> variantsByParent;
  final List<ProductModel> displayableProducts;
  final Map<int?, List<ProductModel>> groupedByCat;
  final List<int?> sortedCatKeys;
  final Map<int, bool> categoryHasStockMap;
  final Map<int, double> availableStockByProductId;

  const _CatalogViewData({
    required this.categoryMap,
    required this.variantsByParent,
    required this.displayableProducts,
    required this.groupedByCat,
    required this.sortedCatKeys,
    required this.categoryHasStockMap,
    required this.availableStockByProductId,
  });
}
