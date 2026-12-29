import 'dart:async';

import 'package:cached_network_image/cached_network_image.dart';
import 'package:pos_app/core/utils/formatters.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../core/components/app_text_field.dart';
import '../../../core/components/app_snackbar.dart';
import '../../../core/components/camera_barcode_scanner.dart';
import '../../../core/components/gardi_logo.dart';
import '../../../core/components/permission_guard.dart';
import '../../../core/utils/notification_sound_service.dart';
import '../../../core/theme/app_colors.dart';
import '../../../core/theme/app_icons.dart';
import '../../../core/theme/app_spacing.dart';
import '../../../core/theme/app_text_styles.dart';
import '../../../core/theme/app_breakpoints.dart';
import '../../products/models/product_model.dart';
import '../../products/providers/products_provider.dart';
import '../../products/views/variant_selector_dialog.dart';
import '../../shared/models/customer.dart';
import '../../shared/providers/customer_provider.dart';
import '../../shared/providers/warehouse_provider.dart';
import '../../shared/views/customer_form_dialog.dart';
import '../../orders/models/order_model.dart';
import '../../orders/providers/orders_provider.dart';
import '../../auth/providers/auth_provider.dart';
import '../../../core/sync/pusher_service.dart';

class CreateOrderScreen extends ConsumerStatefulWidget {
  final int? preselectedCustomerId;
  final OrderModel? existingOrder;

  const CreateOrderScreen({
    super.key,
    this.preselectedCustomerId,
    this.existingOrder,
  });

  @override
  ConsumerState<CreateOrderScreen> createState() => _CreateOrderScreenState();
}

class _CreateOrderScreenState extends ConsumerState<CreateOrderScreen> {
  Customer? _selectedCustomer;
  int? _selectedWarehouseId;
  String? _overridePriceType;
  final Map<int, double> _cart = {}; // product_id -> quantity
  final Map<int, String> _cartNotes = {}; // product_id -> notes
  final Map<int, TextEditingController> _noteControllers = {};
  final Map<int, double> _serverSavedQuantities = {}; // product_id -> quantity saved on server
  final List<Map<String, dynamic>> _returnedItems =
      []; // returned items in this order
  Timer? _debounceTimer;
  Map<int, double> _customerSpecialPrices =
      {}; // product_id -> special unit price
  String _discountType = 'FIXED';
  double _discountValue = 0.0;
  final TextEditingController _notesController = TextEditingController();
  final TextEditingController _searchController = TextEditingController();
  final FocusNode _searchFocusNode = FocusNode();
  final ScrollController _cartScrollController = ScrollController();
  final GlobalKey _searchKey = GlobalKey();

  int? _serverOrderId;
  String? _sharedKey;
  int _currentVersion = 1;
  String? _lastKnownServerStatus;
  int? _subscribedOrderId;
  PusherService? _pusherService;
  StreamSubscription<void>? _orderReconnectSub;
  bool _hasSavedOnce = false;
  bool _isSaving = false;
  bool _pendingRemoteOrderSync = false;
  bool _pendingRemoteSideEventSync = false;
  int _localMutationSeq = 0;

  Timer? _countdownTimer;
  int _secondsRemaining = 0;
  bool _timerPausedForRetry = false;
  int _failureCount = 0;

  String? _lastChangedField;
  final Set<String> _dirtyFields = {};
  final Map<String, int> _fieldMutationSeq = {};
  final Map<String, String> _fieldStates =
      {}; // field_name -> 'saving' | 'success' | 'error'
  final Map<String, String> _fieldErrors = {}; // field_name -> error message
  final Map<String, Timer> _successTimers = {};

  void _markFieldDirty(String field) {
    _localMutationSeq++;
    _lastChangedField = field;
    _dirtyFields.add(field);
    _fieldMutationSeq[field] = _localMutationSeq;
  }

  void _syncNoteControllers() {
    final removedIds = _noteControllers.keys
        .where((pid) => !_cart.containsKey(pid))
        .toList();
    for (final pid in removedIds) {
      _noteControllers.remove(pid)?.dispose();
    }

    for (final pid in _cart.keys) {
      final serverOrLocalText = _cartNotes[pid] ?? '';
      final controller = _noteControllers[pid];
      if (controller == null) {
        _noteControllers[pid] = TextEditingController(text: serverOrLocalText);
      } else if (!_dirtyFields.contains('product_note_$pid') &&
          controller.text != serverOrLocalText) {
        controller.text = serverOrLocalText;
      }
    }
  }

  void _setFieldState(String field, String state, {String? error}) {
    if (!mounted) return;
    if (_fieldStates[field] == state && _fieldErrors[field] == error) {
      return;
    }
    setState(() {
      _fieldStates[field] = state;
      if (error != null) {
        _fieldErrors[field] = error;
      } else {
        _fieldErrors.remove(field);
      }
    });

    if (state == 'success') {
      _successTimers[field]?.cancel();
      _successTimers[field] = Timer(const Duration(seconds: 2), () {
        if (mounted) {
          setState(() {
            _fieldStates.remove(field);
          });
        }
        _successTimers.remove(field);
      });
    }
  }

  Widget? _buildFieldStatusIcon(String field, {double size = 20}) {
    final state = _fieldStates[field];
    if (state == 'saving') {
      return SizedBox(
        width: size,
        height: size,
        child: CircularProgressIndicator(
          strokeWidth: 2,
          valueColor: AlwaysStoppedAnimation<Color>(
            Theme.of(context).colorScheme.primary,
          ),
        ),
      );
    } else if (state == 'success') {
      return Icon(Icons.check_circle, color: AppColors.success, size: size);
    } else if (state == 'error') {
      final errorMsg = _fieldErrors[field] ?? 'هەڵەیەک ڕوویدا';
      return Tooltip(
        message: errorMsg,
        preferBelow: false,
        child: Icon(Icons.error, color: AppColors.danger, size: size),
      );
    }
    return null;
  }

  @override
  void initState() {
    super.initState();
    _pusherService = ref.read(pusherServiceProvider);
    _sharedKey = 'order_${DateTime.now().microsecondsSinceEpoch}';
    _currentVersion = widget.existingOrder?.version ?? 1;

    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      ref.read(productsListProvider.notifier).ensureLoaded();
      if (widget.existingOrder != null) {
        _populateFromExistingOrder(widget.existingOrder!);
        unawaited(_syncSubscribedOrderFromServer());
      } else if (widget.preselectedCustomerId != null) {
        _loadPreselectedCustomer();
      }
    });
  }

  void _populateFromExistingOrder(OrderModel order) {
    final Map<int, double> orderCustomerSpecialPrices = {};
    if (order.customer is Map) {
      final custMap = order.customer as Map;
      final rawSpecial = custMap['special_prices'] ?? custMap['specialPrices'];
      if (rawSpecial is List) {
        for (final sp in rawSpecial) {
          if (sp is Map) {
            final pid = int.tryParse(sp['product_id']?.toString() ?? '');
            final pr = double.tryParse(sp['price']?.toString() ?? '');
            if (pid != null && pr != null) {
              orderCustomerSpecialPrices[pid] = pr;
            }
          }
        }
      }
    }

    setState(() {
      _serverOrderId = order.id;
      _overridePriceType = _inferManualOverrideFromOrder(
        order,
        _selectedCustomer?.id == order.customerId ? _selectedCustomer : null,
      );
      if (orderCustomerSpecialPrices.isNotEmpty) {
        _customerSpecialPrices = orderCustomerSpecialPrices;
      }
      _sharedKey = order.sharedKey;
      _currentVersion = order.version;
      _lastKnownServerStatus = order.status.toUpperCase();
      _hasSavedOnce = true;
      _selectedWarehouseId = order.warehouseId;
      final isCashVanSalesman =
          ref.read(authProvider).user?.isCashVanSalesman ?? false;
      _discountType =
          isCashVanSalesman ||
              (order.discountPercent == 0 && order.discountAmount == 0)
          ? 'FIXED'
          : order.discountType;
      _discountValue = isCashVanSalesman
          ? 0
          : _discountType == 'PERCENT'
          ? order.discountPercent
          : order.discountAmount;
      if (order.notes != null) {
        _notesController.text = order.notes!;
      } else {
        _notesController.clear();
      }
      _cart.clear();
      _cartNotes.clear();
      _serverSavedQuantities.clear();
      for (var item in order.items) {
        _cart[item.productId] = item.quantity;
        _serverSavedQuantities[item.productId] = item.quantity;
        if (item.notes != null) {
          _cartNotes[item.productId] = item.notes!;
        }
      }
      _returnedItems.clear();
      for (var ret in order.returnedItems) {
        _returnedItems.add({
          'product_id': ret.productId,
          'product_name': ret.productName,
          'quantity': ret.quantity,
          'unit_price': ret.unitPrice,
          'subtotal': ret.subtotal,
          'reason': ret.reason,
          'product_unit': ret.productUnit,
          'units_per_carton': ret.unitsPerCarton,
        });
      }

      _dirtyFields.clear();
      _fieldMutationSeq.clear();
      _lastChangedField = null;
      _syncNoteControllers();

      // Clear all local error and saving states since we populated the pristine server-state!
      _fieldStates.removeWhere(
        (key, value) =>
            key.startsWith('product_qty_') ||
            key.startsWith('product_note_') ||
            key == 'customer' ||
            key == 'price_type' ||
            key == 'warehouse' ||
            key == 'discount' ||
            key == 'order_notes' ||
            key == 'returned_items',
      );
      _fieldErrors.removeWhere(
        (key, value) =>
            key.startsWith('product_qty_') ||
            key.startsWith('product_note_') ||
            key == 'customer' ||
            key == 'price_type' ||
            key == 'warehouse' ||
            key == 'discount' ||
            key == 'order_notes' ||
            key == 'returned_items',
      );
    });
    _subscribeToOrderPusher(order.id);
    _loadCustomerById(order.customerId, existingOrder: order);
  }

  void _subscribeToOrderPusher(int orderId) {
    if (_subscribedOrderId == orderId) return;
    _unsubscribeFromOrderPusher();

    final PusherService pusher =
        _pusherService ?? ref.read(pusherServiceProvider);
    _pusherService ??= pusher;
    _subscribedOrderId = orderId;
    pusher.subscribeToOrder(orderId, _onRemoteOrderUpdate);
    _orderReconnectSub = pusher.onReconnected.listen((_) {
      unawaited(_syncSubscribedOrderFromServer());
    });
    debugPrint(
      "CreateOrderScreen: Subscribed to Pusher updates for order $orderId",
    );
  }

  void _unsubscribeFromOrderPusher() {
    _orderReconnectSub?.cancel();
    _orderReconnectSub = null;
    if (_subscribedOrderId == null) return;

    final pusher = _pusherService;
    final orderId = _subscribedOrderId;
    if (pusher != null && orderId != null) {
      pusher.unsubscribeFromOrder(orderId, _onRemoteOrderUpdate);
      debugPrint(
        "CreateOrderScreen: Unsubscribed from Pusher updates for order $orderId",
      );
    }
    _subscribedOrderId = null;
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

    final warehouseId = targetOrder.warehouseId ?? _getEffectiveWarehouseId();
    final double warehouseStock = warehouseId != null
        ? product.getStockForWarehouse(warehouseId)
        : product.totalStock;
    final double savedInTargetOrder =
        targetOrder.items
            .where((it) => it.productId == productId)
            .firstOrNull
            ?.quantity ??
        0.0;
    final maxAllowed = warehouseStock + savedInTargetOrder;
    return maxAllowed < 0 ? 0.0 : maxAllowed;
  }

  Future<void> _refreshMissingOrderProductStocks(OrderModel targetOrder) async {
    final targetItemPids = targetOrder.items.map((it) => it.productId).toSet();
    final missingPids = <int>{
      ..._cart.keys,
      ..._serverSavedQuantities.keys,
    }.where((pid) => !targetItemPids.contains(pid)).toList();

    if (missingPids.isEmpty) return;
    await Future.wait(
      missingPids.map(
        (pid) => ref.read(productsListProvider.notifier).refreshSingleProduct(pid),
      ),
    );
  }

  Future<OrderModel?> _mergeLatestServerOrder(
    int orderId, {
    bool mergePendingLocalChanges = true,
  }) async {
    await ref
        .read(singleOrderProvider(orderId.toString()).notifier)
        .refreshSilently();
    final latestOrder = ref
        .read(singleOrderProvider(orderId.toString()))
        .valueOrNull;
    if (latestOrder == null || !mounted) return null;

    await _refreshMissingOrderProductStocks(latestOrder);
    if (!mounted) return null;

    return _applyServerOrderSnapshot(
      latestOrder,
      mergePendingLocalChanges: mergePendingLocalChanges,
    );
  }

  OrderModel? _applyServerOrderSnapshot(
    OrderModel latestOrder, {
    required bool mergePendingLocalChanges,
  }) {
    if (!mounted) return null;

    final remoteStatus = latestOrder.status.toUpperCase();
    final isCashVanSalesman =
        ref.read(authProvider).user?.isCashVanSalesman ?? false;
    final bool becameUneditable =
        remoteStatus == OrderModel.statusDelivered ||
        remoteStatus == OrderModel.statusCancelled ||
        (!isCashVanSalesman &&
            (remoteStatus == OrderModel.statusReady ||
                remoteStatus == OrderModel.statusInDelivery));

    if (becameUneditable) {
      _debounceTimer?.cancel();
      _countdownTimer?.cancel();
      _unsubscribeFromOrderPusher();
      if (mounted) {
        AppSnackbar.show(
          context,
          message: remoteStatus == OrderModel.statusCancelled
              ? 'ئەم پسوڵەیە لە ئامێرێکی ترەوە هەڵوەشێنرایەوە'
              : 'ئەم پسوڵەیە لە ئامێرێکی ترەوە دۆخەکەی گۆڕدرا و چیتر دەستکاری ناکرێت',
          type: SnackbarType.warning,
        );
        Navigator.of(context).maybePop();
      }
      return latestOrder;
    }

    if (!mergePendingLocalChanges && _dirtyFields.isEmpty) {
      _populateFromExistingOrder(latestOrder);
      return latestOrder;
    }

    final products =
        ref.read(productsListProvider).asData?.value ?? <ProductModel>[];
    final clampedProductNames = <String>[];

    final Map<int, double> serverCart = {};
    final Map<int, String> nextNotes = {};
    final Map<int, double> nextServerSaved = {};
    for (final item in latestOrder.items) {
      serverCart[item.productId] = item.quantity;
      nextServerSaved[item.productId] = item.quantity;
      if (item.notes != null && item.notes!.isNotEmpty) {
        nextNotes[item.productId] = item.notes!;
      }
    }

    final Map<int, double> localNewItems = {};
    final allProductIds = <int>{..._serverSavedQuantities.keys, ..._cart.keys};
    for (final pid in allProductIds) {
      final oldQty = _serverSavedQuantities[pid] ?? 0.0;
      final localQty = _cart[pid] ?? 0.0;
      final delta = localQty - oldQty;
      if (delta.abs() > 1e-6) {
        double updatedQty = (serverCart[pid] ?? 0.0) + delta;
        if (updatedQty > 0 && delta > 0) {
          final maxAllowed = _getMaxAllowedQtyForOrder(
            pid,
            latestOrder,
            products,
          );
          if (maxAllowed != null && updatedQty > maxAllowed) {
            updatedQty = maxAllowed;
            final prod = products.where((p) => p.id == pid).firstOrNull;
            clampedProductNames.add(prod?.name ?? 'کاڵا #$pid');
          }
        }
        if (updatedQty > 0) {
          if (serverCart.containsKey(pid)) {
            serverCart[pid] = updatedQty;
          } else {
            localNewItems[pid] = updatedQty;
          }
        } else {
          serverCart.remove(pid);
          nextNotes.remove(pid);
        }
      }

      if ((_dirtyFields.contains('product_note_$pid') ||
              _fieldStates.containsKey('product_note_$pid')) &&
          (serverCart.containsKey(pid) || localNewItems.containsKey(pid))) {
        final localNote = _cartNotes[pid] ?? '';
        if (localNote.isNotEmpty) {
          nextNotes[pid] = localNote;
        } else {
          nextNotes.remove(pid);
        }
      }
    }

    final Map<int, double> nextCart = {};
    for (final pid in _cart.keys) {
      if (localNewItems.containsKey(pid)) {
        nextCart[pid] = localNewItems[pid]!;
      }
    }
    nextCart.addAll(serverCart);

    final bool shouldReloadCustomer =
        !_dirtyFields.contains('customer') &&
        _selectedCustomer?.id != latestOrder.customerId;

    setState(() {
      _serverOrderId = latestOrder.id;
      _sharedKey = latestOrder.sharedKey;
      _currentVersion = latestOrder.version;
      _lastKnownServerStatus = remoteStatus;
      _hasSavedOnce = true;

      if (!_dirtyFields.contains('price_type')) {
        _overridePriceType = _inferManualOverrideFromOrder(
          latestOrder,
          shouldReloadCustomer ? null : _selectedCustomer,
        );
      }
      if (!_dirtyFields.contains('warehouse')) {
        _selectedWarehouseId = latestOrder.warehouseId;
      }
      if (!_dirtyFields.contains('discount')) {
        _discountType =
            isCashVanSalesman ||
                (latestOrder.discountPercent == 0 &&
                    latestOrder.discountAmount == 0)
            ? 'FIXED'
            : latestOrder.discountType;
        _discountValue = isCashVanSalesman
            ? 0
            : _discountType == 'PERCENT'
            ? latestOrder.discountPercent
            : latestOrder.discountAmount;
      }
      if (!_dirtyFields.contains('order_notes')) {
        final serverNote = latestOrder.notes ?? '';
        if (_notesController.text != serverNote) {
          _notesController.text = serverNote;
        }
      }
      if (!_dirtyFields.contains('returned_items')) {
        _returnedItems.clear();
        for (final ret in latestOrder.returnedItems) {
          _returnedItems.add({
            'product_id': ret.productId,
            'product_name': ret.productName,
            'quantity': ret.quantity,
            'unit_price': ret.unitPrice,
            'subtotal': ret.subtotal,
            'reason': ret.reason,
            'product_unit': ret.productUnit,
            'units_per_carton': ret.unitsPerCarton,
          });
        }
      }

      _serverSavedQuantities
        ..clear()
        ..addAll(nextServerSaved);
      _cart
        ..clear()
        ..addAll(nextCart);
      _cartNotes
        ..clear()
        ..addAll(nextNotes);
      _syncNoteControllers();
    });

    if (clampedProductNames.isNotEmpty && mounted) {
      AppSnackbar.show(
        context,
        message:
            'بڕی ${clampedProductNames.join("، ")} بەپێی ستۆکی بەردەست ڕێکخرایەوە',
        type: SnackbarType.warning,
      );
    }

    if (shouldReloadCustomer) {
      _loadCustomerById(latestOrder.customerId, existingOrder: latestOrder);
    }

    return latestOrder;
  }

  Future<void> _syncSubscribedOrderFromServer({
    bool showNotification = false,
  }) async {
    final targetOrderId = _subscribedOrderId;
    if (targetOrderId == null || !mounted || _isSaving) {
      return;
    }
    try {
      final hasPendingEdits =
          _debounceTimer != null ||
          _timerPausedForRetry ||
          _dirtyFields.isNotEmpty;
      final latestOrder = await _mergeLatestServerOrder(
        targetOrderId,
        mergePendingLocalChanges: hasPendingEdits,
      );
      if (latestOrder != null && mounted && showNotification) {
        AppSnackbar.show(
          context,
          message: 'پسوڵەکە لە لایەن ئامێرێکی ترەوە نوێکرایەوە',
          type: SnackbarType.info,
        );
      }
    } catch (e) {
      debugPrint("CreateOrderScreen: Error fetching updated order: $e");
    }
  }

  void _flushPendingRemoteOrderSyncIfNeeded() {
    if (!_pendingRemoteOrderSync || !mounted || _isSaving) return;
    _pendingRemoteOrderSync = false;
    final bool hadSideEvent = _pendingRemoteSideEventSync;
    _pendingRemoteSideEventSync = false;
    final serverId = _serverOrderId;
    if (serverId == null) return;
    final matchingOrder = ref
        .read(ordersListProvider)
        .asData
        ?.value
        .where((o) => o.id == serverId)
        .firstOrNull;
    if (matchingOrder != null &&
        (matchingOrder.version > _currentVersion ||
            (_lastKnownServerStatus != null &&
                matchingOrder.status.toUpperCase() != _lastKnownServerStatus))) {
      final hasPendingEdits =
          _debounceTimer != null ||
          _timerPausedForRetry ||
          _dirtyFields.isNotEmpty;
      _applyServerOrderSnapshot(
        matchingOrder,
        mergePendingLocalChanges: hasPendingEdits,
      );
    } else if (hadSideEvent && _subscribedOrderId != null) {
      unawaited(_syncSubscribedOrderFromServer());
    }
  }

  void _onRemoteOrderUpdate(Map<String, dynamic> eventData) async {
    debugPrint("CreateOrderScreen: Received Pusher event: $eventData");
    if (!mounted) return;

    // Support both flat and nested 'data' wrappers from Laravel/Pusher
    final dynamic dataObj =
        eventData.containsKey('data') && eventData['data'] is Map
        ? eventData['data']
        : eventData;

    final eventType =
        dataObj['event_type']?.toString() ??
        eventData['event_type']?.toString();
    final targetOrderId = _subscribedOrderId;

    if (eventType == 'delete') {
      _debounceTimer?.cancel();
      _countdownTimer?.cancel();
      _unsubscribeFromOrderPusher();
      if (targetOrderId != null) {
        ref
            .read(ordersListProvider.notifier)
            .removeOrderLocally(targetOrderId.toString());
      }
      if (mounted) {
        AppSnackbar.show(
          context,
          message: 'ئەم پسوڵەیە لە ئامێرێکی ترەوە سڕاوەتەوە',
          type: SnackbarType.warning,
        );
        Navigator.of(context).maybePop();
      }
      return;
    }

    if (targetOrderId == null) return;

    final dynamic rawVersion = dataObj['version'];
    final int? eventVersion = rawVersion is num
        ? rawVersion.toInt()
        : (rawVersion != null ? int.tryParse(rawVersion.toString()) : null);

    final isNonVersionedOrSideEvent = const [
      'status_change',
      'pack_item',
      'return_created',
    ].contains(eventType);

    if (_isSaving) {
      if (eventVersion == null ||
          eventVersion > _currentVersion ||
          (isNonVersionedOrSideEvent && eventVersion >= _currentVersion)) {
        _pendingRemoteOrderSync = true;
        if (isNonVersionedOrSideEvent || eventVersion == null) {
          _pendingRemoteSideEventSync = true;
        }
      }
      return;
    }

    if (eventVersion == null ||
        eventVersion > _currentVersion ||
        (isNonVersionedOrSideEvent && eventVersion >= _currentVersion)) {
      debugPrint(
        "CreateOrderScreen: Remote event ($eventType, v$eventVersion vs v$_currentVersion). Refreshing order...",
      );
      await _syncSubscribedOrderFromServer(showNotification: true);
    } else {
      debugPrint(
        "CreateOrderScreen: Ignored older or duplicate version event (eventVersion: $eventVersion, localVersion: $_currentVersion)",
      );
    }
  }

  String? _inferManualOverrideFromOrder(OrderModel order, Customer? customer) {
    final String customerTier =
        (customer?.priceType?.toUpperCase() ??
        (order.customer is Map
            ? order.customer['price_type']?.toString().toUpperCase()
            : null) ??
        'N3');

    if (order.items.isNotEmpty) {
      if (order.items.any((i) => i.priceType?.toUpperCase() == 'SPECIAL')) {
        return null;
      }
      final tiers = order.items
          .map((i) => i.priceType?.toUpperCase())
          .where((t) => t == 'N1' || t == 'N2' || t == 'N3')
          .toSet();
      if (tiers.length == 1) {
        final singleTier = tiers.first!;
        if (singleTier != customerTier) {
          return singleTier;
        }
      }
      return null;
    }

    final orderTier = order.priceType?.toUpperCase();
    if ((orderTier == 'N1' || orderTier == 'N2' || orderTier == 'N3') &&
        orderTier != customerTier) {
      return orderTier;
    }
    return null;
  }

  void _loadCustomerById(int customerId, {OrderModel? existingOrder}) async {
    if (customerId == 0) {
      if (mounted) {
        setState(() {
          _selectedCustomer = Customer.temporary;
          _customerSpecialPrices = {};
          if (!_dirtyFields.contains('price_type')) {
            _overridePriceType = existingOrder != null
                ? _inferManualOverrideFromOrder(
                    existingOrder,
                    Customer.temporary,
                  )
                : null;
          }
        });
      }
      return;
    }
    if (customerId < 0) return;
    try {
      final customers = await ref.read(customerListProvider.future);
      final match = customers.where((c) => c.id == customerId).firstOrNull;
      if (match != null && mounted) {
        setState(() {
          _selectedCustomer = match;
          if (match.specialPrices.isNotEmpty) {
            _customerSpecialPrices = Map<int, double>.from(match.specialPrices);
          }
          if (existingOrder != null && !_dirtyFields.contains('price_type')) {
            _overridePriceType = _inferManualOverrideFromOrder(
              existingOrder,
              match,
            );
          }
        });
        _fetchSpecialPricesForCustomer(match.id);
        return;
      }
    } catch (_) {}

    // Fallback: load directly using singleCustomerProvider
    try {
      final customer = await ref.read(
        singleCustomerProvider(customerId).future,
      );
      if (mounted) {
        setState(() {
          _selectedCustomer = customer;
          if (customer.specialPrices.isNotEmpty) {
            _customerSpecialPrices = Map<int, double>.from(
              customer.specialPrices,
            );
          }
          if (existingOrder != null && !_dirtyFields.contains('price_type')) {
            _overridePriceType = _inferManualOverrideFromOrder(
              existingOrder,
              customer,
            );
          }
        });
        _fetchSpecialPricesForCustomer(customer.id);
      }
    } catch (e) {
      debugPrint("CreateOrderScreen: Error loading customer $customerId: $e");
    }
  }

  void _loadPreselectedCustomer() async {
    final customerId = widget.preselectedCustomerId;
    if (customerId == 0) {
      if (mounted) {
        setState(() {
          _selectedCustomer = Customer.temporary;
          _customerSpecialPrices = {};
          _overridePriceType = null;
        });
      }
      return;
    }
    if (customerId == null || customerId < 0) return;
    try {
      final customers = await ref.read(customerListProvider.future);
      final match = customers.where((c) => c.id == customerId).firstOrNull;
      if (match != null && mounted) {
        setState(() {
          _selectedCustomer = match;
          if (match.specialPrices.isNotEmpty) {
            _customerSpecialPrices = Map<int, double>.from(match.specialPrices);
          }
        });
        _fetchSpecialPricesForCustomer(match.id);
        return;
      }
    } catch (_) {}

    // Fallback: load directly using singleCustomerProvider
    try {
      final customer = await ref.read(
        singleCustomerProvider(customerId).future,
      );
      if (mounted) {
        setState(() {
          _selectedCustomer = customer;
          if (customer.specialPrices.isNotEmpty) {
            _customerSpecialPrices = Map<int, double>.from(
              customer.specialPrices,
            );
          }
        });
        _fetchSpecialPricesForCustomer(customer.id);
      }
    } catch (e) {
      debugPrint(
        "CreateOrderScreen: Error loading preselected customer $customerId: $e",
      );
    }
  }

  Future<void> _fetchSpecialPricesForCustomer(int customerId) async {
    try {
      final prices = await ref
          .read(customerActionsProvider)
          .fetchSpecialPrices(customerId);
      if (mounted && _selectedCustomer?.id == customerId) {
        setState(() {
          _customerSpecialPrices = prices;
        });
      }
    } catch (_) {}
  }

  Future<void> _handleRefresh() async {
    ref.invalidate(warehouseListProvider);
    if (_selectedCustomer != null && _selectedCustomer!.id > 0) {
      await _fetchSpecialPricesForCustomer(_selectedCustomer!.id);
    }
    try {
      await Future.wait([
        ref.read(productsListProvider.notifier).refreshProductsSilently(),
        ref
            .read(
              filteredCustomerListProvider(defaultCustomerDirectoryFilters)
                  .notifier,
            )
            .refreshSilently(),
        ref.read(warehouseListProvider.future),
      ]);
    } catch (_) {}
  }

  @override
  void dispose() {
    _unsubscribeFromOrderPusher();
    _debounceTimer?.cancel();
    _countdownTimer?.cancel();
    _notesController.dispose();
    _searchController.dispose();
    _searchFocusNode.dispose();
    _cartScrollController.dispose();
    for (final c in _noteControllers.values) {
      c.dispose();
    }
    _noteControllers.clear();
    for (var timer in _successTimers.values) {
      timer.cancel();
    }
    super.dispose();
  }

  bool _isSpecialPriceApplied(int productId) {
    return _overridePriceType == null &&
        _selectedCustomer != null &&
        _selectedCustomer!.id > 0 &&
        _customerSpecialPrices.containsKey(productId);
  }

  double _getProductUnitPrice(ProductModel product) {
    // special prices apply when there is NO manual tier override
    if (_isSpecialPriceApplied(product.id)) {
      return _customerSpecialPrices[product.id]!;
    }

    final String tier =
        _overridePriceType ??
        (_selectedCustomer?.priceType?.toUpperCase() ?? 'N3');

    switch (tier) {
      case 'N1':
        return product.priceN1;
      case 'N3':
        return product.priceN3;
      case 'N2':
      default:
        return product.priceN2;
    }
  }

  double _calculateSubtotal(List<ProductModel> products) {
    double total = 0.0;
    _cart.forEach((productId, qty) {
      final product = products.where((p) => p.id == productId).firstOrNull;
      if (product != null) {
        total += _getProductUnitPrice(product) * qty;
      }
    });
    return total;
  }

  int? _getEffectiveWarehouseId() {
    if (_selectedWarehouseId != null) return _selectedWarehouseId;
    if (widget.existingOrder?.warehouseId != null) {
      return widget.existingOrder!.warehouseId;
    }
    final currentUser = ref.read(authProvider).user;
    final assignedId = currentUser?.warehouseId ??
        ref.read(myAssignedVanWarehouseProvider)?.id;
    if (assignedId != null) return assignedId;

    final warehouses = ref.read(warehouseListProvider).asData?.value;
    if (warehouses != null && warehouses.isNotEmpty) {
      final canSell = warehouses.where((w) => w.canSell).toList();
      if (canSell.isNotEmpty) {
        final mainW = canSell.where((w) => w.isMain).firstOrNull;
        return mainW?.id ?? canSell.first.id;
      }
      final mainW = warehouses.where((w) => w.isMain).firstOrNull;
      return mainW?.id ?? warehouses.first.id;
    }
    return null;
  }

  double _getProductAvailableStock(ProductModel product) {
    final warehouseId = _getEffectiveWarehouseId();
    final double warehouseStock = warehouseId != null
        ? product.getStockForWarehouse(warehouseId)
        : product.totalStock;

    final double savedInThisOrder =
        _serverSavedQuantities[product.id] ?? 0.0;

    return warehouseStock + savedInThisOrder;
  }

  void _scrollCartToTop() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted &&
          _cartScrollController.hasClients &&
          _cartScrollController.offset > 0) {
        _cartScrollController.animateTo(
          0,
          duration: const Duration(milliseconds: 220),
          curve: Curves.easeOut,
        );
      }
    });
  }

  void _prependToCart(int productId, double qty) {
    final reordered = <int, double>{productId: qty};
    for (final entry in _cart.entries) {
      if (entry.key != productId) {
        reordered[entry.key] = entry.value;
      }
    }
    _cart
      ..clear()
      ..addAll(reordered);
  }

  bool _addToCart(int productId, {bool moveToTopIfExisting = true}) {
    final products = ref.read(productsListProvider).asData?.value ?? [];
    final product = products.where((p) => p.id == productId).firstOrNull;
    if (product == null) {
      AppSnackbar.show(
        context,
        message: 'کاڵاکە نەدۆزرایەوە',
        type: SnackbarType.error,
      );
      return false;
    }
    if (product.isParent) {
      _openVariantSelectorDialog(product, products);
      return false;
    }

    final maxStock = _getProductAvailableStock(product);
    final currentQty = _cart[productId] ?? 0.0;

    if (maxStock <= 0) {
      AppSnackbar.show(
        context,
        message: 'ئەم کاڵایە زیاد نابێت لەبەر ئەوەی لە ستۆک تەواو بووە',
        type: SnackbarType.warning,
      );
      return false;
    }

    final double remaining = maxStock - currentQty;
    if (remaining <= 1e-9) {
      AppSnackbar.show(
        context,
        message:
            'تەنها ${Formatters.quantityWithUnit(maxStock, unit: product.unit, unitsPerCarton: product.unitsPerCarton)} لە ستۆک بەردەستە و ناتوانی زیاتر زیاد بکەیت',
        type: SnackbarType.warning,
      );
      return false;
    }

    final double newQty = remaining < 1.0 ? maxStock : currentQty + 1.0;
    final bool isNewItem = !_cart.containsKey(productId);
    final bool shouldMoveToTop = isNewItem || moveToTopIfExisting;

    _markFieldDirty('product_qty_$productId');
    setState(() {
      if (shouldMoveToTop) {
        _prependToCart(productId, newQty);
      } else {
        _cart[productId] = newQty;
      }
      _syncNoteControllers();
    });
    if (shouldMoveToTop) {
      _scrollCartToTop();
    }
    _triggerDebouncedAutoSave();
    return true;
  }

  void _removeFromCart(int productId) {
    _markFieldDirty('product_qty_$productId');
    setState(() {
      if (_cart.containsKey(productId)) {
        if (_cart[productId]! > 1.0) {
          _cart[productId] = _cart[productId]! - 1.0;
        } else {
          _cart.remove(productId);
          _cartNotes.remove(productId);
          _syncNoteControllers();
        }
      }
    });
    _triggerDebouncedAutoSave();
  }

  Future<void> _confirmDeleteItem(int productId, String productName) async {
    final confirmed = await showDialog<bool>(
      context: context,
      barrierDismissible: false,
      builder: (context) => AlertDialog(
        title: Row(
          children: [
            IconButton(
              icon: const Icon(Icons.close),
              padding: EdgeInsets.zero,
              constraints: const BoxConstraints(),
              onPressed: () => Navigator.pop(context, false),
            ),
            const SizedBox(width: 8),
            const Expanded(
              child: Text('سڕینەوەی کاڵا', style: AppTextStyles.h3),
            ),
          ],
        ),
        content: Text(
          'ئایا دڵنیایت لە سڕینەوەی "$productName" لە پسوڵەکەدا؟',
          style: AppTextStyles.bodyMedium,
        ),
        actions: [
          ElevatedButton(
            style: ElevatedButton.styleFrom(
              backgroundColor: AppColors.danger,
              foregroundColor: Colors.white,
            ),
            onPressed: () => Navigator.pop(context, true),
            child: const Text('بەڵێ، بسڕەوە'),
          ),
        ],
      ),
    );

    if (confirmed == true && mounted) {
      _markFieldDirty('product_qty_$productId');
      setState(() {
        _cart.remove(productId);
        _cartNotes.remove(productId);
        _syncNoteControllers();
      });
      _triggerDebouncedAutoSave();
      AppSnackbar.show(
        context,
        message: '$productName لە پسوڵەکە سڕایەوە',
        type: SnackbarType.info,
      );
    }
  }

  Future<void> _editQuantityDialog(
    int productId,
    double currentQty,
    String productName,
  ) async {
    final products = ref.read(productsListProvider).asData?.value ?? [];
    final product = products.where((p) => p.id == productId).firstOrNull;
    final maxStock = product != null ? _getProductAvailableStock(product) : 0.0;

    final controller = TextEditingController(text: currentQty.toString());
    final newQty = await showDialog<double>(
      context: context,
      barrierDismissible: false,
      builder: (context) => AlertDialog(
        title: Row(
          children: [
            IconButton(
              icon: const Icon(Icons.close),
              padding: EdgeInsets.zero,
              constraints: const BoxConstraints(),
              onPressed: () => Navigator.pop(context),
            ),
            const SizedBox(width: 8),
            Expanded(
              child: Text('دەستکاری بڕی $productName', style: AppTextStyles.h3),
            ),
          ],
        ),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            AppTextField(
              controller: controller,
              keyboardType: const TextInputType.numberWithOptions(
                decimal: true,
              ),
              autofocus: true,
              labelText: 'بڕ (${Formatters.productUnit(product?.unit)})',
            ),
            const SizedBox(height: 8),
            Text(
              maxStock <= 0
                  ? 'ئەم کاڵایە لە ستۆک تەواو بووە'
                  : 'ستۆکی بەردەست: ${Formatters.quantityWithUnit(maxStock, unit: product?.unit, unitsPerCarton: product?.unitsPerCarton)}',
              style: AppTextStyles.caption.copyWith(
                color: maxStock > 0 ? AppColors.textSecondary : AppColors.danger,
                fontWeight: FontWeight.bold,
              ),
            ),
          ],
        ),
        actions: [
          ElevatedButton(
            style: ElevatedButton.styleFrom(
              backgroundColor: AppColors.primary,
              foregroundColor: Colors.white,
            ),
            onPressed: () {
              final parsed = double.tryParse(controller.text.trim());
              if (parsed != null && parsed > 0) {
                if (maxStock <= 0) {
                  AppSnackbar.show(
                    context,
                    message: 'ئەم کاڵایە زیاد نابێت لەبەر ئەوەی لە ستۆک تەواو بووە',
                    type: SnackbarType.warning,
                  );
                  return;
                }
                if (parsed > maxStock) {
                  AppSnackbar.show(
                    context,
                    message:
                        'تەنها ${Formatters.quantityWithUnit(maxStock, unit: product?.unit, unitsPerCarton: product?.unitsPerCarton)} لە ستۆک بەردەستە و ناتوانی زیاتر دیاری بکەیت',
                    type: SnackbarType.warning,
                  );
                  return;
                }
                Navigator.pop(context, parsed);
              } else {
                Navigator.pop(context);
              }
            },
            child: const Text('پاشەکەوتکردن'),
          ),
        ],
      ),
    );

    if (newQty != null && newQty > 0 && mounted) {
      _markFieldDirty('product_qty_$productId');
      setState(() {
        _cart[productId] = newQty;
      });
      _triggerDebouncedAutoSave();
    }
  }

  Future<void> _showAddReturnedItemDialog(
    List<ProductModel> allProducts,
  ) async {
    ProductModel? selectedProduct;
    final qtyController = TextEditingController(text: '1');
    final priceController = TextEditingController();
    final reasonController = TextEditingController(text: 'کاڵای بەسەرچوو');
    final searchProductController = TextEditingController();
    String? lastPriceInfo;
    bool isLoadingLastPrice = false;

    await showDialog(
      context: context,
      barrierDismissible: false,
      builder: (dialogCtx) {
        return StatefulBuilder(
          builder: (modalCtx, setDialogState) {
            final theme = Theme.of(context);
            final sellableProducts = allProducts.where((p) => !p.isParent).toList();
            final filteredProducts = searchProductController.text.trim().isEmpty
                ? sellableProducts.take(20).toList()
                : sellableProducts
                      .where((p) {
                        final q = searchProductController.text
                            .trim()
                            .toLowerCase();
                        return p.name.toLowerCase().contains(q) ||
                            p.barcode.toLowerCase().contains(q) ||
                            (p.sku != null && p.sku!.toLowerCase().contains(q));
                      })
                      .take(20)
                      .toList();

            return AlertDialog(
              title: Row(
                children: [
                  IconButton(
                    tooltip: 'داخستن',
                    icon: const Icon(Icons.close),
                    padding: EdgeInsets.zero,
                    constraints: const BoxConstraints(),
                    onPressed: () => Navigator.pop(dialogCtx),
                  ),
                  const SizedBox(width: 8),
                  const Icon(
                    Icons.assignment_return_rounded,
                    color: AppColors.danger,
                  ),
                  const SizedBox(width: 8),
                  const Expanded(
                    child: Text(
                      'تۆمارکردنی کاڵای گەڕاوە لەم پسوڵەیەدا',
                      style: AppTextStyles.h3,
                    ),
                  ),
                ],
              ),
              content: SizedBox(
                width: 450,
                child: SingleChildScrollView(
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      const Text(
                        'کاڵا دیاریبکە:',
                        style: AppTextStyles.bodyBold,
                      ),
                      const SizedBox(height: 6),
                      AppTextField(
                        controller: searchProductController,
                        labelText: 'گەڕان بەپێی ناو یان بارکۆدی کاڵا...',
                        prefixIcon: Icons.search,
                        suffixIcon: IconButton(
                          tooltip: 'سکانی بارکۆد',
                          icon: const Icon(Icons.qr_code_scanner_rounded),
                          onPressed: () {
                            CameraBarcodeScanner.show(modalCtx, (barcode) {
                              searchProductController.text = barcode.trim();
                              setDialogState(() {});
                              return true;
                            }, closeOnScan: true);
                          },
                        ),
                        onChanged: (_) => setDialogState(() {}),
                      ),
                      const SizedBox(height: 8),
                      Container(
                        height: 140,
                        decoration: BoxDecoration(
                          border: Border.all(
                            color: theme.dividerColor.withValues(alpha: 0.3),
                          ),
                          borderRadius: BorderRadius.circular(8),
                        ),
                        child: filteredProducts.isEmpty
                            ? const Center(
                                child: Text(
                                  'هیچ کاڵایەک نەدۆزرایەوە',
                                  style: AppTextStyles.caption,
                                ),
                              )
                            : ListView.separated(
                                itemCount: filteredProducts.length,
                                separatorBuilder: (context, index) =>
                                    const Divider(height: 1),
                                itemBuilder: (context, idx) {
                                  final p = filteredProducts[idx];
                                  final isSel = selectedProduct?.id == p.id;
                                  return ListTile(
                                    dense: true,
                                    selected: isSel,
                                    selectedTileColor: AppColors.danger
                                        .withValues(alpha: 0.1),
                                    title: Text(
                                      p.name,
                                      style: AppTextStyles.bodyMedium.copyWith(
                                        fontWeight: isSel
                                            ? FontWeight.bold
                                            : FontWeight.normal,
                                      ),
                                    ),
                                    subtitle: Text(
                                      '${p.unit} • ${Formatters.currency(_getProductUnitPrice(p))}',
                                      style: AppTextStyles.caption,
                                    ),
                                    onTap: () async {
                                      final fallbackP = _getProductUnitPrice(p);
                                      setDialogState(() {
                                        selectedProduct = p;
                                        priceController.text = fallbackP
                                            .toInt()
                                            .toString();
                                        lastPriceInfo = 'چاوەڕوانبە... دەرهێنانی نرخی کۆتا پسوڵە';
                                        isLoadingLastPrice = true;
                                      });

                                      if (_selectedCustomer != null &&
                                          _selectedCustomer!.id > 0) {
                                        final lastPriceData = await ref
                                            .read(customerActionsProvider)
                                            .fetchLastProductPrice(
                                              _selectedCustomer!.id,
                                              p.id,
                                              excludeOrderId:
                                                  widget.existingOrder?.id ??
                                                  _serverOrderId,
                                            );
                                        if (modalCtx.mounted &&
                                            selectedProduct?.id == p.id) {
                                          setDialogState(() {
                                            isLoadingLastPrice = false;
                                            if (lastPriceData != null &&
                                                lastPriceData['found'] ==
                                                    true) {
                                              final lp =
                                                  lastPriceData['unit_price'];
                                              final ordNum =
                                                  lastPriceData['order_number'] ??
                                                  '';
                                              final ordDate =
                                                  lastPriceData['order_date'] ??
                                                  '';
                                              if (lp != null) {
                                                priceController.text =
                                                    (lp as num)
                                                        .toInt()
                                                        .toString();
                                              }
                                              lastPriceInfo =
                                                  'نرخ لە کۆتا پسوڵە ($ordNum${ordDate.toString().isNotEmpty ? ' - $ordDate' : ''}): ${Formatters.currency((lp as num).toDouble())}';
                                            } else {
                                              lastPriceInfo = 'هیچ پسوڵەیەکی پێشوو نەدۆزرایەوە (نرخی فەرمی دانرا)';
                                            }
                                          });
                                        }
                                      } else {
                                        setDialogState(() {
                                          isLoadingLastPrice = false;
                                          lastPriceInfo = null;
                                        });
                                      }
                                    },
                                  );
                                },
                              ),
                      ),
                      if (selectedProduct != null) ...[
                        const SizedBox(height: 10),
                        Container(
                          padding: const EdgeInsets.all(8),
                          decoration: BoxDecoration(
                            color: AppColors.danger.withValues(alpha: 0.08),
                            borderRadius: BorderRadius.circular(6),
                          ),
                          child: Text(
                            'کاڵای دیاریکراو: ${selectedProduct!.name}',
                            style: AppTextStyles.bodyBold.copyWith(
                              color: AppColors.danger,
                            ),
                          ),
                        ),
                        if (lastPriceInfo != null) ...[
                          const SizedBox(height: 6),
                          Container(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 10,
                              vertical: 6,
                            ),
                            decoration: BoxDecoration(
                              color: isLoadingLastPrice
                                  ? Colors.amber.withValues(alpha: 0.1)
                                  : (lastPriceInfo!.contains('کۆتا پسوڵە')
                                        ? AppColors.success.withValues(
                                            alpha: 0.1,
                                          )
                                        : AppColors.info.withValues(
                                            alpha: 0.1,
                                          )),
                              borderRadius: BorderRadius.circular(6),
                              border: Border.all(
                                color: isLoadingLastPrice
                                    ? Colors.amber.withValues(alpha: 0.4)
                                    : (lastPriceInfo!.contains('کۆتا پسوڵە')
                                          ? AppColors.success.withValues(
                                              alpha: 0.4,
                                            )
                                          : AppColors.info.withValues(
                                              alpha: 0.3,
                                            )),
                              ),
                            ),
                            child: Row(
                              children: [
                                Icon(
                                  isLoadingLastPrice
                                      ? Icons.hourglass_top_rounded
                                      : (lastPriceInfo!.contains('کۆتا پسوڵە')
                                            ? Icons.verified_rounded
                                            : Icons.info_outline),
                                  size: 16,
                                  color: isLoadingLastPrice
                                      ? Colors.amber.shade800
                                      : (lastPriceInfo!.contains('کۆتا پسوڵە')
                                            ? AppColors.success
                                            : AppColors.info),
                                ),
                                const SizedBox(width: 6),
                                Expanded(
                                  child: Text(
                                    lastPriceInfo!,
                                    style: AppTextStyles.caption.copyWith(
                                      color: isLoadingLastPrice
                                          ? Colors.amber.shade900
                                          : (lastPriceInfo!.contains(
                                                  'کۆتا پسوڵە',
                                                )
                                                ? AppColors.success
                                                : AppColors.textSecondary),
                                      fontWeight: FontWeight.bold,
                                    ),
                                  ),
                                ),
                              ],
                            ),
                          ),
                        ],
                        const SizedBox(height: 12),
                        Row(
                          children: [
                            Expanded(
                              flex: 1,
                              child: AppTextField(
                                controller: qtyController,
                                keyboardType: const TextInputType.numberWithOptions(decimal: true),
                                labelText: 'بڕ (${Formatters.productUnit(selectedProduct?.unit)})',
                              ),
                            ),
                            const SizedBox(width: 8),
                            Expanded(
                              flex: 1,
                              child: AppTextField(
                                controller: priceController,
                                keyboardType: TextInputType.number,
                                labelText: 'نرخی دانە (د.ع)',
                              ),
                            ),
                          ],
                        ),
                        const SizedBox(height: 12),
                        Text(
                          'هۆکاری گەڕانەوە:',
                          style: AppTextStyles.caption.copyWith(
                            fontWeight: FontWeight.bold,
                          ),
                        ),
                        const SizedBox(height: 4),
                        Wrap(
                          spacing: 6,
                          children:
                              [
                                'بەسەرچوو',
                                'تێکچوو / شکاوە',
                                'داواکاری کڕیار',
                                'هەڵەی مەندوب',
                              ].map((r) {
                                return ChoiceChip(
                                  label: Text(
                                    r,
                                    style: const TextStyle(fontSize: 11),
                                  ),
                                  selected: reasonController.text == r,
                                  onSelected: (sel) {
                                    if (sel) {
                                      setDialogState(
                                        () => reasonController.text = r,
                                      );
                                    }
                                  },
                                );
                              }).toList(),
                        ),
                        const SizedBox(height: 6),
                        AppTextField(
                          controller: reasonController,
                          labelText: 'تێبینی / هۆکاری تر',
                        ),
                      ],
                    ],
                  ),
                ),
              ),
              actions: [
                ElevatedButton(
                  style: ElevatedButton.styleFrom(
                    backgroundColor: AppColors.danger,
                    foregroundColor: Colors.white,
                  ),
                  onPressed: selectedProduct == null
                      ? null
                      : () {
                          final qty =
                              double.tryParse(qtyController.text.trim()) ?? 1.0;
                          final price =
                              double.tryParse(priceController.text.trim()) ??
                              _getProductUnitPrice(selectedProduct!);
                          if (qty <= 0) {
                            AppSnackbar.show(
                              context,
                              message: 'تکایە بڕێکی دروست بنووسە',
                              type: SnackbarType.warning,
                            );
                            return;
                          }
                          final reason = reasonController.text.trim().isEmpty
                              ? null
                              : reasonController.text.trim();

                          setState(() {
                            final existingIndex = _returnedItems.indexWhere(
                              (r) => r['product_id'] == selectedProduct!.id,
                            );
                            if (existingIndex >= 0) {
                              _returnedItems[existingIndex] = {
                                'product_id': selectedProduct!.id,
                                'product_name': selectedProduct!.name,
                                'quantity': qty,
                                'unit_price': price,
                                'subtotal': qty * price,
                                'reason': reason,
                                'product_unit': selectedProduct!.unit,
                                'units_per_carton': selectedProduct!.unitsPerCarton,
                              };
                            } else {
                              _returnedItems.add({
                                'product_id': selectedProduct!.id,
                                'product_name': selectedProduct!.name,
                                'quantity': qty,
                                'unit_price': price,
                                'subtotal': qty * price,
                                'reason': reason,
                                'product_unit': selectedProduct!.unit,
                                'units_per_carton': selectedProduct!.unitsPerCarton,
                              });
                            }
                          });

                          _markFieldDirty('returned_items');
                          Navigator.pop(dialogCtx);
                          _triggerDebouncedAutoSave();
                          AppSnackbar.show(
                            context,
                            message:
                                'کاڵای گەڕاوە (${selectedProduct!.name}) تۆمارکرا لەم پسوڵەیەدا',
                            type: SnackbarType.success,
                          );
                        },
                  child: const Text('زیادکردن بۆ پسوڵە'),
                ),
              ],
            );
          },
        );
      },
    );
  }

  void _removeReturnedItem(int index) {
    if (index >= 0 && index < _returnedItems.length) {
      final name = _returnedItems[index]['product_name'];
      _markFieldDirty('returned_items');
      setState(() {
        _returnedItems.removeAt(index);
      });
      _triggerDebouncedAutoSave();
      AppSnackbar.show(
        context,
        message: 'کاڵای گەڕاوە ($name) سڕدرایەوە لە پسوڵە',
        type: SnackbarType.info,
      );
    }
  }

  Future<void> _showSpecialPriceDialog(ProductModel product) async {
    if (_selectedCustomer == null || _selectedCustomer!.id <= 0) {
      AppSnackbar.show(
        context,
        message: 'تکایە سەرەتا کڕیارێکی تۆمارکراو هەڵبژێرە بۆ دانانی نرخی تایبەت',
        type: SnackbarType.warning,
      );
      return;
    }

    final hasSpecial = _customerSpecialPrices.containsKey(product.id);
    final currentSpecial = _customerSpecialPrices[product.id];
    final customerTier = (_selectedCustomer!.priceType ?? 'N3').toUpperCase();
    final defaultPrice = customerTier == 'N1'
        ? product.priceN1
        : (customerTier == 'N3' ? product.priceN3 : product.priceN2);

    final controller = TextEditingController(
      text: hasSpecial
          ? currentSpecial!.toInt().toString()
          : defaultPrice.toInt().toString(),
    );

    double? knownCostPrice = product.costPrice > 0 ? product.costPrice : null;
    bool fetchStarted = false;
    bool dialogClosed = false;
    bool isSaving = false;
    String? inlineError;

    double? parseInputPrice() {
      final sanitized = controller.text
          .trim()
          .replaceAll(',', '')
          .replaceAll(' ', '');
      return double.tryParse(sanitized);
    }

    await showDialog(
      context: context,
      barrierDismissible: false,
      builder: (dialogCtx) => StatefulBuilder(
        builder: (modalCtx, setDialogState) {
          if (!fetchStarted && knownCostPrice == null) {
            fetchStarted = true;
            unawaited(
              ref
                  .read(customerActionsProvider)
                  .fetchSpecialPriceMinCost(_selectedCustomer!.id, product.id)
                  .then((fetched) {
                    if (!dialogClosed && modalCtx.mounted && fetched != null) {
                      setDialogState(() {
                        knownCostPrice = fetched;
                      });
                    }
                  }),
            );
          }

          final currentParsed = parseInputPrice();
          final double? activeCostPrice = knownCostPrice;
          final bool violatesKnownCost =
              activeCostPrice != null &&
              currentParsed != null &&
              currentParsed <= activeCostPrice;
          final String? warningOrError =
              inlineError ??
              (activeCostPrice != null
                  ? 'دەبێت نرخی تایبەت زیاتر بێت لە ${Formatters.currency(activeCostPrice)} .'
                  : null);
          final bool isErrorState = inlineError != null || violatesKnownCost;

          return AlertDialog(
            title: Row(
              children: [
                IconButton(
                  icon: const Icon(Icons.close),
                  padding: EdgeInsets.zero,
                  constraints: const BoxConstraints(),
                  onPressed: isSaving ? null : () => Navigator.pop(dialogCtx),
                ),
                const SizedBox(width: 8),
                const Icon(Icons.sell_outlined, color: AppColors.primary),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    'دانانی نرخی تایبەت بۆ ${_selectedCustomer!.name}',
                    style: AppTextStyles.h3,
                  ),
                ),
              ],
            ),
            content: SingleChildScrollView(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text('کاڵا: ${product.name}', style: AppTextStyles.bodyBold),
                  const SizedBox(height: 6),
                  Text(
                    'نرخی بنەڕەتی کڕیار ($customerTier): ${Formatters.currency(defaultPrice)}',
                    style: AppTextStyles.caption,
                  ),
                  if (hasSpecial) ...[
                    const SizedBox(height: 4),
                    Text(
                      'نرخی تایبەتی ئێستا: ${Formatters.currency(currentSpecial!)}',
                      style: AppTextStyles.caption.copyWith(
                        color: AppColors.primary,
                        fontWeight: FontWeight.bold,
                      ),
                    ),
                  ],
                  if (warningOrError != null) ...[
                    const SizedBox(height: 12),
                    Container(
                      width: double.infinity,
                      padding: const EdgeInsets.symmetric(
                        horizontal: 10,
                        vertical: 8,
                      ),
                      decoration: BoxDecoration(
                        color: (isErrorState
                                ? AppColors.danger
                                : AppColors.warning)
                            .withValues(alpha: 0.12),
                        borderRadius: BorderRadius.circular(8),
                        border: Border.all(
                          color: (isErrorState
                                  ? AppColors.danger
                                  : AppColors.warning)
                              .withValues(alpha: 0.5),
                        ),
                      ),
                      child: Row(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Icon(
                            isErrorState
                                ? Icons.error_outline
                                : Icons.warning_amber_rounded,
                            size: 18,
                            color: isErrorState
                                ? AppColors.danger
                                : AppColors.warning,
                          ),
                          const SizedBox(width: 8),
                          Expanded(
                            child: Text(
                              warningOrError,
                              style: AppTextStyles.caption.copyWith(
                                color: isErrorState
                                    ? AppColors.danger
                                    : AppColors.warning,
                                fontWeight: FontWeight.bold,
                              ),
                            ),
                          ),
                        ],
                      ),
                    ),
                  ],
                  const SizedBox(height: 16),
                  AppTextField(
                    controller: controller,
                    keyboardType: TextInputType.number,
                    autofocus: true,
                    labelText: 'نرخی تایبەتی نوێ (دینار)',
                    prefixIcon: Icons.monetization_on_outlined,
                    onChanged: (_) {
                      if (inlineError != null || activeCostPrice != null) {
                        setDialogState(() {
                          inlineError = null;
                        });
                      }
                    },
                  ),
                ],
              ),
            ),
            actions: [
              if (hasSpecial)
                TextButton(
                  style: TextButton.styleFrom(
                    foregroundColor: AppColors.danger,
                  ),
                  onPressed: isSaving
                      ? null
                      : () async {
                          setDialogState(() {
                            isSaving = true;
                            inlineError = null;
                          });
                          try {
                            await ref
                                .read(customerActionsProvider)
                                .deleteSpecialPrice(
                                  _selectedCustomer!.id,
                                  product.id,
                                );
                            if (mounted) {
                              setState(() {
                                _customerSpecialPrices.remove(product.id);
                              });
                              if (_cart.containsKey(product.id)) {
                                _markFieldDirty('price_type');
                                _triggerDebouncedAutoSave();
                              }
                            }
                            if (dialogCtx.mounted) {
                              Navigator.pop(dialogCtx);
                            }
                            if (mounted) {
                              AppSnackbar.show(
                                context,
                                message: 'نرخی تایبەت سڕایەوە و گەڕایەوە بۆ نرخی بنەڕەتی',
                                type: SnackbarType.info,
                              );
                            }
                          } catch (e) {
                            final msg = e
                                .toString()
                                .replaceFirst('Exception: ', '')
                                .trim();
                            if (modalCtx.mounted) {
                              setDialogState(() {
                                inlineError = 'هەڵە لە سڕینەوە: $msg';
                              });
                            }
                          } finally {
                            if (modalCtx.mounted) {
                              setDialogState(() => isSaving = false);
                            }
                          }
                        },
                  child: const Text('سڕینەوەی تایبەت'),
                ),
              ElevatedButton(
                style: ElevatedButton.styleFrom(
                  backgroundColor: AppColors.primary,
                  foregroundColor: Colors.white,
                ),
                onPressed: isSaving
                    ? null
                    : () async {
                        final parsed = parseInputPrice();
                        if (parsed == null || parsed < 0) {
                          setDialogState(() {
                            inlineError = 'تکایە نرخێکی دروست بنووسە';
                          });
                          return;
                        }
                        if (activeCostPrice != null && parsed <= activeCostPrice) {
                          setDialogState(() {
                            inlineError =
                                'دەبێت نرخی تایبەت زیاتر بێت لە ${Formatters.currency(activeCostPrice)} .';
                          });
                          return;
                        }
                        if (parsed <= 0) {
                          setDialogState(() {
                            inlineError =
                                'دەبێت نرخی تایبەت زیاتر بێت لە ${Formatters.currency(0)} .';
                          });
                          return;
                        }
                        setDialogState(() {
                          isSaving = true;
                          inlineError = null;
                        });
                        try {
                          await ref
                              .read(customerActionsProvider)
                              .setSpecialPrice(
                                _selectedCustomer!.id,
                                product.id,
                                parsed,
                              );
                          if (mounted) {
                            setState(() {
                              _customerSpecialPrices[product.id] = parsed;
                              _overridePriceType = null;
                            });
                            if (_cart.containsKey(product.id)) {
                              _markFieldDirty('price_type');
                              _triggerDebouncedAutoSave();
                            }
                          }
                          if (dialogCtx.mounted) {
                            Navigator.pop(dialogCtx);
                          }
                          if (mounted) {
                            AppSnackbar.show(
                              context,
                              message:
                                  'نرخی تایبەت بە سەرکەوتوویی بۆ ئەم کڕیارە پاشەکەوتکرا (${Formatters.currency(parsed)})',
                              type: SnackbarType.success,
                            );
                          }
                        } catch (e) {
                          final msg = e
                              .toString()
                              .replaceFirst('Exception: ', '')
                              .trim();
                          if (modalCtx.mounted) {
                            setDialogState(() {
                              inlineError = msg;
                            });
                          }
                        } finally {
                          if (modalCtx.mounted) {
                            setDialogState(() => isSaving = false);
                          }
                        }
                      },
                child: isSaving
                    ? const SizedBox(
                        width: 16,
                        height: 16,
                        child: CircularProgressIndicator(
                          strokeWidth: 2,
                          color: Colors.white,
                        ),
                      )
                    : const Text('پاشەکەوتکردن'),
              ),
            ],
          );
        },
      ),
    );
    dialogClosed = true;
    Future.delayed(const Duration(milliseconds: 300), controller.dispose);
  }

  void _scanBarcode(List<ProductModel> products) {
    CameraBarcodeScanner.show(context, (scannedBarcode) {
      final matched = products
          .where((p) => !p.isParent && (p.barcode == scannedBarcode || p.sku == scannedBarcode))
          .firstOrNull;
      if (matched != null) {
        final added = _addToCart(matched.id);
        if (added) {
          AppSnackbar.show(
            context,
            message: '${matched.name} زیادکرا بۆ سەبەتە',
            type: SnackbarType.success,
          );
        }
        return true;
      } else {
        AppSnackbar.show(
          context,
          message: 'هیچ کاڵایەک نەدۆزرایەوە بە کۆدی: $scannedBarcode',
          type: SnackbarType.error,
        );
        return false;
      }
    }, closeOnScan: false);
  }

  Future<void> _autoSaveOrder(
    AsyncValue<List<WarehouseModel>> warehousesAsync, {
    List<Map<String, dynamic>>? customItems,
    int remainingConflictRetries = 3,
  }) async {
    if (warehousesAsync.hasError || warehousesAsync.asData == null) return;
    final isCashVanSalesman =
        ref.read(authProvider).user?.isCashVanSalesman ?? false;

    final rawWarehouses = warehousesAsync.asData!.value;
    final warehouses = rawWarehouses.where((w) => w.canSell).toList();
    if (warehouses.isEmpty) return;
    if (_selectedCustomer == null) return;
    if (widget.existingOrder == null && _cart.isEmpty && _returnedItems.isEmpty) {
      return;
    }

    final warehouseId =
        _selectedWarehouseId ??
        (warehouses.any((w) => w.isMain)
            ? warehouses.firstWhere((w) => w.isMain).id
            : warehouses.first.id);

    final List<Map<String, dynamic>> itemsList = [];
    if (customItems != null) {
      itemsList.addAll(customItems);
    } else {
      _cart.forEach((productId, qty) {
        itemsList.add({
          'product_id': productId,
          'quantity': qty,
          'notes': _cartNotes[productId],
        });
      });
    }

    final List<Map<String, dynamic>> retList = [];
    for (var ret in _returnedItems) {
      retList.add({
        'product_id': ret['product_id'],
        'quantity': ret['quantity'],
        'unit_price': ret['unit_price'],
        'reason': ret['reason'],
      });
    }

    final String sharedKey =
        _sharedKey ?? 'order_${DateTime.now().microsecondsSinceEpoch}';
    final int version = _currentVersion;
    final int mutationSeqAtStart = _localMutationSeq;

    final payload = {
      'customer_id': _selectedCustomer!.id,
      'warehouse_id': warehouseId,
      'status': isCashVanSalesman ? 'IN_DELIVERY' : 'PACKING',
      'discount_type': isCashVanSalesman ? 'FIXED' : _discountType,
      'discount_percent': isCashVanSalesman
          ? 0
          : _discountType == 'PERCENT'
          ? _discountValue
          : null,
      'discount_amount': isCashVanSalesman
          ? 0
          : _discountType == 'FIXED'
          ? _discountValue
          : null,
      'shared_key': sharedKey,
      'version': version,
      'price_type':
          _overridePriceType ?? _selectedCustomer?.priceType?.toUpperCase(),
      'is_manual_price_type': _overridePriceType != null,
      'notes': _notesController.text.trim().isEmpty
          ? null
          : _notesController.text.trim(),
      'items': itemsList,
      'returned_items': retList,
    };

    bool didRetry = false;
    if (mounted) {
      setState(() {
        _isSaving = true;
        _pendingRemoteOrderSync = false;
        _pendingRemoteSideEventSync = false;
        if (_lastChangedField != null) {
          _fieldStates[_lastChangedField!] = 'saving';
        }
      });
    }

    try {
      final OrderModel savedOrder;
      if (_hasSavedOnce && _serverOrderId != null) {
        savedOrder = await ref
            .read(orderActionsProvider)
            .updateOrder(_serverOrderId!, payload);
      } else {
        savedOrder = await ref
            .read(orderActionsProvider)
            .createOrder(payload);
        _serverOrderId = savedOrder.id;
        _hasSavedOnce = true;
        _subscribeToOrderPusher(savedOrder.id);
      }

      _currentVersion = savedOrder.version;
      _lastKnownServerStatus = savedOrder.status.toUpperCase();

      if (mounted) {
        _serverSavedQuantities.clear();
        if (savedOrder.items.isNotEmpty) {
          for (final item in savedOrder.items) {
            _serverSavedQuantities[item.productId] = item.quantity;
          }
        } else {
          for (final item in itemsList) {
            final pid = item['product_id'] as int;
            final q = (item['quantity'] as num).toDouble();
            _serverSavedQuantities[pid] = q;
          }
        }

        final bool editedMidFlight = _localMutationSeq != mutationSeqAtStart;

        setState(() {
          _failureCount = 0;
          _timerPausedForRetry = false;

          if (!editedMidFlight) {
            _dirtyFields.clear();
            _fieldMutationSeq.clear();
          } else {
            _dirtyFields.removeWhere(
              (f) => (_fieldMutationSeq[f] ?? 0) <= mutationSeqAtStart,
            );
          }

          _fieldStates.removeWhere(
            (key, value) =>
                !_dirtyFields.contains(key) &&
                (key.startsWith('product_qty_') ||
                    key.startsWith('product_note_') ||
                    key == 'customer' ||
                    key == 'price_type' ||
                    key == 'warehouse' ||
                    key == 'discount' ||
                    key == 'order_notes' ||
                    key == 'returned_items'),
          );
          _fieldErrors.removeWhere(
            (key, value) =>
                !_dirtyFields.contains(key) &&
                (key.startsWith('product_qty_') ||
                    key.startsWith('product_note_') ||
                    key == 'customer' ||
                    key == 'price_type' ||
                    key == 'warehouse' ||
                    key == 'discount' ||
                    key == 'order_notes' ||
                    key == 'returned_items'),
          );
        });
        if (!editedMidFlight && _lastChangedField != null) {
          _setFieldState(_lastChangedField!, 'success');
          _lastChangedField = null;
        } else if (editedMidFlight && _debounceTimer == null) {
          _triggerDebouncedAutoSave();
        }
      }
    } catch (e) {
      final isConflict = _isConcurrencyConflictError(e);
      final isStockError = !isConflict && _isStockInsufficientError(e);
      bool adoptedFromCreate = false;

      if (isConflict &&
          !_hasSavedOnce &&
          e is OrderConcurrencyConflictException &&
          e.orderId != null) {
        _serverOrderId = e.orderId;
        _hasSavedOnce = true;
        adoptedFromCreate = true;
        _subscribeToOrderPusher(e.orderId!);
      }

      if ((isConflict || isStockError) && _hasSavedOnce && _serverOrderId != null) {
        final previousVersion = version;
        final latestOrder = await _mergeLatestServerOrder(
          _serverOrderId!,
          mergePendingLocalChanges: true,
        );
        _pendingRemoteOrderSync = false;
        _pendingRemoteSideEventSync = false;
        if (remainingConflictRetries > 0 &&
            latestOrder != null &&
            (latestOrder.version > previousVersion || adoptedFromCreate) &&
            mounted) {
          didRetry = true;
          await _autoSaveOrder(
            warehousesAsync,
            customItems: customItems,
            remainingConflictRetries: remainingConflictRetries - 1,
          );
          return;
        }
      }

      final errorMsg = e.toString().replaceAll('Exception:', '').trim();
      if (mounted) {
        setState(() {
          _timerPausedForRetry = true;
          _secondsRemaining = 10; // Freeze at 10 for manual retry trigger
          _failureCount++;
        });

        if (_lastChangedField != null) {
          _setFieldState(_lastChangedField!, 'error', error: errorMsg);
        }

        final productsAsync = ref.read(productsListProvider);
        final allProducts = productsAsync.asData?.value ?? <ProductModel>[];

        _showFailedSavePersistentDialog(
          customerName: _selectedCustomer?.name ?? 'کڕیاری نادیار',
          items: itemsList,
          allProducts: allProducts,
          errorMessage: errorMsg,
        );

        _lastChangedField = null;
      }
    } finally {
      if (!didRetry && mounted) {
        setState(() {
          _isSaving = false;
        });
        _flushPendingRemoteOrderSyncIfNeeded();
      }
    }
  }

  void _showFailedSavePersistentDialog({
    required String customerName,
    required List<Map<String, dynamic>> items,
    required List<ProductModel> allProducts,
    required String errorMessage,
  }) {
    if (!mounted) return;

    final List<Map<String, dynamic>> localItems = List.from(items);

    showDialog(
      context: context,
      barrierDismissible: false, // User must dismiss manually
      builder: (BuildContext dialogContext) {
        return StatefulBuilder(
          builder: (BuildContext builderContext, setDialogState) {
            final theme = Theme.of(context);
            int? retryingProductId;

            Future<void> retrySingleItem(
              int prodId,
              double qty, {
              int remainingConflictRetries = 2,
            }) async {
              setDialogState(() {
                retryingProductId = prodId;
              });

              try {
                final List<Map<String, dynamic>> itemsToSave = [];
                _cart.forEach((id, q) {
                  final isFailed = localItems.any(
                    (item) => item['product_id'] == id,
                  );
                  if ((!isFailed || id == prodId) && q > 0) {
                    itemsToSave.add({
                      'product_id': id,
                      'quantity': q,
                      'notes': _cartNotes[id],
                    });
                  }
                });

                final warehousesAsync = ref.read(warehouseListProvider);
                final warehouses = warehousesAsync.asData?.value ?? [];
                final warehouseId =
                    _selectedWarehouseId ??
                    (warehouses.any((w) => w.isMain)
                        ? warehouses.firstWhere((w) => w.isMain).id
                        : warehouses.isNotEmpty
                        ? warehouses.first.id
                        : 1);

                final List<Map<String, dynamic>> retList = _returnedItems
                    .map(
                      (ret) => {
                        'product_id': ret['product_id'],
                        'quantity': ret['quantity'],
                        'unit_price': ret['unit_price'],
                        'reason': ret['reason'],
                      },
                    )
                    .toList();

                final payload = {
                  'customer_id': _selectedCustomer!.id,
                  'warehouse_id': warehouseId,
                  'status':
                      (ref.read(authProvider).user?.isCashVanSalesman ?? false)
                      ? 'IN_DELIVERY'
                      : 'PACKING',
                  'discount_type':
                      (ref.read(authProvider).user?.isCashVanSalesman ?? false)
                      ? 'FIXED'
                      : _discountType,
                  'discount_percent':
                      (ref.read(authProvider).user?.isCashVanSalesman ?? false)
                      ? 0
                      : _discountType == 'PERCENT'
                      ? _discountValue
                      : null,
                  'discount_amount':
                      (ref.read(authProvider).user?.isCashVanSalesman ?? false)
                      ? 0
                      : _discountType == 'FIXED'
                      ? _discountValue
                      : null,
                  'price_type':
                      _overridePriceType ??
                      _selectedCustomer?.priceType?.toUpperCase(),
                  'is_manual_price_type': _overridePriceType != null,
                  'shared_key':
                      _sharedKey ??
                      'order_${DateTime.now().microsecondsSinceEpoch}',
                  'version': _currentVersion,
                  'notes': _notesController.text.trim().isEmpty
                      ? null
                      : _notesController.text.trim(),
                  'items': itemsToSave,
                  'returned_items': retList,
                };

                final OrderModel savedOrder;
                if (_hasSavedOnce && _serverOrderId != null) {
                  savedOrder = await ref
                      .read(orderActionsProvider)
                      .updateOrder(_serverOrderId!, payload);
                } else {
                  savedOrder = await ref
                      .read(orderActionsProvider)
                      .createOrder(payload);
                  _serverOrderId = savedOrder.id;
                  _hasSavedOnce = true;
                  _subscribeToOrderPusher(savedOrder.id);
                }
                _currentVersion = savedOrder.version;
                _lastKnownServerStatus = savedOrder.status.toUpperCase();

                if (mounted) {
                  _serverSavedQuantities.clear();
                  for (final item in savedOrder.items) {
                    _serverSavedQuantities[item.productId] = item.quantity;
                  }
                  setState(() {
                    _dirtyFields.remove('product_qty_$prodId');
                    _dirtyFields.remove('product_note_$prodId');
                    _fieldStates.remove('product_qty_$prodId');
                    _fieldErrors.remove('product_qty_$prodId');
                  });

                  setDialogState(() {
                    localItems.removeWhere(
                      (item) => item['product_id'] == prodId,
                    );
                    retryingProductId = null;
                  });

                  if (localItems.isEmpty) {
                    setState(() {
                      _failureCount = 0;
                      _timerPausedForRetry = false;
                      _secondsRemaining = 0;
                      _dirtyFields.clear();
                      _fieldMutationSeq.clear();
                      _fieldStates.removeWhere(
                        (key, value) =>
                            key.startsWith('product_qty_') ||
                            key.startsWith('product_note_') ||
                            key == 'customer' ||
                            key == 'price_type' ||
                            key == 'warehouse' ||
                            key == 'discount' ||
                            key == 'order_notes' ||
                            key == 'returned_items',
                      );
                      _fieldErrors.removeWhere(
                        (key, value) =>
                            key.startsWith('product_qty_') ||
                            key.startsWith('product_note_') ||
                            key == 'customer' ||
                            key == 'price_type' ||
                            key == 'warehouse' ||
                            key == 'discount' ||
                            key == 'order_notes' ||
                            key == 'returned_items',
                      );
                    });
                    Navigator.pop(context);
                    AppSnackbar.show(
                      context,
                      message: 'هەموو کاڵاکان بە سەرکەوتوویی پاشەکەوتکران',
                      type: SnackbarType.success,
                    );
                  } else {
                    AppSnackbar.show(
                      context,
                      message: 'کاڵاکە بە سەرکەوتوویی پاشەکەوتکرا',
                      type: SnackbarType.success,
                    );
                  }
                }
              } catch (e) {
                if (_isConcurrencyConflictError(e) &&
                    _hasSavedOnce &&
                    _serverOrderId != null) {
                  final previousVersion = _currentVersion;
                  final latestOrder = await _mergeLatestServerOrder(
                    _serverOrderId!,
                    mergePendingLocalChanges: true,
                  );
                  if (remainingConflictRetries > 0 &&
                      latestOrder != null &&
                      latestOrder.version > previousVersion &&
                      mounted) {
                    return retrySingleItem(
                      prodId,
                      _cart[prodId] ?? qty,
                      remainingConflictRetries: remainingConflictRetries - 1,
                    );
                  }
                }
                if (mounted) {
                  final errorMsg = e
                      .toString()
                      .replaceAll('Exception:', '')
                      .trim();
                  setDialogState(() {
                    retryingProductId = null;
                  });
                  AppSnackbar.show(
                    context,
                    message: 'پاشەکەوتکردنی کاڵاکە سەرکەوتوو نەبوو: $errorMsg',
                    type: SnackbarType.error,
                  );
                }
              }
            }

            void deleteSingleItem(int prodId) {
              setState(() {
                _cart.remove(prodId);
                _cartNotes.remove(prodId);
                _dirtyFields.remove('product_qty_$prodId');
                _dirtyFields.remove('product_note_$prodId');
                _syncNoteControllers();
              });
              setDialogState(() {
                localItems.removeWhere((item) => item['product_id'] == prodId);
              });

              AppSnackbar.show(
                context,
                message: 'کاڵاکە لە پسوڵە سڕایەوە',
                type: SnackbarType.info,
              );

              if (localItems.isEmpty) {
                setState(() {
                  _failureCount = 0;
                  _timerPausedForRetry = false;
                  _secondsRemaining = 0;
                  _fieldStates.removeWhere(
                    (key, value) =>
                        key.startsWith('product_qty_') ||
                        key.startsWith('product_note_') ||
                        key == 'customer' ||
                        key == 'warehouse' ||
                        key == 'discount' ||
                        key == 'order_notes',
                  );
                  _fieldErrors.removeWhere(
                    (key, value) =>
                        key.startsWith('product_qty_') ||
                        key.startsWith('product_note_') ||
                        key == 'customer' ||
                        key == 'warehouse' ||
                        key == 'discount' ||
                        key == 'order_notes',
                  );
                });
                Navigator.pop(context);
              }
            }

            return Dialog(
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(16),
              ),
              backgroundColor: theme.colorScheme.surface,
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 480),
                child: Padding(
                  padding: const EdgeInsets.all(20),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      Row(
                        children: [
                          IconButton(
                            icon: const Icon(Icons.close),
                            tooltip: 'داخستن',
                            padding: EdgeInsets.zero,
                            constraints: const BoxConstraints(),
                            onPressed: () => Navigator.pop(dialogContext),
                          ),
                          const SizedBox(width: 8),
                          Container(
                            padding: const EdgeInsets.all(8),
                            decoration: BoxDecoration(
                              color: AppColors.danger.withValues(alpha: 0.1),
                              shape: BoxShape.circle,
                            ),
                            child: const Icon(
                              Icons.error_outline,
                              color: AppColors.danger,
                              size: 28,
                            ),
                          ),
                          const SizedBox(width: 12),
                          Expanded(
                            child: Text(
                              'کێشە لە پاشەکەوتکردنی خۆکار',
                              style: AppTextStyles.h3.copyWith(
                                color: theme.colorScheme.onSurface,
                                fontWeight: FontWeight.bold,
                              ),
                            ),
                          ),
                        ],
                      ),
                      const SizedBox(height: 16),

                      // Error details container
                      Container(
                        padding: const EdgeInsets.all(12),
                        decoration: BoxDecoration(
                          color: AppColors.danger.withValues(alpha: 0.08),
                          borderRadius: BorderRadius.circular(8),
                          border: Border.all(
                            color: AppColors.danger.withValues(alpha: 0.2),
                          ),
                        ),
                        child: Text(
                          'هەڵەی سیستەم: $errorMessage',
                          style: AppTextStyles.bodyMedium.copyWith(
                            color: AppColors.danger,
                            fontWeight: FontWeight.bold,
                          ),
                        ),
                      ),
                      const SizedBox(height: 16),

                      // Invoice Details Title
                      Text(
                        'زانیارییەکانی پسوڵە:',
                        style: AppTextStyles.bodyBold.copyWith(
                          color: theme.colorScheme.onSurfaceVariant,
                        ),
                      ),
                      const SizedBox(height: 8),

                      // Customer row
                      Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 12,
                          vertical: 10,
                        ),
                        decoration: BoxDecoration(
                          color: theme.colorScheme.surfaceContainerHigh,
                          borderRadius: BorderRadius.circular(8),
                        ),
                        child: Row(
                          children: [
                            const Icon(
                              Icons.person_outline,
                              size: 18,
                              color: Colors.grey,
                            ),
                            const SizedBox(width: 8),
                            Expanded(
                              child: Text(
                                'ناوی کڕیار: $customerName',
                                style: AppTextStyles.bodyMedium.copyWith(
                                  fontWeight: FontWeight.bold,
                                ),
                              ),
                            ),
                          ],
                        ),
                      ),
                      const SizedBox(height: 16),

                      // Products title
                      Text(
                        _failureCount >= 2
                            ? 'لیستی کاڵاکان (کرداری یەک بە یەک یان سڕینەوە):'
                            : 'لیستی کاڵاکان و بڕی نێردراو:',
                        style: AppTextStyles.bodyBold.copyWith(
                          color: theme.colorScheme.onSurfaceVariant,
                        ),
                      ),
                      const SizedBox(height: 8),

                      // Product items list
                      Flexible(
                        child: Container(
                          constraints: const BoxConstraints(maxHeight: 180),
                          child: ListView.separated(
                            shrinkWrap: true,
                            itemCount: localItems.length,
                            separatorBuilder: (context, index) =>
                                const SizedBox(height: 6),
                            itemBuilder: (context, index) {
                              final item = localItems[index];
                              final prodId = item['product_id'] as int;
                              final qty = (item['quantity'] as num).toDouble();
                              final product = allProducts
                                  .where((p) => p.id == prodId)
                                  .firstOrNull;
                              final prodName =
                                  product?.name ??
                                  'کاڵای نادیار (کۆد: $prodId)';
                              final unit = product?.unit ?? 'دانە';

                              return Container(
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 12,
                                  vertical: 8,
                                ),
                                decoration: BoxDecoration(
                                  color: theme.colorScheme.surfaceContainer,
                                  borderRadius: BorderRadius.circular(8),
                                  border: Border.all(
                                    color: theme.colorScheme.outlineVariant
                                        .withValues(alpha: 0.5),
                                  ),
                                ),
                                child: Row(
                                  children: [
                                    Expanded(
                                      child: Column(
                                        crossAxisAlignment:
                                            CrossAxisAlignment.start,
                                        mainAxisSize: MainAxisSize.min,
                                        children: [
                                          Text(
                                            prodName,
                                            style: AppTextStyles.bodyMedium
                                                .copyWith(
                                                  fontWeight: FontWeight.w600,
                                                ),
                                            overflow: TextOverflow.ellipsis,
                                          ),
                                          const SizedBox(height: 2),
                                          Text(
                                            '$qty $unit',
                                            style: AppTextStyles.caption
                                                .copyWith(
                                                  color:
                                                      theme.colorScheme.primary,
                                                  fontWeight: FontWeight.bold,
                                                ),
                                          ),
                                        ],
                                      ),
                                    ),
                                    if (_failureCount >= 2) ...[
                                      if (retryingProductId == prodId)
                                        const SizedBox(
                                          width: 20,
                                          height: 20,
                                          child: CircularProgressIndicator(
                                            strokeWidth: 2,
                                            valueColor:
                                                AlwaysStoppedAnimation<Color>(
                                                  AppColors.primary,
                                                ),
                                          ),
                                        )
                                      else ...[
                                        IconButton(
                                          icon: const Icon(
                                            Icons.cloud_upload_outlined,
                                            color: AppColors.success,
                                            size: 20,
                                          ),
                                          tooltip: 'تەنها ناردنی ئەم کاڵایە',
                                          padding: EdgeInsets.zero,
                                          constraints: const BoxConstraints(),
                                          onPressed: () =>
                                              retrySingleItem(prodId, qty),
                                        ),
                                        const SizedBox(width: 12),
                                        IconButton(
                                          icon: const Icon(
                                            Icons.delete_outline,
                                            color: AppColors.danger,
                                            size: 20,
                                          ),
                                          tooltip: 'سڕینەوە لە پسوڵە',
                                          padding: EdgeInsets.zero,
                                          constraints: const BoxConstraints(),
                                          onPressed: () =>
                                              deleteSingleItem(prodId),
                                        ),
                                      ],
                                    ] else ...[
                                      Container(
                                        padding: const EdgeInsets.symmetric(
                                          horizontal: 8,
                                          vertical: 2,
                                        ),
                                        decoration: BoxDecoration(
                                          color: theme
                                              .colorScheme
                                              .primaryContainer
                                              .withValues(alpha: 0.3),
                                          borderRadius: BorderRadius.circular(
                                            12,
                                          ),
                                        ),
                                        child: Text(
                                          '$qty $unit',
                                          style: AppTextStyles.bodyBold
                                              .copyWith(
                                                color:
                                                    theme.colorScheme.primary,
                                                fontSize: 12,
                                              ),
                                        ),
                                      ),
                                    ],
                                  ],
                                ),
                              );
                            },
                          ),
                        ),
                      ),
                      const SizedBox(height: 20),

                      // Action Buttons
                      ElevatedButton.icon(
                        style: ElevatedButton.styleFrom(
                          backgroundColor: AppColors.primary,
                          foregroundColor: Colors.white,
                          padding: const EdgeInsets.symmetric(vertical: 12),
                          shape: RoundedRectangleBorder(
                            borderRadius: BorderRadius.circular(8),
                          ),
                        ),
                        onPressed: () async {
                          Navigator.pop(dialogContext);
                          if (_hasSavedOnce && _serverOrderId != null) {
                            await _mergeLatestServerOrder(
                              _serverOrderId!,
                              mergePendingLocalChanges: true,
                            );
                          } else if (_cart.isNotEmpty) {
                            await Future.wait(
                              _cart.keys.map(
                                (pid) => ref
                                    .read(productsListProvider.notifier)
                                    .refreshSingleProduct(pid),
                              ),
                            );
                          }
                          if (!mounted) return;
                          final products =
                              ref.read(productsListProvider).asData?.value ?? [];
                          setState(() {
                            for (var entry in _cart.entries.toList()) {
                              final prod = products
                                  .where((p) => p.id == entry.key)
                                  .firstOrNull;
                              if (prod != null) {
                                final maxStock =
                                    _getProductAvailableStock(prod);
                                if (maxStock <= 0) {
                                  _cart.remove(entry.key);
                                  _cartNotes.remove(entry.key);
                                } else if (entry.value > maxStock) {
                                  _cart[entry.key] = maxStock;
                                }
                              }
                            }
                            _syncNoteControllers();
                            _failureCount = 0;
                            _timerPausedForRetry = false;
                          });
                          _triggerAutoSave();
                        },
                        icon: const Icon(Icons.auto_fix_high_rounded, size: 18),
                        label: const Text(
                          'ڕێکخستنەوەی بڕ بەپێی ستۆکی بەردەست',
                          style: TextStyle(
                            fontFamily: 'KJino',
                            fontWeight: FontWeight.bold,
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
      },
    );
  }

  void _triggerAutoSave() {
    _debounceTimer?.cancel();
    _countdownTimer?.cancel();
    if (mounted) {
      setState(() {
        _secondsRemaining = 0;
        _timerPausedForRetry = false;
      });
    }
    final productsAsync = ref.read(productsListProvider);
    final warehousesAsync = ref.read(warehouseListProvider);
    if (productsAsync.asData != null && warehousesAsync.asData != null) {
      _autoSaveOrder(warehousesAsync);
    }
  }

  void _triggerDebouncedAutoSave() {
    _debounceTimer?.cancel();
    _countdownTimer?.cancel();

    if (mounted) {
      setState(() {
        _secondsRemaining = 10;
        _timerPausedForRetry = false;
      });
    }

    _countdownTimer = Timer.periodic(const Duration(seconds: 1), (timer) {
      if (!mounted) {
        timer.cancel();
        return;
      }
      setState(() {
        if (_secondsRemaining > 1) {
          _secondsRemaining--;
        } else {
          _secondsRemaining = 0;
          timer.cancel();
        }
      });
    });

    _debounceTimer = Timer(const Duration(seconds: 10), () {
      _countdownTimer?.cancel();
      if (mounted) {
        setState(() {
          _secondsRemaining = 0;
        });
      }
      _triggerAutoSave();
    });
  }

  @override
  Widget build(BuildContext context) {
    return PermissionGuard(
      permission: 'orders.create',
      child: PopScope(
        canPop: true,
        onPopInvokedWithResult: (didPop, result) {
          if (_debounceTimer?.isActive == true) {
            _debounceTimer?.cancel();
            _triggerAutoSave();
          }
        },
        child: _buildScaffold(context),
      ),
    );
  }

  Widget _buildScaffold(BuildContext context) {
    final theme = Theme.of(context);
    final isDark = theme.brightness == Brightness.dark;
    final productsAsync = ref.watch(productsListProvider);
    final customersAsync = ref.watch(customerListProvider);
    final warehousesAsync = ref.watch(warehouseListProvider);

    ref.listen<AsyncValue<List<OrderModel>>>(ordersListProvider, (_, next) {
      final serverId = _serverOrderId;
      if (serverId == null || !mounted) return;
      final orders = next.asData?.value;
      if (orders == null) return;
      final matchingOrder = orders.where((o) => o.id == serverId).firstOrNull;
      if (matchingOrder == null) return;

      final matchingStatus = matchingOrder.status.toUpperCase();
      if (matchingOrder.version > _currentVersion ||
          (_lastKnownServerStatus != null &&
              matchingStatus != _lastKnownServerStatus)) {
        if (_isSaving) {
          _pendingRemoteOrderSync = true;
          return;
        }
        final hasPendingEdits =
            _debounceTimer != null ||
            _timerPausedForRetry ||
            _dirtyFields.isNotEmpty;
        _applyServerOrderSnapshot(
          matchingOrder,
          mergePendingLocalChanges: hasPendingEdits,
        );
      }
    });

    ref.listen<AsyncValue<List<Customer>>>(customerListProvider, (_, next) {
      final selected = _selectedCustomer;
      if (selected == null || selected.id <= 0) return;
      final customers = next.asData?.value;
      if (customers == null) return;
      final updated = customers.where((c) => c.id == selected.id).firstOrNull;
      if (updated == null) return;

      final specialChanged =
          updated.specialPrices.length != selected.specialPrices.length ||
          updated.specialPrices.entries.any(
            (e) => selected.specialPrices[e.key] != e.value,
          );
      final changed =
          updated.name != selected.name ||
          updated.phone != selected.phone ||
          updated.address != selected.address ||
          updated.balance != selected.balance ||
          updated.creditLimit != selected.creditLimit ||
          updated.priceType != selected.priceType ||
          updated.permanentDiscount != selected.permanentDiscount ||
          specialChanged;

      if (changed && mounted) {
        setState(() {
          _selectedCustomer = updated;
          if (specialChanged) {
            _customerSpecialPrices = updated.specialPrices.isNotEmpty
                ? Map<int, double>.from(updated.specialPrices)
                : {};
          }
        });
        if (specialChanged && updated.specialPrices.isEmpty) {
          _fetchSpecialPricesForCustomer(updated.id);
        }
      }
    });

    final currentUser = ref.watch(authProvider).user;
    final isSalesman = currentUser?.isSalesman ?? false;
    final assignedWarehouseId =
        currentUser?.warehouseId ??
        ref.watch(myAssignedVanWarehouseProvider)?.id;
    if (isSalesman &&
        assignedWarehouseId != null &&
        _selectedWarehouseId != assignedWarehouseId) {
      _selectedWarehouseId = assignedWarehouseId;
    }

    final effectiveWhId = _getEffectiveWarehouseId();
    final rawProducts = productsAsync.asData?.value ?? [];
    final allProducts = isSalesman && effectiveWhId == null
        ? <ProductModel>[]
        : rawProducts;

    return Scaffold(
      appBar: AppBar(
        leadingWidth: GardiAppBarLeading.backWithLogoWidth,
        leading: GardiAppBarLeading(
          showBackButton: true,
          onRefresh: () async {
            ref.invalidate(customerListProvider);
            final customerId = _selectedCustomer?.id;
            if (customerId != null) {
              await _fetchSpecialPricesForCustomer(customerId);
            }
            await ref
                .read(productsListProvider.notifier)
                .refreshProductsSilently();
          },
        ),
        titleSpacing: 0,
        centerTitle: false,
        title: Padding(
          padding: const EdgeInsetsDirectional.only(start: 8, end: 12),
          child: Row(
            children: [
              Expanded(
                child: SizedBox(
                  height: 42,
                  child: _buildCustomerSelectionDropdown(customersAsync),
                ),
              ),
              const SizedBox(width: 4),
              IconButton(
                icon: const Icon(Icons.person_add_alt_1_outlined, size: 20),
                tooltip: 'تۆمارکردنی کڕیاری نوێ',
                onPressed: () async {
                  final result = await showDialog<dynamic>(
                    context: context,
                    barrierDismissible: false,
                    builder: (context) => const CustomerFormDialog(),
                  );
                  if (result != null && result is Customer && mounted) {
                    _markFieldDirty('customer');
                    setState(() {
                      _selectedCustomer = result;
                    });
                    _fetchSpecialPricesForCustomer(result.id);
                    _triggerDebouncedAutoSave();
                  }
                },
              ),
              const SizedBox(width: 4),
              _buildPriceTypeBadge(),
              if (_secondsRemaining > 0 || _timerPausedForRetry) ...[
                const SizedBox(width: 8),
                InkWell(
                  onTap: _timerPausedForRetry ? _triggerAutoSave : null,
                  borderRadius: BorderRadius.circular(8),
                  child: Container(
                    height: 42,
                    padding: const EdgeInsets.symmetric(horizontal: 10),
                    decoration: BoxDecoration(
                      color: _timerPausedForRetry
                          ? theme.colorScheme.error.withValues(alpha: 0.15)
                          : (isDark ? AppColors.warningDark : Colors.orange)
                                .withValues(alpha: 0.15),
                      borderRadius: BorderRadius.circular(8),
                      border: Border.all(
                        color: _timerPausedForRetry
                            ? theme.colorScheme.error.withValues(alpha: 0.4)
                            : (isDark ? AppColors.warningDark : Colors.orange)
                                  .withValues(alpha: 0.4),
                      ),
                    ),
                    alignment: Alignment.center,
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Icon(
                          _timerPausedForRetry
                              ? Icons.refresh
                              : Icons.timer_outlined,
                          size: 16,
                          color: _timerPausedForRetry
                              ? theme.colorScheme.error
                              : (isDark
                                    ? AppColors.warningDark
                                    : Colors.orange),
                        ),
                        const SizedBox(width: 6),
                        Text(
                          '$_secondsRemaining',
                          style: AppTextStyles.bodyBold.copyWith(
                            color: _timerPausedForRetry
                                ? theme.colorScheme.error
                                : (isDark
                                      ? AppColors.warningDark
                                      : Colors.orange),
                            fontSize: 13,
                            fontWeight: FontWeight.bold,
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ],
              if (_isSaving) ...[
                const SizedBox(width: 8),
                SizedBox(
                  width: 16,
                  height: 16,
                  child: CircularProgressIndicator(
                    strokeWidth: 2,
                    valueColor: AlwaysStoppedAnimation<Color>(
                      theme.colorScheme.primary,
                    ),
                  ),
                ),
              ],
            ],
          ),
        ),
      ),
      body: LayoutBuilder(
        builder: (context, constraints) {
          final isDesktopOrTablet =
              constraints.maxWidth >= AppBreakpoints.tabletMin;

          return Column(
            children: [
              // 1. Customer & Warehouse Selection Bar
              _buildTopBar(customersAsync, warehousesAsync),

              // 2. Product selection & Cart Split
              Expanded(
                child: isDesktopOrTablet
                    ? Row(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Expanded(
                            flex: 2,
                            child: _buildProductSelectionSection(productsAsync),
                          ),
                          const VerticalDivider(width: 1, thickness: 1),
                          Expanded(
                            flex: 1,
                            child: _buildCartPanel(allProducts),
                          ),
                        ],
                      )
                    : Column(
                        children: [
                          if (productsAsync.isLoading)
                            const LinearProgressIndicator(),
                          Expanded(child: _buildCartPanel(allProducts)),
                        ],
                      ),
              ),
            ],
          );
        },
      ),
    );
  }

  Widget _buildTopBar(
    AsyncValue<List<Customer>> customersAsync,
    AsyncValue<List<WarehouseModel>> warehousesAsync,
  ) {
    final theme = Theme.of(context);
    final currentUser = ref.watch(authProvider).user;
    final isSalesman = currentUser?.isSalesman ?? false;

    return Container(
      padding: const EdgeInsets.only(
        left: AppSpacing.md,
        right: AppSpacing.md,
        top: AppSpacing.sm,
        bottom: 2.0,
      ),
      color: theme.colorScheme.surfaceContainerLow,
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.center,
        children: [
          if (!isSalesman && currentUser?.isCashVan != true)
            Expanded(
              flex: 2,
              child: warehousesAsync.when(
                loading: () => const SizedBox(
                  height: 48,
                  child: Center(
                    child: CircularProgressIndicator(strokeWidth: 2),
                  ),
                ),
                error: (err, _) => const Text('هەڵە لە کۆگا'),
                data: (warehouses) {
                  if (warehouses.isEmpty) {
                    return const Text('کۆگا نییە');
                  }
                  final selectedId =
                      _selectedWarehouseId ??
                      (warehouses.any((w) => w.isMain)
                          ? warehouses.firstWhere((w) => w.isMain).id
                          : warehouses.first.id);

                  return DropdownButtonFormField<int>(
                    key: ValueKey(selectedId),
                    isExpanded: true,
                    initialValue: warehouses.any((w) => w.id == selectedId)
                        ? selectedId
                        : warehouses.first.id,
                    dropdownColor: theme.colorScheme.surface,
                    decoration: InputDecoration(
                      labelText: 'دیاریکردنی کۆگا',
                      prefixIcon: const Icon(
                        Icons.warehouse_outlined,
                        size: 20,
                      ),
                      suffixIcon: _buildFieldStatusIcon('warehouse'),
                      border: const OutlineInputBorder(),
                      contentPadding: const EdgeInsets.symmetric(
                        horizontal: 8,
                        vertical: 8,
                      ),
                    ),
                    style: theme.textTheme.bodyMedium,
                    items: warehouses.map((w) {
                      return DropdownMenuItem<int>(
                        value: w.id,
                        child: Text(
                          w.name,
                          style: const TextStyle(fontSize: 11),
                          overflow: TextOverflow.ellipsis,
                        ),
                      );
                    }).toList(),
                    onChanged: (val) {
                      if (val != null) {
                        _markFieldDirty('warehouse');
                        setState(() {
                          _selectedWarehouseId = val;
                          final products =
                              ref.read(productsListProvider).asData?.value ?? [];
                          final List<String> adjusted = [];
                          _cart.keys.toList().forEach((pid) {
                            final p = products
                                .where((prod) => prod.id == pid)
                                .firstOrNull;
                            if (p != null) {
                              final maxStock = p.getStockForWarehouse(val);
                              final currentQty = _cart[pid] ?? 0.0;
                              if (maxStock <= 0) {
                                _cart.remove(pid);
                                _cartNotes.remove(pid);
                                adjusted.add(
                                    '${p.name} (لە کۆگای نوێ بەردەست نییە و سڕایەوە)');
                              } else if (currentQty > maxStock) {
                                _cart[pid] = maxStock;
                                adjusted.add(
                                    '${p.name} (بڕەکەی کەمکرایەوە بۆ ${Formatters.quantityWithUnit(maxStock, unit: p.unit, unitsPerCarton: p.unitsPerCarton)})');
                              }
                            }
                          });
                          if (adjusted.isNotEmpty) {
                            AppSnackbar.show(
                              context,
                              message: adjusted.join('\n'),
                              type: SnackbarType.warning,
                            );
                          }
                        });
                        _triggerDebouncedAutoSave();
                      }
                    },
                  );
                },
              ),
            )
          else
            Expanded(
              flex: 2,
              child: AppTextField(
                controller: _notesController,
                hintText: 'تێبینی...',
                prefixIcon: Icons.note_alt_outlined,
                suffixIcon: _buildFieldStatusIcon('order_notes'),
                borderRadius: BorderRadius.circular(8),
                onChanged: (val) {
                  _markFieldDirty('order_notes');
                  _triggerDebouncedAutoSave();
                },
              ),
            ),
          if (currentUser?.isCashVan == true) ...[
            const SizedBox(width: AppSpacing.sm),
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
              decoration: BoxDecoration(
                color: Colors.orange.withValues(alpha: 0.12),
                borderRadius: BorderRadius.circular(8),
                border: Border.all(color: Colors.orange.withValues(alpha: 0.3)),
              ),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  const Icon(
                    Icons.local_shipping_outlined,
                    size: 16,
                    color: Colors.orange,
                  ),
                  const SizedBox(width: 6),
                  Text(
                    'کاشڤان: ${currentUser?.warehouseName ?? "ئۆتۆمبێل"}',
                    style: AppTextStyles.caption.copyWith(
                      fontWeight: FontWeight.bold,
                      color: Colors.orange.shade900,
                    ),
                  ),
                ],
              ),
            ),
          ],
        ],
      ),
    );
  }

  Widget _buildProductSelectionSection(
    AsyncValue<List<ProductModel>> productsAsync,
  ) {
    final theme = Theme.of(context);

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (productsAsync.isLoading) const LinearProgressIndicator(),
        Expanded(
          child: RefreshIndicator(
            onRefresh: _handleRefresh,
            child: LayoutBuilder(
              builder: (context, constraints) => SingleChildScrollView(
                physics: const AlwaysScrollableScrollPhysics(),
                padding: const EdgeInsets.all(AppSpacing.xl),
                child: ConstrainedBox(
                  constraints: BoxConstraints(
                    minHeight: constraints.maxHeight - AppSpacing.xl * 2,
                  ),
                  child: Column(
                    mainAxisAlignment: MainAxisAlignment.center,
                    children: [
                      Container(
                        padding: const EdgeInsets.all(AppSpacing.lg),
                        decoration: BoxDecoration(
                          color: theme.colorScheme.primaryContainer.withValues(
                            alpha: 0.3,
                          ),
                          shape: BoxShape.circle,
                        ),
                        child: Icon(
                          Icons.qr_code_scanner,
                          size: 48,
                          color: theme.colorScheme.primary,
                        ),
                      ),
                      const SizedBox(height: AppSpacing.md),
                      const Text(
                        'گەڕان بەپێی ناوی کاڵا یان باڕکۆد',
                        style: AppTextStyles.h3,
                      ),
                      const SizedBox(height: AppSpacing.xs),
                      ConstrainedBox(
                        constraints: const BoxConstraints(maxWidth: 420),
                        child: Text(
                          'لە ڕێگەی ئینپوتی گەڕانی سەرەوەی سەبەتە بە ناوی کاڵا یان باڕکۆد بگەڕێ بۆ ئەوەی ڕاستەوخۆ کاڵا زیادبکەیت بۆ پسوڵەکە',
                          textAlign: TextAlign.center,
                          style: AppTextStyles.bodyMedium.copyWith(
                            color: theme.colorScheme.onSurfaceVariant,
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ),
        ),
      ],
    );
  }

  double _getOptionAvailableStock(
    ProductModel product,
    List<ProductModel> allProducts,
  ) {
    if (product.isParent) {
      final childVariants = allProducts
          .where((v) => v.isActive && v.parentId == product.id)
          .toList();
      double sum = 0.0;
      for (final v in childVariants) {
        final s = _getProductAvailableStock(v);
        if (s > 0) sum += s;
      }
      return sum;
    }
    return _getProductAvailableStock(product);
  }

  Widget _buildProductAutocompleteInput(List<ProductModel> allProducts) {
    final theme = Theme.of(context);
    final isDark = theme.brightness == Brightness.dark;

    return LayoutBuilder(
      builder: (context, constraints) {
        final panelWidth = constraints.maxWidth;

        return RawAutocomplete<ProductModel>(
      textEditingController: _searchController,
      focusNode: _searchFocusNode,
      displayStringForOption: (ProductModel option) => option.name,
      optionsBuilder: (TextEditingValue textEditingValue) {
        final query = textEditingValue.text.trim().toLowerCase();
        if (query.isEmpty) {
          return const Iterable<ProductModel>.empty();
        }

        final Map<int, List<ProductModel>> variantsByParent = {};
        for (final p in allProducts) {
          if (p.isActive && p.parentId != null) {
            variantsByParent.putIfAbsent(p.parentId!, () => []).add(p);
          }
        }

        // 1. Exact barcode or SKU match on a concrete sellable product goes first
        final exactConcreteMatches = allProducts.where((p) {
          if (!p.isActive || p.isParent) return false;
          return p.barcode.toLowerCase() == query ||
              (p.sku != null && p.sku!.toLowerCase() == query);
        }).toList();

        // 2. Top-level items (parents + standalone) matching parent OR any child variant
        bool matchesQuery(ProductModel item) {
          return item.name.toLowerCase().contains(query) ||
              (item.variantName != null &&
                  item.variantName!.toLowerCase().contains(query)) ||
              item.barcode.toLowerCase().contains(query) ||
              (item.sku != null && item.sku!.toLowerCase().contains(query));
        }

        final topLevelMatches = allProducts.where((p) {
          if (!p.isActive || p.isVariant) return false;
          if (exactConcreteMatches.any((e) => e.id == p.id)) return false;
          final children = p.isParent
              ? (variantsByParent[p.id] ?? const <ProductModel>[])
              : const <ProductModel>[];
          if (p.isParent && children.isEmpty) return false;
          return matchesQuery(p) || children.any(matchesQuery);
        }).toList();

        // Sort topLevelMatches: startsWith name/barcode first, then alphabetical
        topLevelMatches.sort((a, b) {
          final aNameStarts = a.name.toLowerCase().startsWith(query);
          final bNameStarts = b.name.toLowerCase().startsWith(query);
          if (aNameStarts && !bNameStarts) return -1;
          if (!aNameStarts && bNameStarts) return 1;

          return a.name.compareTo(b.name);
        });

        bool isAvailable(ProductModel p) {
          if (p.isParent) {
            final children = variantsByParent[p.id] ?? const <ProductModel>[];
            return children.any((v) => _getProductAvailableStock(v) > 0);
          }
          return _getProductAvailableStock(p) > 0;
        }

        final combined = [...exactConcreteMatches, ...topLevelMatches];
        final availableMatches = combined.where(isAvailable).toList();
        final unavailableMatches = combined
            .where((p) => !isAvailable(p))
            .toList();

        return [...availableMatches, ...unavailableMatches];
      },
      onSelected: (ProductModel selection) {
        _handleProductSelected(selection);
      },
      fieldViewBuilder:
          (
            BuildContext context,
            TextEditingController textEditingController,
            FocusNode focusNode,
            VoidCallback onFieldSubmitted,
          ) {
            return Padding(
              padding: const EdgeInsets.only(
                left: AppSpacing.md,
                right: AppSpacing.md,
                top: 2.0,
                bottom: AppSpacing.sm,
              ),
              child: Row(
                children: [
                  Expanded(
                    child: Container(
                      key: _searchKey,
                      child: AppTextField(
                        controller: textEditingController,
                        focusNode: focusNode,
                        borderRadius: BorderRadius.circular(8),
                        hintText: 'گەڕان بەپێی ناوی کاڵا یان باڕکۆد...',
                        prefixIcon: AppIcons.search,
                        suffixIcon: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            if (textEditingController.text.isNotEmpty)
                              IconButton(
                                icon: const Icon(Icons.close, size: 18),
                                tooltip: 'سڕینەوەی دەق',
                                onPressed: () {
                                  textEditingController.clear();
                                  focusNode.requestFocus();
                                  setState(() {});
                                },
                              ),
                            IconButton(
                              icon: const Icon(AppIcons.scan),
                              tooltip: 'سکانی باڕکۆد',
                              onPressed: () => _scanBarcode(allProducts),
                            ),
                          ],
                        ),
                        onChanged: (_) {
                          setState(() {});
                        },
                        onFieldSubmitted: (_) {
                          _handleBarcodeOrSearchSubmit(
                            textEditingController,
                            focusNode,
                            allProducts,
                          );
                        },
                      ),
                    ),
                  ),
                  const SizedBox(width: 8),
                  Tooltip(
                    message: 'تۆمارکردنی کاڵای گەڕاوە لەم پسوڵەیەدا',
                    child: OutlinedButton.icon(
                      onPressed: () => _showAddReturnedItemDialog(allProducts),
                      icon: const Icon(
                        Icons.assignment_return_rounded,
                        size: 16,
                        color: AppColors.danger,
                      ),
                      label: const Text(
                        'کاڵای گەڕاوە',
                        style: TextStyle(
                          fontSize: 12,
                          color: AppColors.danger,
                          fontWeight: FontWeight.bold,
                          fontFamily: 'KJino',
                        ),
                      ),
                      style: OutlinedButton.styleFrom(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 10,
                          vertical: 8,
                        ),
                        side: const BorderSide(color: AppColors.danger),
                      ),
                    ),
                  ),
                ],
              ),
            );
          },
      optionsViewBuilder:
          (
            BuildContext context,
            AutocompleteOnSelected<ProductModel> onSelected,
            Iterable<ProductModel> options,
          ) {
            final allOptions = options.toList();
            final availableOptions = <ProductModel>[];
            final unavailableOptions = <ProductModel>[];

            for (final option in allOptions) {
              if (_getOptionAvailableStock(option, allProducts) > 0) {
                availableOptions.add(option);
              } else {
                unavailableOptions.add(option);
              }
            }

            final Color frameBorderColor = theme.colorScheme.primary.withValues(
              alpha: isDark ? 0.6 : 0.45,
            );
            final Color frameBgColor = isDark
                ? AppColors.surfaceContainerDark
                : theme.colorScheme.surface;
            final Color headerBgColor = theme.colorScheme.primary.withValues(
              alpha: isDark ? 0.16 : 0.08,
            );
            final Color dangerAccent = isDark
                ? AppColors.dangerDark
                : AppColors.danger;

            return TapRegion(
              groupId: _searchFocusNode,
              child: Align(
                alignment: AlignmentDirectional.topStart,
                child: SizedBox(
                  width: panelWidth,
                  child: Padding(
                    padding: const EdgeInsets.fromLTRB(
                      AppSpacing.md,
                      4,
                      AppSpacing.md,
                      8,
                    ),
                    child: Container(
                      decoration: BoxDecoration(
                        borderRadius: BorderRadius.circular(14),
                        boxShadow: [
                          BoxShadow(
                            color: Colors.black.withValues(
                              alpha: isDark ? 0.55 : 0.18,
                            ),
                            blurRadius: 18,
                            offset: const Offset(0, 8),
                          ),
                          BoxShadow(
                            color: theme.colorScheme.primary.withValues(
                              alpha: isDark ? 0.15 : 0.08,
                            ),
                            blurRadius: 8,
                            spreadRadius: 1,
                          ),
                        ],
                      ),
                      child: Material(
                        elevation: 0,
                        color: frameBgColor,
                        shape: RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(14),
                          side: BorderSide(color: frameBorderColor, width: 1.5),
                        ),
                        clipBehavior: Clip.antiAlias,
                        child: ConstrainedBox(
                          constraints: const BoxConstraints(maxHeight: 400),
                          child: Column(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Container(
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 12,
                                  vertical: 9,
                                ),
                                decoration: BoxDecoration(
                                  color: headerBgColor,
                                  border: Border(
                                    bottom: BorderSide(
                                      color: theme.colorScheme.primary
                                          .withValues(alpha: 0.25),
                                      width: 1,
                                    ),
                                  ),
                                ),
                                child: Row(
                                  children: [
                                    Container(
                                      padding: const EdgeInsets.all(4),
                                      decoration: BoxDecoration(
                                        color: theme.colorScheme.primary
                                            .withValues(alpha: 0.15),
                                        borderRadius: BorderRadius.circular(6),
                                      ),
                                      child: Icon(
                                        Icons.manage_search_rounded,
                                        size: 16,
                                        color: theme.colorScheme.primary,
                                      ),
                                    ),
                                    const SizedBox(width: 8),
                                    Expanded(
                                      child: Text(
                                        'ئەنجامی گەڕان (${allOptions.length} کاڵا)',
                                        style: AppTextStyles.caption.copyWith(
                                          fontWeight: FontWeight.bold,
                                          fontSize: 12,
                                          color: theme.colorScheme.onSurface,
                                        ),
                                        overflow: TextOverflow.ellipsis,
                                      ),
                                    ),
                                    InkWell(
                                      onTap: () {
                                        _searchFocusNode.unfocus();
                                      },
                                      borderRadius: BorderRadius.circular(8),
                                      child: Container(
                                        padding: const EdgeInsets.symmetric(
                                          horizontal: 8,
                                          vertical: 4,
                                        ),
                                        decoration: BoxDecoration(
                                          color: theme.colorScheme.primary
                                              .withValues(alpha: 0.12),
                                          borderRadius:
                                              BorderRadius.circular(8),
                                          border: Border.all(
                                            color: theme.colorScheme.primary
                                                .withValues(alpha: 0.3),
                                          ),
                                        ),
                                        child: Row(
                                          mainAxisSize: MainAxisSize.min,
                                          children: [
                                            Text(
                                              'داخستن',
                                              style: AppTextStyles.caption
                                                  .copyWith(
                                                    color: theme
                                                        .colorScheme
                                                        .primary,
                                                    fontWeight: FontWeight.bold,
                                                  ),
                                            ),
                                            const SizedBox(width: 4),
                                            Icon(
                                              Icons.close,
                                              size: 14,
                                              color: theme.colorScheme.primary,
                                            ),
                                          ],
                                        ),
                                      ),
                                    ),
                                  ],
                                ),
                              ),
                              Flexible(
                                child: ListView(
                                  padding: EdgeInsets.zero,
                                  shrinkWrap: true,
                                  children: [
                                    for (int i = 0;
                                        i < availableOptions.length;
                                        i++) ...[
                                      _buildSearchOptionItem(
                                        product: availableOptions[i],
                                        allProducts: allProducts,
                                        isUnavailable: false,
                                        isDark: isDark,
                                      ),
                                      if (i < availableOptions.length - 1)
                                        Divider(
                                          height: 1,
                                          color: theme.dividerColor
                                              .withValues(alpha: 0.2),
                                        ),
                                    ],
                                    if (unavailableOptions.isNotEmpty) ...[
                                      Container(
                                        width: double.infinity,
                                        padding: const EdgeInsets.symmetric(
                                          horizontal: 12,
                                          vertical: 7,
                                        ),
                                        decoration: BoxDecoration(
                                          color: AppColors.danger.withValues(
                                            alpha: isDark ? 0.2 : 0.1,
                                          ),
                                          border: Border(
                                            top: BorderSide(
                                              color: dangerAccent.withValues(
                                                alpha: 0.55,
                                              ),
                                              width: availableOptions.isEmpty
                                                  ? 0
                                                  : 1.5,
                                            ),
                                            bottom: BorderSide(
                                              color: dangerAccent.withValues(
                                                alpha: 0.35,
                                              ),
                                              width: 1,
                                            ),
                                          ),
                                        ),
                                        child: Row(
                                          children: [
                                            Icon(
                                              Icons.block_rounded,
                                              size: 14,
                                              color: dangerAccent,
                                            ),
                                            const SizedBox(width: 6),
                                            Text(
                                              'کاڵا بەردەستنەبووەکان (${unavailableOptions.length})',
                                              style: AppTextStyles.caption
                                                  .copyWith(
                                                    fontWeight: FontWeight.bold,
                                                    color: dangerAccent,
                                                  ),
                                            ),
                                          ],
                                        ),
                                      ),
                                      for (int i = 0;
                                          i < unavailableOptions.length;
                                          i++) ...[
                                        _buildSearchOptionItem(
                                          product: unavailableOptions[i],
                                          allProducts: allProducts,
                                          isUnavailable: true,
                                          isDark: isDark,
                                        ),
                                        if (i < unavailableOptions.length - 1)
                                          Divider(
                                            height: 1,
                                            color: dangerAccent.withValues(
                                              alpha: 0.25,
                                            ),
                                          ),
                                      ],
                                    ],
                                  ],
                                ),
                              ),
                            ],
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
              ),
            );
          },
        );
      },
    );
  }

  Widget _buildSearchOptionItem({
    required ProductModel product,
    required List<ProductModel> allProducts,
    required bool isUnavailable,
    required bool isDark,
  }) {
    final theme = Theme.of(context);
    final childVariants = product.isParent
        ? allProducts
              .where((v) => v.isActive && v.parentId == product.id)
              .toList()
        : const <ProductModel>[];
    final double unitPrice = product.isParent && childVariants.isNotEmpty
        ? (childVariants.map(_getProductUnitPrice).toList()..sort()).first
        : _getProductUnitPrice(product);
    final double qtyInCart = product.isParent
        ? childVariants.fold<double>(0, (s, v) => s + (_cart[v.id] ?? 0.0))
        : (_cart[product.id] ?? 0.0);
    final double availStock = _getOptionAvailableStock(product, allProducts);
    final bool isOut = isUnavailable || availStock <= 0;
    final Color dangerAccent = isDark ? AppColors.dangerDark : AppColors.danger;

    final rowContent = Material(
      color: Colors.transparent,
      child: InkWell(
        onTap: () {
          if (product.isParent) {
            final queryText = _searchController.text.trim();
            _searchController.clear();
            _searchFocusNode.unfocus();
            _openVariantSelectorDialog(
              product,
              allProducts,
              initialQuery: queryText,
            );
            return;
          }
          final added = _addToCart(product.id);
          if (!added) return;
          _searchController.clear();
          _searchFocusNode.unfocus();
          WidgetsBinding.instance.addPostFrameCallback((_) {
            if (mounted) {
              _searchFocusNode.requestFocus();
            }
          });
          final updatedQty = _cart[product.id] ?? qtyInCart;
          ScaffoldMessenger.of(context).hideCurrentSnackBar();
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(
              content: Text(
                '${product.name} زیادکرا بۆ سەبەتە (${Formatters.cleanNumberString(updatedQty)})',
              ),
              backgroundColor: AppColors.success,
              duration: const Duration(milliseconds: 900),
            ),
          );
        },
        onLongPress: () {
          if (product.isParent) {
            final queryText = _searchController.text.trim();
            _searchController.clear();
            _searchFocusNode.unfocus();
            _openVariantSelectorDialog(
              product,
              allProducts,
              initialQuery: queryText,
            );
            return;
          }
          final added = _addToCart(product.id);
          if (!added) return;
          final updatedQty = _cart[product.id] ?? qtyInCart;
          ScaffoldMessenger.of(context).hideCurrentSnackBar();
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(
              content: Text(
                '${product.name} زیادکرا (${Formatters.cleanNumberString(updatedQty)})',
              ),
              backgroundColor: AppColors.success,
              duration: const Duration(milliseconds: 900),
            ),
          );
        },
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
          child: Row(
            children: [
              Container(
                width: 40,
                height: 40,
                decoration: BoxDecoration(
                  color: (isOut
                          ? AppColors.danger
                          : theme.colorScheme.primaryContainer)
                      .withValues(alpha: isOut ? 0.16 : 0.5),
                  borderRadius: BorderRadius.circular(8),
                ),
                clipBehavior: Clip.antiAlias,
                child:
                    (product.imagePath != null && product.imagePath!.isNotEmpty)
                    ? GestureDetector(
                        onTap: () {
                          _showLargeImageDialog(
                            context,
                            product.imagePath!,
                            product.name,
                          );
                        },
                        child: CachedNetworkImage(
                          imageUrl: product.imagePath!,
                          fit: BoxFit.cover,
                          errorWidget: (context, url, error) => Icon(
                            Icons.inventory_2_outlined,
                            color: isOut
                                ? dangerAccent
                                : theme.colorScheme.primary,
                            size: 20,
                          ),
                        ),
                      )
                    : Icon(
                        Icons.inventory_2_outlined,
                        color: isOut
                            ? dangerAccent
                            : theme.colorScheme.primary,
                        size: 20,
                      ),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Row(
                      children: [
                        Flexible(
                          child: Text(
                            product.name,
                            style: AppTextStyles.bodyBold.copyWith(
                              color: isOut
                                  ? theme.colorScheme.onSurface.withValues(
                                      alpha: 0.78,
                                    )
                                  : null,
                            ),
                            overflow: TextOverflow.ellipsis,
                          ),
                        ),
                        if (product.isParent) ...[
                          const SizedBox(width: 6),
                          Container(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 6,
                              vertical: 2,
                            ),
                            decoration: BoxDecoration(
                              color: AppColors.primary.withValues(alpha: 0.14),
                              borderRadius: BorderRadius.circular(6),
                            ),
                            child: Text(
                              '${childVariants.length} جۆر',
                              style: const TextStyle(
                                fontSize: 10,
                                fontWeight: FontWeight.bold,
                                color: AppColors.primary,
                              ),
                            ),
                          ),
                        ],
                      ],
                    ),
                    const SizedBox(height: 4),
                    Row(
                      children: [
                        if (!product.isParent &&
                            product.barcode.isNotEmpty) ...[
                          const Icon(
                            Icons.qr_code,
                            size: 14,
                            color: Colors.grey,
                          ),
                          const SizedBox(width: 4),
                          Text(
                            product.barcode,
                            style: AppTextStyles.caption.copyWith(
                              fontFamily: 'monospace',
                            ),
                          ),
                          const SizedBox(width: 8),
                        ],
                        Text(
                          Formatters.currency(unitPrice),
                          style: AppTextStyles.caption.copyWith(
                            color: isOut
                                ? theme.colorScheme.onSurfaceVariant
                                : theme.colorScheme.primary,
                            fontWeight: FontWeight.bold,
                          ),
                        ),
                        const SizedBox(width: 4),
                        Text(
                          '(${Formatters.productUnit(product.unit)})',
                          style: AppTextStyles.caption.copyWith(
                            color: theme.colorScheme.onSurfaceVariant,
                            fontSize: 10,
                          ),
                        ),
                        const SizedBox(width: 6),
                        Container(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 6,
                            vertical: 1.5,
                          ),
                          decoration: BoxDecoration(
                            color:
                                (isOut
                                        ? AppColors.danger
                                        : (availStock <= 3
                                              ? AppColors.warning
                                              : AppColors.success))
                                    .withValues(alpha: 0.14),
                            borderRadius: BorderRadius.circular(4),
                            border: Border.all(
                              color:
                                  (isOut
                                          ? AppColors.danger
                                          : (availStock <= 3
                                                ? AppColors.warning
                                                : AppColors.success))
                                      .withValues(alpha: 0.35),
                            ),
                          ),
                          child: Text(
                            isOut
                                ? 'بەردەست نییە'
                                : 'ستۆک: ${Formatters.cleanNumberString(availStock)}',
                            style: TextStyle(
                              fontSize: 9.5,
                              color: isOut
                                  ? dangerAccent
                                  : (availStock <= 3
                                        ? AppColors.warning
                                        : AppColors.success),
                              fontWeight: FontWeight.bold,
                            ),
                          ),
                        ),
                      ],
                    ),
                  ],
                ),
              ),
              const SizedBox(width: 8),
              if (qtyInCart > 0)
                Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 8,
                    vertical: 4,
                  ),
                  decoration: BoxDecoration(
                    color: theme.colorScheme.primaryContainer.withValues(
                      alpha: 0.3,
                    ),
                    borderRadius: BorderRadius.circular(12),
                    border: Border.all(
                      color: theme.colorScheme.primary.withValues(alpha: 0.5),
                    ),
                  ),
                  child: Text(
                    '${Formatters.cleanNumberString(qtyInCart)} ${Formatters.productUnit(product.unit)}',
                    style: AppTextStyles.caption.copyWith(
                      color: theme.colorScheme.primary,
                      fontWeight: FontWeight.bold,
                    ),
                  ),
                ),
            ],
          ),
        ),
      ),
    );

    if (!isOut) return rowContent;

    return Stack(
      children: [
        rowContent,
        Positioned.fill(
          child: IgnorePointer(
            child: Container(
              decoration: BoxDecoration(
                gradient: LinearGradient(
                  begin: AlignmentDirectional.centerStart,
                  end: AlignmentDirectional.centerEnd,
                  colors: [
                    AppColors.danger.withValues(alpha: isDark ? 0.28 : 0.17),
                    AppColors.danger.withValues(alpha: isDark ? 0.16 : 0.09),
                  ],
                ),
                border: BorderDirectional(
                  start: BorderSide(color: dangerAccent, width: 4),
                ),
              ),
            ),
          ),
        ),
      ],
    );
  }

  Widget _buildCustomerSelectionDropdown(
    AsyncValue<List<Customer>> customersAsync,
  ) {
    final theme = Theme.of(context);

    return customersAsync.when(
      loading: () => SizedBox(
        height: 36,
        child: Center(
          child: SizedBox(
            width: 18,
            height: 18,
            child: CircularProgressIndicator(
              strokeWidth: 2,
              valueColor: AlwaysStoppedAnimation<Color>(
                theme.colorScheme.primary,
              ),
            ),
          ),
        ),
      ),
      error: (error, stackTrace) => Text(
        'هەڵە لە بارکردنی کڕیاران',
        style: TextStyle(color: theme.colorScheme.error, fontSize: 11),
      ),
      data: (customers) {
        final dropdownCustomers = List<Customer>.from(customers);
        if (_selectedCustomer != null &&
            !dropdownCustomers.any((c) => c.id == _selectedCustomer!.id)) {
          dropdownCustomers.insert(0, _selectedCustomer!);
        }

        return DropdownButtonFormField<int>(
          key: ValueKey(_selectedCustomer?.id),
          isExpanded: true,
          initialValue:
              dropdownCustomers.any((c) => c.id == _selectedCustomer?.id)
              ? _selectedCustomer?.id
              : null,
          decoration: InputDecoration(
            isDense: true,
            hintText: 'دیاریکردنی کڕیار',
            hintStyle: TextStyle(
              color: theme.colorScheme.onSurfaceVariant,
              fontSize: 12,
              fontFamily: 'KJino',
            ),
            prefixIcon: Icon(
              Icons.person_outline,
              size: 18,
              color: theme.colorScheme.onSurfaceVariant,
            ),
            prefixIconConstraints: const BoxConstraints(
              minWidth: 32,
              minHeight: 32,
            ),
            suffixIcon: _buildFieldStatusIcon('customer', size: 16),
            suffixIconConstraints: const BoxConstraints(
              minWidth: 28,
              minHeight: 28,
            ),
            border: OutlineInputBorder(
              borderRadius: BorderRadius.circular(8),
              borderSide: BorderSide(
                color: theme.colorScheme.outline.withValues(alpha: 0.6),
              ),
            ),
            enabledBorder: OutlineInputBorder(
              borderRadius: BorderRadius.circular(8),
              borderSide: BorderSide(
                color: theme.colorScheme.outline.withValues(alpha: 0.6),
              ),
            ),
            focusedBorder: OutlineInputBorder(
              borderRadius: BorderRadius.circular(8),
              borderSide: BorderSide(
                color: theme.colorScheme.primary,
                width: 1.5,
              ),
            ),
            filled: true,
            fillColor: theme.colorScheme.surface,
            contentPadding: const EdgeInsets.symmetric(
              horizontal: 8,
              vertical: 8,
            ),
          ),
          dropdownColor: theme.colorScheme.surface,
          style: theme.textTheme.bodyMedium?.copyWith(
            color: theme.colorScheme.onSurface,
            fontFamily: 'KJino',
            fontSize: 12,
          ),
          iconEnabledColor: theme.colorScheme.onSurfaceVariant,
          items: dropdownCustomers.map((c) {
            return DropdownMenuItem<int>(
              value: c.id,
              child: Text(
                c.name,
                style: theme.textTheme.bodyMedium?.copyWith(
                  fontSize: 12,
                  fontFamily: 'KJino',
                  color: theme.colorScheme.onSurface,
                ),
                overflow: TextOverflow.ellipsis,
              ),
            );
          }).toList(),
          onChanged: (val) {
            final found = dropdownCustomers
                .where((c) => c.id == val)
                .firstOrNull;
            _markFieldDirty('customer');
            setState(() {
              _selectedCustomer = found;
              _overridePriceType = null;
              _customerSpecialPrices =
                  found != null && found.specialPrices.isNotEmpty
                  ? Map<int, double>.from(found.specialPrices)
                  : {};
            });
            if (found != null && found.id > 0) {
              _fetchSpecialPricesForCustomer(found.id);
            }
            _triggerDebouncedAutoSave();
          },
        );
      },
    );
  }

  Widget _buildPriceTypeBadge() {
    final theme = Theme.of(context);
    final isDark = theme.brightness == Brightness.dark;
    final String customerTier =
        (_selectedCustomer?.priceType?.toUpperCase() ?? 'N3');
    final String rawTier = _overridePriceType ?? customerTier;
    final String priceType = const ['N1', 'N2', 'N3'].contains(rawTier)
        ? rawTier
        : (const ['N1', 'N2', 'N3'].contains(customerTier)
              ? customerTier
              : 'N3');

    Color badgeColor;
    if (priceType == 'N1') {
      badgeColor = isDark ? AppColors.successDark : AppColors.n1;
    } else if (priceType == 'N2') {
      badgeColor = isDark ? AppColors.warningDark : AppColors.n2;
    } else {
      badgeColor = isDark ? AppColors.primaryDark : AppColors.n3;
    }

    return InkWell(
      onTap: () async {
        final selected = await showDialog<String>(
          context: context,
          barrierDismissible: false,
          builder: (context) => AlertDialog(
            title: Row(
              children: [
                IconButton(
                  icon: const Icon(Icons.close),
                  padding: EdgeInsets.zero,
                  constraints: const BoxConstraints(),
                  onPressed: () => Navigator.pop(context),
                ),
                const SizedBox(width: 8),
                const Expanded(
                  child: Text('دیاریکردنی جۆری نرخ', style: AppTextStyles.h3),
                ),
              ],
            ),
            content: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                if (_selectedCustomer != null && _selectedCustomer!.id > 0) ...[
                  ListTile(
                    title: Text('ئۆتۆماتیک ($customerTier + نرخی تایبەت)'),
                    trailing: _overridePriceType == null
                        ? const Icon(Icons.check, color: AppColors.primary)
                        : null,
                    onTap: () => Navigator.pop(context, 'AUTO'),
                  ),
                  const Divider(height: 1),
                ],
                ListTile(
                  title: const Text('N1 - تاک'),
                  trailing:
                      (_overridePriceType == 'N1' ||
                          ((_selectedCustomer == null ||
                                  _selectedCustomer!.id <= 0) &&
                              _overridePriceType == null &&
                              priceType == 'N1'))
                      ? const Icon(Icons.check, color: AppColors.primary)
                      : null,
                  onTap: () => Navigator.pop(context, 'N1'),
                ),
                ListTile(
                  title: const Text('N2 - کۆ'),
                  trailing:
                      (_overridePriceType == 'N2' ||
                          ((_selectedCustomer == null ||
                                  _selectedCustomer!.id <= 0) &&
                              _overridePriceType == null &&
                              priceType == 'N2'))
                      ? const Icon(Icons.check, color: AppColors.primary)
                      : null,
                  onTap: () => Navigator.pop(context, 'N2'),
                ),
                ListTile(
                  title: const Text('N3 - تایبەت / کاتی'),
                  trailing:
                      (_overridePriceType == 'N3' ||
                          ((_selectedCustomer == null ||
                                  _selectedCustomer!.id <= 0) &&
                              _overridePriceType == null &&
                              priceType == 'N3'))
                      ? const Icon(Icons.check, color: AppColors.primary)
                      : null,
                  onTap: () => Navigator.pop(context, 'N3'),
                ),
              ],
            ),
          ),
        );

        if (selected != null && mounted) {
          _markFieldDirty('price_type');
          setState(() {
            _overridePriceType = selected == 'AUTO' ? null : selected;
          });
          _triggerDebouncedAutoSave();
        }
      },
      borderRadius: BorderRadius.circular(8),
      child: Container(
        height: 42,
        padding: const EdgeInsets.symmetric(horizontal: 10),
        decoration: BoxDecoration(
          color: badgeColor.withValues(alpha: 0.15),
          borderRadius: BorderRadius.circular(8),
          border: Border.all(color: badgeColor.withValues(alpha: 0.4)),
        ),
        alignment: Alignment.center,
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(Icons.sell_outlined, size: 14, color: badgeColor),
            const SizedBox(width: 6),
            Text(
              priceType,
              style: AppTextStyles.bodyBold.copyWith(
                color: badgeColor,
                fontSize: 12,
                fontWeight: FontWeight.w900,
              ),
            ),
          ],
        ),
      ),
    );
  }

  void _showLargeImageDialog(
    BuildContext context,
    String imageUrl,
    String productName,
  ) {
    showDialog(
      context: context,
      barrierDismissible: false,
      builder: (BuildContext context) {
        return Dialog(
          backgroundColor: Colors.transparent,
          insetPadding: const EdgeInsets.all(16),
          child: Stack(
            alignment: Alignment.center,
            children: [
              GestureDetector(
                onTap: () => Navigator.pop(context),
                child: Container(
                  color: Colors.transparent,
                  width: double.infinity,
                  height: double.infinity,
                ),
              ),
              Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Container(
                    constraints: BoxConstraints(
                      maxHeight: MediaQuery.of(context).size.height * 0.7,
                      maxWidth: MediaQuery.of(context).size.width * 0.9,
                    ),
                    decoration: BoxDecoration(
                      borderRadius: BorderRadius.circular(16),
                      color: Colors.black,
                    ),
                    clipBehavior: Clip.antiAlias,
                    child: CachedNetworkImage(
                      imageUrl: imageUrl,
                      fit: BoxFit.contain,
                      errorWidget: (context, url, error) {
                        return Container(
                          padding: const EdgeInsets.all(32),
                          color: Theme.of(context).colorScheme.surface,
                          child: Column(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              const Icon(
                                Icons.broken_image_outlined,
                                size: 48,
                                color: Colors.grey,
                              ),
                              const SizedBox(height: 8),
                              Text(
                                'بارکردنی وێنەکە سەرکەوتوو نەبوو',
                                style: AppTextStyles.bodyMedium,
                              ),
                            ],
                          ),
                        );
                      },
                    ),
                  ),
                  const SizedBox(height: 12),
                  Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 16,
                      vertical: 8,
                    ),
                    decoration: BoxDecoration(
                      color: Colors.black.withValues(alpha: 0.7),
                      borderRadius: BorderRadius.circular(20),
                    ),
                    child: Text(
                      productName,
                      style: const TextStyle(
                        color: Colors.white,
                        fontSize: 14,
                        fontWeight: FontWeight.bold,
                        fontFamily: 'KJino',
                      ),
                      textAlign: TextAlign.center,
                    ),
                  ),
                ],
              ),
              Positioned(
                top: 0,
                right: 0,
                child: IconButton(
                  icon: const Icon(Icons.close, color: Colors.white, size: 30),
                  onPressed: () => Navigator.pop(context),
                ),
              ),
            ],
          ),
        );
      },
    );
  }

  Future<void> _openVariantSelectorDialog(
    ProductModel parentProduct,
    List<ProductModel> allProducts, {
    String? initialQuery,
  }) async {
    final variants = allProducts
        .where((p) => p.isActive && p.parentId == parentProduct.id)
        .toList()
      ..sort((a, b) => a.id.compareTo(b.id));

    if (variants.isEmpty) {
      AppSnackbar.show(
        context,
        message: 'هیچ جۆرێکی چالاک بۆ ئەم کاڵایە بەردەست نییە',
        type: SnackbarType.warning,
      );
      return;
    }

    final initialQuantities = <int, double>{
      for (final v in variants) v.id: _cart[v.id] ?? 0.0,
    };

    final updated = await VariantSelectorDialog.show(
      context,
      parentProduct: parentProduct,
      variants: variants,
      initialQuantities: initialQuantities,
      getPrice: _getProductUnitPrice,
      getAvailableStock: _getProductAvailableStock,
      enforceStockLimit: true,
      initialQuery: initialQuery,
    );

    if (updated == null || !mounted) return;

    _markFieldDirty('product_qty_${parentProduct.id}');
    bool addedAnyNewVariant = false;
    setState(() {
      for (final v in variants) {
        final qty = updated[v.id] ?? 0;
        if (qty > 0) {
          if (!_cart.containsKey(v.id)) {
            _prependToCart(v.id, qty);
            addedAnyNewVariant = true;
          } else {
            _cart[v.id] = qty;
          }
        } else {
          _cart.remove(v.id);
          _cartNotes.remove(v.id);
        }
      }
      _syncNoteControllers();
    });
    if (addedAnyNewVariant) {
      _scrollCartToTop();
    }
    _triggerDebouncedAutoSave();
  }

  void _handleProductSelected(ProductModel selection) {
    if (selection.isParent) {
      final allProducts = ref.read(productsListProvider).asData?.value ?? [];
      _openVariantSelectorDialog(selection, allProducts);
      return;
    }
    final added = _addToCart(selection.id);
    if (!added) return;
    ScaffoldMessenger.of(context).hideCurrentSnackBar();
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text('${selection.name} زیادکرا بۆ سەبەتە'),
        backgroundColor: AppColors.success,
        duration: const Duration(seconds: 1),
      ),
    );
  }

  void _handleBarcodeOrSearchSubmit(
    TextEditingController controller,
    FocusNode focusNode,
    List<ProductModel> allProducts,
  ) {
    final query = controller.text.trim();
    if (query.isEmpty) return;

    final lowerQuery = query.toLowerCase();

    // 1. Exact barcode match (concrete products only)
    ProductModel? match = allProducts
        .where((p) => !p.isParent && p.barcode.toLowerCase() == lowerQuery)
        .firstOrNull;

    // 2. Exact SKU match (concrete products only)
    match ??= allProducts
        .where((p) => !p.isParent && p.sku != null && p.sku!.toLowerCase() == lowerQuery)
        .firstOrNull;

    // 3. Exact name match
    match ??= allProducts
        .where((p) => p.name.toLowerCase() == lowerQuery)
        .firstOrNull;

    // 4. Barcode starts with query (concrete products only)
    match ??= allProducts
        .where((p) => !p.isParent && p.barcode.toLowerCase().startsWith(lowerQuery))
        .firstOrNull;

    // 5. Name contains query
    match ??= allProducts
        .where((p) => p.name.toLowerCase().contains(lowerQuery))
        .firstOrNull;

    if (match != null) {
      if (match.isParent) {
        controller.clear();
        focusNode.unfocus();
        _openVariantSelectorDialog(match, allProducts, initialQuery: query);
        return;
      }
      final added = _addToCart(match.id);
      if (!added) {
        try {
          NotificationSoundService.playErrorSound();
        } catch (_) {}
        return;
      }
      try {
        NotificationSoundService.playSuccessSound();
      } catch (_) {}
      ScaffoldMessenger.of(context).hideCurrentSnackBar();
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text('${match.name} زیادکرا بۆ سەبەتە'),
          backgroundColor: AppColors.success,
          duration: const Duration(seconds: 1),
        ),
      );
      controller.clear();
      focusNode.requestFocus();
    } else {
      try {
        NotificationSoundService.playErrorSound();
      } catch (_) {}
      ScaffoldMessenger.of(context).hideCurrentSnackBar();
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text('هیچ کاڵایەک نەدۆزرایەوە بە: $query'),
          backgroundColor: AppColors.danger,
          duration: const Duration(seconds: 2),
        ),
      );
    }
  }

  Widget _buildCartPanel(List<ProductModel> allProducts) {
    final theme = Theme.of(context);
    final isDark = theme.brightness == Brightness.dark;
    final isCashVanSalesman =
        ref.read(authProvider).user?.isCashVanSalesman ?? false;
    final subtotal = _calculateSubtotal(allProducts);
    final permDiscountPercent = _selectedCustomer?.permanentDiscount ?? 0.0;
    final permDiscountAmount = (subtotal * permDiscountPercent) / 100;
    final amountAfterPerm = subtotal - permDiscountAmount;
    final invoiceDiscountAmount = isCashVanSalesman
        ? 0.0
        : _discountType == 'PERCENT'
        ? (amountAfterPerm * _discountValue) / 100
        : _discountValue;
    final totalAmount = amountAfterPerm - invoiceDiscountAmount;
    final totalReturnAmount = _returnedItems.fold<double>(
      0.0,
      (sum, item) =>
          sum +
          (double.tryParse(item['subtotal']?.toString() ?? '0') ??
              ((double.tryParse(item['unit_price']?.toString() ?? '0') ?? 0.0) *
                  (double.tryParse(item['quantity']?.toString() ?? '0') ?? 0))),
    );

    return Container(
      color: theme.colorScheme.surface,
      child: Column(
        children: [
          _buildProductAutocompleteInput(allProducts),
          if (_returnedItems.isNotEmpty)
            Container(
              margin: const EdgeInsets.symmetric(
                horizontal: AppSpacing.md,
                vertical: 4,
              ),
              padding: const EdgeInsets.all(8),
              decoration: BoxDecoration(
                color: Colors.amber.withValues(alpha: 0.12),
                borderRadius: BorderRadius.circular(8),
                border: Border.all(color: Colors.amber.shade700, width: 1.2),
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    mainAxisAlignment: MainAxisAlignment.spaceBetween,
                    children: [
                      Row(
                        children: [
                          Icon(
                            Icons.assignment_return_rounded,
                            size: 16,
                            color: Colors.amber.shade900,
                          ),
                          const SizedBox(width: 6),
                          Text(
                            'کاڵا گەڕاوەکان (${_returnedItems.length})',
                            style: AppTextStyles.caption.copyWith(
                              fontWeight: FontWeight.bold,
                              color: isDark
                                  ? Colors.amber.shade300
                                  : Colors.amber.shade900,
                            ),
                          ),
                        ],
                      ),
                      InkWell(
                        onTap: () => _showAddReturnedItemDialog(allProducts),
                        child: Text(
                          '+ زیادکردنی تر',
                          style: TextStyle(
                            fontSize: 11,
                            fontWeight: FontWeight.bold,
                            color: isDark
                                ? Colors.amber.shade300
                                : Colors.amber.shade900,
                            fontFamily: 'KJino',
                          ),
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 6),
                  ..._returnedItems.asMap().entries.map((entry) {
                    final index = entry.key;
                    final ret = entry.value;
                    final retProduct = allProducts
                        .where((p) => p.id == ret['product_id'])
                        .firstOrNull;
                    final retQty = ret['quantity'] is num
                        ? ret['quantity'] as num
                        : (num.tryParse(ret['quantity']?.toString() ?? '0') ??
                              0);
                    final retUnit =
                        ret['product_unit']?.toString() ?? retProduct?.unit;
                    final retUpc = ret['units_per_carton'] is num
                        ? ret['units_per_carton'] as num
                        : (num.tryParse(
                                ret['units_per_carton']?.toString() ?? '',
                              ) ??
                              retProduct?.unitsPerCarton ??
                              1);
                    final retQtyLabel = Formatters.quantityWithUnit(
                      retQty,
                      unit: retUnit,
                      unitsPerCarton: retUpc,
                    );
                    return Padding(
                      padding: const EdgeInsets.symmetric(vertical: 2),
                      child: Row(
                        children: [
                          Expanded(
                            child: Text(
                              '↩ ${ret['product_name']} ($retQtyLabel) • ${Formatters.currency(ret['subtotal'] ?? (ret['unit_price'] * ret['quantity']))}${ret['reason'] != null && ret['reason'].toString().isNotEmpty ? ' (${ret['reason']})' : ''}',
                              style: AppTextStyles.caption.copyWith(
                                fontSize: 11,
                              ),
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                            ),
                          ),
                          InkWell(
                            onTap: () => _removeReturnedItem(index),
                            child: const Padding(
                              padding: EdgeInsets.symmetric(horizontal: 4),
                              child: Icon(
                                Icons.delete_outline,
                                size: 16,
                                color: AppColors.danger,
                              ),
                            ),
                          ),
                        ],
                      ),
                    );
                  }),
                ],
              ),
            ),
          const Divider(height: 1),
          Expanded(
            child: RefreshIndicator(
              onRefresh: _handleRefresh,
              child: _cart.isEmpty
                  ? LayoutBuilder(
                      builder: (context, constraints) => SingleChildScrollView(
                        physics: const AlwaysScrollableScrollPhysics(),
                        child: ConstrainedBox(
                          constraints: BoxConstraints(
                            minHeight: constraints.maxHeight,
                          ),
                          child: Center(
                            child: Text(
                              _returnedItems.isEmpty ? 'سەبەتە بەتاڵە' : 'کاڵای فرۆشتن لە سەبەتە نییە (تەنها کاڵای گەڕاوە هەیە)',
                              style: AppTextStyles.bodyMedium,
                            ),
                          ),
                        ),
                      ),
                    )
                  : Builder(
                      builder: (context) {
                        final cartKeys = _cart.keys.toList();
                        return ListView.separated(
                          controller: _cartScrollController,
                          physics: const AlwaysScrollableScrollPhysics(),
                          padding: const EdgeInsets.all(AppSpacing.md),
                          itemCount: cartKeys.length,
                          separatorBuilder: (context, index) =>
                              const SizedBox(height: AppSpacing.sm),
                          itemBuilder: (context, index) {
                            final productId = cartKeys[index];
                            final qty = _cart[productId]!;
                            final product = allProducts
                                .where((p) => p.id == productId)
                                .firstOrNull;
                            final unitPrice = product != null
                                ? _getProductUnitPrice(product)
                                : 0.0;
                            final isSpecialPrice = _isSpecialPriceApplied(
                              productId,
                            );
                            final double maxStock = product != null
                                ? _getProductAvailableStock(product)
                                : 0.0;
                            final bool canIncreaseQty =
                                product != null &&
                                maxStock > 0 &&
                                (maxStock - qty) > 1e-9;

                            return Material(
                              key: ValueKey('cart_item_$productId'),
                              color: Colors.transparent,
                              child: InkWell(
                                borderRadius: BorderRadius.circular(8),
                                onTap: null,
                                onLongPress: product != null
                                    ? () => _showSpecialPriceDialog(product)
                                    : null,
                                child: Container(
                                  padding: const EdgeInsets.all(8),
                                  decoration: BoxDecoration(
                                    border: Border.all(
                                      color: isSpecialPrice
                                          ? theme.colorScheme.primary
                                          : theme.dividerColor.withValues(
                                              alpha: 0.3,
                                            ),
                                      width: isSpecialPrice ? 1.5 : 1,
                                    ),
                                    borderRadius: BorderRadius.circular(8),
                                    color: isSpecialPrice
                                        ? theme.colorScheme.primary.withValues(
                                            alpha: 0.05,
                                          )
                                        : null,
                                  ),
                                  child: Column(
                                    crossAxisAlignment:
                                        CrossAxisAlignment.stretch,
                                    children: [
                                      Row(
                                        children: [
                                          Expanded(
                                            child: Column(
                                              crossAxisAlignment:
                                                  CrossAxisAlignment.start,
                                              children: [
                                                Row(
                                                  children: [
                                                    Expanded(
                                                      child: Text(
                                                        product?.name ?? 'کاڵا',
                                                        style: AppTextStyles
                                                            .bodyBold,
                                                        overflow: TextOverflow
                                                            .ellipsis,
                                                      ),
                                                    ),
                                                    if (isSpecialPrice)
                                                      const SizedBox(width: 4),
                                                    if (isSpecialPrice)
                                                      GestureDetector(
                                                        onTap: product != null
                                                            ? () =>
                                                                  _showSpecialPriceDialog(
                                                                    product,
                                                                  )
                                                            : null,
                                                        child: Container(
                                                          padding:
                                                              const EdgeInsets.symmetric(
                                                                horizontal: 6,
                                                                vertical: 2,
                                                              ),
                                                          decoration: BoxDecoration(
                                                            color: theme
                                                                .colorScheme
                                                                .primary,
                                                            borderRadius:
                                                                BorderRadius.circular(
                                                                  4,
                                                                ),
                                                          ),
                                                          child: const Text(
                                                            'نرخی تایبەت',
                                                            style: TextStyle(
                                                              color: Colors.white,
                                                              fontSize: 10,
                                                              fontWeight:
                                                                  FontWeight.bold,
                                                            ),
                                                          ),
                                                        ),
                                                      ),
                                                  ],
                                                ),
                                                const SizedBox(height: 2),
                                                Text(
                                                  Formatters.productUnit(product?.unit) != 'دانە'
                                                      ? '${Formatters.quantityWithUnit(qty, unit: product?.unit, unitsPerCarton: product?.unitsPerCarton)} • ${Formatters.currency(unitPrice)}'
                                                      : Formatters.currency(unitPrice),
                                                  style: AppTextStyles.caption
                                                      .copyWith(
                                                        color: isSpecialPrice
                                                            ? theme
                                                                  .colorScheme
                                                                  .primary
                                                            : null,
                                                        fontWeight:
                                                            isSpecialPrice
                                                            ? FontWeight.bold
                                                            : null,
                                                      ),
                                                ),
                                              ],
                                            ),
                                          ),
                                          const SizedBox(width: 8),
                                          Column(
                                            mainAxisSize: MainAxisSize.min,
                                            crossAxisAlignment:
                                                CrossAxisAlignment.center,
                                            children: [
                                              Row(
                                                mainAxisSize: MainAxisSize.min,
                                                children: [
                                                  if (_buildFieldStatusIcon(
                                                        'product_qty_$productId',
                                                        size: 18,
                                                      ) !=
                                                      null) ...[
                                                    _buildFieldStatusIcon(
                                                      'product_qty_$productId',
                                                      size: 18,
                                                    )!,
                                                    const SizedBox(width: 4),
                                                  ],
                                                  IconButton(
                                                    tooltip: canIncreaseQty
                                                        ? 'زیادکردن'
                                                        : 'زیاتر لە ستۆک بەردەست نییە',
                                                    icon: Icon(
                                                      Icons.add_circle_outline,
                                                      color: canIncreaseQty
                                                          ? theme
                                                                .colorScheme
                                                                .primary
                                                          : theme
                                                                .colorScheme
                                                                .onSurface
                                                                .withValues(
                                                                  alpha: 0.28,
                                                                ),
                                                    ),
                                                    onPressed: canIncreaseQty
                                                        ? () => _addToCart(
                                                            productId,
                                                            moveToTopIfExisting:
                                                                false,
                                                          )
                                                        : null,
                                                  ),
                                                  InkWell(
                                                    onTap: () =>
                                                        _editQuantityDialog(
                                                          productId,
                                                          qty,
                                                          product?.name ??
                                                              'کاڵا',
                                                        ),
                                                    borderRadius:
                                                        BorderRadius.circular(
                                                          4,
                                                        ),
                                                    child: Padding(
                                                      padding:
                                                          const EdgeInsets.symmetric(
                                                            horizontal: 6,
                                                            vertical: 4,
                                                          ),
                                                      child: Row(
                                                        mainAxisSize:
                                                            MainAxisSize.min,
                                                        children: [
                                                          Text(
                                                            Formatters.cleanNumberString(qty),
                                                            style: AppTextStyles
                                                                .bodyBold
                                                                .copyWith(
                                                                  decoration:
                                                                      TextDecoration
                                                                          .underline,
                                                                ),
                                                          ),
                                                          const SizedBox(
                                                            width: 4,
                                                          ),
                                                          Text(
                                                            Formatters.productUnit(
                                                              product?.unit,
                                                            ),
                                                            style: AppTextStyles
                                                                .caption
                                                                .copyWith(
                                                                  color: theme
                                                                      .colorScheme
                                                                      .onSurfaceVariant,
                                                                  fontWeight:
                                                                      FontWeight
                                                                          .bold,
                                                                ),
                                                          ),
                                                        ],
                                                      ),
                                                    ),
                                                  ),
                                                  IconButton(
                                                    icon: const Icon(
                                                      Icons
                                                          .remove_circle_outline,
                                                      color: AppColors.danger,
                                                    ),
                                                    onPressed: () {
                                                      if (qty <= 1) {
                                                        _confirmDeleteItem(
                                                          productId,
                                                          product?.name ??
                                                              'کاڵا',
                                                        );
                                                      } else {
                                                        _removeFromCart(
                                                          productId,
                                                        );
                                                      }
                                                    },
                                                  ),
                                                ],
                                              ),
                                              const SizedBox(height: 4),
                                              Text(
                                                'کۆ: ${Formatters.currency(unitPrice * qty)}',
                                                style: AppTextStyles.caption
                                                    .copyWith(
                                                      fontWeight:
                                                          FontWeight.bold,
                                                      color: theme
                                                          .colorScheme
                                                          .primary,
                                                    ),
                                              ),
                                            ],
                                          ),
                                        ],
                                      ),
                                      const Divider(height: 8, thickness: 0.5),
                                      Row(
                                        children: [
                                          const Icon(
                                            Icons.note_alt_outlined,
                                            size: 14,
                                            color: Colors.grey,
                                          ),
                                          const SizedBox(width: 4),
                                          Expanded(
                                            child: TextFormField(
                                              controller: _noteControllers.putIfAbsent(
                                                productId,
                                                () => TextEditingController(
                                                  text: _cartNotes[productId] ?? '',
                                                ),
                                              ),
                                              style: const TextStyle(
                                                fontSize: 11,
                                              ),
                                              decoration: InputDecoration(
                                                hintText:
                                                    'تێبینی بۆ ئەم کاڵایە...',
                                                isDense: true,
                                                contentPadding:
                                                    const EdgeInsets.symmetric(
                                                      vertical: 4,
                                                      horizontal: 8,
                                                    ),
                                                border: InputBorder.none,
                                                suffixIcon:
                                                    _buildFieldStatusIcon(
                                                      'product_note_$productId',
                                                      size: 16,
                                                    ),
                                                suffixIconConstraints:
                                                    const BoxConstraints(
                                                      minWidth: 16,
                                                      minHeight: 16,
                                                    ),
                                              ),
                                              onChanged: (val) {
                                                _cartNotes[productId] = val;
                                                _markFieldDirty(
                                                  'product_note_$productId',
                                                );
                                                _triggerDebouncedAutoSave();
                                              },
                                            ),
                                          ),
                                        ],
                                      ),
                                    ],
                                  ),
                                ),
                              ),
                            );
                          },
                        );
                      },
                    ),
            ),
          ),
          const Divider(height: 1),
          Padding(
            padding: const EdgeInsets.all(AppSpacing.md),
            child: Column(
              children: [
                if (permDiscountPercent > 0) ...[
                  Row(
                    mainAxisAlignment: MainAxisAlignment.spaceBetween,
                    children: [
                      Text(
                        'داشکاندنی بەردەوامی کڕیار (${permDiscountPercent.toStringAsFixed(1)}%):',
                        style: AppTextStyles.caption,
                      ),
                      Text(
                        '-${Formatters.currency(permDiscountAmount)}',
                        style: AppTextStyles.caption.copyWith(
                          color: AppColors.danger,
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: AppSpacing.xs),
                ],
                if (_returnedItems.isNotEmpty) ...[
                  Row(
                    mainAxisAlignment: MainAxisAlignment.spaceBetween,
                    children: [
                      Text(
                        'کۆی کاڵای گەڕاوە:',
                        style: AppTextStyles.caption.copyWith(
                          color: AppColors.danger,
                          fontWeight: FontWeight.bold,
                        ),
                      ),
                      Text(
                        '-${Formatters.currency(totalReturnAmount)}',
                        style: AppTextStyles.caption.copyWith(
                          color: AppColors.danger,
                          fontWeight: FontWeight.bold,
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: AppSpacing.xs),
                ],
                const SizedBox(height: AppSpacing.sm),
                Row(
                  children: [
                    if (!isCashVanSalesman)
                      Expanded(
                        flex: 3,
                        child: Container(
                          height: 52,
                          padding: const EdgeInsets.symmetric(horizontal: 16),
                          decoration: BoxDecoration(
                            color: theme.colorScheme.surface,
                            border: Border(
                              top: BorderSide(
                                color: theme.colorScheme.outline.withValues(
                                  alpha: 0.6,
                                ),
                                width: 1,
                              ),
                              bottom: BorderSide(
                                color: theme.colorScheme.outline.withValues(
                                  alpha: 0.6,
                                ),
                                width: 1,
                              ),
                              right: BorderSide(
                                color: theme.colorScheme.outline.withValues(
                                  alpha: 0.6,
                                ),
                                width: 1,
                              ),
                            ),
                            borderRadius: const BorderRadius.only(
                              topRight: Radius.circular(24),
                              bottomRight: Radius.circular(24),
                            ),
                          ),
                          child: Row(
                            children: [
                              Text(
                                'داشکان: ',
                                style: TextStyle(
                                  fontSize: 13,
                                  fontWeight: FontWeight.bold,
                                  color: theme.colorScheme.onSurfaceVariant,
                                ),
                              ),
                              const SizedBox(width: 4),
                              DropdownButtonHideUnderline(
                                child: DropdownButton<String>(
                                  value: _discountType,
                                  dropdownColor: theme.colorScheme.surface,
                                  style: theme.textTheme.bodyMedium?.copyWith(
                                    fontSize: 13,
                                    fontWeight: FontWeight.bold,
                                    color: theme.colorScheme.onSurface,
                                  ),
                                  isDense: true,
                                  items: const [
                                    DropdownMenuItem(
                                      value: 'FIXED',
                                      child: Text(
                                        'بڕ (پارە)',
                                        style: TextStyle(fontSize: 13),
                                      ),
                                    ),
                                    DropdownMenuItem(
                                      value: 'PERCENT',
                                      child: Text(
                                        '% (ڕێژە)',
                                        style: TextStyle(fontSize: 13),
                                      ),
                                    ),
                                  ],
                                  onChanged: (val) {
                                    if (val != null) {
                                      _markFieldDirty('discount');
                                      setState(() {
                                        _discountType = val;
                                        if (_discountType == 'PERCENT' &&
                                            _discountValue > 100) {
                                          _discountValue = 100;
                                        }
                                      });
                                      _triggerDebouncedAutoSave();
                                    }
                                  },
                                ),
                              ),
                              const SizedBox(width: 8),
                              Expanded(
                                child: AppTextField(
                                  key: ValueKey(
                                    'discount_field_${_discountValue}_$_discountType',
                                  ),
                                  controller:
                                      TextEditingController(
                                          text: _discountValue == 0
                                              ? ''
                                              : (_discountValue ==
                                                        _discountValue
                                                            .roundToDouble()
                                                    ? _discountValue
                                                          .toInt()
                                                          .toString()
                                                    : _discountValue
                                                          .toString()),
                                        )
                                        ..selection = TextSelection.fromPosition(
                                          TextPosition(
                                            offset:
                                                (_discountValue == 0
                                                        ? ''
                                                        : (_discountValue ==
                                                                  _discountValue
                                                                      .roundToDouble()
                                                              ? _discountValue
                                                                    .toInt()
                                                                    .toString()
                                                              : _discountValue
                                                                    .toString()))
                                                    .length,
                                          ),
                                        ),
                                  keyboardType:
                                      const TextInputType.numberWithOptions(
                                        decimal: true,
                                      ),
                                  borderRadius: BorderRadius.zero,
                                  customDecoration: InputDecoration(
                                    isDense: true,
                                    contentPadding: const EdgeInsets.symmetric(
                                      vertical: 8,
                                    ),
                                    border: InputBorder.none,
                                    hintText: '0',
                                    suffixIcon: _buildFieldStatusIcon(
                                      'discount',
                                    ),
                                  ),
                                  onChanged: (val) {
                                    final parsed = double.tryParse(val) ?? 0.0;
                                    _markFieldDirty('discount');
                                    setState(() {
                                      _discountValue = parsed;
                                      if (_discountType == 'PERCENT' &&
                                          _discountValue > 100) {
                                        _discountValue = 100;
                                      }
                                    });
                                    _triggerDebouncedAutoSave();
                                  },
                                ),
                              ),
                            ],
                          ),
                        ),
                      ),
                    Expanded(
                      flex: 2,
                      child: Container(
                        height: 52, // Matches AppTextField height exactly
                        padding: const EdgeInsets.symmetric(horizontal: 12),
                        decoration: BoxDecoration(
                          color: theme.colorScheme.surface,
                          border: Border(
                            top: BorderSide(
                              color: theme.colorScheme.outline.withValues(
                                alpha: 0.6,
                              ),
                              width: 1,
                            ),
                            bottom: BorderSide(
                              color: theme.colorScheme.outline.withValues(
                                alpha: 0.6,
                              ),
                              width: 1,
                            ),
                            left: BorderSide(
                              color: theme.colorScheme.outline.withValues(
                                alpha: 0.6,
                              ),
                              width: 1,
                            ),
                          ),
                          borderRadius: const BorderRadius.only(
                            topLeft: Radius.circular(24),
                            bottomLeft: Radius.circular(24),
                          ),
                        ),
                        child: Row(
                          mainAxisAlignment: MainAxisAlignment.spaceBetween,
                          children: [
                            Text(
                              'کۆ:',
                              style: TextStyle(
                                fontSize: 12,
                                fontWeight: FontWeight.bold,
                                color: theme.colorScheme.onSurfaceVariant,
                              ),
                            ),
                            Expanded(
                              child: Text(
                                Formatters.currency(totalAmount),
                                textAlign: TextAlign.end,
                                style: AppTextStyles.bodyBold.copyWith(
                                  color: theme.colorScheme.primary,
                                  fontSize: 18,
                                  fontWeight: FontWeight.bold,
                                ),
                                overflow: TextOverflow.ellipsis,
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                  ],
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}
