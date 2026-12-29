import 'dart:async';
import 'dart:convert';
import 'dart:math';
import 'package:cached_network_image/cached_network_image.dart';
import 'package:pos_app/core/utils/formatters.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../../core/components/app_card.dart';
import '../../../core/components/app_button.dart';
import '../../../core/components/app_text_field.dart';
import '../../../core/components/status_badge.dart';
import '../../../core/components/app_dialog.dart';
import '../../../core/components/app_snackbar.dart';
import '../../../core/components/gardi_logo.dart';
import '../../../core/components/permission_guard.dart';
import '../../../core/components/camera_barcode_scanner.dart';
import '../../../core/components/customer_avatar.dart';
import '../../../core/theme/app_breakpoints.dart';
import '../../../core/theme/app_colors.dart';
import '../../../core/theme/app_icons.dart';
import '../../../core/theme/app_spacing.dart';
import '../../../core/theme/app_text_styles.dart';
import '../../products/models/supplier_model.dart';
import '../../products/models/product_model.dart';
import '../../products/providers/suppliers_provider.dart';
import '../../products/providers/products_provider.dart';
import '../../products/providers/categories_provider.dart';
import '../../shared/providers/warehouse_provider.dart';
import '../../auth/providers/auth_provider.dart';
import '../../shared/models/receipt_data.dart';
import '../../shared/services/receipt_print_service.dart';
import '../models/purchase_order_model.dart';
import '../providers/purchase_provider.dart';
import '../../products/views/supplier_reconciliation_dialog.dart';
import '../../products/views/product_form_dialog.dart';
import 'supplier_form_dialog.dart';
import '../../../core/router/navigation_tabs_provider.dart';

enum PurchaseUnitType { baseUnit, carton }
enum CartonContentMode { byUnit, byPieces }

class PurchaseCartItem {
  ProductModel product;
  PurchaseUnitType unitType;
  double quantity; // Base unit count OR carton count
  CartonContentMode cartonContentMode;
  int cartonContentValue; // If byUnit: units per carton. If byPieces: pieces per carton.
  double unitCost;
  double? cartonCost;
  String? notes;

  PurchaseCartItem({
    required this.product,
    this.unitType = PurchaseUnitType.baseUnit,
    this.quantity = 1.0,
    this.cartonContentMode = CartonContentMode.byUnit,
    int? cartonContentValue,
    double? unitCost,
    this.cartonCost,
    this.notes,
  })  : cartonContentValue = cartonContentValue ?? (product.unitsPerCarton > 0 ? 10 : 1),
        unitCost = unitCost ?? product.costPrice;

  String get baseUnitName {
    final u = product.unit?.trim();
    return (u != null && u.isNotEmpty) ? u : 'دانە';
  }

  int get piecesPerUnit {
    return product.unitsPerCarton > 0 ? product.unitsPerCarton : 1;
  }

  int get unitsPerOneCarton {
    if (cartonContentMode == CartonContentMode.byUnit) {
      return cartonContentValue > 0 ? cartonContentValue : 1;
    } else {
      final p = piecesPerUnit;
      final val = (cartonContentValue / p).round();
      return val > 0 ? val : 1;
    }
  }

  double get totalStockUnits {
    if (unitType == PurchaseUnitType.baseUnit) {
      return quantity > 0 ? quantity : 1.0;
    } else {
      return (quantity > 0 ? quantity : 1.0) * unitsPerOneCarton;
    }
  }

  double get totalLineCost {
    if (unitType == PurchaseUnitType.carton && cartonCost != null && cartonCost! > 0) {
      return (quantity > 0 ? quantity : 1.0) * cartonCost!;
    }
    return totalStockUnits * unitCost;
  }

  int get effectiveUnitCostForServer {
    if (totalStockUnits <= 0) return unitCost.round();
    return (totalLineCost / totalStockUnits).round();
  }

  Map<String, dynamic> toJson() {
    return {
      'product_id': product.id,
      'product_name': product.name,
      'product_barcode': product.barcode,
      'product_unit': product.unit,
      'product_cost_price': product.costPrice,
      'product_price_n1': product.priceN1,
      'product_price_n2': product.priceN2,
      'product_price_n3': product.priceN3,
      'product_units_per_carton': product.unitsPerCarton,
      'product_sku': product.sku,
      'unit_type': unitType == PurchaseUnitType.carton ? 'carton' : 'baseUnit',
      'quantity': quantity,
      'carton_content_mode':
          cartonContentMode == CartonContentMode.byPieces ? 'byPieces' : 'byUnit',
      'carton_content_value': cartonContentValue,
      'unit_cost': unitCost,
      'carton_cost': cartonCost,
      'notes': notes,
    };
  }

  factory PurchaseCartItem.fromJson(Map<String, dynamic> json,
      {ProductModel? matchedProduct}) {
    final prod = matchedProduct ??
        ProductModel(
          id: json['product_id'] ?? 0,
          name: json['product_name'] ?? '',
          barcode: json['product_barcode'] ?? '',
          sku: json['product_sku'],
          unit: json['product_unit'],
          costPrice: double.tryParse(json['product_cost_price']?.toString() ?? '0') ?? 0.0,
          priceN1: double.tryParse(json['product_price_n1']?.toString() ?? '0') ?? 0.0,
          priceN2: double.tryParse(json['product_price_n2']?.toString() ?? '0') ?? 0.0,
          priceN3: double.tryParse(json['product_price_n3']?.toString() ?? '0') ?? 0.0,
          unitsPerCarton:
              int.tryParse(json['product_units_per_carton']?.toString() ?? '1') ?? 1,
        );

    final uType = (json['unit_type'] == 'carton')
        ? PurchaseUnitType.carton
        : PurchaseUnitType.baseUnit;
    final cMode = (json['carton_content_mode'] == 'byPieces')
        ? CartonContentMode.byPieces
        : CartonContentMode.byUnit;

    return PurchaseCartItem(
      product: prod,
      unitType: uType,
      quantity: double.tryParse(json['quantity']?.toString() ?? '1') ?? 1.0,
      cartonContentMode: cMode,
      cartonContentValue: int.tryParse(json['carton_content_value']?.toString() ?? ''),
      unitCost: double.tryParse(json['unit_cost']?.toString() ?? ''),
      cartonCost: double.tryParse(json['carton_cost']?.toString() ?? ''),
      notes: json['notes'] as String?,
    );
  }
}

class AdminPurchasesScreen extends ConsumerStatefulWidget {
  final int? initialTabIndex;
  const AdminPurchasesScreen({super.key, this.initialTabIndex});

  @override
  ConsumerState<AdminPurchasesScreen> createState() =>
      _AdminPurchasesScreenState();
}

class _AdminPurchasesScreenState extends ConsumerState<AdminPurchasesScreen>
    with SingleTickerProviderStateMixin {
  static const String _kPurchaseCartDraftKey = 'admin_purchase_cart_draft';
  static const String _kAnonymousSupplierName = 'دابینکەری نوێ (بێناو)';
  static const String _kLegacyAnonymousSupplierName = 'دابینکەری گشتی (بێناو)';

  bool _isAnonymousSupplierName(String name) {
    final trimmed = name.trim();
    return trimmed == _kAnonymousSupplierName ||
        trimmed == _kLegacyAnonymousSupplierName;
  }

  late TabController _tabController;

  final List<PurchaseCartItem> _purchaseCart = [];
  final Map<int, PurchaseOrderModel> _purchaseOrderOverrides = {};
  int? _activeDraftOrderId;
  String? _lastSavedDraftSignature;
  bool _isEditingPurchaseDraft = false;
  bool _isPurchaseDraftDialogOpen = false;
  StateSetter? _draftDialogSetState;
  int? _selectedSupplierId; // null = دابینکەری نوێ (بێناو)
  int? _selectedWarehouseId;
  final TextEditingController _poNotesController = TextEditingController();
  final TextEditingController _poPaidAmountController = TextEditingController();
  final TextEditingController _productSearchController = TextEditingController();
  final FocusNode _productSearchFocusNode = FocusNode();

  final Set<int> _checkedProductIds = {};
  String _lowStockFilter = 'all'; // 'all', 'checked', 'unchecked'
  int? _lowStockSupplierFilterId; // null = هەموو, -1 = بێ دابینکەر, >0 = supplier id
  bool _isLowStockExpanded = false;

  bool _isDraftViewLowStockExpanded = false;
  String _draftViewLowStockFilter = 'all';
  final Set<int> _draftViewCheckedProductIds = {};

  bool _isSubmittingPO = false;
  bool _userModifiedPaidAmount = false;

  bool _hasRestoredDraft = false;
  bool _isLoadingDraftData = false;
  Timer? _draftDebounceTimer;

  void _notifyCartAndDialogChanged() {
    if (mounted) {
      setState(() {});
    }
    _draftDialogSetState?.call(() {});
  }

  void _updatePurchaseViewState(VoidCallback fn) {
    if (mounted) {
      setState(fn);
    } else {
      fn();
    }
    _draftDialogSetState?.call(() {});
  }

  @override
  void initState() {
    super.initState();
    _isLoadingDraftData = true;
    _poPaidAmountController.text = '0';
    _isLoadingDraftData = false;
    final int selectedTab = widget.initialTabIndex ?? ref.read(adminPurchasesSubTabIndexProvider);
    final int safeInitialIndex = (selectedTab >= 0 && selectedTab < 3) ? selectedTab : 0;
    _tabController = TabController(
      length: 3,
      vsync: this,
      initialIndex: safeInitialIndex,
    );
    _tabController.addListener(() {
      if (!_tabController.indexIsChanging) {
        if (ref.read(adminPurchasesSubTabIndexProvider) != _tabController.index) {
          ref.read(adminPurchasesSubTabIndexProvider.notifier).state = _tabController.index;
        }
      }
      setState(() {});
    });
    _poNotesController.addListener(_onCartDataChanged);
    _poPaidAmountController.addListener(_onCartDataChanged);
  }

  void _onCartDataChanged() {
    if (_isLoadingDraftData) return;
    _draftDebounceTimer?.cancel();
    _draftDebounceTimer = Timer(const Duration(milliseconds: 350), () {
      _saveCartDraft();
    });
  }

  int _resolveWarehouseId(List<WarehouseModel> warehouses) {
    if (_selectedWarehouseId != null &&
        warehouses.any((warehouse) => warehouse.id == _selectedWarehouseId)) {
      return _selectedWarehouseId!;
    }

    final mainWarehouse = warehouses.where((warehouse) => warehouse.isMain);
    if (mainWarehouse.isNotEmpty) return mainWarehouse.first.id;
    if (warehouses.isNotEmpty) return warehouses.first.id;
    return _selectedWarehouseId ?? 1;
  }

  void _loadDraftOrderData(PurchaseOrderModel draft, List<ProductModel> allProducts) {
    _isLoadingDraftData = true;
    try {
      _selectedSupplierId = (draft.supplierId > 0 &&
              !_isAnonymousSupplierName(draft.supplierName))
          ? draft.supplierId
          : null;
      _selectedWarehouseId = draft.warehouseId;
      _poNotesController.text = draft.notes ?? '';
      _poPaidAmountController.text = draft.paidAmount.round().toString();
      _userModifiedPaidAmount = draft.paidAmount != draft.totalAmount;
    } finally {
      _isLoadingDraftData = false;
    }

    _purchaseCart.clear();
    for (final it in draft.items) {
      final matched = allProducts.where((p) => p.id == it.productId).firstOrNull;
      final prod = matched ??
          ProductModel(
            id: it.productId,
            name: it.productName,
            barcode: '',
            costPrice: it.unitCost.toDouble(),
            priceN1: 0,
            priceN2: 0,
            priceN3: 0,
            unitsPerCarton: it.unitsPerCarton,
          );

      _purchaseCart.add(PurchaseCartItem(
        product: prod,
        quantity: it.quantity,
        unitCost: it.unitCost.toDouble(),
      ));
    }

    final warehouses = ref.read(warehouseListProvider).asData?.value ?? [];
    final warehouseId = _selectedWarehouseId ??
        (warehouses.any((warehouse) => warehouse.isMain)
            ? warehouses.firstWhere((warehouse) => warehouse.isMain).id
            : (warehouses.isNotEmpty ? warehouses.first.id : 1));
    _lastSavedDraftSignature = _draftSignature(
      supplierId: _selectedSupplierId,
      warehouseId: warehouseId,
      items: _purchaseCart
          .map(
            (item) => {
              'product_id': item.product.id,
              'quantity': item.totalStockUnits,
              'unit_cost': item.effectiveUnitCostForServer,
            },
          )
          .toList(),
      paidAmount:
          double.tryParse(_poPaidAmountController.text.trim()) ?? 0,
      notes: _poNotesController.text.trim().isEmpty
          ? null
          : _poNotesController.text.trim(),
    );
  }

  Future<void> _createNewDraftInvoice(
    List<dynamic> warehouses, {
    required int? supplierId,
  }) async {
    try {
      _selectedSupplierId = supplierId;
      final defaultWhId = _selectedWarehouseId ??
          (warehouses.any((w) => (w as dynamic).isMain == true)
              ? (warehouses.firstWhere((w) => (w as dynamic).isMain == true) as dynamic).id
              : (warehouses.isNotEmpty ? (warehouses.first as dynamic).id : 1));

      final newOrder = await ref.read(purchaseActionsProvider).createPurchaseOrder(
        supplierId: supplierId,
        warehouseId: defaultWhId,
        items: [],
        autoReceive: false,
        notes: null,
        refreshRelatedProviders: false,
      );

      setState(() {
        _isLoadingDraftData = true;
        try {
          _activeDraftOrderId = newOrder.id;
          _purchaseOrderOverrides[newOrder.id] = newOrder;
          _isEditingPurchaseDraft = true;
          _purchaseCart.clear();
          _poNotesController.clear();
          _poPaidAmountController.text = '0';
          _userModifiedPaidAmount = false;
          _lastSavedDraftSignature = _draftSignature(
            supplierId: supplierId,
            warehouseId: defaultWhId,
            items: const [],
            paidAmount: 0.0,
            notes: null,
          );
        } finally {
          _isLoadingDraftData = false;
        }
      });
      _showPurchaseDraftDialog();
    } catch (e) {
      if (mounted) {
        AppSnackbar.show(
          context,
          message: 'کێشە لە دروستکردنی پسوڵەی نوێ: $e',
          type: SnackbarType.error,
        );
      }
    }
  }

  Future<void> _closePurchaseDraftEditor() async {
    _draftDebounceTimer?.cancel();
    String? saveError;
    try {
      await _saveCartDraft(forceSaveToBackend: true, rethrowOnError: true);
    } catch (e) {
      saveError = e.toString().replaceAll('Exception: ', '');
    }
    if (!mounted) return;
    setState(() {
      _isEditingPurchaseDraft = false;
      _activeDraftOrderId = null;
      _lastSavedDraftSignature = null;
      _lowStockSupplierFilterId = null;
    });
    if (_isPurchaseDraftDialogOpen) {
      Navigator.of(context, rootNavigator: true).pop();
    }
    if (saveError != null && saveError.isNotEmpty) {
      AppSnackbar.show(
        context,
        message: 'گۆڕانکارییەکان لە سێرڤەر پاشەکەوت نەکران: $saveError',
        type: SnackbarType.error,
      );
    }
  }

  void _showPurchaseDraftDialog() {
    if (!mounted || _isPurchaseDraftDialogOpen) return;
    _isPurchaseDraftDialogOpen = true;
    showDialog<void>(
      context: context,
      barrierDismissible: false,
      builder: (_) => StatefulBuilder(
        builder: (dialogContext, setDialogState) {
          _draftDialogSetState = setDialogState;
          return Consumer(
            builder: (consumerContext, ref, _) {
              ref.watch(productsListProvider);
              ref.watch(suppliersListProvider);
              ref.watch(warehouseListProvider);
              ref.watch(purchaseOrdersProvider);

              return Dialog.fullscreen(
                child: Scaffold(
                  resizeToAvoidBottomInset: true,
                  appBar: AppBar(
                    automaticallyImplyLeading: false,
                    title: Directionality(
                      textDirection: TextDirection.ltr,
                      child: Row(
                        children: [
                          IconButton(
                            tooltip: 'داخستن',
                            icon: const Icon(Icons.close),
                            onPressed: _closePurchaseDraftEditor,
                          ),
                          const SizedBox(width: 8),
                          Expanded(
                            child: Directionality(
                              textDirection: TextDirection.rtl,
                              child: Text(
                                'دەستکاریکردنی پسوڵەی کڕین',
                                style: AppTextStyles.h2,
                              ),
                            ),
                          ),
                          const SizedBox(width: 8),
                          GardiRefreshLogo(
                            size: 34,
                            onRefresh: () async {
                              ref.invalidate(productsListProvider);
                              ref.invalidate(suppliersListProvider);
                              ref.invalidate(warehouseListProvider);
                              ref.invalidate(purchaseOrdersProvider);
                              await ref.read(purchaseOrdersProvider.future);
                            },
                          ),
                        ],
                      ),
                    ),
                  ),
                  body: _buildPurchasesTab(
                    dialogContext,
                    isInsideDialog: true,
                    onSupplierSelectionChanged: () => setDialogState(() {}),
                  ),
                ),
              );
            },
          );
        },
      ),
    ).whenComplete(() {
      _draftDialogSetState = null;
      _isPurchaseDraftDialogOpen = false;
      if (mounted && _isEditingPurchaseDraft) {
        setState(() => _isEditingPurchaseDraft = false);
      }
    });
  }

  Future<void> _deletePurchaseDraft(PurchaseOrderModel order) async {
    final confirmed = await AppDialog.showConfirm(
      context,
      title: 'سڕینەوەی پسوڵەی کڕین',
      message:
          'ئایا دڵنیایت لە سڕینەوەی پسوڵەی کڕینی #${order.orderNumber} لە داتابەیس؟',
      confirmText: 'بەڵێ، بسڕەوە',
      isDanger: true,
    );

    if (confirmed == true && mounted) {
      try {
        await ref.read(purchaseActionsProvider).deletePurchaseOrder(order.id);
        if (!mounted) return;
        _purchaseOrderOverrides.remove(order.id);
        if (_activeDraftOrderId == order.id) {
          setState(() {
            _activeDraftOrderId = null;
            _isEditingPurchaseDraft = false;
            _lastSavedDraftSignature = null;
            _purchaseCart.clear();
            _poNotesController.clear();
            _poPaidAmountController.text = '0';
          });
          if (_isPurchaseDraftDialogOpen) {
            Navigator.of(context, rootNavigator: true).pop();
          }
          await _clearCartDraft();
        }
        _refreshPurchaseOrders();
        if (mounted) {
          AppSnackbar.show(
            context,
            message: 'پسوڵەی کڕین بەسەرکەوتوویی سڕایەوە',
            type: SnackbarType.success,
          );
        }
      } catch (e) {
        if (mounted) {
          AppSnackbar.show(
            context,
            message: 'کێشە لە سڕینەوە: $e',
            type: SnackbarType.error,
          );
        }
      }
    }
  }

  void _switchDraftOrder(
    int draftId,
    List<PurchaseOrderModel> draftOrders,
    List<ProductModel> allProducts,
  ) async {
    if (_isEditingPurchaseDraft && _activeDraftOrderId == draftId) {
      _showPurchaseDraftDialog();
      return;
    }

    if (_isEditingPurchaseDraft &&
        _activeDraftOrderId != null &&
        _purchaseCart.isNotEmpty) {
      _draftDebounceTimer?.cancel();
      try {
        await _saveCartDraft(forceSaveToBackend: true, rethrowOnError: true);
      } catch (e) {
        if (mounted) {
          AppSnackbar.show(
            context,
            message: e.toString().replaceAll('Exception: ', ''),
            type: SnackbarType.error,
          );
        }
      }
    }

    final draft = draftOrders.firstWhere((d) => d.id == draftId);
    if (!mounted) return;
    setState(() {
      _activeDraftOrderId = draftId;
      _loadDraftOrderData(draft, allProducts);
      _isEditingPurchaseDraft = true;
    });
    _showPurchaseDraftDialog();
  }

  Future<void> _saveCartDraft({
    bool forceSaveToBackend = false,
    bool rethrowOnError = false,
  }) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      if (_purchaseCart.isEmpty && _activeDraftOrderId == null) {
        await prefs.remove(_kPurchaseCartDraftKey);
        return;
      }
      final warehousesAsync = ref.read(warehouseListProvider);
      final warehouses = warehousesAsync.asData?.value ?? [];
      final warehouseId = _resolveWarehouseId(warehouses);
      final draftData = {
        'active_draft_order_id': _activeDraftOrderId,
        'items': _purchaseCart.map((item) => item.toJson()).toList(),
        'supplier_id': _selectedSupplierId,
        'warehouse_id': warehouseId,
        'notes': _poNotesController.text,
        'paid_amount': _poPaidAmountController.text,
      };
      await prefs.setString(_kPurchaseCartDraftKey, jsonEncode(draftData));

      final itemsPayload = _purchaseCart.map((item) {
        return {
          'product_id': item.product.id,
          'quantity': item.totalStockUnits,
          'unit_cost': item.effectiveUnitCostForServer,
        };
      }).toList();

      final textVal = _poPaidAmountController.text.trim();
      final parsedPaid = double.tryParse(textVal);
      final totalAmount = _calculateCartTotal();
      final paidAmount = parsedPaid ?? (_userModifiedPaidAmount ? 0.0 : totalAmount);
      final notes = _poNotesController.text.trim().isEmpty
          ? null
          : _poNotesController.text.trim();
      final signature = _draftSignature(
        supplierId: _selectedSupplierId,
        warehouseId: warehouseId,
        items: itemsPayload,
        paidAmount: paidAmount,
        notes: notes,
      );

      if (_activeDraftOrderId != null) {
        if (signature != _lastSavedDraftSignature) {
          final updatedOrder = await ref
              .read(purchaseActionsProvider)
              .updatePurchaseOrder(
                orderId: _activeDraftOrderId!,
                supplierId: _selectedSupplierId,
                includeNullSupplierId: true,
                warehouseId: warehouseId,
                items: itemsPayload,
                paidAmount: paidAmount,
                autoReceive: false,
                notes: notes,
                refreshRelatedProviders: false,
              );
          if (mounted) {
            setState(() {
              _purchaseOrderOverrides[updatedOrder.id] = updatedOrder;
              _lastSavedDraftSignature = signature;
            });
            _draftDialogSetState?.call(() {});
          } else {
            _purchaseOrderOverrides[updatedOrder.id] = updatedOrder;
            _lastSavedDraftSignature = signature;
          }
        }
      } else if (_purchaseCart.isNotEmpty && forceSaveToBackend) {
        final newOrder = await ref.read(purchaseActionsProvider).createPurchaseOrder(
          supplierId: _selectedSupplierId,
          warehouseId: warehouseId,
          items: itemsPayload,
          paidAmount: paidAmount,
          autoReceive: false,
          notes: notes,
          refreshRelatedProviders: false,
        );
        if (mounted) {
          setState(() {
            _activeDraftOrderId = newOrder.id;
            _purchaseOrderOverrides[newOrder.id] = newOrder;
            _lastSavedDraftSignature = signature;
          });
          _draftDialogSetState?.call(() {});
        }
      }

    } catch (e) {
      debugPrint('Error saving purchase cart draft: $e');
      if (rethrowOnError) rethrow;
    }
  }

  String _draftSignature({
    required int? supplierId,
    required int warehouseId,
    required List<Map<String, dynamic>> items,
    required num paidAmount,
    required String? notes,
  }) {
    return jsonEncode({
      'supplier_id': supplierId,
      'warehouse_id': warehouseId,
      'items': items,
      'paid_amount': paidAmount,
      'notes': notes,
    });
  }

  List<PurchaseOrderModel> _mergePurchaseOrderOverrides(
    List<PurchaseOrderModel> orders,
  ) {
    final merged = List<PurchaseOrderModel>.from(orders);
    for (final entry in _purchaseOrderOverrides.entries) {
      final index = merged.indexWhere((order) => order.id == entry.key);
      if (index == -1) {
        merged.add(entry.value);
      } else {
        merged[index] = entry.value;
      }
    }
    return merged;
  }

  void _refreshPurchaseOrders() {
    _purchaseOrderOverrides.clear();
    ref.invalidate(purchaseOrdersProvider);
  }

  Future<void> _clearCartDraft() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.remove(_kPurchaseCartDraftKey);
    } catch (e) {
      debugPrint('Error clearing purchase cart draft: $e');
    }
  }

  Future<void> _restoreCartDraft(List<ProductModel> allProducts) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final draftStr = prefs.getString(_kPurchaseCartDraftKey);
      if (draftStr == null || draftStr.isEmpty) return;

      final dynamic decoded = jsonDecode(draftStr);
      if (decoded is! Map<String, dynamic>) return;

      final List<dynamic>? rawItems = decoded['items'];
      if (rawItems == null || rawItems.isEmpty) return;

      final List<PurchaseCartItem> restoredItems = [];
      for (final raw in rawItems) {
        if (raw is Map<String, dynamic>) {
          final prodId = raw['product_id'];
          ProductModel? matched;
          if (prodId != null) {
            matched = allProducts.where((p) => p.id == prodId).firstOrNull;
          }
          restoredItems.add(
              PurchaseCartItem.fromJson(raw, matchedProduct: matched));
        }
      }

      if (restoredItems.isNotEmpty && mounted) {
        setState(() {
          _isLoadingDraftData = true;
          try {
            _purchaseCart.clear();
            _purchaseCart.addAll(restoredItems);
            if (decoded['supplier_id'] != null) {
              _selectedSupplierId = decoded['supplier_id'] as int?;
            }
            if (decoded['warehouse_id'] != null) {
              _selectedWarehouseId = decoded['warehouse_id'] as int?;
            }
            final savedNotes = decoded['notes'] as String?;
            if (savedNotes != null && savedNotes.isNotEmpty) {
              _poNotesController.text = savedNotes;
            }
            final savedPaid = decoded['paid_amount'] as String?;
            if (savedPaid != null && savedPaid.isNotEmpty) {
              _poPaidAmountController.text = savedPaid;
              _userModifiedPaidAmount = true;
            } else {
              _updatePaidAmountToTotal(force: true);
            }
          } finally {
            _isLoadingDraftData = false;
          }
        });
      }
    } catch (e) {
      debugPrint('Error restoring purchase cart draft: $e');
    }
  }

  void _clearEntireCart() async {
    final confirmed = await AppDialog.showConfirm(
      context,
      title: 'سڕینەوەی سەبەتەی کڕین',
      message: 'ئایا دڵنیایت لە سڕینەوەی تەواوی کاڵاکانی ئەم پسوڵەیە؟',
      confirmText: 'بەڵێ، بسڕەوە',
      cancelText: 'پەشیمانبوونەوە',
      isDanger: true,
    );

    if (confirmed == true && mounted) {
      _isLoadingDraftData = true;
      try {
        _purchaseCart.clear();
        _poNotesController.clear();
        _poPaidAmountController.text = '0';
        _userModifiedPaidAmount = false;
      } finally {
        _isLoadingDraftData = false;
      }
      _notifyCartAndDialogChanged();
      _clearCartDraft();
      if (mounted) {
        AppSnackbar.show(
          context,
          message: 'کاڵاکانی پسوڵە بەسەرکەوتوویی سڕانەوە',
          type: SnackbarType.info,
        );
      }
    }
  }

  @override
  void dispose() {
    _draftDebounceTimer?.cancel();
    _poNotesController.removeListener(_onCartDataChanged);
    _poPaidAmountController.removeListener(_onCartDataChanged);
    _tabController.dispose();
    _poNotesController.dispose();
    _poPaidAmountController.dispose();
    _productSearchController.dispose();
    _productSearchFocusNode.dispose();
    super.dispose();
  }

  Future<void> _showAddSupplierDialog(
    BuildContext context, {
    VoidCallback? onSupplierSelectionChanged,
  }) async {
    final result = await showDialog<Object?>(
      context: context,
      barrierDismissible: false,
      builder: (context) => const SupplierFormDialog(),
    );
    if (!mounted) return;

    if (result is SupplierModel) {
      ref.invalidate(suppliersListProvider);
      await ref.read(suppliersListProvider.future);
      if (!mounted) return;
      setState(() => _selectedSupplierId = result.id);
      onSupplierSelectionChanged?.call();
      await _saveCartDraft();
    } else if (result == true) {
      ref.invalidate(suppliersListProvider);
      await ref.read(suppliersListProvider.future);
      onSupplierSelectionChanged?.call();
    }
  }

  Future<void> _showEditSupplierDialog(
    BuildContext context,
    SupplierModel supplier,
  ) async {
    final success = await showDialog<bool>(
      context: context,
      barrierDismissible: false,
      builder: (context) => SupplierFormDialog(supplier: supplier),
    );
    if (success == true && mounted) {
      ref.invalidate(suppliersListProvider);
      await ref.read(suppliersListProvider.future);
    }
  }

  void _deleteSupplier(SupplierModel supplier) async {
    final confirmed = await AppDialog.showConfirm(
      context,
      title: 'سڕینەوەی کۆمپانیا',
      message: 'دڵنیایت لە سڕینەوەی کۆمپانیای "${supplier.name}"؟',
      confirmText: 'سڕینەوە',
      cancelText: 'پەشیمانبوونەوە',
      isDanger: true,
    );

    if (confirmed == true && mounted) {
      try {
        await ref.read(supplierActionsProvider).deleteSupplier(supplier.id);
        if (!mounted) return;
        ref.invalidate(suppliersListProvider);
        await ref.read(suppliersListProvider.future);
        if (mounted) {
          AppSnackbar.show(
            context,
            message: 'کۆمپانیا بە سەرکەوتوویی سڕایەوە',
            type: SnackbarType.success,
          );
        }
      } catch (e) {
        if (mounted) {
          AppSnackbar.show(
            context,
            message: 'کێشە لە سڕینەوە: $e',
            type: SnackbarType.error,
          );
        }
      }
    }
  }

  void _confirmPO(PurchaseOrderModel order) async {
    final confirmed = await AppDialog.showConfirm(
      context,
      title: 'پەسەندکردنی پسوڵەی کڕین',
      message:
          'ئایا دڵنیایت لە پەسەندکردنی پسوڵەی کڕینی #${order.orderNumber}؟',
      confirmText: 'پەسەندکردن',
      cancelText: 'پەشیمانبوونەوە',
    );

    if (confirmed == true && mounted) {
      try {
        await ref.read(purchaseActionsProvider).confirmPurchaseOrder(order.id);
        _purchaseOrderOverrides.remove(order.id);
        if (mounted) {
          AppSnackbar.show(
            context,
            message: 'پسوڵەی کڕین بەسەرکەوتوویی پەسەندکرا',
            type: SnackbarType.success,
          );
        }
      } catch (e) {
        if (mounted) {
          AppSnackbar.show(
            context,
            message: e.toString().replaceAll('Exception: ', ''),
            type: SnackbarType.error,
          );
        }
      }
    }
  }

  void _receivePO(PurchaseOrderModel order) async {
    final confirmed = await showDialog<bool>(
      context: context,
      barrierDismissible: false,
      builder: (context) => ReceivePODialog(
        order: order,
        actions: ref.read(purchaseActionsProvider),
      ),
    );

    if (confirmed == true && mounted) {
    _purchaseOrderOverrides.remove(order.id);
    AppSnackbar.show(
      context,
      message: 'کرداری وەرگرتنی پسوڵەی کڕین جێبەجێکرا',
      type: SnackbarType.success,
    );
    }
  }

  void _cancelPO(PurchaseOrderModel order) async {
    final confirmed = await AppDialog.showConfirm(
      context,
      title: 'هەڵوەشاندنەوەی پسوڵەی کڕین',
      message:
          'ئایا دڵنیایت لە هەڵوەشاندنەوەی پسوڵەی کڕینی #${order.orderNumber}؟ بەم کارە داواکارییەکان دەگەڕێنەوە لیستی داواکاری کراوە.',
      confirmText: 'هەڵوەشاندنەوە',
      cancelText: 'پەشیمانبوونەوە',
      isDanger: true,
    );

    if (confirmed == true && mounted) {
      try {
        await ref.read(purchaseActionsProvider).cancelPurchaseOrder(order.id);
        _purchaseOrderOverrides.remove(order.id);
        if (mounted) {
          AppSnackbar.show(
            context,
            message: 'پسوڵەی کڕین بەسەرکەوتوویی هەڵوەشێنرایەوە',
            type: SnackbarType.success,
          );
        }
      } catch (e) {
        if (mounted) {
          AppSnackbar.show(
            context,
            message: e.toString().replaceAll('Exception: ', ''),
            type: SnackbarType.error,
          );
        }
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    ref.listen<int>(adminPurchasesSubTabIndexProvider, (previous, next) {
      if (next >= 0 && next < _tabController.length) {
        if (_isEditingPurchaseDraft && next != 0) {
          setState(() {
            _isEditingPurchaseDraft = false;
          });
        }
        if (next != _tabController.index) {
          _tabController.animateTo(next);
        }
      }
    });

    return PermissionGuard(
      permission: 'suppliers.manage',
      child: _buildScaffold(context),
    );
  }

  Widget _buildScaffold(BuildContext context) {
    final isEditingDraft = _tabController.index == 0 && _isEditingPurchaseDraft;
    final canPopRoute = ModalRoute.of(context)?.impliesAppBarDismissal ?? false;
    final showBack = isEditingDraft || canPopRoute;

    Future<void> refreshPurchasesData() async {
      ref.invalidate(purchaseOrdersProvider);
      ref.invalidate(suppliersListProvider);
      ref.invalidate(productsListProvider);
      ref.invalidate(warehouseListProvider);
      if (_tabController.index == 2) {
        await ref.read(suppliersListProvider.future);
      } else {
        await ref.read(purchaseOrdersProvider.future);
      }
    }

    return Scaffold(
      appBar: AppBar(
        automaticallyImplyLeading: false,
        leadingWidth: showBack ? GardiAppBarLeading.backWithLogoWidth : null,
        leading: GardiAppBarLeading(
          showBackButton: showBack,
          onBack: isEditingDraft ? _closePurchaseDraftEditor : null,
          onRefresh: refreshPurchasesData,
        ),
        title: Text(
          _tabController.index == 0 && _isEditingPurchaseDraft
              ? 'دەستکاریکردنی پسوڵەی کڕین'
              : 'بازاڕ و کۆمپانیا',
          style: AppTextStyles.h2,
        ),
        actions: [
          if (_tabController.index == 0 && !_isEditingPurchaseDraft)
            _buildCreatePurchaseOrderButton(context),
          if (_tabController.index == 2)
            _buildAddSupplierButton(context),
        ],
        bottom: TabBar(
          controller: _tabController,
          tabs: const [
            Tab(text: 'کڕین'),
            Tab(text: 'پسوڵەکانی کڕین'),
            Tab(text: 'کۆمپانیاکان'),
          ],
          labelStyle: AppTextStyles.bodyBold,
        ),
      ),
      body: TabBarView(
        controller: _tabController,
        children: [
          _buildPurchasesTab(context, isInsideDialog: false),
          _buildPurchaseOrdersTab(context),
          _buildSuppliersTab(context),
        ],
      ),
    );
  }

  Widget _buildCreatePurchaseOrderButton(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;

    return Padding(
      padding: const EdgeInsetsDirectional.only(start: 12, top: 7, bottom: 7, end: 4),
      child: Tooltip(
        message: 'دروستکردنی پسوڵەی کڕینی نوێ',
        child: Material(
          color: Colors.transparent,
          child: InkWell(
            onTap: () => _createNewDraftInvoice(
              ref.read(warehouseListProvider).asData?.value ?? [],
              supplierId: null,
            ),
            borderRadius: BorderRadius.circular(10),
            child: Ink(
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
              decoration: BoxDecoration(
                gradient: isDark
                    ? const LinearGradient(
                        colors: [Color(0xFF2563EB), Color(0xFF1D4ED8)],
                        begin: Alignment.topLeft,
                        end: Alignment.bottomRight,
                      )
                    : const LinearGradient(
                        colors: [Color(0xFF1B3B6F), Color(0xFF122D5A)],
                        begin: Alignment.topLeft,
                        end: Alignment.bottomRight,
                      ),
                borderRadius: BorderRadius.circular(10),
                border: Border.all(
                  color: isDark
                      ? Colors.white.withValues(alpha: 0.16)
                      : Colors.white.withValues(alpha: 0.18),
                  width: 0.8,
                ),
                boxShadow: [
                  BoxShadow(
                    color: isDark
                        ? const Color(0xFF2563EB).withValues(alpha: 0.32)
                        : const Color(0xFF122D5A).withValues(alpha: 0.22),
                    blurRadius: 8,
                    offset: const Offset(0, 2),
                  ),
                ],
              ),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Container(
                    padding: const EdgeInsets.all(4),
                    decoration: BoxDecoration(
                      color: Colors.white.withValues(alpha: 0.16),
                      borderRadius: BorderRadius.circular(6),
                    ),
                    child: const Icon(
                      Icons.add_shopping_cart_rounded,
                      color: Colors.white,
                      size: 16,
                    ),
                  ),
                  const SizedBox(width: 8),
                  const Text(
                    'پسوڵەی نوێ',
                    style: TextStyle(
                      fontFamily: 'KJino',
                      fontSize: 12.5,
                      fontWeight: FontWeight.bold,
                      color: Colors.white,
                      letterSpacing: 0.2,
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildAddSupplierButton(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;

    return Padding(
      padding: const EdgeInsetsDirectional.only(start: 12, top: 7, bottom: 7, end: 4),
      child: Tooltip(
        message: 'زیادکردنی کۆمپانیا',
        child: Material(
          color: Colors.transparent,
          child: InkWell(
            onTap: () => _showAddSupplierDialog(context),
            borderRadius: BorderRadius.circular(10),
            child: Ink(
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
              decoration: BoxDecoration(
                gradient: isDark
                    ? const LinearGradient(
                        colors: [Color(0xFF2563EB), Color(0xFF1D4ED8)],
                        begin: Alignment.topLeft,
                        end: Alignment.bottomRight,
                      )
                    : const LinearGradient(
                        colors: [Color(0xFF1B3B6F), Color(0xFF122D5A)],
                        begin: Alignment.topLeft,
                        end: Alignment.bottomRight,
                      ),
                borderRadius: BorderRadius.circular(10),
                border: Border.all(
                  color: isDark
                      ? Colors.white.withValues(alpha: 0.16)
                      : Colors.white.withValues(alpha: 0.18),
                  width: 0.8,
                ),
                boxShadow: [
                  BoxShadow(
                    color: isDark
                        ? const Color(0xFF2563EB).withValues(alpha: 0.32)
                        : const Color(0xFF122D5A).withValues(alpha: 0.22),
                    blurRadius: 8,
                    offset: const Offset(0, 2),
                  ),
                ],
              ),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Container(
                    padding: const EdgeInsets.all(4),
                    decoration: BoxDecoration(
                      color: Colors.white.withValues(alpha: 0.16),
                      borderRadius: BorderRadius.circular(6),
                    ),
                    child: const Icon(
                      Icons.add_business_rounded,
                      color: Colors.white,
                      size: 16,
                    ),
                  ),
                  const SizedBox(width: 8),
                  const Text(
                    'کۆمپانیای نوێ',
                    style: TextStyle(
                      fontFamily: 'KJino',
                      fontSize: 12.5,
                      fontWeight: FontWeight.bold,
                      color: Colors.white,
                      letterSpacing: 0.2,
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }

  double _calculateCartTotal() {
    return _purchaseCart.fold(0.0, (sum, item) => sum + item.totalLineCost);
  }

  void _updatePaidAmountToTotal({bool force = false}) {
    _isLoadingDraftData = true;
    try {
      _userModifiedPaidAmount = false;
      final total = _calculateCartTotal();
      final formatted = total > 0
          ? (total % 1 == 0 ? total.toInt().toString() : total.toStringAsFixed(2))
          : '0';
      _poPaidAmountController.text = formatted;
    } finally {
      _isLoadingDraftData = false;
    }
    _notifyCartAndDialogChanged();
    _saveCartDraft();
  }

  void _addProductToCart(ProductModel product, {bool clearSearch = true}) {
    double currentQty = 1.0;
    final existingIndex = _purchaseCart.indexWhere((item) => item.product.id == product.id);
    if (existingIndex >= 0) {
      _purchaseCart[existingIndex].quantity += 1.0;
      currentQty = _purchaseCart[existingIndex].quantity;
    } else {
      _purchaseCart.add(PurchaseCartItem(
        product: product,
        quantity: 1.0,
      ));
      currentQty = 1.0;
    }
    if (clearSearch) {
      _productSearchController.clear();
    }
    _updatePaidAmountToTotal();
    _notifyCartAndDialogChanged();
    _saveCartDraft();

    final qtyStr = currentQty % 1 == 0 ? currentQty.toInt().toString() : currentQty.toString();
    ScaffoldMessenger.of(context).hideCurrentSnackBar();
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text('${product.name} زیادکرا بۆ پسوڵە (بڕ: $qtyStr)'),
        backgroundColor: AppColors.success,
        duration: const Duration(milliseconds: 700),
      ),
    );
  }

  Future<void> _confirmDeleteCartItem(PurchaseCartItem item) async {
    final confirmed = await AppDialog.showConfirm(
      context,
      title: 'سڕینەوەی کاڵا',
      message: 'ئایا دڵنیایت لە سڕینەوەی «${item.product.name}» لە پسوڵەی کڕین؟',
      confirmText: 'بەڵێ، بسڕەوە',
      isDanger: true,
    );
    if (confirmed == true && mounted) {
      _deleteCartItem(item);
    }
  }

  void _removeFromCart(PurchaseCartItem item) {
    if (item.quantity > 1) {
      item.quantity -= 1;
      _updatePaidAmountToTotal();
      _notifyCartAndDialogChanged();
      _saveCartDraft();
    } else {
      _confirmDeleteCartItem(item);
    }
  }

  void _deleteCartItem(PurchaseCartItem item) {
    _purchaseCart.remove(item);
    _updatePaidAmountToTotal();
    _notifyCartAndDialogChanged();
    _saveCartDraft();
  }

  void _showItemConfigDialog(PurchaseCartItem item) {
    final latestProducts = ref.read(productsListProvider).valueOrNull ?? [];
    final currentProduct = latestProducts
            .where((p) => p.id == item.product.id)
            .firstOrNull ??
        item.product;

    final String initialName = currentProduct.isVariant
        ? ((currentProduct.variantName != null &&
                currentProduct.variantName!.trim().isNotEmpty)
            ? currentProduct.variantName!.trim()
            : currentProduct.displayVariantLabel)
        : currentProduct.name;
    final nameController = TextEditingController(text: initialName);
    final qtyController = TextEditingController(
      text: item.quantity % 1 == 0
          ? item.quantity.toInt().toString()
          : item.quantity.toString(),
    );
    final costController = TextEditingController(
      text: Formatters.cleanNumberString(item.unitCost),
    );
    final priceN1Controller = TextEditingController(
      text: Formatters.cleanNumberString(currentProduct.priceN1),
    );
    final priceN2Controller = TextEditingController(
      text: Formatters.cleanNumberString(currentProduct.priceN2),
    );
    final priceN3Controller = TextEditingController(
      text: Formatters.cleanNumberString(currentProduct.priceN3),
    );

    final int? parsedCatId = currentProduct.categoryId ??
        (currentProduct.category is Map
            ? Formatters.parseInt(currentProduct.category['id'])
            : null);
    final int? initialCategoryId =
        (parsedCatId != null && parsedCatId > 0) ? parsedCatId : null;
    int? selectedCategoryId = initialCategoryId;
    bool isSaving = false;

    const String fallbackImageUrl =
        'https://thumbs.dreamstime.com/b/image-not-available-icon-vector-set-white-background-eps-330821927.jpg';

    showDialog<void>(
      context: context,
      barrierDismissible: false,
      builder: (ctx) {
        return StatefulBuilder(
          builder: (context, setDialogState) {
            final theme = Theme.of(context);
            final rawImagePath = currentProduct.imagePath;
            final hasProductImage =
                rawImagePath != null && rawImagePath.trim().isNotEmpty;
            final initialImageUrl =
                hasProductImage ? rawImagePath.trim() : fallbackImageUrl;
            final fieldRadius = BorderRadius.circular(24);

            InputDecoration compactPriceDecoration(String label) =>
                InputDecoration(
                  labelText: label,
                  labelStyle: AppTextStyles.bodyMedium.copyWith(
                    color: theme.colorScheme.onSurfaceVariant,
                    fontSize: 12,
                  ),
                  floatingLabelStyle: AppTextStyles.bodyMedium.copyWith(
                    color: theme.colorScheme.primary,
                    fontWeight: FontWeight.bold,
                    fontSize: 12,
                  ),
                  contentPadding: const EdgeInsets.symmetric(
                    horizontal: 12,
                    vertical: 14,
                  ),
                  filled: true,
                  fillColor: theme.colorScheme.surface,
                  border: OutlineInputBorder(
                    borderRadius: fieldRadius,
                    borderSide:
                        BorderSide(color: theme.colorScheme.outline, width: 1),
                  ),
                  enabledBorder: OutlineInputBorder(
                    borderRadius: fieldRadius,
                    borderSide: BorderSide(
                      color: theme.colorScheme.outline.withValues(alpha: 0.6),
                      width: 1,
                    ),
                  ),
                  focusedBorder: OutlineInputBorder(
                    borderRadius: fieldRadius,
                    borderSide: BorderSide(
                      color: theme.colorScheme.primary,
                      width: 1.5,
                    ),
                  ),
                );

            return Dialog.fullscreen(
              child: Scaffold(
                backgroundColor: theme.colorScheme.surface,
                appBar: AppBar(
                  elevation: 0,
                  backgroundColor: theme.colorScheme.surface,
                  automaticallyImplyLeading: false,
                  leading: IconButton(
                    icon: const Icon(Icons.close),
                    tooltip: 'داخستن',
                    onPressed: isSaving ? null : () => Navigator.pop(ctx),
                  ),
                  title: Directionality(
                    textDirection: TextDirection.rtl,
                    child: Text(
                      'دەستکاری کڕینی ${currentProduct.name}',
                      style: AppTextStyles.h3,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                  centerTitle: true,
                  actions: [
                    Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 6),
                      child: Center(
                        child: GardiRefreshLogo(
                          size: 34,
                          onRefresh: () async {
                            ref.invalidate(suppliersListProvider);
                            ref.invalidate(warehouseListProvider);
                            ref.invalidate(categoriesListProvider);
                            await ref
                                .read(productsListProvider.notifier)
                                .refreshProductsSilently();
                          },
                        ),
                      ),
                    ),
                  ],
                ),
                body: SafeArea(
                  child: LayoutBuilder(
                    builder: (context, constraints) {
                      final isLandscape =
                          constraints.maxWidth > constraints.maxHeight &&
                              constraints.maxWidth > 600;

                      Widget buildImageWidget() {
                        return Container(
                          width: double.infinity,
                          height: isLandscape
                              ? constraints.maxHeight * 0.75
                              : (constraints.maxHeight * 0.34)
                                  .clamp(180.0, 320.0),
                          decoration: BoxDecoration(
                            color: theme.colorScheme.surfaceContainerHighest
                                .withValues(alpha: 0.3),
                            borderRadius: BorderRadius.circular(16),
                            border: Border.all(
                              color: theme.colorScheme.outline
                                  .withValues(alpha: 0.2),
                            ),
                          ),
                          child: ClipRRect(
                            borderRadius: BorderRadius.circular(16),
                            child: CachedNetworkImage(
                              imageUrl: initialImageUrl,
                              fit: BoxFit.contain,
                              progressIndicatorBuilder:
                                  (context, url, downloadProgress) {
                                return Center(
                                  child: CircularProgressIndicator(
                                    value: downloadProgress.progress,
                                  ),
                                );
                              },
                              errorWidget: (context, url, error) {
                                return CachedNetworkImage(
                                  imageUrl: fallbackImageUrl,
                                  fit: BoxFit.contain,
                                  errorWidget: (context, url, error) {
                                    return const Center(
                                      child: Icon(
                                        Icons.image_not_supported_outlined,
                                        size: 64,
                                        color: Colors.grey,
                                      ),
                                    );
                                  },
                                );
                              },
                            ),
                          ),
                        );
                      }

                      Widget buildPriceFields(double availableWidth) {
                        final n1Field = AppTextField(
                          controller: priceN1Controller,
                          labelText: 'نرخی ١ (N1)',
                          keyboardType: const TextInputType.numberWithOptions(
                              decimal: true),
                          customDecoration:
                              compactPriceDecoration('نرخی ١ (N1)'),
                        );
                        final n2Field = AppTextField(
                          controller: priceN2Controller,
                          labelText: 'نرخی ٢ (N2)',
                          keyboardType: const TextInputType.numberWithOptions(
                              decimal: true),
                          customDecoration:
                              compactPriceDecoration('نرخی ٢ (N2)'),
                        );
                        final n3Field = AppTextField(
                          controller: priceN3Controller,
                          labelText: 'نرخی ٣ (N3)',
                          keyboardType: const TextInputType.numberWithOptions(
                              decimal: true),
                          customDecoration:
                              compactPriceDecoration('نرخی ٣ (N3)'),
                        );

                        if (availableWidth < 340) {
                          return Column(
                            children: [
                              n1Field,
                              const SizedBox(height: AppSpacing.md),
                              n2Field,
                              const SizedBox(height: AppSpacing.md),
                              n3Field,
                            ],
                          );
                        }

                        return Row(
                          children: [
                            Expanded(child: n1Field),
                            const SizedBox(width: AppSpacing.sm),
                            Expanded(child: n2Field),
                            const SizedBox(width: AppSpacing.sm),
                            Expanded(child: n3Field),
                          ],
                        );
                      }

                      Widget buildCategoryField() {
                        return Consumer(
                          builder: (context, ref, _) {
                            final categoriesAsync =
                                ref.watch(categoriesListProvider);
                            return categoriesAsync.when(
                              data: (categories) {
                                final int? validCategoryId =
                                    (selectedCategoryId != null &&
                                            categories.any((c) =>
                                                c.id == selectedCategoryId))
                                        ? selectedCategoryId
                                        : null;
                                return DropdownButtonFormField<int?>(
                                  key: ValueKey(
                                    'purchase_item_cat_${validCategoryId}_${categories.length}',
                                  ),
                                  initialValue: validCategoryId,
                                  isExpanded: true,
                                  decoration: InputDecoration(
                                    labelText: 'جۆری کاڵا',
                                    labelStyle:
                                        AppTextStyles.bodyMedium.copyWith(
                                      color:
                                          theme.colorScheme.onSurfaceVariant,
                                    ),
                                    floatingLabelStyle:
                                        AppTextStyles.bodyMedium.copyWith(
                                      color: theme.colorScheme.primary,
                                      fontWeight: FontWeight.bold,
                                    ),
                                    contentPadding:
                                        const EdgeInsets.symmetric(
                                      horizontal: 20,
                                      vertical: 14,
                                    ),
                                    filled: true,
                                    fillColor: theme.colorScheme.surface,
                                    border: OutlineInputBorder(
                                      borderRadius: fieldRadius,
                                      borderSide: BorderSide(
                                        color: theme.colorScheme.outline,
                                        width: 1,
                                      ),
                                    ),
                                    enabledBorder: OutlineInputBorder(
                                      borderRadius: fieldRadius,
                                      borderSide: BorderSide(
                                        color: theme.colorScheme.outline
                                            .withValues(alpha: 0.6),
                                        width: 1,
                                      ),
                                    ),
                                    focusedBorder: OutlineInputBorder(
                                      borderRadius: fieldRadius,
                                      borderSide: BorderSide(
                                        color: theme.colorScheme.primary,
                                        width: 1.5,
                                      ),
                                    ),
                                  ),
                                  items: [
                                    const DropdownMenuItem<int?>(
                                      value: null,
                                      child: Text('بێ جۆر'),
                                    ),
                                    ...categories.map(
                                      (c) => DropdownMenuItem<int?>(
                                        value: c.id,
                                        child: Text(
                                          c.name,
                                          overflow: TextOverflow.ellipsis,
                                        ),
                                      ),
                                    ),
                                  ],
                                  onChanged: isSaving
                                      ? null
                                      : (value) {
                                          setDialogState(() {
                                            selectedCategoryId = value;
                                          });
                                        },
                                );
                              },
                              loading: () => const Padding(
                                padding: EdgeInsets.symmetric(vertical: 12),
                                child: Center(
                                  child: SizedBox(
                                    width: 20,
                                    height: 20,
                                    child: CircularProgressIndicator(
                                      strokeWidth: 2,
                                    ),
                                  ),
                                ),
                              ),
                              error: (err, stack) => Padding(
                                padding:
                                    const EdgeInsets.symmetric(vertical: 8),
                                child: Text(
                                  'کێشە لە هێنانی جۆرەکان',
                                  style: AppTextStyles.caption.copyWith(
                                    color: AppColors.danger,
                                  ),
                                  textAlign: TextAlign.center,
                                ),
                              ),
                            );
                          },
                        );
                      }

                      Widget buildFormFields(double availableWidth) {
                        return Column(
                          crossAxisAlignment: CrossAxisAlignment.stretch,
                          children: [
                            AppTextField(
                              controller: nameController,
                              labelText: currentProduct.isVariant
                                  ? 'ناوی جۆر / ڕەنگ'
                                  : 'ناوی کاڵا',
                            ),
                            if (currentProduct.barcode.isNotEmpty) ...[
                              const SizedBox(height: AppSpacing.xs),
                              Text(
                                'بارکۆد: ${currentProduct.barcode}',
                                style: AppTextStyles.caption.copyWith(
                                  color: theme.colorScheme.onSurfaceVariant,
                                ),
                                textAlign: TextAlign.center,
                              ),
                            ],
                            const SizedBox(height: AppSpacing.md),
                            AppTextField(
                              controller: qtyController,
                              labelText: 'بڕی یەکە (${item.baseUnitName})',
                              keyboardType:
                                  const TextInputType.numberWithOptions(
                                      decimal: true),
                            ),
                            const SizedBox(height: AppSpacing.md),
                            AppTextField(
                              controller: costController,
                              labelText:
                                  'تێچووی یەکەی کاڵا (${item.baseUnitName}) - د.ع',
                              keyboardType:
                                  const TextInputType.numberWithOptions(
                                      decimal: true),
                            ),
                            const SizedBox(height: AppSpacing.md),
                            buildPriceFields(availableWidth),
                            const SizedBox(height: AppSpacing.md),
                            buildCategoryField(),
                            const SizedBox(height: AppSpacing.xl),
                            // Primary action button only (GEMINI.md rule compliant)
                            AppButton(
                              text: 'پاشەکەوتکردن',
                              isLoading: isSaving,
                              onPressed: () async {
                                if (isSaving) return;

                                double? parseNonNegative(
                                  String raw,
                                  double fallback,
                                ) {
                                  final trimmed = raw.trim();
                                  if (trimmed.isEmpty) return fallback;
                                  final parsed = double.tryParse(trimmed);
                                  if (parsed == null || parsed < 0) return null;
                                  return parsed;
                                }

                                final parsedQty =
                                    double.tryParse(qtyController.text.trim()) ??
                                        1.0;
                                final safeQty = parsedQty > 0 ? parsedQty : 1.0;

                                final safeCost = parseNonNegative(
                                  costController.text,
                                  item.unitCost,
                                );
                                final safeN1 = parseNonNegative(
                                  priceN1Controller.text,
                                  currentProduct.priceN1,
                                );
                                final safeN2 = parseNonNegative(
                                  priceN2Controller.text,
                                  currentProduct.priceN2,
                                );
                                final safeN3 = parseNonNegative(
                                  priceN3Controller.text,
                                  currentProduct.priceN3,
                                );

                                if (safeCost == null ||
                                    safeN1 == null ||
                                    safeN2 == null ||
                                    safeN3 == null) {
                                  AppSnackbar.show(
                                    ctx,
                                    message:
                                        'تکایە نرخ و تێچووی دروست بنووسە (نابێت لە سفر کەمتر بێت)',
                                    type: SnackbarType.error,
                                  );
                                  return;
                                }

                                final safeName = nameController.text.trim();
                                if (safeName.isEmpty) {
                                  AppSnackbar.show(
                                    ctx,
                                    message: currentProduct.isVariant
                                        ? 'تکایە ناوی جۆر / ڕەنگ بنووسە'
                                        : 'تکایە ناوی کاڵا بنووسە',
                                    type: SnackbarType.error,
                                  );
                                  return;
                                }

                                final nameChanged = safeName != initialName;
                                final costChanged =
                                    (safeCost - currentProduct.costPrice).abs() >
                                        0.0001;
                                final n1Changed =
                                    (safeN1 - currentProduct.priceN1).abs() >
                                        0.0001;
                                final n2Changed =
                                    (safeN2 - currentProduct.priceN2).abs() >
                                        0.0001;
                                final n3Changed =
                                    (safeN3 - currentProduct.priceN3).abs() >
                                        0.0001;
                                final pricesChanged = costChanged ||
                                    n1Changed ||
                                    n2Changed ||
                                    n3Changed;
                                final categoryChanged =
                                    selectedCategoryId != initialCategoryId;
                                final productChanged = nameChanged ||
                                    pricesChanged ||
                                    categoryChanged;

                                ProductModel updatedProduct = currentProduct;
                                if (productChanged) {
                                  setDialogState(() => isSaving = true);
                                  try {
                                    final payload = <String, dynamic>{
                                      'name': currentProduct.isVariant
                                          ? currentProduct.name
                                          : safeName,
                                      if (currentProduct.sku != null &&
                                          currentProduct.sku!.trim().isNotEmpty)
                                        'sku': currentProduct.sku!.trim(),
                                      'barcode':
                                          currentProduct.barcode.trim().isEmpty
                                              ? null
                                              : currentProduct.barcode.trim(),
                                      'category_id': selectedCategoryId,
                                      'supplier_id': currentProduct.supplierId,
                                      'unit': currentProduct.unit,
                                      'units_per_carton':
                                          currentProduct.unitsPerCarton > 0
                                              ? currentProduct.unitsPerCarton
                                              : 1,
                                      'cost_price': safeCost,
                                      'price_n1': safeN1,
                                      'price_n2': safeN2,
                                      'price_n3': safeN3,
                                      'image_path': currentProduct.imagePath,
                                      'is_active': currentProduct.isActive,
                                      'is_parent': currentProduct.isParent,
                                      if (currentProduct.isVariant) ...{
                                        'variant_name': safeName,
                                        'use_parent_price': pricesChanged
                                            ? false
                                            : currentProduct.useParentPrice,
                                      },
                                    };

                                    updatedProduct = await ref
                                        .read(productActionsProvider)
                                        .updateProduct(
                                            currentProduct.id, payload);
                                  } catch (e) {
                                    if (ctx.mounted) {
                                      setDialogState(() => isSaving = false);
                                      AppSnackbar.show(
                                        ctx,
                                        message:
                                            'کێشە لە پاشەکەوتکردنی زانیاری کاڵا: ${e.toString().replaceAll('Exception: ', '')}',
                                        type: SnackbarType.error,
                                      );
                                    }
                                    return;
                                  }
                                }

                                if (mounted) {
                                  setState(() {
                                    item.unitType = PurchaseUnitType.baseUnit;
                                    item.quantity = safeQty;
                                    item.cartonCost = null;
                                    item.unitCost = safeCost;
                                    item.product = updatedProduct;
                                    _updatePaidAmountToTotal();
                                  });
                                  _notifyCartAndDialogChanged();
                                }
                                _saveCartDraft(forceSaveToBackend: true);

                                if (ctx.mounted) {
                                  Navigator.pop(ctx);
                                }
                              },
                            ),
                          ],
                        );
                      }

                      if (isLandscape) {
                        final formWidth =
                            (constraints.maxWidth - (AppSpacing.md * 2) - AppSpacing.lg) *
                                (6 / 11);
                        return Padding(
                          padding: const EdgeInsets.all(AppSpacing.md),
                          child: Row(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Expanded(
                                flex: 5,
                                child: Center(child: buildImageWidget()),
                              ),
                              const SizedBox(width: AppSpacing.lg),
                              Expanded(
                                flex: 6,
                                child: SingleChildScrollView(
                                  child: buildFormFields(formWidth),
                                ),
                              ),
                            ],
                          ),
                        );
                      }

                      final formWidth =
                          constraints.maxWidth - (AppSpacing.md * 2);
                      return SingleChildScrollView(
                        padding: const EdgeInsets.all(AppSpacing.md),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.stretch,
                          children: [
                            buildImageWidget(),
                            const SizedBox(height: AppSpacing.lg),
                            buildFormFields(formWidth),
                          ],
                        ),
                      );
                    },
                  ),
                ),
              ),
            );
          },
        );
      },
    ).whenComplete(() {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        nameController.dispose();
        qtyController.dispose();
        costController.dispose();
        priceN1Controller.dispose();
        priceN2Controller.dispose();
        priceN3Controller.dispose();
      });
    });
  }

  Future<void> _scanBarcode(List<ProductModel> allProducts) async {
    String? notFoundBarcode;
    await CameraBarcodeScanner.show(
      context,
      (barcode) {
        final trimmed = barcode.trim();
        final matches = allProducts
            .where((p) => !p.isParent && p.barcode == trimmed)
            .toList();
        if (_selectedSupplierId != null) {
          matches.sort((a, b) {
            final aIsSupplier = a.supplierId == _selectedSupplierId ? 0 : 1;
            final bIsSupplier = b.supplierId == _selectedSupplierId ? 0 : 1;
            return aIsSupplier.compareTo(bIsSupplier);
          });
        }
        final found = matches.firstOrNull;
        if (found != null) {
          _addProductToCart(found);
          return true;
        } else {
          notFoundBarcode = trimmed;
          return false;
        }
      },
      closeOnScan: true,
    );
    if (!mounted || notFoundBarcode == null || notFoundBarcode!.isEmpty) return;
    await _showAddNewProductDialog(context, initialBarcode: notFoundBarcode);
  }

  void _addCheckedProductsToCart(List<ProductModel> products) {
    int addedCount = 0;
    for (final prod in products) {
      if (_checkedProductIds.contains(prod.id)) {
        final existingIndex = _purchaseCart.indexWhere((item) => item.product.id == prod.id);
        const double qtyToAdd = 1.0;

        if (existingIndex >= 0) {
          _purchaseCart[existingIndex].quantity += qtyToAdd;
        } else {
          _purchaseCart.add(PurchaseCartItem(
            product: prod,
            quantity: qtyToAdd,
          ));
        }
        addedCount++;
      }
    }
    if (addedCount > 0) {
      _checkedProductIds.clear();
      _updatePaidAmountToTotal();
      _saveCartDraft();
      AppSnackbar.show(
        context,
        message: '$addedCount کاڵا زیادکران بۆ سەبەتەی کڕین',
        type: SnackbarType.success,
      );
    }
  }

  Widget _buildLowStockBarSegment({
    required ThemeData theme,
    required String label,
    required bool selected,
    required VoidCallback onTap,
    required int flex,
  }) {
    final isDark = theme.brightness == Brightness.dark;
    final activeBg = theme.colorScheme.primary.withValues(
      alpha: isDark ? 0.28 : 0.14,
    );
    final textColor = selected
        ? (isDark ? theme.colorScheme.primary : theme.colorScheme.primary)
        : theme.colorScheme.onSurfaceVariant;

    return Expanded(
      flex: flex,
      child: Material(
        color: selected ? activeBg : Colors.transparent,
        child: InkWell(
          onTap: onTap,
          child: Center(
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 4),
              child: FittedBox(
                fit: BoxFit.scaleDown,
                child: Text(
                  label,
                  maxLines: 1,
                  style: AppTextStyles.caption.copyWith(
                    fontSize: 11,
                    fontWeight: selected ? FontWeight.bold : FontWeight.w500,
                    color: textColor,
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildLowStockBarActionSegment({
    required ThemeData theme,
    required int count,
    required VoidCallback? onTap,
    required int flex,
  }) {
    final enabled = onTap != null && count > 0;
    final bgColor = enabled
        ? theme.colorScheme.primary
        : theme.colorScheme.surfaceContainerHighest.withValues(alpha: 0.35);
    final fgColor = enabled
        ? theme.colorScheme.onPrimary
        : theme.colorScheme.onSurfaceVariant.withValues(alpha: 0.45);

    return Expanded(
      flex: flex,
      child: Material(
        color: bgColor,
        child: InkWell(
          onTap: onTap,
          child: Center(
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 5),
              child: FittedBox(
                fit: BoxFit.scaleDown,
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Icon(
                      Icons.add_shopping_cart,
                      size: 13,
                      color: fgColor,
                    ),
                    const SizedBox(width: 3),
                    Text(
                      'زیادکردن ($count)',
                      maxLines: 1,
                      style: AppTextStyles.caption.copyWith(
                        fontSize: 11,
                        fontWeight: FontWeight.bold,
                        color: fgColor,
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }

  void _showLowStockImagePreview(ProductModel product) {
    final rawUrl = product.imagePath?.trim() ?? '';
    if (rawUrl.isEmpty) return;

    bool useProxy = false;
    bool failed = false;

    showDialog<void>(
      context: context,
      barrierDismissible: true,
      builder: (dialogCtx) {
        final theme = Theme.of(dialogCtx);
        return StatefulBuilder(
          builder: (context, setDialogState) {
            final targetUrl = useProxy
                ? Formatters.proxyImageUrl(rawUrl)
                : Formatters.directImageUrl(rawUrl);

            return Dialog(
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(16),
              ),
              insetPadding: const EdgeInsets.all(16),
              clipBehavior: Clip.antiAlias,
              child: ConstrainedBox(
                constraints: BoxConstraints(
                  maxWidth: 460,
                  maxHeight: MediaQuery.of(context).size.height * 0.78,
                ),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 8,
                        vertical: 6,
                      ),
                      decoration: BoxDecoration(
                        color: theme.colorScheme.surfaceContainerHighest
                            .withValues(alpha: 0.45),
                        border: Border(
                          bottom: BorderSide(
                            color: theme.colorScheme.outline
                                .withValues(alpha: 0.2),
                          ),
                        ),
                      ),
                      child: Directionality(
                        textDirection: TextDirection.ltr,
                        child: Row(
                          children: [
                            IconButton(
                              icon: const Icon(Icons.close),
                              tooltip: 'داخستن',
                              onPressed: () => Navigator.of(dialogCtx).pop(),
                            ),
                            Expanded(
                              child: Directionality(
                                textDirection: TextDirection.rtl,
                                child: Text(
                                  product.name,
                                  style: AppTextStyles.bodyBold,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  textAlign: TextAlign.right,
                                ),
                              ),
                            ),
                            const SizedBox(width: 8),
                          ],
                        ),
                      ),
                    ),
                    Flexible(
                      child: Container(
                        color: theme.colorScheme.surface,
                        padding: const EdgeInsets.all(12),
                        child: (targetUrl.isEmpty || failed)
                            ? Center(
                                child: Padding(
                                  padding: const EdgeInsets.all(32),
                                  child: Column(
                                    mainAxisSize: MainAxisSize.min,
                                    children: [
                                      Icon(
                                        Icons.broken_image_outlined,
                                        size: 48,
                                        color:
                                            theme.colorScheme.onSurfaceVariant,
                                      ),
                                      const SizedBox(height: 8),
                                      Text(
                                        'بارکردنی وێنەکە سەرکەوتوو نەبوو',
                                        style: AppTextStyles.caption,
                                      ),
                                    ],
                                  ),
                                ),
                              )
                            : InteractiveViewer(
                                minScale: 0.8,
                                maxScale: 3.5,
                                child: Center(
                                  child: CachedNetworkImage(
                                    imageUrl: targetUrl,
                                    fit: BoxFit.contain,
                                    progressIndicatorBuilder:
                                        (context, url, downloadProgress) {
                                      return Padding(
                                        padding: const EdgeInsets.all(32),
                                        child: CircularProgressIndicator(
                                          value: downloadProgress.progress,
                                        ),
                                      );
                                    },
                                    errorWidget: (context, url, error) {
                                      if (!useProxy) {
                                        WidgetsBinding.instance
                                            .addPostFrameCallback((_) {
                                          if (dialogCtx.mounted) {
                                            setDialogState(() {
                                              useProxy = true;
                                            });
                                          }
                                        });
                                      } else if (!failed) {
                                        WidgetsBinding.instance
                                            .addPostFrameCallback((_) {
                                          if (dialogCtx.mounted) {
                                            setDialogState(() {
                                              failed = true;
                                            });
                                          }
                                        });
                                      }
                                      return const Padding(
                                        padding: EdgeInsets.all(32),
                                        child: CircularProgressIndicator(
                                          strokeWidth: 2,
                                        ),
                                      );
                                    },
                                  ),
                                ),
                              ),
                      ),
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

  Widget _buildLowStockProductCard({
    required ThemeData theme,
    required ProductModel prod,
    required bool isChecked,
    required bool isWide,
    String? supplierName,
    required VoidCallback onToggleCheck,
    required VoidCallback onAddToCart,
  }) {
    final isDark = theme.brightness == Brightness.dark;
    final isOutOfStock = prod.totalStock <= 0;
    final statusColor = isOutOfStock ? AppColors.danger : AppColors.warning;
    final unitStr = Formatters.productUnit(prod.unit);
    final stockText = Formatters.cleanNumberString(prod.totalStock);
    final minStockText = Formatters.cleanNumberString(prod.minStockLevel);
    final shortage = prod.minStockLevel > prod.totalStock
        ? (prod.minStockLevel - prod.totalStock)
        : 0.0;
    final hasImage =
        prod.imagePath != null && prod.imagePath!.trim().isNotEmpty;
    final hasBarcode = prod.barcode.trim().isNotEmpty;
    final hasCost = prod.costPrice > 0;
    final trimmedSupplierName = supplierName?.trim() ?? '';
    final hasSupplierName = trimmedSupplierName.isNotEmpty;

    final cardBg = isChecked
        ? theme.colorScheme.primary.withValues(alpha: isDark ? 0.16 : 0.08)
        : theme.colorScheme.surface.withValues(alpha: isDark ? 0.92 : 1.0);
    final cardBorder = isChecked
        ? theme.colorScheme.primary.withValues(alpha: 0.75)
        : statusColor.withValues(alpha: isDark ? 0.25 : 0.22);

    return Material(
      color: cardBg,
      borderRadius: BorderRadius.circular(10),
      child: InkWell(
        onTap: onToggleCheck,
        borderRadius: BorderRadius.circular(10),
        child: AnimatedContainer(
          duration: const Duration(milliseconds: 160),
          padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(10),
            border: Border.all(
              color: cardBorder,
              width: isChecked ? 1.4 : 1.0,
            ),
          ),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.center,
            children: [
              // Compact animated checkbox (whole card toggles check too)
              AnimatedContainer(
                duration: const Duration(milliseconds: 150),
                width: 20,
                height: 20,
                decoration: BoxDecoration(
                  color: isChecked
                      ? theme.colorScheme.primary
                      : Colors.transparent,
                  borderRadius: BorderRadius.circular(6),
                  border: Border.all(
                    color: isChecked
                        ? theme.colorScheme.primary
                        : theme.colorScheme.outline.withValues(alpha: 0.65),
                    width: 1.5,
                  ),
                ),
                child: isChecked
                    ? Icon(
                        Icons.check_rounded,
                        size: 14,
                        color: theme.colorScheme.onPrimary,
                      )
                    : null,
              ),
              const SizedBox(width: 8),

              // Product thumbnail image (tap to preview enlarged)
              GestureDetector(
                onTap: hasImage ? () => _showLowStockImagePreview(prod) : null,
                child: Stack(
                  clipBehavior: Clip.none,
                  children: [
                    Container(
                      decoration: BoxDecoration(
                        borderRadius: BorderRadius.circular(9),
                        border: Border.all(
                          color: statusColor.withValues(alpha: 0.45),
                          width: 1.0,
                        ),
                      ),
                      child: CustomerAvatar(
                        imageUrl: prod.imagePath,
                        size: 42,
                        borderRadius: 8,
                        placeholderIcon: Icons.inventory_2_outlined,
                        iconSize: 19,
                        backgroundColor: statusColor.withValues(alpha: 0.1),
                        iconColor: statusColor,
                      ),
                    ),
                    if (hasImage)
                      Positioned(
                        bottom: -2,
                        left: -2,
                        child: Container(
                          padding: const EdgeInsets.all(1.5),
                          decoration: BoxDecoration(
                            color: theme.colorScheme.surface
                                .withValues(alpha: 0.92),
                            shape: BoxShape.circle,
                            border: Border.all(
                              color: theme.colorScheme.outline
                                  .withValues(alpha: 0.35),
                            ),
                          ),
                          child: Icon(
                            Icons.zoom_in_rounded,
                            size: 10,
                            color: theme.colorScheme.onSurfaceVariant,
                          ),
                        ),
                      ),
                  ],
                ),
              ),
              const SizedBox(width: 8),

              // Product name, stock status, min/shortage, cost, barcode & supplier
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(
                      prod.name,
                      style: AppTextStyles.bodyBold.copyWith(
                        fontSize: 12.5,
                        height: 1.15,
                      ),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                    const SizedBox(height: 2),
                    Wrap(
                      spacing: 5,
                      runSpacing: 2,
                      crossAxisAlignment: WrapCrossAlignment.center,
                      children: [
                        Container(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 6,
                            vertical: 1.5,
                          ),
                          decoration: BoxDecoration(
                            color: statusColor.withValues(
                              alpha: isDark ? 0.2 : 0.13,
                            ),
                            borderRadius: BorderRadius.circular(20),
                            border: Border.all(
                              color: statusColor.withValues(alpha: 0.35),
                              width: 0.8,
                            ),
                          ),
                          child: Text(
                            'مەوجود: $stockText $unitStr',
                            style: AppTextStyles.caption.copyWith(
                              fontSize: 10,
                              fontWeight: FontWeight.bold,
                              color: statusColor,
                              height: 1.05,
                            ),
                          ),
                        ),
                        if (prod.minStockLevel > 0)
                          Text(
                            'کەمترین: $minStockText',
                            style: AppTextStyles.caption.copyWith(
                              fontSize: 10,
                              height: 1.05,
                              color: theme.colorScheme.onSurfaceVariant,
                            ),
                          ),
                        if (shortage > 0)
                          Text(
                            '• کەمی: ${Formatters.cleanNumberString(shortage)}',
                            style: AppTextStyles.caption.copyWith(
                              fontSize: 10,
                              height: 1.05,
                              fontWeight: FontWeight.w600,
                              color: AppColors.danger,
                            ),
                          ),
                      ],
                    ),
                    if (hasCost || hasBarcode || hasSupplierName) ...[
                      const SizedBox(height: 1.5),
                      Text(
                        [
                          if (hasCost)
                            'تێچوو: ${Formatters.currency(prod.costPrice)}',
                          if (hasBarcode) 'بارکۆد: ${prod.barcode}',
                          if (hasSupplierName) trimmedSupplierName,
                        ].join('  •  '),
                        style: AppTextStyles.caption.copyWith(
                          fontSize: 10,
                          height: 1.1,
                          color: theme.colorScheme.onSurfaceVariant
                              .withValues(alpha: 0.85),
                        ),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                    ],
                  ],
                ),
              ),
              const SizedBox(width: 6),

              // Prominent one-tap Add to Purchase Invoice button
              Material(
                color: theme.colorScheme.primary,
                borderRadius: BorderRadius.circular(9),
                elevation: 0,
                child: InkWell(
                  onTap: onAddToCart,
                  borderRadius: BorderRadius.circular(9),
                  child: Tooltip(
                    message: 'زیادکردن بۆ پسوڵەی کڕین',
                    child: Padding(
                      padding: EdgeInsets.symmetric(
                        horizontal: isWide ? 10 : 8,
                        vertical: 7,
                      ),
                      child: isWide
                          ? Row(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                Icon(
                                  Icons.add_shopping_cart_rounded,
                                  size: 15,
                                  color: theme.colorScheme.onPrimary,
                                ),
                                const SizedBox(width: 4),
                                Text(
                                  'زیادکردن',
                                  style: AppTextStyles.caption.copyWith(
                                    color: theme.colorScheme.onPrimary,
                                    fontWeight: FontWeight.bold,
                                    fontSize: 11,
                                  ),
                                ),
                              ],
                            )
                          : Icon(
                              Icons.add_shopping_cart_rounded,
                              size: 18,
                              color: theme.colorScheme.onPrimary,
                            ),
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

  Future<void> _submitPurchaseInvoice() async {
    if (_isSubmittingPO) return;
    if (_purchaseCart.isEmpty) {
      AppSnackbar.show(
        context,
        message: 'سەبەتەی کڕین بەتاڵە! لانیکەم یەک کاڵا زیاد بکە',
        type: SnackbarType.warning,
      );
      return;
    }

    final warehousesAsync = ref.read(warehouseListProvider);
    final warehouses = warehousesAsync.asData?.value ?? [];
    final warehouseId = _selectedWarehouseId ??
        (warehouses.any((w) => (w as dynamic).isMain == true)
            ? (warehouses.firstWhere((w) => (w as dynamic).isMain == true) as dynamic).id
            : (warehouses.isNotEmpty ? (warehouses.first as dynamic).id : 1));

    final totalAmount = _calculateCartTotal();
    final textVal = _poPaidAmountController.text.trim();
    final parsedPaid = double.tryParse(textVal);
    final paidAmount = parsedPaid ?? (_userModifiedPaidAmount ? 0.0 : totalAmount);

    final itemsPayload = _purchaseCart.map((item) {
      return {
        'product_id': item.product.id,
        'quantity': item.totalStockUnits,
        'unit_cost': item.effectiveUnitCostForServer,
      };
    }).toList();

    _draftDebounceTimer?.cancel();
    setState(() => _isSubmittingPO = true);
    try {
      PurchaseOrderModel order;
      if (_activeDraftOrderId != null) {
        order = await ref.read(purchaseActionsProvider).updatePurchaseOrder(
              orderId: _activeDraftOrderId!,
              supplierId: _selectedSupplierId,
              includeNullSupplierId: true,
              warehouseId: warehouseId,
              items: itemsPayload,
              paidAmount: paidAmount,
              autoReceive: true,
              notes: _poNotesController.text.trim().isEmpty ? null : _poNotesController.text.trim(),
            );
      } else {
        order = await ref.read(purchaseActionsProvider).createPurchaseOrder(
              supplierId: _selectedSupplierId,
              warehouseId: warehouseId,
              items: itemsPayload,
              paidAmount: paidAmount,
              autoReceive: true,
              notes: _poNotesController.text.trim().isEmpty ? null : _poNotesController.text.trim(),
            );
      }

      if (mounted) {
        if (_isPurchaseDraftDialogOpen) {
          Navigator.of(context, rootNavigator: true).pop();
        }

        setState(() {
          _isLoadingDraftData = true;
          try {
            _purchaseOrderOverrides.remove(order.id);
            _activeDraftOrderId = null;
            _lastSavedDraftSignature = null;
            _isEditingPurchaseDraft = false;
            _purchaseCart.clear();
            _poNotesController.clear();
            _poPaidAmountController.text = '0';
            _checkedProductIds.clear();
            _lowStockSupplierFilterId = null;
            _userModifiedPaidAmount = false;
          } finally {
            _isLoadingDraftData = false;
          }
        });
        _clearCartDraft();

        final remainingDebt = order.remainingDebt;
        final debtMsg = remainingDebt > 0
            ? ' (قەرزی ماوە بۆ دابینکەر: ${Formatters.currency(remainingDebt)} د.ع)'
            : ' (تەواوی بڕی پسوڵە درا)';

        AppSnackbar.show(
          context,
          message: 'پسوڵەی کڕین #${order.orderNumber} بەسەرکەوتوویی تەئکید کرایەوە و تۆمارکرا$debtMsg',
          type: SnackbarType.success,
        );

        _tabController.animateTo(0);
      }
    } catch (e) {
      if (mounted) {
        AppSnackbar.show(
          context,
          message: e.toString().replaceAll('Exception: ', ''),
          type: SnackbarType.error,
        );
      }
    } finally {
      if (mounted) setState(() => _isSubmittingPO = false);
    }
  }

  void _showMoveItemDialog(
    PurchaseCartItem item,
    List<PurchaseOrderModel> draftOrders,
    List<dynamic> warehouses,
    List<ProductModel> allProducts,
  ) {
    final otherDrafts = draftOrders.where((d) => d.id != _activeDraftOrderId).toList();
    int? targetDraftId = otherDrafts.isNotEmpty ? otherDrafts.first.id : null;
    bool isCreateNew = otherDrafts.isEmpty;

    showDialog(
      context: context,
      barrierDismissible: false,
      builder: (ctx) {
        return StatefulBuilder(
          builder: (context, setDlgState) {
            final theme = Theme.of(context);
            return AlertDialog(
              backgroundColor: theme.colorScheme.surface,
              shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
              title: Row(
                mainAxisAlignment: MainAxisAlignment.spaceBetween,
                children: [
                  Expanded(
                    child: Text('گواستنەوەی کاڵا بۆ پسوڵەیەکی تر', style: AppTextStyles.h2.copyWith(fontSize: 16)),
                  ),
                  IconButton(
                    icon: const Icon(Icons.close),
                    onPressed: () => Navigator.of(ctx).pop(),
                  ),
                ],
              ),
              content: SingleChildScrollView(
                child: SizedBox(
                  width: min(MediaQuery.of(context).size.width * 0.9, 440),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Container(
                        padding: const EdgeInsets.all(AppSpacing.sm),
                        decoration: BoxDecoration(
                          color: theme.colorScheme.surfaceContainerHighest.withValues(alpha: 0.4),
                          borderRadius: BorderRadius.circular(8),
                        ),
                        child: Row(
                          children: [
                            const Icon(Icons.inventory_2_outlined, size: 20, color: AppColors.primary),
                            const SizedBox(width: 8),
                            Expanded(
                              child: Text(
                                '${item.product.name} (بڕ: ${item.quantity} ${item.baseUnitName})',
                                style: AppTextStyles.bodyBold.copyWith(fontSize: 13),
                              ),
                            ),
                          ],
                        ),
                      ),
                      const SizedBox(height: AppSpacing.md),
                      if (otherDrafts.isNotEmpty) ...[
                        InkWell(
                          onTap: () => setDlgState(() => isCreateNew = false),
                          borderRadius: BorderRadius.circular(8),
                          child: Padding(
                            padding: const EdgeInsets.symmetric(vertical: 8),
                            child: Row(
                              children: [
                                Icon(
                                  !isCreateNew ? Icons.radio_button_checked : Icons.radio_button_off,
                                  color: !isCreateNew ? AppColors.primary : theme.colorScheme.outline,
                                  size: 20,
                                ),
                                const SizedBox(width: 8),
                                const Expanded(
                                  child: Text('گواستنەوە بۆ پسوڵەیەکی کراوەی تر:'),
                                ),
                              ],
                            ),
                          ),
                        ),
                        if (!isCreateNew)
                          Container(
                            height: 44,
                            padding: const EdgeInsets.symmetric(horizontal: 10),
                            decoration: BoxDecoration(
                              borderRadius: BorderRadius.circular(8),
                              border: Border.all(color: theme.colorScheme.outline.withValues(alpha: 0.3)),
                            ),
                            child: DropdownButtonHideUnderline(
                              child: DropdownButton<int>(
                                value: targetDraftId,
                                isExpanded: true,
                                items: otherDrafts.map((d) {
                                  final sName = d.supplierName.isNotEmpty ? d.supplierName : 'بێناو';
                                  return DropdownMenuItem<int>(
                                    value: d.id,
                                    child: Text(sName),
                                  );
                                }).toList(),
                                onChanged: (val) {
                                  if (val != null) {
                                    setDlgState(() => targetDraftId = val);
                                  }
                                },
                              ),
                            ),
                          ),
                      ],
                      InkWell(
                        onTap: () => setDlgState(() => isCreateNew = true),
                        borderRadius: BorderRadius.circular(8),
                        child: Padding(
                          padding: const EdgeInsets.symmetric(vertical: 8),
                          child: Row(
                            children: [
                              Icon(
                                isCreateNew ? Icons.radio_button_checked : Icons.radio_button_off,
                                color: isCreateNew ? AppColors.primary : theme.colorScheme.outline,
                                size: 20,
                              ),
                              const SizedBox(width: 8),
                              const Expanded(
                                child: Text('دروستکردنی پسوڵەی نوێ بۆ ئەم کاڵایە'),
                              ),
                            ],
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              ),
              actions: [
                AppButton(
                  text: 'گواستنەوەی کاڵا',
                  onPressed: () async {
                    Navigator.of(ctx).pop();
                    await _executeMoveItem(item, isCreateNew, targetDraftId, otherDrafts, warehouses, allProducts);
                  },
                ),
              ],
            );
          },
        );
      },
    );
  }

  Future<void> _executeMoveItem(
    PurchaseCartItem item,
    bool isCreateNew,
    int? targetDraftId,
    List<PurchaseOrderModel> otherDrafts,
    List<dynamic> warehouses,
    List<ProductModel> allProducts,
  ) async {
    try {
      setState(() {
        _purchaseCart.removeWhere((i) => i.product.id == item.product.id);
        _updatePaidAmountToTotal();
      });
      await _saveCartDraft(forceSaveToBackend: true);

      final defaultWhId = _selectedWarehouseId ??
          (warehouses.any((w) => (w as dynamic).isMain == true)
              ? (warehouses.firstWhere((w) => (w as dynamic).isMain == true) as dynamic).id
              : (warehouses.isNotEmpty ? (warehouses.first as dynamic).id : 1));

      if (isCreateNew) {
        final itemCost = item.totalStockUnits * item.effectiveUnitCostForServer;
        final newOrder = await ref.read(purchaseActionsProvider).createPurchaseOrder(
          supplierId: item.product.supplierId ?? _selectedSupplierId,
          warehouseId: defaultWhId,
          items: [
            {
              'product_id': item.product.id,
              'quantity': item.totalStockUnits,
              'unit_cost': item.effectiveUnitCostForServer,
            }
          ],
          paidAmount: itemCost,
          autoReceive: false,
        );
        _purchaseOrderOverrides[newOrder.id] = newOrder;
        _refreshPurchaseOrders();
        if (mounted) {
          AppSnackbar.show(
            context,
            message: 'کاڵای «${item.product.name}» گوازرایەوە بۆ پسوڵەی نوێ #${newOrder.orderNumber}',
            type: SnackbarType.success,
          );
        }
      } else if (targetDraftId != null) {
        final targetDraft = otherDrafts.firstWhere((d) => d.id == targetDraftId);
        final updatedItems = targetDraft.items.map((it) => {
          'product_id': it.productId,
          'quantity': it.quantity,
          'unit_cost': it.unitCost,
        }).toList();

        final existingIdx = updatedItems.indexWhere((it) => it['product_id'] == item.product.id);
        if (existingIdx >= 0) {
          updatedItems[existingIdx]['quantity'] = (updatedItems[existingIdx]['quantity'] as num) + item.totalStockUnits;
        } else {
          updatedItems.add({
            'product_id': item.product.id,
            'quantity': item.totalStockUnits,
            'unit_cost': item.effectiveUnitCostForServer,
          });
        }

        double newTargetTotal = 0.0;
        for (final it in updatedItems) {
          final q = (it['quantity'] as num).toDouble();
          final c = (it['unit_cost'] as num).toDouble();
          newTargetTotal += q * c;
        }

        final bool wasFullyPaid = (targetDraft.paidAmount == targetDraft.totalAmount || targetDraft.paidAmount == 0);
        final num targetPaidAmount = wasFullyPaid
            ? newTargetTotal
            : (targetDraft.paidAmount + (item.totalStockUnits * item.effectiveUnitCostForServer));

        final updatedOrder = await ref.read(purchaseActionsProvider).updatePurchaseOrder(
          orderId: targetDraft.id,
          items: updatedItems,
          paidAmount: targetPaidAmount,
        );
        _purchaseOrderOverrides[updatedOrder.id] = updatedOrder;

        _refreshPurchaseOrders();
        if (mounted) {
          AppSnackbar.show(
            context,
            message: 'کاڵای «${item.product.name}» گوازرایەوە بۆ پسوڵەی #${targetDraft.orderNumber}',
            type: SnackbarType.success,
          );
        }
      }
    } catch (e) {
      if (mounted) {
        AppSnackbar.show(
          context,
          message: 'کێشە لە گواستنەوەی کاڵا: $e',
          type: SnackbarType.error,
        );
      }
    }
  }

  void _showSupplierLowStockDialog(
    BuildContext context,
    List<ProductModel> allProducts,
    List<SupplierModel> suppliers,
  ) {
    int? currentSupplierFilter = _selectedSupplierId;
    final TextEditingController thresholdController = TextEditingController(text: '10');

    showDialog(
      context: context,
      barrierDismissible: false,
      builder: (dialogCtx) {
        return StatefulBuilder(
          builder: (context, setDialogState) {
            final theme = Theme.of(context);
            final threshold = int.tryParse(thresholdController.text.trim()) ?? 10;

            final cartProductIds = _purchaseCart.map((item) => item.product.id).toSet();

            var filtered = allProducts.where((p) {
              if (p.isParent) return false;
              if (cartProductIds.contains(p.id)) return false;
              final matchSupplier = currentSupplierFilter == null || p.supplierId == currentSupplierFilter;
              final matchStock = p.totalStock < threshold;
              return matchSupplier && matchStock;
            }).toList();

            // ڕیزکردن بەپێی بچووکترین ستۆک بۆ گەورەترین
            filtered.sort((a, b) => a.totalStock.compareTo(b.totalStock));

            return AlertDialog(
              backgroundColor: theme.colorScheme.surface,
              shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
              title: Row(
                mainAxisAlignment: MainAxisAlignment.spaceBetween,
                children: [
                  Expanded(
                    child: Row(
                      children: [
                        const Icon(Icons.inventory_2_outlined, color: AppColors.primary, size: 22),
                        const SizedBox(width: 8),
                        Text(
                          'کاڵاکانی دابینکەر (کەمیی ستۆک)',
                          style: AppTextStyles.h2.copyWith(fontSize: 16),
                        ),
                      ],
                    ),
                  ),
                  IconButton(
                    icon: const Icon(Icons.close),
                    onPressed: () => Navigator.of(dialogCtx).pop(),
                  ),
                ],
              ),
              content: SizedBox(
                width: min(MediaQuery.of(context).size.width * 0.95, 550),
                height: 520,
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    // فلتەری هەڵبژاردنی دابینکەر
                    Container(
                      height: 44,
                      padding: const EdgeInsets.symmetric(horizontal: 10),
                      decoration: BoxDecoration(
                        color: theme.colorScheme.surfaceContainerHighest.withValues(alpha: 0.4),
                        borderRadius: BorderRadius.circular(8),
                        border: Border.all(color: theme.colorScheme.outline.withValues(alpha: 0.3)),
                      ),
                      child: DropdownButtonHideUnderline(
                        child: DropdownButton<int?>(
                          value: currentSupplierFilter,
                          isExpanded: true,
                          hint: const Text('هەموو دابینکەرەکان'),
                          items: [
                            const DropdownMenuItem<int?>(
                              value: null,
                              child: Row(
                                children: [
                                  Icon(Icons.people_alt_outlined, size: 18),
                                  SizedBox(width: 8),
                                  Text('هەموو دابینکەرەکان'),
                                ],
                              ),
                            ),
                            ...suppliers.map((s) => DropdownMenuItem<int?>(
                                  value: s.id,
                                  child: Row(
                                    children: [
                                      const Icon(Icons.business_outlined, size: 18),
                                      const SizedBox(width: 8),
                                      Expanded(
                                        child: Text(s.name, overflow: TextOverflow.ellipsis),
                                      ),
                                    ],
                                  ),
                                )),
                          ],
                          onChanged: (val) {
                            setDialogState(() {
                              currentSupplierFilter = val;
                            });
                          },
                        ),
                      ),
                    ),
                    const SizedBox(height: 8),

                    // فلتەری ستۆکی کەمتر لە ئینپوتێک
                    Row(
                      children: [
                        Expanded(
                          child: Text(
                            'نیشاندانی ستۆکی کەمتر لە:',
                            style: AppTextStyles.bodyBold.copyWith(fontSize: 13),
                          ),
                        ),
                        SizedBox(
                          width: 90,
                          height: 38,
                          child: AppTextField(
                            controller: thresholdController,
                            keyboardType: TextInputType.number,
                            textAlign: TextAlign.center,
                            customDecoration: InputDecoration(
                              isDense: true,
                              contentPadding: const EdgeInsets.symmetric(
                                horizontal: 8,
                                vertical: 8,
                              ),
                              border: OutlineInputBorder(
                                borderRadius: BorderRadius.circular(8),
                              ),
                            ),
                            onChanged: (_) => setDialogState(() {}),
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 8),
                    const Divider(height: 1),
                    const SizedBox(height: 6),

                    // لیستی کاڵاکان بەپێی کەمترین ستۆک
                    Expanded(
                      child: filtered.isEmpty
                          ? Center(
                              child: Column(
                                mainAxisAlignment: MainAxisAlignment.center,
                                children: [
                                  Icon(Icons.check_circle_outline, size: 48, color: AppColors.success.withValues(alpha: 0.7)),
                                  const SizedBox(height: 8),
                                  Text(
                                    'هیچ کاڵایەک ستۆکی کەمتر لە $threshold نییە',
                                    style: AppTextStyles.bodyMedium,
                                  ),
                                ],
                              ),
                            )
                          : ListView.separated(
                              itemCount: filtered.length,
                              separatorBuilder: (ctx, i) => const Divider(height: 1),
                              itemBuilder: (ctx, i) {
                                final prod = filtered[i];
                                final unitStr = prod.unit?.trim().isNotEmpty == true ? prod.unit! : 'دانە';

                                return Padding(
                                  padding: const EdgeInsets.symmetric(vertical: 4),
                                  child: Row(
                                    children: [
                                      Expanded(
                                        child: Column(
                                          crossAxisAlignment: CrossAxisAlignment.start,
                                          children: [
                                            Text(
                                              prod.name,
                                              style: AppTextStyles.bodyBold.copyWith(fontSize: 13),
                                              overflow: TextOverflow.ellipsis,
                                            ),
                                            const SizedBox(height: 2),
                                            Text(
                                              'تێچوو: ${Formatters.currency(prod.costPrice)} • بارکۆد: ${prod.barcode}',
                                              style: AppTextStyles.caption.copyWith(fontSize: 11),
                                            ),
                                          ],
                                        ),
                                      ),
                                      const SizedBox(width: 8),
                                      StatusBadge(
                                        label: 'مەوجود: ${prod.totalStock} $unitStr',
                                        type: prod.totalStock <= 0 ? StatusBadgeType.danger : StatusBadgeType.warning,
                                      ),
                                      const SizedBox(width: 6),
                                      IconButton(
                                        icon: const Icon(Icons.add_circle, color: AppColors.primary, size: 28),
                                        tooltip: 'زیادکردن بۆ پسوڵە',
                                        onPressed: () {
                                          _showAddLowStockProductToCartDialog(prod);
                                        },
                                      ),
                                    ],
                                  ),
                                );
                              },
                            ),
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

  Future<void> _showAddNewProductDialog(
    BuildContext context, {
    String? initialBarcode,
  }) async {
    final initialName = initialBarcode == null
        ? _productSearchController.text.trim()
        : '';
    final result = await showDialog<Object?>(
      context: context,
      barrierDismissible: false,
      builder: (context) => ProductFormDialog(
        initialSupplierId: _selectedSupplierId,
        initialName: initialName.isEmpty ? null : initialName,
        initialBarcode: initialBarcode,
      ),
    );

    if (!mounted || result == null) return;

    ProductModel? createdProduct;
    if (result is ProductModel) {
      createdProduct = result;
    } else {
      final products = ref.read(productsListProvider).valueOrNull;
      if (products != null && products.isNotEmpty) {
        createdProduct = products.first;
      }
    }

    if (createdProduct != null && mounted) {
      if (createdProduct.isParent) {
        final variants = (ref.read(productsListProvider).valueOrNull ?? [])
            .where((p) => p.parentId == createdProduct!.id)
            .toList();
        if (_selectedSupplierId == null && createdProduct.supplierId != null) {
          _selectedSupplierId = createdProduct.supplierId;
        }
        if (variants.length == 1) {
          _addProductToCart(variants.first);
        } else {
          _productSearchController.text = createdProduct.name;
          _updatePurchaseViewState(() {});
          AppSnackbar.show(
            context,
            message: 'کاڵای فرە-جۆر دروستکرا؛ تکایە جۆری دڵخواز لە لیستەکە هەڵبژێرە',
            type: SnackbarType.info,
          );
        }
        return;
      }

      ref.read(productsListProvider.notifier).addProductLocally(createdProduct);
      if (_selectedSupplierId == null && createdProduct.supplierId != null) {
        _selectedSupplierId = createdProduct.supplierId;
      }
      final existingIdx = _purchaseCart.indexWhere((it) => it.product.id == createdProduct!.id);
      if (existingIdx >= 0) {
        final it = _purchaseCart[existingIdx];
        it.product = createdProduct;
        it.unitCost = createdProduct.costPrice;
        if (it.unitType == PurchaseUnitType.carton) {
          it.cartonCost = createdProduct.costPrice * it.unitsPerOneCarton;
        }
      } else {
        _addProductToCart(createdProduct);
      }
      _updatePaidAmountToTotal();
      _notifyCartAndDialogChanged();
      await _saveCartDraft(forceSaveToBackend: true);
    }
  }

  void _showAddLowStockProductToCartDialog(ProductModel product) {
    final TextEditingController qtyController = TextEditingController(text: '1');
    final TextEditingController costController = TextEditingController(
      text: product.costPrice.toInt().toString(),
    );

    showDialog(
      context: context,
      barrierDismissible: false,
      builder: (ctx) {
        return StatefulBuilder(
          builder: (context, setDialogState) {
            final theme = Theme.of(context);
            final parsedQty = double.tryParse(qtyController.text) ?? 1.0;
            final double safeQty = parsedQty > 0 ? parsedQty : 1.0;
            final parsedCost = double.tryParse(costController.text) ?? product.costPrice;
            final safeCost = parsedCost >= 0 ? parsedCost : product.costPrice;
            final double computedTotalCost = safeQty * safeCost;
            final unitName = product.unit?.trim().isNotEmpty == true ? product.unit! : 'دانە';

            return AlertDialog(
              backgroundColor: theme.colorScheme.surface,
              shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
              title: Directionality(
                textDirection: TextDirection.ltr,
                child: Row(
                  children: [
                    IconButton(
                      icon: const Icon(Icons.close),
                      onPressed: () => Navigator.of(ctx).pop(),
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Directionality(
                        textDirection: TextDirection.rtl,
                        child: Text(
                          'زیادکردنی ${product.name}',
                          style: AppTextStyles.h2.copyWith(fontSize: 16),
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                    ),
                  ],
                ),
              ),
              content: SingleChildScrollView(
                child: SizedBox(
                  width: min(MediaQuery.of(context).size.width * 0.9, 450),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      AppTextField(
                        controller: qtyController,
                        labelText: 'بڕی کڕین بە یەکە ($unitName)',
                        keyboardType: const TextInputType.numberWithOptions(decimal: true),
                        onChanged: (_) => setDialogState(() {}),
                      ),
                      const SizedBox(height: AppSpacing.md),
                      AppTextField(
                        controller: costController,
                        labelText: 'نرخی تێچووی یەکە ($unitName) - د.ع',
                        keyboardType: const TextInputType.numberWithOptions(decimal: true),
                        onChanged: (_) => setDialogState(() {}),
                      ),
                      const SizedBox(height: AppSpacing.sm),
                      Container(
                        padding: const EdgeInsets.all(AppSpacing.sm),
                        decoration: BoxDecoration(
                          color: theme.colorScheme.primaryContainer.withValues(alpha: 0.25),
                          borderRadius: BorderRadius.circular(8),
                        ),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              'کۆی ستۆکی زیادکراو: ${safeQty % 1 == 0 ? safeQty.toInt() : safeQty} $unitName',
                              style: AppTextStyles.caption.copyWith(fontWeight: FontWeight.bold),
                            ),
                            const SizedBox(height: 2),
                            Text(
                              'کۆی نرخی ئەم کاڵایە: ${Formatters.currency(computedTotalCost)}',
                              style: AppTextStyles.caption.copyWith(
                                fontWeight: FontWeight.bold,
                                color: theme.colorScheme.primary,
                              ),
                            ),
                          ],
                        ),
                      ),
                    ],
                  ),
                ),
              ),
              actions: [
                AppButton(
                  text: 'زیادکردن بۆ پسوڵە',
                  onPressed: () {
                    if (mounted) {
                      setState(() {
                        final existingIndex = _purchaseCart.indexWhere(
                          (it) => it.product.id == product.id,
                        );
                        if (existingIndex >= 0) {
                          final existingItem = _purchaseCart[existingIndex];
                          existingItem.unitType = PurchaseUnitType.baseUnit;
                          existingItem.cartonCost = null;
                          existingItem.unitCost = safeCost;
                          existingItem.quantity += safeQty;
                        } else {
                          _purchaseCart.add(PurchaseCartItem(
                            product: product,
                            unitType: PurchaseUnitType.baseUnit,
                            quantity: safeQty,
                            unitCost: safeCost,
                          ));
                        }
                        _updatePaidAmountToTotal();
                      });
                    }

                    _saveCartDraft(forceSaveToBackend: true);
                    Navigator.of(ctx).pop();

                    ScaffoldMessenger.of(context).hideCurrentSnackBar();
                    ScaffoldMessenger.of(context).showSnackBar(
                      SnackBar(
                        content: Text('«${product.name}» زیادکرا بۆ پسوڵەی کڕین'),
                        backgroundColor: AppColors.success,
                        duration: const Duration(milliseconds: 900),
                      ),
                    );
                  },
                ),
              ],
            );
          },
        );
      },
    );
  }

  Widget _buildSupplierDropdownText(SupplierModel supplier) {
    return Text.rich(
      TextSpan(
        children: [
          TextSpan(text: supplier.name),
          if (supplier.debt > 0)
            TextSpan(
              text: ' (${Formatters.number(supplier.debt)})',
              style: const TextStyle(
                color: AppColors.danger,
                fontSize: 11.5,
                fontWeight: FontWeight.w600,
              ),
            ),
        ],
      ),
      overflow: TextOverflow.ellipsis,
    );
  }

  String? _resolveLowStockSupplierName(
    ProductModel product,
    Map<int, String> supplierNameById,
  ) {
    final id = product.supplierId;
    if (id != null && id > 0) {
      final fromList = supplierNameById[id]?.trim();
      if (fromList != null &&
          fromList.isNotEmpty &&
          !_isAnonymousSupplierName(fromList)) {
        return fromList;
      }
    }
    final rawSupplier = product.supplier;
    if (rawSupplier is Map) {
      final name = rawSupplier['name']?.toString().trim();
      if (name != null &&
          name.isNotEmpty &&
          !_isAnonymousSupplierName(name)) {
        return name;
      }
    }
    return null;
  }

  Widget _buildPurchasesTab(
    BuildContext context, {
    bool isInsideDialog = false,
    VoidCallback? onSupplierSelectionChanged,
  }) {
    final theme = Theme.of(context);
    final productsAsync = ref.watch(productsListProvider);
    final suppliersAsync = ref.watch(suppliersListProvider);
    final warehousesAsync = ref.watch(warehouseListProvider);
    final posAsync = ref.watch(purchaseOrdersProvider);
    final allOrders = _mergePurchaseOrderOverrides(
      posAsync.asData?.value ?? [],
    );
    final draftOrders = allOrders.where((o) => o.status.toUpperCase() == 'DRAFT').toList();

    return productsAsync.when(
      loading: () => const Center(child: CircularProgressIndicator()),
      error: (err, _) => Center(
        child: Text('هەڵە لە بارکردنی کاڵاکان: $err', style: AppTextStyles.bodyMedium),
      ),
      data: (allProducts) {
        for (final item in _purchaseCart) {
          final matched = allProducts.where((p) => p.id == item.product.id).firstOrNull;
          if (matched != null) {
            item.product = matched;
          }
        }
        if (!_hasRestoredDraft) {
          _hasRestoredDraft = true;
          if (draftOrders.isEmpty && _activeDraftOrderId == null) {
            WidgetsBinding.instance.addPostFrameCallback((_) {
              if (mounted) {
                _restoreCartDraft(allProducts);
              }
            });
          }
        }
        if (!_isEditingPurchaseDraft || (_isPurchaseDraftDialogOpen && !isInsideDialog)) {
          return _buildDraftPurchasesView(
            allProducts: allProducts,
            ordersAsync: posAsync,
            warehouses: warehousesAsync.asData?.value ?? [],
          );
        }

        // Find products that need purchasing (totalStock <= minStockLevel or stock <= 0)
        // Exclude products that are already added to the purchase cart
        // Exclude products that are already present in any "Awaiting Confirmation" (DRAFT) purchase order
        final draftOrderProductIds = <int>{};
        for (final draft in draftOrders) {
          for (final item in draft.items) {
            draftOrderProductIds.add(item.productId);
          }
        }

        final cartProductIds = _purchaseCart.map((item) => item.product.id).toSet();
        final lowStockProducts = allProducts.where((p) {
          if (p.isParent) {
            return false;
          }
          if (cartProductIds.contains(p.id)) {
            return false;
          }
          if (draftOrderProductIds.contains(p.id)) {
            return false;
          }
          if (_selectedSupplierId != null &&
              p.supplierId != _selectedSupplierId) {
            return false;
          }
          if (p.minStockLevel > 0) {
            return p.totalStock <= p.minStockLevel;
          }
          return p.totalStock <= 0;
        }).toList();

        final suppliers = suppliersAsync.asData?.value ?? [];
        final dropdownSuppliers = suppliers
            .where((s) => !_isAnonymousSupplierName(s.name))
            .toList();
        final supplierNameById = <int, String>{
          for (final s in suppliers) s.id: s.name,
        };

        final lowStockSupplierCounts = <int, int>{};
        final lowStockSupplierNames = <int, String>{};
        int noSupplierLowStockCount = 0;

        for (final prod in lowStockProducts) {
          final supplierName =
              _resolveLowStockSupplierName(prod, supplierNameById);
          final supplierId = prod.supplierId;
          if (supplierId != null && supplierId > 0 && supplierName != null) {
            lowStockSupplierCounts[supplierId] =
                (lowStockSupplierCounts[supplierId] ?? 0) + 1;
            lowStockSupplierNames[supplierId] = supplierName;
          } else {
            noSupplierLowStockCount++;
          }
        }

        final lowStockSupplierEntries = lowStockSupplierNames.entries.toList()
          ..sort((a, b) => a.value.compareTo(b.value));

        final bool hasSelectedSupplierFilter =
            _lowStockSupplierFilterId == null ||
            (_lowStockSupplierFilterId == -1
                ? noSupplierLowStockCount > 0
                : lowStockSupplierCounts
                    .containsKey(_lowStockSupplierFilterId));
        final int? effectiveLowStockSupplierFilterId =
            hasSelectedSupplierFilter ? _lowStockSupplierFilterId : null;

        final supplierFilteredLowStock = effectiveLowStockSupplierFilterId ==
                null
            ? lowStockProducts
            : lowStockProducts.where((p) {
                final supplierName =
                    _resolveLowStockSupplierName(p, supplierNameById);
                final supplierId = p.supplierId;
                final hasValidSupplier = supplierId != null &&
                    supplierId > 0 &&
                    supplierName != null;
                if (effectiveLowStockSupplierFilterId == -1) {
                  return !hasValidSupplier;
                }
                return hasValidSupplier &&
                    supplierId == effectiveLowStockSupplierFilterId;
              }).toList();

        final activeCheckedCount = supplierFilteredLowStock
            .where((p) => _checkedProductIds.contains(p.id))
            .length;

        List<ProductModel> filteredLowStock;
        if (_lowStockFilter == 'checked') {
          filteredLowStock = supplierFilteredLowStock
              .where((p) => _checkedProductIds.contains(p.id))
              .toList();
        } else if (_lowStockFilter == 'unchecked') {
          filteredLowStock = supplierFilteredLowStock
              .where((p) => !_checkedProductIds.contains(p.id))
              .toList();
        } else {
          filteredLowStock = supplierFilteredLowStock;
        }

        final int? effectiveSelectedSupplierId =
            (_selectedSupplierId != null &&
                    dropdownSuppliers.any((s) => s.id == _selectedSupplierId))
                ? _selectedSupplierId
                : null;
        final warehouses = warehousesAsync.asData?.value ?? [];
        final selectedWarehouseId = _resolveWarehouseId(warehouses);

        final totalAmount = _calculateCartTotal();
        final textVal = _poPaidAmountController.text.trim();
        final parsedPaid = double.tryParse(textVal);
        final paidAmount = parsedPaid ?? (_userModifiedPaidAmount ? 0.0 : totalAmount);
        final remainingDebt = max(0.0, totalAmount - paidAmount);

        return LayoutBuilder(
          builder: (context, constraints) {
            final availableHeight = constraints.maxHeight;
            final isWideLowStock = constraints.maxWidth >= 460;
            const double targetFiveItemsHeight = 304.0;
            final double reservedOtherHeight =
                _purchaseCart.isEmpty ? 416.0 : 452.0;
            final double maxSafeLowStockList = max(
              72.0,
              availableHeight - reservedOtherHeight,
            );
            final double lowStockMaxHeight = min(
              maxSafeLowStockList,
              targetFiveItemsHeight,
            );
            final allVisibleChecked = filteredLowStock.isNotEmpty &&
                filteredLowStock
                    .every((p) => _checkedProductIds.contains(p.id));

            return Scaffold(
              backgroundColor: Colors.transparent,
              resizeToAvoidBottomInset: false,
              body: Column(
                children: [
                // Section 1: Note/Notice of Low Stock / Needed Products (کەمی ستۆک / پێویست بۆ کڕین)
                if (lowStockProducts.isNotEmpty)
                  Container(
                    margin: const EdgeInsets.symmetric(
                      horizontal: AppSpacing.sm,
                      vertical: 3,
                    ),
                    decoration: BoxDecoration(
                      color: theme.colorScheme.surfaceContainerHighest
                          .withValues(alpha: 0.42),
                      borderRadius: BorderRadius.circular(14),
                      border: Border.all(
                        color: AppColors.warning.withValues(alpha: 0.38),
                      ),
                    ),
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        InkWell(
                          onTap: () {
                            _updatePurchaseViewState(() {
                              _isLowStockExpanded = !_isLowStockExpanded;
                            });
                          },
                          borderRadius: _isLowStockExpanded
                              ? const BorderRadius.vertical(
                                  top: Radius.circular(14),
                                )
                              : BorderRadius.circular(14),
                          child: Container(
                            padding: const EdgeInsets.symmetric(
                              horizontal: AppSpacing.sm,
                              vertical: 6,
                            ),
                            decoration: BoxDecoration(
                              color: AppColors.warning.withValues(alpha: 0.08),
                              borderRadius: _isLowStockExpanded
                                  ? const BorderRadius.vertical(
                                      top: Radius.circular(13),
                                    )
                                  : BorderRadius.circular(13),
                            ),
                            child: Row(
                              children: [
                                Container(
                                  width: 26,
                                  height: 26,
                                  decoration: BoxDecoration(
                                    color: AppColors.warning
                                        .withValues(alpha: 0.16),
                                    borderRadius: BorderRadius.circular(7),
                                  ),
                                  child: const Icon(
                                    Icons.warning_amber_rounded,
                                    color: AppColors.warning,
                                    size: 17,
                                  ),
                                ),
                                const SizedBox(width: AppSpacing.xs),
                                Expanded(
                                  child: Text(
                                    effectiveLowStockSupplierFilterId != null
                                        ? 'تێبینی: ${supplierFilteredLowStock.length} لە ${lowStockProducts.length} کاڵا گەیشتوونەتە کەمترین بڕی ستۆک'
                                        : 'تێبینی: ${lowStockProducts.length} کاڵا گەیشتوونەتە کەمترین بڕی ستۆک و پێویستن بۆ کڕین',
                                    style: AppTextStyles.caption.copyWith(
                                      fontWeight: FontWeight.bold,
                                      fontSize: 11.5,
                                      color: theme.colorScheme.onSurface,
                                    ),
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                  ),
                                ),
                                Icon(
                                  _isLowStockExpanded
                                      ? Icons.keyboard_arrow_up_rounded
                                      : Icons.keyboard_arrow_down_rounded,
                                  size: 20,
                                  color: theme.colorScheme.onSurfaceVariant,
                                ),
                              ],
                            ),
                          ),
                        ),
                        if (_isLowStockExpanded) ...[
                          const Divider(height: 1),
                          Padding(
                            padding: const EdgeInsets.fromLTRB(
                              AppSpacing.sm,
                              5,
                              AppSpacing.sm,
                              4,
                            ),
                            child: Row(
                              children: [
                                Tooltip(
                                  message: allVisibleChecked
                                      ? 'لابردنی دیاریکردنی هەموو'
                                      : 'دیاریکردنی هەموو کاڵاکانی ئەم لیستە',
                                  child: Material(
                                    color: allVisibleChecked
                                        ? theme.colorScheme.primary
                                            .withValues(alpha: 0.18)
                                        : theme.colorScheme.surface
                                            .withValues(alpha: 0.85),
                                    borderRadius: BorderRadius.circular(9),
                                    child: InkWell(
                                      borderRadius: BorderRadius.circular(9),
                                      onTap: filteredLowStock.isEmpty
                                          ? null
                                          : () {
                                              _updatePurchaseViewState(() {
                                                if (allVisibleChecked) {
                                                  for (final p
                                                      in filteredLowStock) {
                                                    _checkedProductIds
                                                        .remove(p.id);
                                                  }
                                                } else {
                                                  for (final p
                                                      in filteredLowStock) {
                                                    _checkedProductIds
                                                        .add(p.id);
                                                  }
                                                }
                                              });
                                            },
                                      child: Container(
                                        width: 30,
                                        height: 30,
                                        decoration: BoxDecoration(
                                          borderRadius:
                                              BorderRadius.circular(9),
                                          border: Border.all(
                                            color: allVisibleChecked
                                                ? theme.colorScheme.primary
                                                    .withValues(alpha: 0.6)
                                                : theme.colorScheme.outline
                                                    .withValues(alpha: 0.35),
                                          ),
                                        ),
                                        child: Icon(
                                          allVisibleChecked
                                              ? Icons.check_box_rounded
                                              : Icons.done_all_rounded,
                                          size: 16,
                                          color: allVisibleChecked
                                              ? theme.colorScheme.primary
                                              : theme
                                                  .colorScheme.onSurfaceVariant,
                                        ),
                                      ),
                                    ),
                                  ),
                                ),
                                const SizedBox(width: 6),
                                Expanded(
                                  child: Container(
                                    height: 30,
                                    decoration: BoxDecoration(
                                      color: theme.colorScheme.surface
                                          .withValues(alpha: 0.85),
                                      borderRadius: BorderRadius.circular(9),
                                      border: Border.all(
                                        color: theme.colorScheme.outline
                                            .withValues(alpha: 0.35),
                                      ),
                                    ),
                                    child: ClipRRect(
                                      borderRadius: BorderRadius.circular(8),
                                      child: Row(
                                        crossAxisAlignment:
                                            CrossAxisAlignment.stretch,
                                        children: [
                                          _buildLowStockBarSegment(
                                            theme: theme,
                                            label:
                                                'هەموو (${supplierFilteredLowStock.length})',
                                            selected: _lowStockFilter == 'all',
                                            onTap: () =>
                                                _updatePurchaseViewState(
                                              () => _lowStockFilter = 'all',
                                            ),
                                            flex: 22,
                                          ),
                                          Container(
                                            width: 1,
                                            color: theme.colorScheme.outline
                                                .withValues(alpha: 0.28),
                                          ),
                                          _buildLowStockBarSegment(
                                            theme: theme,
                                            label:
                                                'چێککراو ($activeCheckedCount)',
                                            selected:
                                                _lowStockFilter == 'checked',
                                            onTap: () =>
                                                _updatePurchaseViewState(
                                              () =>
                                                  _lowStockFilter = 'checked',
                                            ),
                                            flex: 24,
                                          ),
                                          Container(
                                            width: 1,
                                            color: theme.colorScheme.outline
                                                .withValues(alpha: 0.28),
                                          ),
                                          _buildLowStockBarSegment(
                                            theme: theme,
                                            label:
                                                'چێکنەکراو (${supplierFilteredLowStock.length - activeCheckedCount})',
                                            selected:
                                                _lowStockFilter == 'unchecked',
                                            onTap: () =>
                                                _updatePurchaseViewState(
                                              () => _lowStockFilter =
                                                  'unchecked',
                                            ),
                                            flex: 27,
                                          ),
                                          Container(
                                            width: 1,
                                            color: theme.colorScheme.outline
                                                .withValues(alpha: 0.28),
                                          ),
                                          _buildLowStockBarActionSegment(
                                            theme: theme,
                                            count: activeCheckedCount,
                                            onTap: activeCheckedCount > 0
                                                ? () =>
                                                    _addCheckedProductsToCart(
                                                      supplierFilteredLowStock,
                                                    )
                                                : null,
                                            flex: 27,
                                          ),
                                        ],
                                      ),
                                    ),
                                  ),
                                ),
                              ],
                            ),
                          ),
                          Padding(
                            padding: const EdgeInsets.fromLTRB(
                              AppSpacing.sm,
                              0,
                              AppSpacing.sm,
                              5,
                            ),
                            child: Row(
                              children: [
                                Expanded(
                                  child: Container(
                                    height: 30,
                                    padding: const EdgeInsets.symmetric(
                                      horizontal: 8,
                                    ),
                                    decoration: BoxDecoration(
                                      color: theme.colorScheme.surface
                                          .withValues(alpha: 0.85),
                                      borderRadius: BorderRadius.circular(9),
                                      border: Border.all(
                                        color: effectiveLowStockSupplierFilterId !=
                                                null
                                            ? theme.colorScheme.primary
                                                .withValues(alpha: 0.55)
                                            : theme.colorScheme.outline
                                                .withValues(alpha: 0.35),
                                      ),
                                    ),
                                    child: DropdownButtonHideUnderline(
                                      child: DropdownButton<int?>(
                                        value:
                                            effectiveLowStockSupplierFilterId,
                                        isDense: true,
                                        isExpanded: true,
                                        icon: const Icon(
                                          Icons.keyboard_arrow_down_rounded,
                                          size: 18,
                                        ),
                                        style: AppTextStyles.caption.copyWith(
                                          fontSize: 11.5,
                                          color: theme.colorScheme.onSurface,
                                        ),
                                        items: [
                                          DropdownMenuItem<int?>(
                                            value: null,
                                            child: Row(
                                              children: [
                                                Icon(
                                                  Icons.people_alt_outlined,
                                                  size: 15,
                                                  color: theme.colorScheme
                                                      .onSurfaceVariant,
                                                ),
                                                const SizedBox(width: 6),
                                                Expanded(
                                                  child: Text(
                                                    'هەموو دابینکەرەکان (${lowStockProducts.length})',
                                                    overflow:
                                                        TextOverflow.ellipsis,
                                                    maxLines: 1,
                                                  ),
                                                ),
                                              ],
                                            ),
                                          ),
                                          ...lowStockSupplierEntries.map(
                                            (entry) => DropdownMenuItem<int?>(
                                              value: entry.key,
                                              child: Row(
                                                children: [
                                                  Icon(
                                                    Icons.business_outlined,
                                                    size: 15,
                                                    color: theme
                                                        .colorScheme.primary,
                                                  ),
                                                  const SizedBox(width: 6),
                                                  Expanded(
                                                    child: Text(
                                                      '${entry.value} (${lowStockSupplierCounts[entry.key] ?? 0})',
                                                      overflow:
                                                          TextOverflow.ellipsis,
                                                      maxLines: 1,
                                                    ),
                                                  ),
                                                ],
                                              ),
                                            ),
                                          ),
                                          if (noSupplierLowStockCount > 0)
                                            DropdownMenuItem<int?>(
                                              value: -1,
                                              child: Row(
                                                children: [
                                                  Icon(
                                                    Icons
                                                        .person_off_outlined,
                                                    size: 15,
                                                    color: theme.colorScheme
                                                        .onSurfaceVariant,
                                                  ),
                                                  const SizedBox(width: 6),
                                                  Expanded(
                                                    child: Text(
                                                      'بێ دابینکەر ($noSupplierLowStockCount)',
                                                      overflow:
                                                          TextOverflow.ellipsis,
                                                      maxLines: 1,
                                                    ),
                                                  ),
                                                ],
                                              ),
                                            ),
                                        ],
                                        onChanged: (value) {
                                          _updatePurchaseViewState(() {
                                            _lowStockSupplierFilterId = value;
                                          });
                                        },
                                      ),
                                    ),
                                  ),
                                ),
                                if (effectiveLowStockSupplierFilterId !=
                                    null) ...[
                                  const SizedBox(width: 6),
                                  Tooltip(
                                    message: 'لابردنی فلتەری دابینکەر',
                                    child: Material(
                                      color: theme.colorScheme.surface
                                          .withValues(alpha: 0.85),
                                      borderRadius: BorderRadius.circular(9),
                                      child: InkWell(
                                        borderRadius: BorderRadius.circular(9),
                                        onTap: () {
                                          _updatePurchaseViewState(() {
                                            _lowStockSupplierFilterId = null;
                                          });
                                        },
                                        child: Container(
                                          width: 30,
                                          height: 30,
                                          decoration: BoxDecoration(
                                            borderRadius:
                                                BorderRadius.circular(9),
                                            border: Border.all(
                                              color: theme.colorScheme.outline
                                                  .withValues(alpha: 0.35),
                                            ),
                                          ),
                                          child: Icon(
                                            Icons.close_rounded,
                                            size: 16,
                                            color: theme
                                                .colorScheme.onSurfaceVariant,
                                          ),
                                        ),
                                      ),
                                    ),
                                  ),
                                ],
                              ],
                            ),
                          ),
                          ConstrainedBox(
                            constraints:
                                BoxConstraints(maxHeight: lowStockMaxHeight),
                            child: filteredLowStock.isEmpty
                                ? Padding(
                                    padding: const EdgeInsets.symmetric(
                                      vertical: 14,
                                    ),
                                    child: Center(
                                      child: Text(
                                        'هیچ کاڵایەک لەم فلتەرەدا نییە',
                                        style: AppTextStyles.caption,
                                      ),
                                    ),
                                  )
                                : ListView.separated(
                                    shrinkWrap: true,
                                    padding: const EdgeInsets.fromLTRB(
                                      AppSpacing.sm,
                                      2,
                                      AppSpacing.sm,
                                      6,
                                    ),
                                    itemCount: filteredLowStock.length,
                                    separatorBuilder: (context, index) =>
                                        const SizedBox(height: 4),
                                    itemBuilder: (context, index) {
                                      final prod = filteredLowStock[index];
                                      final isChecked = _checkedProductIds
                                          .contains(prod.id);

                                      return _buildLowStockProductCard(
                                        theme: theme,
                                        prod: prod,
                                        isChecked: isChecked,
                                        isWide: isWideLowStock,
                                        supplierName:
                                            _resolveLowStockSupplierName(
                                          prod,
                                          supplierNameById,
                                        ),
                                        onToggleCheck: () {
                                          _updatePurchaseViewState(() {
                                            if (isChecked) {
                                              _checkedProductIds
                                                  .remove(prod.id);
                                            } else {
                                              _checkedProductIds.add(prod.id);
                                            }
                                          });
                                        },
                                        onAddToCart: () {
                                          _checkedProductIds.remove(prod.id);
                                          _addProductToCart(prod);
                                        },
                                      );
                                    },
                                  ),
                          ),
                        ],
                      ],
                    ),
                  ),

                // Section 2: Top Control Bar (Supplier + Add Supplier + Warehouse + Notes)
                Container(
                  padding: const EdgeInsets.symmetric(horizontal: AppSpacing.sm, vertical: 4),
                  color: theme.colorScheme.surfaceContainerLow,
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Row(
                        children: [
                          // Supplier selection dropdown
                          Expanded(
                            flex: 3,
                            child: Container(
                              height: 40,
                              padding: const EdgeInsets.symmetric(horizontal: 10),
                          decoration: BoxDecoration(
                            color: theme.colorScheme.surface,
                            borderRadius: BorderRadius.circular(8),
                            border: Border.all(
                              color: theme.colorScheme.outline.withValues(
                                alpha: 0.4,
                              ),
                            ),
                          ),
                          child: DropdownButtonHideUnderline(
                            child: DropdownButton<int?>(
                              value: effectiveSelectedSupplierId,
                              isExpanded: true,
                              hint: const Text('دابینکەری نوێ (بێناو)'),
                              items: [
                                const DropdownMenuItem<int?>(
                                  value: null,
                                  child: Row(
                                    children: [
                                      Icon(
                                        Icons.person_outline,
                                        size: 18,
                                        color: Colors.grey,
                                      ),
                                      SizedBox(width: 8),
                                      Text('دابینکەری نوێ (بێناو)'),
                                    ],
                                  ),
                                ),
                                ...dropdownSuppliers.map(
                                  (supplier) => DropdownMenuItem<int?>(
                                    value: supplier.id,
                                    child: Row(
                                      children: [
                                        const Icon(
                                          Icons.business_outlined,
                                          size: 18,
                                        ),
                                        const SizedBox(width: 8),
                                        Expanded(
                                          child: _buildSupplierDropdownText(supplier),
                                        ),
                                      ],
                                    ),
                                  ),
                                ),
                              ],
                              onChanged: (value) {
                                setState(() {
                                  _selectedSupplierId = value;
                                  _lowStockSupplierFilterId = null;
                                });
                                onSupplierSelectionChanged?.call();
                                _notifyCartAndDialogChanged();
                                _saveCartDraft();
                              },
                            ),
                          ),
                        ),
                      ),
                      const SizedBox(width: 4),

                      // (+) Add Supplier icon button
                      IconButton(
                        icon: const Icon(Icons.person_add_alt_1_outlined, size: 22),
                        tooltip: 'زیادکردنی دابینکەری نوێ',
                        onPressed: () {
                          _showAddSupplierDialog(
                            context,
                            onSupplierSelectionChanged:
                                onSupplierSelectionChanged,
                          );
                        },
                      ),
                      const SizedBox(width: 4),

                      // Warehouse selector dropdown
                      Expanded(
                        flex: 2,
                        child: Container(
                          height: 42,
                          padding: const EdgeInsets.symmetric(horizontal: 10),
                          decoration: BoxDecoration(
                            color: theme.colorScheme.surface,
                            borderRadius: BorderRadius.circular(8),
                            border: Border.all(color: theme.colorScheme.outline.withValues(alpha: 0.4)),
                          ),
                          child: DropdownButtonHideUnderline(
                            child: DropdownButton<int>(
                              value: selectedWarehouseId,
                              isExpanded: true,
                              items: warehouses.map((w) {
                                return DropdownMenuItem<int>(
                                  value: (w as dynamic).id as int,
                                  child: Text((w as dynamic).name as String, overflow: TextOverflow.ellipsis),
                                );
                              }).toList(),
                              onChanged: (val) {
                                if (val != null) {
                                  setState(() {
                                    _selectedWarehouseId = val;
                                  });
                                  _notifyCartAndDialogChanged();
                                  _saveCartDraft();
                                }
                              },
                            ),
                          ),
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 4),

                  // Notes text field
                  AppTextField(
                    controller: _poNotesController,
                    hintText: 'تێبینی پسوڵەی کڕین...',
                    prefixIcon: Icons.note_alt_outlined,
                    borderRadius: BorderRadius.circular(8),
                  ),
                ],
              ),
            ),

            // Section 3: Product Search Bar & Barcode Scanner
            Container(
              padding: const EdgeInsets.symmetric(horizontal: AppSpacing.sm, vertical: 4),
              child: RawAutocomplete<ProductModel>(
                textEditingController: _productSearchController,
                focusNode: _productSearchFocusNode,
                displayStringForOption: (ProductModel option) => option.name,
                onSelected: (ProductModel selection) {
                  _addProductToCart(selection, clearSearch: true);
                  _productSearchFocusNode.unfocus();
                },
                optionsBuilder: (TextEditingValue textEditingValue) {
                  if (textEditingValue.text.isEmpty) {
                    return const Iterable<ProductModel>.empty();
                  }
                  final query = textEditingValue.text.toLowerCase().trim();
                  final matched = allProducts.where((p) {
                    if (p.isParent) return false;
                    return p.name.toLowerCase().contains(query) ||
                        p.barcode.toLowerCase().contains(query) ||
                        (p.sku != null && p.sku!.toLowerCase().contains(query));
                  }).toList();

                  if (_selectedSupplierId != null) {
                    matched.sort((a, b) {
                      final aIsSupplier = a.supplierId == _selectedSupplierId ? 0 : 1;
                      final bIsSupplier = b.supplierId == _selectedSupplierId ? 0 : 1;
                      return aIsSupplier.compareTo(bIsSupplier);
                    });
                  }

                  return matched;
                },
                fieldViewBuilder: (context, controller, focusNode, onFieldSubmitted) {
                  return GestureDetector(
                    onLongPress: () {
                      _showSupplierLowStockDialog(context, allProducts, suppliers);
                    },
                    child: AppTextField(
                      controller: controller,
                      focusNode: focusNode,
                      hintText: 'گەڕان بەپێی ناوی کاڵا یان بارکۆد (لۆنگ پرێس: کاڵاکانی دابینکەر)...',
                      prefixIcon: Icons.search,
                      suffixIcon: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          IconButton(
                            icon: const Icon(Icons.add),
                            tooltip: 'زیادکردنی کاڵای نوێ',
                            onPressed: () => _showAddNewProductDialog(context),
                          ),
                          IconButton(
                            icon: const Icon(Icons.inventory_2_outlined, size: 20),
                            tooltip: 'کاڵاکانی دابینکەر بەپێی کەمیی ستۆک (لۆنگ پرێس)',
                            onPressed: () => _showSupplierLowStockDialog(context, allProducts, suppliers),
                          ),
                          if (controller.text.isNotEmpty)
                            IconButton(
                              icon: const Icon(Icons.clear, size: 18),
                              onPressed: () {
                                controller.clear();
                                _updatePurchaseViewState(() {});
                              },
                            ),
                          IconButton(
                            icon: const Icon(Icons.qr_code_scanner),
                            tooltip: 'سکانی باڕکۆد',
                            onPressed: () => _scanBarcode(allProducts),
                          ),
                        ],
                      ),
                      onChanged: (_) => _updatePurchaseViewState(() {}),
                    ),
                  );
                },
                optionsViewBuilder: (context, onSelected, options) {
                  return TapRegion(
                    groupId: _productSearchFocusNode,
                    child: Align(
                      alignment: AlignmentDirectional.topStart,
                      child: Padding(
                        padding: const EdgeInsets.only(top: 4.0),
                        child: Material(
                          elevation: 8,
                          shadowColor: Colors.black.withValues(alpha: 0.2),
                          borderRadius: BorderRadius.circular(10),
                          clipBehavior: Clip.antiAlias,
                          color: theme.colorScheme.surface,
                          child: SizedBox(
                            width: MediaQuery.of(context).size.width - (AppSpacing.sm * 2),
                            child: ConstrainedBox(
                              constraints: const BoxConstraints(maxHeight: 300),
                              child: ListView.separated(
                                shrinkWrap: true,
                                padding: EdgeInsets.zero,
                                itemCount: options.length,
                                separatorBuilder: (context, index) => const Divider(height: 1),
                                itemBuilder: (context, index) {
                                  final prod = options.elementAt(index);
                                  return Material(
                                    color: Colors.transparent,
                                    child: InkWell(
                                      onTap: () {
                                        _addProductToCart(prod, clearSearch: true);
                                        _productSearchFocusNode.unfocus();
                                      },
                                      onLongPress: () {
                                        _addProductToCart(prod, clearSearch: false);
                                      },
                                      child: Padding(
                                        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
                                        child: Row(
                                          children: [
                                            IconButton(
                                              icon: const Icon(Icons.add_shopping_cart, size: 20),
                                              tooltip: 'زیادکردن (بێ لانەچوونی لیستەکە)',
                                              onPressed: () {
                                                _addProductToCart(prod, clearSearch: false);
                                              },
                                            ),
                                            const SizedBox(width: 8),
                                            Expanded(
                                              child: Column(
                                                crossAxisAlignment: CrossAxisAlignment.start,
                                                mainAxisSize: MainAxisSize.min,
                                                children: [
                                                  Text(
                                                    prod.name,
                                                    style: AppTextStyles.bodyBold,
                                                    maxLines: 1,
                                                    overflow: TextOverflow.ellipsis,
                                                  ),
                                                  const SizedBox(height: 2),
                                                  Text(
                                                    'تێچوو: ${Formatters.currency(prod.costPrice)} • ستۆک: ${Formatters.quantityWithUnit(prod.totalStock, unit: prod.unit, unitsPerCarton: prod.unitsPerCarton)}',
                                                    style: AppTextStyles.caption,
                                                  ),
                                                ],
                                              ),
                                            ),
                                          ],
                                        ),
                                      ),
                                    ),
                                  );
                                },
                              ),
                            ),
                          ),
                        ),
                      ),
                    ),
                  );
                },
              ),
            ),

            // Section 4: Cart Items List
            if (_purchaseCart.isNotEmpty)
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: AppSpacing.sm, vertical: 4),
                child: Row(
                  children: [
                    const Icon(Icons.shopping_bag_outlined, size: 18),
                    const SizedBox(width: 6),
                    Text(
                      'کاڵاکانی پسوڵە (${_purchaseCart.length})',
                      style: AppTextStyles.bodyBold.copyWith(fontSize: 13),
                    ),
                    const Spacer(),
                    TextButton.icon(
                      style: TextButton.styleFrom(
                        foregroundColor: AppColors.danger,
                        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
                        visualDensity: VisualDensity.compact,
                      ),
                      icon: const Icon(Icons.delete_sweep_outlined, size: 18),
                      label: const Text('سڕینەوەی هەمووی', style: TextStyle(fontSize: 12)),
                      onPressed: _clearEntireCart,
                    ),
                  ],
                ),
              ),
            Expanded(
              child: _purchaseCart.isEmpty
                  ? Center(
                      child: SingleChildScrollView(
                        padding: const EdgeInsets.symmetric(horizontal: AppSpacing.md, vertical: AppSpacing.sm),
                        child: Column(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Icon(
                              Icons.remove_shopping_cart_outlined,
                              size: 64,
                              color: Colors.grey.shade400,
                            ),
                            const SizedBox(height: AppSpacing.md),
                            Text(
                              'سەبەتەی کڕین بەتاڵە',
                              style: AppTextStyles.h3.copyWith(
                                color: Colors.grey.shade600,
                              ),
                            ),
                            const SizedBox(height: AppSpacing.xs),
                            Text(
                              'کاڵاکان لە بەشی گەڕان یان لە بەشی کەمی ستۆکی سەرەوە زیاد بکە',
                              style: AppTextStyles.caption,
                              textAlign: TextAlign.center,
                            ),
                          ],
                        ),
                      ),
                    )
                  : ListView.separated(
                      padding: const EdgeInsets.all(AppSpacing.sm),
                      itemCount: _purchaseCart.length,
                      separatorBuilder: (context, index) => const SizedBox(height: AppSpacing.xs),
                      itemBuilder: (context, index) {
                        final item = _purchaseCart[index];

                        return InkWell(
                          onTap: () => _showItemConfigDialog(item),
                          onLongPress: () => _confirmDeleteCartItem(item),
                          borderRadius: BorderRadius.circular(10),
                          child: AppCard(
                            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                // Top row: Thumbnail + Product Name + Stepper
                                Row(
                                  children: [
                                    Container(
                                      width: 32,
                                      height: 32,
                                      decoration: BoxDecoration(
                                        color: theme.colorScheme.primaryContainer.withValues(alpha: 0.3),
                                        borderRadius: BorderRadius.circular(8),
                                      ),
                                      child: Icon(Icons.inventory_2_outlined, size: 18, color: theme.colorScheme.primary),
                                    ),
                                    const SizedBox(width: AppSpacing.xs),
                                    Expanded(
                                      child: Text(
                                        item.product.name,
                                        style: AppTextStyles.bodyBold.copyWith(fontSize: 13),
                                        maxLines: 1,
                                        overflow: TextOverflow.ellipsis,
                                      ),
                                    ),
                                    IconButton(
                                      icon: const Icon(Icons.drive_file_move_outlined, size: 18, color: AppColors.primary),
                                      tooltip: 'گواستنەوە بۆ پسوڵەیەکی تر',
                                      visualDensity: VisualDensity.compact,
                                      padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 2),
                                      constraints: const BoxConstraints(minWidth: 28, minHeight: 28),
                                      onPressed: () => _showMoveItemDialog(item, draftOrders, warehouses, allProducts),
                                    ),
                                    const SizedBox(width: AppSpacing.xs),
                                    // Stepper: [+] [qty] [-]
                                    Container(
                                      decoration: BoxDecoration(
                                        color: theme.colorScheme.surfaceContainerHighest.withValues(alpha: 0.5),
                                        borderRadius: BorderRadius.circular(8),
                                        border: Border.all(
                                          color: theme.colorScheme.outline.withValues(alpha: 0.2),
                                        ),
                                      ),
                                      child: Row(
                                        mainAxisSize: MainAxisSize.min,
                                        children: [
                                          IconButton(
                                            icon: const Icon(Icons.add, size: 16),
                                            visualDensity: VisualDensity.compact,
                                            padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 2),
                                            constraints: const BoxConstraints(minWidth: 28, minHeight: 28),
                                            tooltip: 'زیادکردن',
                                            onPressed: () {
                                              setState(() {
                                                item.quantity += 1;
                                                _updatePaidAmountToTotal();
                                              });
                                            },
                                          ),
                                          Padding(
                                            padding: const EdgeInsets.symmetric(horizontal: 6),
                                            child: Text(
                                              item.quantity % 1 == 0
                                                  ? '${item.quantity.toInt()}'
                                                  : '${item.quantity}',
                                              style: AppTextStyles.bodyBold.copyWith(fontSize: 13),
                                            ),
                                          ),
                                          IconButton(
                                            icon: const Icon(Icons.remove, size: 16),
                                            visualDensity: VisualDensity.compact,
                                            padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 2),
                                            constraints: const BoxConstraints(minWidth: 28, minHeight: 28),
                                            tooltip: 'کەمکردنەوە',
                                            onPressed: () => _removeFromCart(item),
                                          ),
                                        ],
                                      ),
                                    ),
                                  ],
                                ),
                                const SizedBox(height: 4),

                                // Second row: Unit Badge + Unit Cost + Line Total Cost
                                SizedBox(
                                  width: double.infinity,
                                  child: Wrap(
                                    alignment: WrapAlignment.spaceBetween,
                                    crossAxisAlignment: WrapCrossAlignment.center,
                                    spacing: 8,
                                    runSpacing: 4,
                                    children: [
                                      Row(
                                        mainAxisSize: MainAxisSize.min,
                                        children: [
                                          InkWell(
                                            onTap: () => _showItemConfigDialog(item),
                                            borderRadius: BorderRadius.circular(4),
                                            child: Container(
                                              padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                                              decoration: BoxDecoration(
                                                color: theme.colorScheme.secondaryContainer.withValues(alpha: 0.5),
                                                borderRadius: BorderRadius.circular(4),
                                                border: Border.all(
                                                  color: theme.colorScheme.outlineVariant,
                                                  width: 0.8,
                                                ),
                                              ),
                                              child: Row(
                                                mainAxisSize: MainAxisSize.min,
                                                children: [
                                                  Icon(
                                                    Icons.straighten,
                                                    size: 13,
                                                    color: theme.colorScheme.primary,
                                                  ),
                                                  const SizedBox(width: 4),
                                                  Text(
                                                    'یەکە: ${item.baseUnitName}',
                                                    style: AppTextStyles.caption.copyWith(
                                                      fontWeight: FontWeight.bold,
                                                      fontSize: 11,
                                                    ),
                                                  ),
                                                  const SizedBox(width: 4),
                                                  Icon(
                                                    Icons.edit_outlined,
                                                    size: 11,
                                                    color: theme.colorScheme.onSurfaceVariant,
                                                  ),
                                                ],
                                              ),
                                            ),
                                          ),
                                          const SizedBox(width: 6),
                                          Text(
                                            'تێچوو: ${Formatters.currency(item.unitCost)}',
                                            style: AppTextStyles.caption.copyWith(fontSize: 11),
                                          ),
                                        ],
                                      ),
                                      Row(
                                        mainAxisSize: MainAxisSize.min,
                                        children: [
                                          Text(
                                            'کۆی گشتی دێڕ: ',
                                            style: AppTextStyles.caption.copyWith(fontSize: 11),
                                          ),
                                          Text(
                                            Formatters.currency(item.totalLineCost),
                                            style: AppTextStyles.bodyBold.copyWith(
                                              color: theme.colorScheme.primary,
                                              fontSize: 12,
                                            ),
                                          ),
                                        ],
                                      ),
                                    ],
                                  ),
                                ),
                              ],
                            ),
                          ),
                        );
                      },
                    ),
            ),
          ],
        ),
        bottomNavigationBar: Container(
          padding: const EdgeInsets.all(AppSpacing.sm),
          decoration: BoxDecoration(
            color: theme.colorScheme.surface,
            boxShadow: [
              BoxShadow(
                color: Colors.black.withValues(alpha: 0.08),
                offset: const Offset(0, -2),
                blurRadius: 6,
              ),
            ],
          ),
          child: SafeArea(
            top: false,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                // Financial Summary: Total, Paid Amount, Remaining Debt
                Row(
                  children: [
                    // Total
                    Expanded(
                      child: Container(
                        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
                        decoration: BoxDecoration(
                          color: theme.colorScheme.surfaceContainerHighest.withValues(alpha: 0.5),
                          borderRadius: BorderRadius.circular(8),
                        ),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text('کۆی پسوڵە:', style: AppTextStyles.caption),
                            Text(
                              Formatters.currency(totalAmount),
                              style: AppTextStyles.bodyBold.copyWith(
                                color: theme.colorScheme.primary,
                                fontSize: 16,
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                    const SizedBox(width: AppSpacing.xs),

                    // Paid Amount field
                    Expanded(
                      child: Container(
                        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
                        decoration: BoxDecoration(
                          color: theme.colorScheme.surfaceContainerHighest.withValues(alpha: 0.5),
                          borderRadius: BorderRadius.circular(8),
                        ),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text('بڕی پارەی دراو:', style: AppTextStyles.caption),
                            AppTextField(
                              controller: _poPaidAmountController,
                              labelText: 'بڕی پارەی دراو',
                              keyboardType: TextInputType.number,
                              style: AppTextStyles.bodyBold.copyWith(
                                fontSize: 15,
                                color: theme.colorScheme.primary,
                              ),
                              customDecoration: const InputDecoration(
                                isDense: true,
                                border: InputBorder.none,
                                enabledBorder: InputBorder.none,
                                focusedBorder: InputBorder.none,
                                errorBorder: InputBorder.none,
                                focusedErrorBorder: InputBorder.none,
                                contentPadding: EdgeInsets.zero,
                                hintText: '0',
                                filled: false,
                              ),
                              onChanged: (_) {
                                _userModifiedPaidAmount = true;
                                _updatePurchaseViewState(() {});
                              },
                            ),
                          ],
                        ),
                      ),
                    ),
                    const SizedBox(width: AppSpacing.xs),

                    // Remaining Debt
                    Expanded(
                      child: Container(
                        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
                        decoration: BoxDecoration(
                          color: remainingDebt > 0
                              ? AppColors.warning.withValues(alpha: 0.15)
                              : theme.colorScheme.surfaceContainerHighest.withValues(alpha: 0.5),
                          borderRadius: BorderRadius.circular(8),
                          border: remainingDebt > 0
                              ? Border.all(color: AppColors.warning.withValues(alpha: 0.35))
                              : null,
                        ),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text('قەرزی ماوە:', style: AppTextStyles.caption),
                            Text(
                              Formatters.currency(remainingDebt),
                              style: AppTextStyles.bodyBold.copyWith(
                                color: remainingDebt > 0 ? AppColors.warning : theme.colorScheme.onSurface,
                                fontSize: 14,
                              ),
                              overflow: TextOverflow.ellipsis,
                            ),
                          ],
                        ),
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: AppSpacing.sm),

                // Confirm Purchase Button
                SizedBox(
                  width: double.infinity,
                  child: AppButton(
                    text: 'تەئکیدکردنەوە و تۆمارکردنی پسوڵە',
                    isLoading: _isSubmittingPO,
                    onPressed: _purchaseCart.isEmpty ? null : _submitPurchaseInvoice,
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

  Widget _buildDraftPurchasesView({
    required List<ProductModel> allProducts,
    required AsyncValue<List<PurchaseOrderModel>> ordersAsync,
    required List<dynamic> warehouses,
  }) {
    final theme = Theme.of(context);
    final suppliers = ref.watch(suppliersListProvider).asData?.value ?? [];

    return Column(
      children: [
        Expanded(
          child: ordersAsync.when(
            loading: () => const Center(child: CircularProgressIndicator()),
            error: (error, stack) => Center(
              child: Padding(
                padding: const EdgeInsets.all(AppSpacing.lg),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(
                      'کێشە لە بارکردنی پسوڵەکان: '
                      '${error.toString().replaceAll('Exception: ', '')}',
                      textAlign: TextAlign.center,
                    ),
                    const SizedBox(height: AppSpacing.sm),
                    TextButton.icon(
                      onPressed: _refreshPurchaseOrders,
                      icon: const Icon(Icons.refresh),
                      label: const Text('دووبارە هەوڵبدەرەوە'),
                    ),
                  ],
                ),
              ),
            ),
            data: (orders) {
              final visibleOrders = _mergePurchaseOrderOverrides(orders);
              final drafts = visibleOrders
                  .where((order) => order.status.toUpperCase() == 'DRAFT')
                  .toList();

              final draftOrderProductIds = <int>{};
              for (final draft in drafts) {
                for (final item in draft.items) {
                  draftOrderProductIds.add(item.productId);
                }
              }

              final lowStockNotInDrafts = allProducts.where((p) {
                if (p.isParent) {
                  return false;
                }
                if (draftOrderProductIds.contains(p.id)) {
                  return false;
                }
                if (p.minStockLevel > 0) {
                  return p.totalStock <= p.minStockLevel;
                }
                return p.totalStock <= 0;
              }).toList();

              if (drafts.isEmpty) {
                return Column(
                  children: [
                    if (lowStockNotInDrafts.isNotEmpty)
                      _buildDraftViewLowStockBanner(
                        lowStockProducts: lowStockNotInDrafts,
                        existingDrafts: drafts,
                        warehouses: warehouses,
                      ),
                    Expanded(
                      child: RefreshIndicator(
                        onRefresh: () async => _refreshPurchaseOrders(),
                        child: ListView(
                          physics: const AlwaysScrollableScrollPhysics(),
                          children: [
                            SizedBox(
                              height: MediaQuery.of(context).size.height * 0.45,
                              child: Center(
                                child: Column(
                                  mainAxisSize: MainAxisSize.min,
                                  children: [
                                    Icon(
                                      Icons.receipt_long_outlined,
                                      size: 64,
                                      color: theme.colorScheme.outline,
                                    ),
                                    const SizedBox(height: AppSpacing.sm),
                                    const Text('هیچ پسوڵەیەکی چاوەڕوانی تەئکید نییە'),
                                    const SizedBox(height: AppSpacing.xs),
                                    const Text(
                                      'پسوڵەی نوێ زیاد بکە و دابینکەر لە ناو پسوڵەکە دیاری بکە',
                                      style: AppTextStyles.caption,
                                    ),
                                    const SizedBox(height: AppSpacing.md),
                                    ElevatedButton.icon(
                                      style: ElevatedButton.styleFrom(
                                        backgroundColor: Theme.of(context).brightness == Brightness.dark
                                            ? AppColors.primaryDark
                                            : AppColors.primary,
                                        foregroundColor: Colors.white,
                                        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
                                        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
                                      ),
                                      onPressed: () => _createNewDraftInvoice(warehouses, supplierId: null),
                                      icon: const Icon(Icons.add_shopping_cart_rounded, size: 18),
                                      label: const Text(
                                        'دروستکردنی پسوڵەی نوێ',
                                        style: TextStyle(fontFamily: 'KJino', fontWeight: FontWeight.bold),
                                      ),
                                    ),
                                  ],
                                ),
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                  ],
                );
              }

              final totalDraftsCount = drafts.length;
              final totalDraftsAmount = drafts.fold<num>(
                0,
                (sum, order) => sum + order.totalAmount,
              );
              final totalDraftsPaid = drafts.fold<num>(
                0,
                (sum, order) => sum + order.paidAmount,
              );
              final totalDraftsRemaining = drafts.fold<num>(
                0,
                (sum, order) => sum + order.remainingDebt,
              );

              return Column(
                children: [
                  Expanded(
                    child: RefreshIndicator(
                      onRefresh: () async => _refreshPurchaseOrders(),
                      child: ListView.separated(
                        padding: const EdgeInsets.all(AppSpacing.screenHorizontal),
                        itemCount: drafts.length,
                        separatorBuilder: (context, index) =>
                            const SizedBox(height: AppSpacing.sm),
                        itemBuilder: (context, index) {
                          final order = drafts[index];
                          final supplier = order.supplierId > 0
                              ? suppliers.where((s) => s.id == order.supplierId).firstOrNull
                              : null;
                          final int supplierDebt = supplier?.debt ?? 0;

                          return AppCard(
                            onTap: () =>
                                _switchDraftOrder(order.id, drafts, allProducts),
                            onLongPress: () => _deletePurchaseDraft(order),
                            child: Padding(
                              padding: const EdgeInsets.symmetric(
                                vertical: AppSpacing.xs,
                              ),
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  Row(
                                    crossAxisAlignment: CrossAxisAlignment.center,
                                    children: [
                                      const Icon(
                                        Icons.receipt_long_outlined,
                                        color: AppColors.primary,
                                      ),
                                      const SizedBox(width: AppSpacing.xs),
                                      Expanded(
                                        child: Wrap(
                                          crossAxisAlignment: WrapCrossAlignment.center,
                                          spacing: 6,
                                          children: [
                                            Text(
                                              order.supplierName.isNotEmpty
                                                  ? order.supplierName
                                                  : 'بێ دابینکەر',
                                              style: AppTextStyles.bodyBold,
                                              overflow: TextOverflow.ellipsis,
                                            ),
                                            Text(
                                              '• ${order.itemsCount} کاڵا',
                                              style: AppTextStyles.caption,
                                            ),
                                          ],
                                        ),
                                      ),
                                      const SizedBox(width: AppSpacing.xs),
                                      const StatusBadge(
                                        label: 'چاوەڕوانی تەئکید',
                                        type: StatusBadgeType.warning,
                                      ),
                                    ],
                                  ),
                                  const SizedBox(height: AppSpacing.xs),
                                  Row(
                                    mainAxisAlignment: MainAxisAlignment.spaceBetween,
                                    crossAxisAlignment: CrossAxisAlignment.center,
                                    children: [
                                      Expanded(
                                        child: Wrap(
                                          crossAxisAlignment: WrapCrossAlignment.center,
                                          spacing: AppSpacing.md,
                                          runSpacing: AppSpacing.xs,
                                          children: [
                                            Text(
                                              'کۆی پسوڵە: ${_formatCurrency(order.totalAmount)}',
                                              style: AppTextStyles.bodyBold.copyWith(
                                                color: theme.colorScheme.primary,
                                              ),
                                            ),
                                            if (_formatCurrency(order.paidAmount) !=
                                                _formatCurrency(order.totalAmount))
                                              Text(
                                                'پارەی دراو: '
                                                '${_formatCurrency(order.paidAmount)}',
                                                style: AppTextStyles.bodyBold,
                                              ),
                                          ],
                                        ),
                                      ),
                                      if (supplier != null && supplierDebt > 0) ...[
                                        const SizedBox(width: AppSpacing.xs),
                                        Material(
                                          color: Colors.transparent,
                                          child: InkWell(
                                            onTap: () {
                                              showDialog(
                                                context: context,
                                                barrierDismissible: false,
                                                builder: (dialogCtx) => SupplierFormDialog(
                                                  supplier: supplier,
                                                  initialTabIndex: 1,
                                                ),
                                              );
                                            },
                                            borderRadius: BorderRadius.circular(12),
                                            child: Container(
                                              padding: const EdgeInsets.symmetric(
                                                horizontal: 8,
                                                vertical: 3,
                                              ),
                                              decoration: BoxDecoration(
                                                color: AppColors.danger,
                                                borderRadius: BorderRadius.circular(12),
                                                boxShadow: [
                                                  BoxShadow(
                                                    color: AppColors.danger.withValues(alpha: 0.3),
                                                    blurRadius: 4,
                                                    offset: const Offset(0, 1),
                                                  ),
                                                ],
                                              ),
                                              child: Row(
                                                mainAxisSize: MainAxisSize.min,
                                                children: [
                                                  const Icon(
                                                    Icons.payments_outlined,
                                                    color: Colors.white,
                                                    size: 13,
                                                  ),
                                                  const SizedBox(width: 4),
                                                  Text(
                                                    'قەرز: ${_formatCurrency(supplierDebt)}',
                                                    style: const TextStyle(
                                                      color: Colors.white,
                                                      fontSize: 11,
                                                      fontWeight: FontWeight.bold,
                                                      fontFamily: 'KJino',
                                                    ),
                                                  ),
                                                ],
                                              ),
                                            ),
                                          ),
                                        ),
                                      ],
                                    ],
                                  ),
                                ],
                              ),
                            ),
                          );
                        },
                      ),
                    ),
                  ),
                  Container(
                    width: double.infinity,
                    padding: const EdgeInsets.symmetric(
                      horizontal: AppSpacing.md,
                      vertical: AppSpacing.sm,
                    ),
                    decoration: BoxDecoration(
                      color: theme.colorScheme.surfaceContainerHigh,
                      borderRadius: const BorderRadius.vertical(
                        top: Radius.circular(16),
                      ),
                      boxShadow: [
                        BoxShadow(
                          color: Colors.black.withValues(alpha: 0.08),
                          offset: const Offset(0, -2),
                          blurRadius: 8,
                        ),
                      ],
                      border: Border(
                        top: BorderSide(
                          color: theme.colorScheme.outlineVariant.withValues(alpha: 0.5),
                        ),
                      ),
                    ),
                    child: SafeArea(
                      top: false,
                      child: Row(
                        children: [
                          Container(
                            padding: const EdgeInsets.all(8),
                            decoration: BoxDecoration(
                              color: theme.colorScheme.primaryContainer,
                              borderRadius: BorderRadius.circular(10),
                            ),
                            child: Icon(
                              Icons.calculate_outlined,
                              color: theme.colorScheme.primary,
                              size: 22,
                            ),
                          ),
                          const SizedBox(width: AppSpacing.sm),
                          Expanded(
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                Row(
                                  children: [
                                    Text(
                                      'کۆی پسوڵەکان',
                                      style: AppTextStyles.bodyBold.copyWith(
                                        fontSize: 13,
                                      ),
                                    ),
                                    const SizedBox(width: 6),
                                    Container(
                                      padding: const EdgeInsets.symmetric(
                                        horizontal: 6,
                                        vertical: 1,
                                      ),
                                      decoration: BoxDecoration(
                                        color: AppColors.warning.withValues(alpha: 0.2),
                                        borderRadius: BorderRadius.circular(8),
                                      ),
                                      child: Text(
                                        '$totalDraftsCount پسوڵە',
                                        style: const TextStyle(
                                          fontSize: 11,
                                          fontWeight: FontWeight.bold,
                                          color: AppColors.warning,
                                        ),
                                      ),
                                    ),
                                  ],
                                ),
                                const SizedBox(height: 2),
                                Text(
                                  _formatCurrency(totalDraftsAmount),
                                  style: AppTextStyles.h3.copyWith(
                                    color: theme.colorScheme.primary,
                                    fontWeight: FontWeight.bold,
                                    fontSize: 16,
                                  ),
                                ),
                              ],
                            ),
                          ),
                          if (totalDraftsPaid > 0) ...[
                            Column(
                              crossAxisAlignment: CrossAxisAlignment.end,
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                Text(
                                  'کۆی دراوە:',
                                  style: AppTextStyles.caption.copyWith(fontSize: 11),
                                ),
                                const SizedBox(height: 2),
                                Text(
                                  _formatCurrency(totalDraftsPaid),
                                  style: AppTextStyles.bodyBold.copyWith(
                                    color: AppColors.success,
                                    fontSize: 13,
                                  ),
                                ),
                              ],
                            ),
                            const SizedBox(width: AppSpacing.md),
                          ],
                          if (totalDraftsRemaining > 0) ...[
                            Column(
                              crossAxisAlignment: CrossAxisAlignment.end,
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                Text(
                                  'کۆی قەرز:',
                                  style: AppTextStyles.caption.copyWith(fontSize: 11),
                                ),
                                const SizedBox(height: 2),
                                Text(
                                  _formatCurrency(totalDraftsRemaining),
                                  style: AppTextStyles.bodyBold.copyWith(
                                    color: AppColors.warning,
                                    fontSize: 13,
                                  ),
                                ),
                              ],
                            ),
                          ],
                        ],
                      ),
                    ),
                  ),
                ],
              );
            },
          ),
        ),
      ],
    );
  }

  Widget _buildDraftViewLowStockBanner({
    required List<ProductModel> lowStockProducts,
    required List<PurchaseOrderModel> existingDrafts,
    required List<dynamic> warehouses,
  }) {
    final theme = Theme.of(context);
    final activeCheckedCount = lowStockProducts
        .where((p) => _draftViewCheckedProductIds.contains(p.id))
        .length;

    List<ProductModel> filteredLowStock;
    if (_draftViewLowStockFilter == 'checked') {
      filteredLowStock = lowStockProducts
          .where((p) => _draftViewCheckedProductIds.contains(p.id))
          .toList();
    } else if (_draftViewLowStockFilter == 'unchecked') {
      filteredLowStock = lowStockProducts
          .where((p) => !_draftViewCheckedProductIds.contains(p.id))
          .toList();
    } else {
      filteredLowStock = lowStockProducts;
    }

    final checkedProducts = lowStockProducts
        .where((p) => _draftViewCheckedProductIds.contains(p.id))
        .toList();

    return LayoutBuilder(
      builder: (context, constraints) {
        final availableHeight = constraints.maxHeight;
        final lowStockMaxHeight = max(65.0, min(140.0, availableHeight * 0.25));

        return Container(
          margin: const EdgeInsets.symmetric(
            horizontal: AppSpacing.sm,
            vertical: 4,
          ),
          decoration: BoxDecoration(
            color: theme.colorScheme.surfaceContainerHighest.withValues(alpha: 0.5),
            borderRadius: BorderRadius.circular(12),
            border: Border.all(
              color: AppColors.warning.withValues(alpha: 0.35),
            ),
          ),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              InkWell(
                onTap: () {
                  _updatePurchaseViewState(() {
                    _isDraftViewLowStockExpanded = !_isDraftViewLowStockExpanded;
                  });
                },
                borderRadius: BorderRadius.circular(12),
                child: Padding(
                  padding: const EdgeInsets.symmetric(
                    horizontal: AppSpacing.md,
                    vertical: 8,
                  ),
                  child: Row(
                    children: [
                      const Icon(
                        Icons.warning_amber_rounded,
                        color: AppColors.warning,
                        size: 20,
                      ),
                      const SizedBox(width: AppSpacing.xs),
                      Expanded(
                        child: Text(
                          'تێبینی: ${lowStockProducts.length} کاڵا گەیشتوونەتە کەمترین بڕی ستۆک و پێویستن بۆ کڕین',
                          style: AppTextStyles.caption.copyWith(
                            fontWeight: FontWeight.bold,
                            color: theme.colorScheme.onSurface,
                          ),
                        ),
                      ),
                      Icon(
                        _isDraftViewLowStockExpanded
                            ? Icons.keyboard_arrow_up
                            : Icons.keyboard_arrow_down,
                        size: 20,
                      ),
                    ],
                  ),
                ),
              ),
              if (_isDraftViewLowStockExpanded) ...[
                const Divider(height: 1),
                Padding(
                  padding: const EdgeInsets.symmetric(
                    horizontal: AppSpacing.sm,
                    vertical: 4,
                  ),
                  child: SingleChildScrollView(
                    scrollDirection: Axis.horizontal,
                    child: Row(
                      children: [
                        ChoiceChip(
                          label: Text(
                            'هەموو (${lowStockProducts.length})',
                            style: const TextStyle(fontSize: 11),
                          ),
                          selected: _draftViewLowStockFilter == 'all',
                          onSelected: (_) => _updatePurchaseViewState(
                            () => _draftViewLowStockFilter = 'all',
                          ),
                        ),
                        const SizedBox(width: 4),
                        ChoiceChip(
                          label: Text(
                            'چێککراو ($activeCheckedCount)',
                            style: const TextStyle(fontSize: 11),
                          ),
                          selected: _draftViewLowStockFilter == 'checked',
                          onSelected: (_) => _updatePurchaseViewState(
                            () => _draftViewLowStockFilter = 'checked',
                          ),
                        ),
                        const SizedBox(width: 4),
                        ChoiceChip(
                          label: Text(
                            'چێکنەکراو (${lowStockProducts.length - activeCheckedCount})',
                            style: const TextStyle(fontSize: 11),
                          ),
                          selected: _draftViewLowStockFilter == 'unchecked',
                          onSelected: (_) => _updatePurchaseViewState(
                            () => _draftViewLowStockFilter = 'unchecked',
                          ),
                        ),
                        if (activeCheckedCount > 0) ...[
                          const SizedBox(width: 8),
                          ElevatedButton.icon(
                            style: ElevatedButton.styleFrom(
                              backgroundColor: AppColors.primary,
                              foregroundColor: Colors.white,
                              visualDensity: VisualDensity.compact,
                              padding: const EdgeInsets.symmetric(
                                horizontal: 10,
                                vertical: 4,
                              ),
                            ),
                            icon: const Icon(Icons.playlist_add_check_rounded, size: 16),
                            label: Text(
                              'خستنە نێو پسوڵەی کڕین ($activeCheckedCount)',
                              style: const TextStyle(fontSize: 12),
                            ),
                            onPressed: () => _showMoveProductsToPODialog(
                              context: context,
                              selectedProducts: checkedProducts,
                              existingDrafts: existingDrafts,
                              warehouses: warehouses,
                            ),
                          ),
                        ],
                      ],
                    ),
                  ),
                ),
                ConstrainedBox(
                  constraints: BoxConstraints(maxHeight: lowStockMaxHeight),
                  child: filteredLowStock.isEmpty
                      ? Padding(
                          padding: const EdgeInsets.symmetric(vertical: 8),
                          child: Center(
                            child: Text(
                              'هیچ کاڵایەک لەم فلتەرەدا نییە',
                              style: AppTextStyles.caption,
                            ),
                          ),
                        )
                      : ListView.separated(
                          shrinkWrap: true,
                          padding: const EdgeInsets.symmetric(
                            horizontal: AppSpacing.sm,
                            vertical: 2,
                          ),
                          itemCount: filteredLowStock.length,
                          separatorBuilder: (context, index) =>
                              const Divider(height: 1),
                          itemBuilder: (context, index) {
                            final prod = filteredLowStock[index];
                            final isChecked =
                                _draftViewCheckedProductIds.contains(prod.id);
                            final unitStr = prod.unit?.trim().isNotEmpty == true
                                ? prod.unit!
                                : 'دانە';

                            return Row(
                              children: [
                                Checkbox(
                                  value: isChecked,
                                  visualDensity: VisualDensity.compact,
                                  onChanged: (val) {
                                    _updatePurchaseViewState(() {
                                      if (val == true) {
                                        _draftViewCheckedProductIds.add(prod.id);
                                      } else {
                                        _draftViewCheckedProductIds.remove(prod.id);
                                      }
                                    });
                                  },
                                ),
                                Expanded(
                                  child: Column(
                                    crossAxisAlignment: CrossAxisAlignment.start,
                                    mainAxisSize: MainAxisSize.min,
                                    children: [
                                      Text(
                                        prod.name,
                                        style: AppTextStyles.caption.copyWith(
                                          fontWeight: FontWeight.bold,
                                        ),
                                        overflow: TextOverflow.ellipsis,
                                      ),
                                      Text(
                                        'مابوو: ${prod.totalStock} $unitStr • کەمترین: ${prod.minStockLevel}',
                                        style: AppTextStyles.caption.copyWith(
                                          fontSize: 10,
                                          color: AppColors.danger,
                                        ),
                                      ),
                                    ],
                                  ),
                                ),
                                IconButton(
                                  icon: const Icon(
                                    Icons.playlist_add_rounded,
                                    color: AppColors.primary,
                                    size: 20,
                                  ),
                                  tooltip: 'خستنە نێو پسوڵەی کڕین',
                                  onPressed: () => _showMoveProductsToPODialog(
                                    context: context,
                                    selectedProducts: [prod],
                                    existingDrafts: existingDrafts,
                                    warehouses: warehouses,
                                  ),
                                ),
                              ],
                            );
                          },
                        ),
                ),
              ],
            ],
          ),
        );
      },
    );
  }

  Future<void> _showMoveProductsToPODialog({
    required BuildContext context,
    required List<ProductModel> selectedProducts,
    required List<PurchaseOrderModel> existingDrafts,
    required List<dynamic> warehouses,
  }) async {
    if (selectedProducts.isEmpty) return;

    final theme = Theme.of(context);
    final isDark = theme.brightness == Brightness.dark;

    showDialog(
      context: context,
      builder: (dialogCtx) {
        return Dialog(
          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
          child: Container(
            constraints: const BoxConstraints(maxWidth: 480, maxHeight: 580),
            padding: const EdgeInsets.all(AppSpacing.md),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Row(
                  children: [
                    IconButton(
                      icon: const Icon(Icons.close),
                      tooltip: 'داخستن',
                      onPressed: () => Navigator.of(dialogCtx).pop(),
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        'خستنە نێو پسوڵەی کڕین',
                        style: AppTextStyles.h3.copyWith(fontWeight: FontWeight.bold),
                        textAlign: TextAlign.right,
                      ),
                    ),
                  ],
                ),
                const Divider(),
                const SizedBox(height: AppSpacing.xs),
                Text(
                  'دیاری بکە بەمەبەستی گوستنەوە یان زیادکردنی ${selectedProducts.length} کاڵا بۆ پسوڵەیەک:',
                  style: AppTextStyles.caption.copyWith(color: theme.colorScheme.onSurfaceVariant),
                  textAlign: TextAlign.right,
                ),
                const SizedBox(height: AppSpacing.md),
                Expanded(
                  child: ListView(
                    children: [
                      InkWell(
                        onTap: () async {
                          Navigator.of(dialogCtx).pop();
                          await _createPOFromLowStockProducts(selectedProducts, warehouses);
                        },
                        borderRadius: BorderRadius.circular(12),
                        child: Container(
                          padding: const EdgeInsets.all(AppSpacing.md),
                          decoration: BoxDecoration(
                            color: (isDark ? AppColors.primaryDark : AppColors.primary).withValues(alpha: 0.1),
                            borderRadius: BorderRadius.circular(12),
                            border: Border.all(
                              color: (isDark ? AppColors.primaryDark : AppColors.primary).withValues(alpha: 0.4),
                            ),
                          ),
                          child: Row(
                            children: [
                              Container(
                                padding: const EdgeInsets.all(8),
                                decoration: BoxDecoration(
                                  color: isDark ? AppColors.primaryDark : AppColors.primary,
                                  shape: BoxShape.circle,
                                ),
                                child: const Icon(Icons.add_shopping_cart_rounded, color: Colors.white, size: 20),
                              ),
                              const SizedBox(width: AppSpacing.sm),
                              Expanded(
                                child: Column(
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  children: [
                                    Text(
                                      'دروستکردنی پسوڵەی کڕینی نوێ',
                                      style: AppTextStyles.bodyBold.copyWith(
                                        color: isDark ? AppColors.primaryDark : AppColors.primary,
                                      ),
                                    ),
                                    const SizedBox(height: 2),
                                    Text(
                                      'پسوڵەیەکی نوێی چاوەڕوانی تەئکید بۆ ئەم کاڵایانە دروست بکە',
                                      style: AppTextStyles.caption,
                                    ),
                                  ],
                                ),
                              ),
                              const Icon(Icons.arrow_forward_ios_rounded, size: 14),
                            ],
                          ),
                        ),
                      ),
                      if (existingDrafts.isNotEmpty) ...[
                        const SizedBox(height: AppSpacing.md),
                        Text(
                          'یاخود زیادی بکە بۆ پسوڵەیەکی هەبووی چاوەڕوانی تەئکید:',
                          style: AppTextStyles.caption.copyWith(fontWeight: FontWeight.bold),
                          textAlign: TextAlign.right,
                        ),
                        const SizedBox(height: AppSpacing.xs),
                        ...existingDrafts.map((draft) {
                          return Padding(
                            padding: const EdgeInsets.only(bottom: AppSpacing.xs),
                            child: InkWell(
                              onTap: () async {
                                Navigator.of(dialogCtx).pop();
                                await _addProductsToExistingDraft(draft, selectedProducts);
                              },
                              borderRadius: BorderRadius.circular(12),
                              child: Container(
                                padding: const EdgeInsets.all(AppSpacing.sm),
                                decoration: BoxDecoration(
                                  color: theme.colorScheme.surfaceContainerHighest.withValues(alpha: 0.5),
                                  borderRadius: BorderRadius.circular(12),
                                  border: Border.all(
                                    color: theme.colorScheme.outlineVariant.withValues(alpha: 0.5),
                                  ),
                                ),
                                child: Row(
                                  children: [
                                    const Icon(Icons.receipt_long_outlined, color: AppColors.primary),
                                    const SizedBox(width: AppSpacing.sm),
                                    Expanded(
                                      child: Column(
                                        crossAxisAlignment: CrossAxisAlignment.start,
                                        children: [
                                          Text(
                                            draft.supplierName.isNotEmpty ? draft.supplierName : 'بێ دابینکەر',
                                            style: AppTextStyles.bodyBold,
                                          ),
                                          Text(
                                            '${draft.itemsCount} کاڵا',
                                            style: AppTextStyles.caption,
                                          ),
                                        ],
                                      ),
                                    ),
                                    Text(
                                      Formatters.currency(draft.totalAmount),
                                      style: AppTextStyles.caption.copyWith(fontWeight: FontWeight.bold),
                                    ),
                                    const SizedBox(width: 8),
                                    const Icon(Icons.add_circle_outline, color: AppColors.primary, size: 20),
                                  ],
                                ),
                              ),
                            ),
                          );
                        }),
                      ],
                    ],
                  ),
                ),
              ],
            ),
          ),
        );
      },
    );
  }

  Future<void> _createPOFromLowStockProducts(
    List<ProductModel> products,
    List<dynamic> warehouses,
  ) async {
    try {
      final warehouseId = _resolveWarehouseId(List<WarehouseModel>.from(warehouses.whereType<WarehouseModel>()));
      final supplierIds = products.map((p) => p.supplierId).where((id) => id != null && id > 0).toSet();
      final supplierId = supplierIds.length == 1 ? supplierIds.first : null;

      final items = products.map((p) {
        final qty = (p.minStockLevel > p.totalStock && p.minStockLevel > 0)
            ? (p.minStockLevel - p.totalStock)
            : 1;
        return {
          'product_id': p.id,
          'quantity': qty > 0 ? qty : 1,
          'unit_cost': p.costPrice > 0 ? p.costPrice : 0,
        };
      }).toList();

      final newOrder = await ref.read(purchaseActionsProvider).createPurchaseOrder(
        supplierId: supplierId,
        warehouseId: warehouseId,
        items: items,
        autoReceive: false,
        notes: null,
        refreshRelatedProviders: true,
      );

      setState(() {
        _draftViewCheckedProductIds.removeAll(products.map((p) => p.id));
      });
      _refreshPurchaseOrders();

      if (mounted) {
        AppSnackbar.show(
          context,
          message: 'پسوڵەی نوێ #${newOrder.orderNumber} بەسەرکەوتوویی بۆ ${products.length} کاڵا دروستکرا',
          type: SnackbarType.success,
        );
      }
    } catch (e) {
      if (mounted) {
        AppSnackbar.show(
          context,
          message: 'کێشە لە دروستکردنی پسوڵە: $e',
          type: SnackbarType.error,
        );
      }
    }
  }

  Future<void> _addProductsToExistingDraft(
    PurchaseOrderModel draftOrder,
    List<ProductModel> products,
  ) async {
    try {
      final existingItems = draftOrder.items.map((it) {
        return {
          'product_id': it.productId,
          'quantity': it.quantity,
          'unit_cost': it.unitCost,
        };
      }).toList();

      final existingMap = <int, Map<String, dynamic>>{};
      for (final it in existingItems) {
        existingMap[it['product_id'] as int] = it;
      }

      for (final prod in products) {
        final neededQty = (prod.minStockLevel > prod.totalStock && prod.minStockLevel > 0)
            ? (prod.minStockLevel - prod.totalStock)
            : 1;
        final qtyToAdd = neededQty > 0 ? neededQty : 1;
        final unitCost = prod.costPrice > 0 ? prod.costPrice : 0;

        if (existingMap.containsKey(prod.id)) {
          existingMap[prod.id]!['quantity'] =
              (existingMap[prod.id]!['quantity'] as num) + qtyToAdd;
        } else {
          final newItem = {
            'product_id': prod.id,
            'quantity': qtyToAdd,
            'unit_cost': unitCost,
          };
          existingItems.add(newItem);
          existingMap[prod.id] = newItem;
        }
      }

      await ref.read(purchaseActionsProvider).updatePurchaseOrder(
        orderId: draftOrder.id,
        supplierId: draftOrder.supplierId > 0 ? draftOrder.supplierId : null,
        warehouseId: draftOrder.warehouseId,
        items: existingItems,
        autoReceive: false,
        refreshRelatedProviders: true,
      );

      setState(() {
        _draftViewCheckedProductIds.removeAll(products.map((p) => p.id));
      });
      _refreshPurchaseOrders();

      if (mounted) {
        AppSnackbar.show(
          context,
          message: '${products.length} کاڵا بەسەرکەوتوویی خسترانە نێو پسوڵەی #${draftOrder.orderNumber}',
          type: SnackbarType.success,
        );
      }
    } catch (e) {
      if (mounted) {
        AppSnackbar.show(
          context,
          message: 'کێشە لە نوێکردنەوەی پسوڵە: $e',
          type: SnackbarType.error,
        );
      }
    }
  }

  Widget _buildPurchaseOrdersTab(BuildContext context) {
    final posAsync = ref.watch(purchaseOrdersProvider);
    final theme = Theme.of(context);

    return posAsync.when(
      loading: () => const Center(child: CircularProgressIndicator()),
      error: (err, stack) => Center(
        child: SingleChildScrollView(
          physics: const AlwaysScrollableScrollPhysics(),
          padding: const EdgeInsets.all(AppSpacing.lg),
          child: Column(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              Icon(
                Icons.error_outline,
                size: 64,
                color: theme.colorScheme.error,
              ),
              const SizedBox(height: AppSpacing.md),
              const Text('کێشەیەک لە بارکردنی پسوڵەکان دروستبوو'),
              const SizedBox(height: AppSpacing.sm),
              Text(
                err.toString().replaceAll('Exception: ', ''),
                style: AppTextStyles.caption,
                textAlign: TextAlign.center,
              ),
              const SizedBox(height: AppSpacing.lg),
              ElevatedButton.icon(
                onPressed: _refreshPurchaseOrders,
                icon: const Icon(Icons.refresh),
                label: const Text('دووبارە هەوڵبدەرەوە'),
              ),
            ],
          ),
        ),
      ),
      data: (orders) {
        final visibleOrders = _mergePurchaseOrderOverrides(orders);
        if (visibleOrders.isEmpty) {
          return RefreshIndicator(
            onRefresh: () async => _refreshPurchaseOrders(),
            child: SingleChildScrollView(
              physics: const AlwaysScrollableScrollPhysics(),
              child: Container(
                height: MediaQuery.of(context).size.height * 0.6,
                alignment: Alignment.center,
                padding: const EdgeInsets.all(AppSpacing.lg),
                child: Column(
                  mainAxisAlignment: MainAxisAlignment.center,
                  children: [
                    Icon(
                      Icons.receipt_long_outlined,
                      size: 80,
                      color: Colors.grey.shade400,
                    ),
                    const SizedBox(height: AppSpacing.md),
                    Text(
                      'هیچ پسوڵەیەکی کڕین تۆمار نەکراوە',
                      style: AppTextStyles.bodyBold.copyWith(
                        color: Colors.grey.shade600,
                      ),
                    ),
                  ],
                ),
              ),
            ),
          );
        }

        return RefreshIndicator(
          onRefresh: () async => _refreshPurchaseOrders(),
          child: ListView.separated(
            padding: const EdgeInsets.all(AppSpacing.screenHorizontal),
            itemCount: visibleOrders.length,
            separatorBuilder: (context, index) =>
                const SizedBox(height: AppSpacing.sm),
            itemBuilder: (context, index) {
              final order = visibleOrders[index];
              final status = order.status.toUpperCase();
              final isDraft = status == 'DRAFT';
              final isConfirmed = status == 'CONFIRMED';
              final isReceived = status == 'RECEIVED';
              final isCancelled = status == 'CANCELLED';

              String badgeLabel = 'ڕەشنووس';
              StatusBadgeType badgeType = StatusBadgeType.warning;
              if (isConfirmed) {
                badgeLabel = 'پەسەندکراوە';
                badgeType = StatusBadgeType.info;
              } else if (isReceived) {
                badgeLabel = 'وەرگیراوە';
                badgeType = StatusBadgeType.success;
              } else if (isCancelled) {
                badgeLabel = 'هەڵوەشاوە';
                badgeType = StatusBadgeType.danger;
              }

              return AppCard(
                onTap: isDraft
                    ? () {
                        final allProducts = ref.read(productsListProvider).valueOrNull ?? [];
                        _switchDraftOrder(order.id, visibleOrders, allProducts);
                        _tabController.animateTo(0);
                      }
                    : (isConfirmed ? () => _receivePO(order) : null),
                onLongPress: isDraft
                    ? () => _deletePurchaseDraft(order)
                    : null,
                child: ListTile(
                  contentPadding: EdgeInsets.zero,
                  leading: CircleAvatar(
                    backgroundColor: isReceived
                        ? AppColors.success.withValues(alpha: 0.1)
                        : (isConfirmed
                            ? theme.colorScheme.primaryContainer
                            : theme.colorScheme.surfaceContainerHighest),
                    child: Icon(
                      AppIcons.order,
                      color: isReceived
                          ? AppColors.success
                          : theme.colorScheme.primary,
                    ),
                  ),
                  title: Text(
                    'پسوڵەی کڕین #${order.orderNumber}',
                    style: AppTextStyles.bodyBold,
                  ),
                  subtitle: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        '${order.supplierName} • ${order.itemsCount} کاڵا • کۆ: ${_formatCurrency(order.totalAmount)}'
                        '${order.paidAmount > 0 ? " • دراوە: ${_formatCurrency(order.paidAmount)}" : ""}'
                        '${order.remainingDebt > 0 ? " • ماوە (قەرز): ${_formatCurrency(order.remainingDebt)}" : ""}',
                        style: AppTextStyles.caption,
                      ),
                      Align(
                        alignment: Alignment.centerRight,
                        child: TextButton.icon(
                          style: TextButton.styleFrom(
                            visualDensity: VisualDensity.compact,
                            padding: EdgeInsets.zero,
                          ),
                          onPressed: () => ReceiptPrintService.show(
                            context,
                            ReceiptData.fromPurchaseOrder(
                              order,
                              employee: ref.read(authProvider).user,
                            ),
                          ),
                          icon: const Icon(Icons.image_outlined, size: 16),
                          label: const Text('وێنەی پسوڵە'),
                        ),
                      ),
                    ],
                  ),
                  trailing: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      StatusBadge(
                        label: badgeLabel,
                        type: badgeType,
                      ),
                      if (isDraft) ...[
                        IconButton(
                          icon: const Icon(Icons.edit_note, color: AppColors.primary),
                          tooltip: 'کردنەوە و دەستکاریکردن لە بەشی کڕین',
                          onPressed: () {
                            final allProducts = ref.read(productsListProvider).valueOrNull ?? [];
                            _switchDraftOrder(order.id, orders, allProducts);
                            _tabController.animateTo(0);
                          },
                        ),
                        IconButton(
                          icon: const Icon(Icons.check_circle_outline, color: AppColors.success),
                          tooltip: 'پەسەندکردن و وەرگرتنی پسوڵە',
                          onPressed: () => _confirmPO(order),
                        ),
                      ],
                      if (isConfirmed)
                        IconButton(
                          icon: const Icon(Icons.download_done, color: AppColors.success),
                          tooltip: 'وەرگرتن',
                          onPressed: () => _receivePO(order),
                        ),
                      if (isDraft || isConfirmed)
                        IconButton(
                          icon: const Icon(Icons.cancel_outlined, color: AppColors.danger),
                          tooltip: 'هەڵوەشاندنەوە',
                          onPressed: () => _cancelPO(order),
                        ),
                    ],
                  ),
                ),
              );
            },
          ),
        );
      },
    );
  }

  Widget _buildSuppliersTab(BuildContext context) {
    final suppliersAsync = ref.watch(suppliersListProvider);

    return RefreshIndicator(
      onRefresh: () async => ref.invalidate(suppliersListProvider),
      child: suppliersAsync.when(
        data: (suppliers) {
          if (suppliers.isEmpty) {
            return LayoutBuilder(
              builder: (context, constraints) => SingleChildScrollView(
                physics: const AlwaysScrollableScrollPhysics(),
                child: ConstrainedBox(
                  constraints: BoxConstraints(minHeight: constraints.maxHeight),
                  child: Center(
                    child: Column(
                      mainAxisAlignment: MainAxisAlignment.center,
                      children: [
                        Icon(
                          Icons.store_outlined,
                          size: 64,
                          color: Theme.of(context).colorScheme.outline,
                        ),
                        const SizedBox(height: AppSpacing.md),
                        const Text(
                          'هیچ کۆمپانیایەک نییە',
                          style: AppTextStyles.bodyBold,
                        ),
                        const SizedBox(height: AppSpacing.sm),
                        TextButton.icon(
                          onPressed: () => _showAddSupplierDialog(context),
                          icon: const Icon(Icons.add),
                          label: const Text('زیادکردنی کۆمپانیا'),
                        ),
                      ],
                    ),
                  ),
                ),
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

          final bool isMobileOrTablet = screenWidth < AppBreakpoints.desktopMin;

          return GridView.builder(
            physics: const AlwaysScrollableScrollPhysics(),
            padding: const EdgeInsets.all(AppSpacing.screenHorizontal),
            itemCount: suppliers.length,
            gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
              crossAxisCount: crossAxisCount,
              crossAxisSpacing: AppSpacing.md,
              mainAxisSpacing: AppSpacing.sm,
              mainAxisExtent: isMobileOrTablet ? 124 : 82,
            ),
            itemBuilder: (context, index) =>
                _buildSupplierCard(
                  context,
                  suppliers[index],
                  isMobileOrTablet: isMobileOrTablet,
                ),
          );
        },
        loading: () => const Center(child: CircularProgressIndicator()),
        error: (error, stack) => LayoutBuilder(
          builder: (context, constraints) => SingleChildScrollView(
            physics: const AlwaysScrollableScrollPhysics(),
            child: ConstrainedBox(
              constraints: BoxConstraints(minHeight: constraints.maxHeight),
              child: Center(
                child: Padding(
                  padding: const EdgeInsets.all(AppSpacing.lg),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Text(
                        'شکست لە هێنانی زانیارییەکان: ${Formatters.cleanError(error)}',
                        style: const TextStyle(color: AppColors.danger),
                        textAlign: TextAlign.center,
                      ),
                      const SizedBox(height: AppSpacing.sm),
                      TextButton.icon(
                        onPressed: () => ref.invalidate(suppliersListProvider),
                        icon: const Icon(Icons.refresh),
                        label: const Text('دووبارە هەوڵبدەرەوە'),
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
  }

  String _formatCurrency(num amount) {
    return Formatters.currency(amount);
  }

  Widget _buildSupplierCard(
    BuildContext context,
    SupplierModel supplier, {
    bool isMobileOrTablet = false,
  }) {
    final theme = Theme.of(context);
    final bool hasDebt = supplier.debt > 0;
    final authState = ref.watch(authProvider);
    final user = authState.user;
    final canReconcile = user?.hasPermission('users.manage') ?? false;

    final String phoneText =
        (supplier.phone != null && supplier.phone!.trim().isNotEmpty)
            ? supplier.phone!.trim()
            : 'مۆبایل نییە';
    final String addressText =
        (supplier.address != null && supplier.address!.trim().isNotEmpty)
            ? supplier.address!.trim()
            : 'ناونیشان نییە';

    final bool isMobileOrTabletView = isMobileOrTablet ||
        (MediaQuery.of(context).size.width < AppBreakpoints.desktopMin);

    return AppCard(
      onTap: () => _showEditSupplierDialog(context, supplier),
      onLongPress: () => _deleteSupplier(supplier),
      padding: const EdgeInsets.symmetric(
        horizontal: 12.0,
        vertical: 8.0,
      ),
      child: Row(
        children: [
          Container(
            width: 48,
            height: 48,
            decoration: BoxDecoration(
              color: theme.colorScheme.primary.withValues(alpha: 0.1),
              borderRadius: BorderRadius.circular(14),
            ),
            child: Icon(
              Icons.storefront,
              color: theme.colorScheme.primary,
              size: 26,
            ),
          ),
          const SizedBox(width: AppSpacing.sm),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                Row(
                  children: [
                    Expanded(
                      child: Text(
                        supplier.name,
                        style: AppTextStyles.bodyBold.copyWith(fontSize: 14),
                        overflow: TextOverflow.ellipsis,
                        maxLines: 1,
                      ),
                    ),
                    if (canReconcile)
                      IconButton(
                        icon: const Icon(
                          Icons.account_balance_wallet_outlined,
                          size: 18,
                        ),
                        padding: EdgeInsets.zero,
                        constraints: const BoxConstraints(),
                        onPressed: () {
                          showDialog(
                            context: context,
                            barrierDismissible: false,
                            builder: (context) =>
                                SupplierReconciliationDialog(
                                    supplier: supplier),
                          );
                        },
                        tooltip: 'لێکترازانی دارایی',
                      ),
                  ],
                ),
                const SizedBox(height: 2),
                Text(
                  'کەسی پەیوەندی: ${supplier.contactPerson != null && supplier.contactPerson!.isNotEmpty ? supplier.contactPerson : '-'}',
                  style: AppTextStyles.caption.copyWith(
                    color: theme.colorScheme.onSurfaceVariant,
                    fontSize: 11,
                  ),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
                const SizedBox(height: 2),
                if (isMobileOrTabletView) ...[
                  Text(
                    phoneText,
                    style: AppTextStyles.caption.copyWith(
                      color: theme.colorScheme.onSurfaceVariant.withValues(
                        alpha: 0.8,
                      ),
                      fontSize: 11,
                    ),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                  const SizedBox(height: 2),
                  Text(
                    addressText,
                    style: AppTextStyles.caption.copyWith(
                      color: theme.colorScheme.onSurfaceVariant.withValues(
                        alpha: 0.8,
                      ),
                      fontSize: 11,
                    ),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                ] else ...[
                  Text(
                    '$phoneText • $addressText',
                    style: AppTextStyles.caption.copyWith(
                      color: theme.colorScheme.onSurfaceVariant.withValues(
                        alpha: 0.8,
                      ),
                      fontSize: 11,
                    ),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                ],
              ],
            ),
          ),
          const SizedBox(width: AppSpacing.sm),
          Column(
            crossAxisAlignment: CrossAxisAlignment.end,
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              Text(
                'کۆد: #${supplier.id}',
                style: AppTextStyles.caption.copyWith(
                  color: theme.colorScheme.onSurfaceVariant.withValues(
                    alpha: 0.7,
                  ),
                  fontSize: 11,
                ),
              ),
              const SizedBox(height: 4),
              Container(
                padding: const EdgeInsets.symmetric(
                  horizontal: 7,
                  vertical: 3,
                ),
                decoration: BoxDecoration(
                  color: hasDebt
                      ? AppColors.danger.withValues(alpha: 0.1)
                      : AppColors.success.withValues(alpha: 0.1),
                  borderRadius: BorderRadius.circular(16),
                ),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(
                      _formatCurrency(supplier.debt),
                      style: AppTextStyles.bodyBold.copyWith(
                        color: hasDebt ? AppColors.danger : AppColors.success,
                        fontSize: 11,
                      ),
                    ),
                    const SizedBox(width: 4),
                    Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 5,
                        vertical: 1.5,
                      ),
                      decoration: BoxDecoration(
                        color: hasDebt ? AppColors.danger : AppColors.success,
                        borderRadius: BorderRadius.circular(12),
                      ),
                      child: Text(
                        hasDebt ? 'قەرزدار' : 'پاکە',
                        style: const TextStyle(
                          color: Colors.white,
                          fontSize: 9,
                          fontWeight: FontWeight.bold,
                          fontFamily: 'KJino',
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }
}

class ReceivePODialog extends StatefulWidget {
  final PurchaseOrderModel order;
  final PurchaseActions actions;

  const ReceivePODialog({
    super.key,
    required this.order,
    required this.actions,
  });

  @override
  State<ReceivePODialog> createState() => _ReceivePODialogState();
}

class _ReceivePODialogState extends State<ReceivePODialog> {
  final Map<int, TextEditingController> _controllers = {};
  final _formKey = GlobalKey<FormState>();
  bool _isSubmitting = false;

  @override
  void initState() {
    super.initState();
    for (var item in widget.order.items) {
      final remaining = item.quantity - item.receivedQuantity;
      _controllers[item.id] = TextEditingController(text: remaining.toString());
    }
  }

  @override
  void dispose() {
    for (var controller in _controllers.values) {
      controller.dispose();
    }
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: Row(
        mainAxisAlignment: MainAxisAlignment.spaceBetween,
        children: [
          Expanded(
            child: Text(
              'وەرگرتنی پسوڵەی کڕین #${widget.order.orderNumber}',
              style: AppTextStyles.bodyBold,
              textAlign: TextAlign.right,
            ),
          ),
          IconButton(
            icon: const Icon(Icons.close),
            onPressed: _isSubmitting ? null : () => Navigator.pop(context),
            padding: EdgeInsets.zero,
            constraints: const BoxConstraints(),
          ),
        ],
      ),
      content: SizedBox(
        width: double.maxFinite,
        child: Form(
          key: _formKey,
          child: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(
                  'دەتوانیت بڕی وەرگیراو بۆ هەر کاڵایەک دەستکاری بکەیت بۆ وەرگرتنی بەشەکی، یان سەرجەمیان وەک خۆی وەرگریت.',
                  style: AppTextStyles.caption,
                  textDirection: TextDirection.rtl,
                ),
                const SizedBox(height: AppSpacing.md),
                ...widget.order.items.map((item) {
                  final remaining = item.quantity - item.receivedQuantity;
                  final controller = _controllers[item.id];
                  return Padding(
                    padding: const EdgeInsets.only(bottom: AppSpacing.md),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          item.productName,
                          style: AppTextStyles.bodyBold,
                          textDirection: TextDirection.rtl,
                        ),
                        const SizedBox(height: 4),
                        Row(
                          mainAxisAlignment: MainAxisAlignment.spaceBetween,
                          children: [
                            Text(
                              'سەرجەم: ${item.quantity} • وەرگیراو: ${item.receivedQuantity}',
                              style: AppTextStyles.caption,
                            ),
                            Text(
                              'مابووەوە: $remaining',
                              style: AppTextStyles.caption.copyWith(
                                color: remaining > 0 ? AppColors.warning : AppColors.success,
                              ),
                            ),
                          ],
                        ),
                        const SizedBox(height: 8),
                        AppTextField(
                          controller: controller,
                          keyboardType: const TextInputType.numberWithOptions(decimal: true),
                          labelText: 'بڕی وەرگیراوی ئەمجارە',
                          validator: (value) {
                            if (value == null || value.trim().isEmpty) {
                              return 'پێویستە بڕێک بنووسیت';
                            }
                            final qty = double.tryParse(value);
                            if (qty == null) {
                              return 'پێویستە ژمارەیەکی دروست بێت';
                            }
                            if (qty < 0) {
                              return 'ناتوانرێت بڕی کەمتر لە ٠ بێت';
                            }
                            if (qty > remaining) {
                              return 'ناتوانرێت لە بڕی مابووەوە ($remaining) زیاتر بێت';
                            }
                            return null;
                          },
                        ),
                        const Divider(height: AppSpacing.lg),
                      ],
                    ),
                  );
                }),
              ],
            ),
          ),
        ),
      ),
      actions: [
        ElevatedButton(
          onPressed: _isSubmitting ? null : _submitFullReceive,
          style: ElevatedButton.styleFrom(
            backgroundColor: AppColors.success.withValues(alpha: 0.1),
            foregroundColor: AppColors.success,
          ),
          child: const Text('وەرگرتنی تەواو'),
        ),
        ElevatedButton(
          onPressed: _isSubmitting ? null : _submitPartialReceive,
          child: const Text('وەرگرتنی دیاریکراو'),
        ),
      ],
    );
  }

  void _submitFullReceive() async {
    setState(() {
      _isSubmitting = true;
    });
    try {
      await widget.actions.receivePurchaseOrder(widget.order.id);
      if (mounted) {
        Navigator.pop(context, true);
      }
    } catch (e) {
      if (mounted) {
        AppSnackbar.show(
          context,
          message: e.toString().replaceAll('Exception: ', ''),
          type: SnackbarType.error,
        );
      }
    } finally {
      if (mounted) {
        setState(() {
          _isSubmitting = false;
        });
      }
    }
  }

  void _submitPartialReceive() async {
    if (!_formKey.currentState!.validate()) return;

    setState(() {
      _isSubmitting = true;
    });

    try {
      final List<Map<String, dynamic>> itemsPayload = [];
      for (var item in widget.order.items) {
        final controller = _controllers[item.id];
        final qty = double.parse(controller!.text);
        if (qty > 0) {
          itemsPayload.add({
            'item_id': item.id,
            'product_id': item.productId,
            'quantity': qty,
          });
        }
      }

      if (itemsPayload.isEmpty) {
        throw Exception('هیچ کاڵایەک هەڵنەبژێردراوە بۆ وەرگرتن (بڕی هەموویان ٠ یە).');
      }

      await widget.actions.receivePurchaseOrder(widget.order.id, items: itemsPayload);
      if (mounted) {
        Navigator.pop(context, true);
      }
    } catch (e) {
      if (mounted) {
        AppSnackbar.show(
          context,
          message: e.toString().replaceAll('Exception: ', ''),
          type: SnackbarType.error,
        );
      }
    } finally {
      if (mounted) {
        setState(() {
          _isSubmitting = false;
        });
      }
    }
  }
}
