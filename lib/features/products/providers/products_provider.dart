import 'dart:async';
import 'dart:convert';
import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../core/api_client.dart';
import '../../../core/sync/pusher_service.dart';
import '../../auth/providers/auth_provider.dart';
import '../models/product_model.dart';

class ProductsListNotifier
    extends StateNotifier<AsyncValue<List<ProductModel>>> {
  final ApiClient _api;
  final PusherService _pusher;
  final Ref _ref;
  final Map<int, Future<void>> _inFlightProductFetches = {};
  final Set<int> _pendingProductFetches = {};
  bool _isRefreshingProducts = false;
  bool _pendingRefreshProducts = false;
  late final void Function(Map<String, dynamic>) _onProductEvent;
  StreamSubscription<void>? _reconnectSub;

  ProductsListNotifier(this._api, this._pusher, this._ref)
      : super(const AsyncValue.loading()) {
    _onProductEvent = _handleRealtimeEvent;
    final user = _ref.read(authProvider).user;
    if (user != null) {
      fetchProducts();
      _subscribeToPusher();
    } else {
      state = const AsyncValue.data([]);
    }
  }

  void _subscribeToPusher() {
    _pusher.subscribeToChannel('private-products', _onProductEvent);
    _reconnectSub?.cancel();
    _reconnectSub = _pusher.onReconnected.listen((_) {
      unawaited(refreshProductsSilently());
    });
  }

  bool _shouldIncludeProductForUser(
    ProductModel product,
    List<ProductModel> currentList,
  ) {
    final user = _ref.read(authProvider).user;
    if (user == null) return false;

    if (user.isCustomer) {
      if (!product.isActive) return false;
      final allowedIds = user.customer?.allowedCategoryIds ?? const <int>[];
      return product.categoryId != null &&
          allowedIds.contains(product.categoryId);
    }

    if (user.isCashVanSalesman) {
      final vanWarehouseId = user.warehouseId;
      if (vanWarehouseId == null) return false;
      final hasVanStock = product.stocks.any(
        (s) =>
            s is Map &&
            int.tryParse(s['warehouse_id']?.toString() ?? '') == vanWarehouseId,
      );
      if (hasVanStock) return true;
      if (product.isParent) {
        return currentList.any((v) => v.parentId == product.id);
      }
      return false;
    }

    return true;
  }

  ProductModel _mergeProductPayload(
    ProductModel existing,
    Map<String, dynamic> pMap,
  ) {
    final hasParentIdKey = pMap.containsKey('parent_id');
    final parsedParentId = hasParentIdKey
        ? (pMap['parent_id'] != null
            ? int.tryParse(pMap['parent_id'].toString())
            : null)
        : existing.parentId;
    final hasVariantNameKey = pMap.containsKey('variant_name');
    final hasSkuKey = pMap.containsKey('sku');
    final hasCategoryIdKey = pMap.containsKey('category_id');
    final parsedCategoryId = hasCategoryIdKey
        ? (pMap['category_id'] != null
            ? int.tryParse(pMap['category_id'].toString())
            : null)
        : existing.categoryId;
    final hasSupplierIdKey = pMap.containsKey('supplier_id');
    final parsedSupplierId = hasSupplierIdKey
        ? (pMap['supplier_id'] != null
            ? int.tryParse(pMap['supplier_id'].toString())
            : null)
        : existing.supplierId;
    final hasCategoryKey = pMap.containsKey('category');
    final hasSupplierKey = pMap.containsKey('supplier');
    final hasUnitKey = pMap.containsKey('unit');
    final hasImagePathKey = pMap.containsKey('image_path');

    return existing.copyWith(
      parentId: parsedParentId,
      clearParentId: hasParentIdKey && parsedParentId == null,
      isParent: pMap['is_parent'] != null
          ? (pMap['is_parent'] == 1 || pMap['is_parent'] == true)
          : existing.isParent,
      name: pMap['name']?.toString() ?? existing.name,
      variantName: pMap['variant_name']?.toString(),
      clearVariantName: hasVariantNameKey && pMap['variant_name'] == null,
      sku: pMap['sku']?.toString(),
      clearSku: hasSkuKey && pMap['sku'] == null,
      barcode: pMap['barcode']?.toString() ?? existing.barcode,
      categoryId: parsedCategoryId,
      clearCategoryId: hasCategoryIdKey && parsedCategoryId == null,
      supplierId: parsedSupplierId,
      clearSupplierId: hasSupplierIdKey && parsedSupplierId == null,
      category: hasCategoryKey ? pMap['category'] : existing.category,
      clearCategory: hasCategoryKey && pMap['category'] == null,
      supplier: hasSupplierKey ? pMap['supplier'] : existing.supplier,
      clearSupplier: hasSupplierKey && pMap['supplier'] == null,
      unit: pMap['unit']?.toString(),
      clearUnit: hasUnitKey && pMap['unit'] == null,
      unitsPerCarton: pMap['units_per_carton'] != null
          ? (int.tryParse(pMap['units_per_carton'].toString()) ??
              existing.unitsPerCarton)
          : existing.unitsPerCarton,
      imagePath: pMap['image_path']?.toString(),
      clearImagePath: hasImagePathKey && pMap['image_path'] == null,
      useParentPrice: pMap['use_parent_price'] != null
          ? (pMap['use_parent_price'] == 1 || pMap['use_parent_price'] == true)
          : existing.useParentPrice,
      isActive: pMap['is_active'] != null
          ? (pMap['is_active'] == 1 || pMap['is_active'] == true)
          : existing.isActive,
      costPrice: pMap['cost_price'] != null
          ? (double.tryParse(pMap['cost_price'].toString()) ??
              existing.costPrice)
          : existing.costPrice,
      priceN1: pMap['price_n1'] != null
          ? (double.tryParse(pMap['price_n1'].toString()) ?? existing.priceN1)
          : existing.priceN1,
      priceN2: pMap['price_n2'] != null
          ? (double.tryParse(pMap['price_n2'].toString()) ?? existing.priceN2)
          : existing.priceN2,
      priceN3: pMap['price_n3'] != null
          ? (double.tryParse(pMap['price_n3'].toString()) ?? existing.priceN3)
          : existing.priceN3,
      stocks: pMap['stocks'] is List
          ? (pMap['stocks'] as List)
          : existing.stocks,
    );
  }

  void _handleRealtimeEvent(dynamic eventData) {
    if (eventData == null || !mounted) return;

    Map<String, dynamic> data;
    if (eventData is Map) {
      data = Map<String, dynamic>.from(eventData);
    } else if (eventData is String) {
      try {
        data = Map<String, dynamic>.from(jsonDecode(eventData));
      } catch (_) {
        return;
      }
    } else {
      return;
    }

    final eventType = data['event_type']?.toString();
    final productId = data['product_id'] != null
        ? int.tryParse(data['product_id'].toString())
        : null;

    if (productId == null) {
      refreshProductsSilently();
      return;
    }

    state.whenData((currentList) {
      if (eventType == 'delete') {
        removeProductLocally(productId);
        return;
      }

      // 1. Granular patch or insert if product payload is provided
      if (data['product'] is Map) {
        final pMap = Map<String, dynamic>.from(data['product'] as Map);
        final index = currentList.indexWhere((p) => p.id == productId);
        if (index != -1) {
          final existing = currentList[index];
          final updated = _mergeProductPayload(existing, pMap);
          if (!_shouldIncludeProductForUser(updated, currentList)) {
            removeProductLocally(productId);
            return;
          }
          if (_sameProductData(existing, updated)) {
            return;
          }
          final updatedList = List<ProductModel>.from(currentList);
          updatedList[index] = updated;
          state = AsyncValue.data(updatedList);
          return;
        }

        // Not currently in local list: insert if visible to this user
        final candidate = ProductModel.fromJson(pMap);
        if (_shouldIncludeProductForUser(candidate, currentList)) {
          state = AsyncValue.data([candidate, ...currentList]);
          if (candidate.parentId != null &&
              !currentList.any((p) => p.id == candidate.parentId)) {
            _fetchSingleProduct(candidate.parentId!);
          }
        }
        return;
      }

      // 2. Granular stocks update
      if (data['stocks'] is List) {
        final incomingStocks = data['stocks'] as List;
        final index = currentList.indexWhere((p) => p.id == productId);
        if (index != -1) {
          final existing = currentList[index];
          final updated = existing.copyWith(stocks: incomingStocks);
          if (_sameProductData(existing, updated)) {
            return;
          }
          final updatedList = List<ProductModel>.from(currentList);
          updatedList[index] = updated;
          state = AsyncValue.data(updatedList);
          return;
        }
        // Unknown product now has stock event (e.g. stock transferred to CashVan): fetch single product
        _fetchSingleProduct(productId);
        return;
      }

      // 3. Granular price update
      if (data['price_n1'] != null ||
          data['price_n2'] != null ||
          data['price_n3'] != null ||
          data['cost_price'] != null) {
        final index = currentList.indexWhere((p) => p.id == productId);
        if (index != -1) {
          final existing = currentList[index];
          final updated = existing.copyWith(
            costPrice: data['cost_price'] != null
                ? (double.tryParse(data['cost_price'].toString()) ??
                    existing.costPrice)
                : existing.costPrice,
            priceN1: data['price_n1'] != null
                ? (double.tryParse(data['price_n1'].toString()) ??
                    existing.priceN1)
                : existing.priceN1,
            priceN2: data['price_n2'] != null
                ? (double.tryParse(data['price_n2'].toString()) ??
                    existing.priceN2)
                : existing.priceN2,
            priceN3: data['price_n3'] != null
                ? (double.tryParse(data['price_n3'].toString()) ??
                    existing.priceN3)
                : existing.priceN3,
          );
          if (_sameProductData(existing, updated)) {
            return;
          }
          final updatedList = List<ProductModel>.from(currentList);
          updatedList[index] = updated;
          state = AsyncValue.data(updatedList);
          return;
        }
      }

      // 4. Targeted single product fetch without downloading the entire product catalog
      _fetchSingleProduct(productId);
    });
  }

  Future<void> _fetchSingleProduct(int productId) async {
    final existingFuture = _inFlightProductFetches[productId];
    if (existingFuture != null) {
      _pendingProductFetches.add(productId);
      await existingFuture;
      return;
    }

    Future<void> runFetchLoop() async {
      while (mounted) {
        _pendingProductFetches.remove(productId);
        try {
          final response = await _api.client.get(
            '/products/$productId',
            queryParameters: {'_t': DateTime.now().millisecondsSinceEpoch},
            options: Options(
              headers: {'Cache-Control': 'no-cache', 'Pragma': 'no-cache'},
            ),
          );
          if (!mounted) return;
          if (response.statusCode == 200 &&
              response.data is Map &&
              response.data['data'] is Map) {
            final singleProduct = ProductModel.fromJson(
              Map<String, dynamic>.from(response.data['data']),
            );
            final latestList = state.valueOrNull;
            if (latestList == null) return;

            final index = latestList.indexWhere((p) => p.id == productId);
            if (!_shouldIncludeProductForUser(singleProduct, latestList)) {
              if (index != -1) {
                removeProductLocally(productId);
              }
              return;
            }
            if (index == -1 || !_sameProductData(latestList[index], singleProduct)) {
              final updatedList = List<ProductModel>.from(latestList);
              if (index != -1) {
                updatedList[index] = singleProduct;
              } else {
                updatedList.insert(0, singleProduct);
              }
              state = AsyncValue.data(updatedList);

              if (singleProduct.parentId != null &&
                  !updatedList.any((p) => p.id == singleProduct.parentId)) {
                _fetchSingleProduct(singleProduct.parentId!);
              }
            }
          }
        } catch (_) {
          // Background single product patch error ignored to avoid disrupting UI
        }
        if (!mounted || !_pendingProductFetches.remove(productId)) {
          break;
        }
      }
    }

    final future = runFetchLoop();
    _inFlightProductFetches[productId] = future;
    try {
      await future;
    } finally {
      if (identical(_inFlightProductFetches[productId], future)) {
        _inFlightProductFetches.remove(productId);
      }
      _pendingProductFetches.remove(productId);
    }
  }

  Future<void> refreshSingleProduct(int productId) async {
    if (state.valueOrNull != null) {
      await _fetchSingleProduct(productId);
    }
  }

  Future<void> ensureLoaded() async {
    if (state.asData != null && !state.hasError) {
      return;
    }
    await fetchProducts();
  }

  void patchProductsFromOrderData(Map<String, dynamic> orderData) {
    state.whenData((currentList) {
      final items = orderData['items'];
      if (items is! List || items.isEmpty) return;

      bool anyUpdated = false;
      final updatedList = List<ProductModel>.from(currentList);

      for (final item in items) {
        if (item is Map) {
          final prodMap = item['product'];
          final pid = int.tryParse(
            (item['product_id'] ?? prodMap?['id'])?.toString() ?? '',
          );
          if (pid != null && prodMap is Map && prodMap['stocks'] is List) {
            final index = updatedList.indexWhere((p) => p.id == pid);
            if (index != -1) {
              final existing = updatedList[index];
              final patched = existing.copyWith(
                stocks: prodMap['stocks'] as List,
              );
              if (!_sameProductData(existing, patched)) {
                updatedList[index] = patched;
                anyUpdated = true;
              }
            }
          } else if (pid != null) {
            _fetchSingleProduct(pid);
          }
        }
      }

      if (anyUpdated) {
        state = AsyncValue.data(updatedList);
      }
    });
  }

  Future<void> fetchProducts() async {
    state = const AsyncValue.loading();
    try {
      final products = await _fetchProductsFromApi();
      if (mounted) state = AsyncValue.data(products);
    } catch (e, st) {
      if (!mounted) return;
      state = AsyncValue.error(_api.parseError(e), st);
    }
  }

  Future<void> refreshProductsSilently({bool rethrowOnError = false}) async {
    if (_isRefreshingProducts) {
      _pendingRefreshProducts = true;
      return;
    }
    _isRefreshingProducts = true;
    try {
      final freshProducts = await _fetchProductsFromApi();
      if (!mounted) return;

      final currentProducts = state.valueOrNull;
      if (currentProducts == null) {
        state = AsyncValue.data(freshProducts);
        return;
      }

      final currentById = {
        for (final product in currentProducts) product.id: product,
      };
      final updatedProducts = freshProducts.map((freshProduct) {
        final currentProduct = currentById[freshProduct.id];
        return currentProduct != null &&
                _sameProductData(currentProduct, freshProduct)
            ? currentProduct
            : freshProduct;
      }).toList();

      var hasChanges = currentProducts.length != updatedProducts.length;
      for (var index = 0;
          !hasChanges && index < currentProducts.length;
          index++) {
        hasChanges = !identical(currentProducts[index], updatedProducts[index]);
      }
      if (!hasChanges) {
        return;
      }

      state = AsyncValue.data(updatedProducts);
    } catch (e, st) {
      if (mounted) {
        debugPrint('Silent product refresh failed: $e\n$st');
      }
      if (rethrowOnError) rethrow;
    } finally {
      _isRefreshingProducts = false;
      if (_pendingRefreshProducts && mounted) {
        _pendingRefreshProducts = false;
        unawaited(refreshProductsSilently());
      }
    }
  }

  Future<List<ProductModel>> _fetchProductsFromApi() async {
    final response = await _api.client.get(
      '/products',
      queryParameters: {'_t': DateTime.now().millisecondsSinceEpoch},
      options: Options(
        headers: {'Cache-Control': 'no-cache', 'Pragma': 'no-cache'},
      ),
    );
    if (response.statusCode != 200) {
      throw Exception(
        _api.formatInvalidStatusError(response.statusCode, response.data),
      );
    }

    final resData = response.data;
    if (resData is! Map || resData['data'] is! List) {
      throw const FormatException(
        'داتای وەڵامدانەوەی سێرڤەر نادروستە (Malformed products response payload)',
      );
    }

    final List data = resData['data'] as List;
    return data.map((json) => ProductModel.fromJson(json)).toList();
  }

  bool _sameProductData(ProductModel current, ProductModel fresh) {
    return current.id == fresh.id &&
        current.parentId == fresh.parentId &&
        current.isParent == fresh.isParent &&
        current.name == fresh.name &&
        current.variantName == fresh.variantName &&
        current.sku == fresh.sku &&
        current.barcode == fresh.barcode &&
        current.categoryId == fresh.categoryId &&
        current.supplierId == fresh.supplierId &&
        _sameNestedData(current.category, fresh.category) &&
        _sameNestedData(current.supplier, fresh.supplier) &&
        current.unit == fresh.unit &&
        current.costPrice == fresh.costPrice &&
        current.priceN1 == fresh.priceN1 &&
        current.priceN2 == fresh.priceN2 &&
        current.priceN3 == fresh.priceN3 &&
        current.useParentPrice == fresh.useParentPrice &&
        current.unitsPerCarton == fresh.unitsPerCarton &&
        current.imagePath == fresh.imagePath &&
        current.isActive == fresh.isActive &&
        _sameNestedData(current.stocks, fresh.stocks);
  }

  bool _sameNestedData(Object? current, Object? fresh) {
    if (identical(current, fresh)) return true;
    if (current is List && fresh is List) {
      if (current.length != fresh.length) return false;
      for (var index = 0; index < current.length; index++) {
        if (!_sameNestedData(current[index], fresh[index])) return false;
      }
      return true;
    }
    if (current is Map && fresh is Map) {
      if (current.length != fresh.length) return false;
      for (final entry in current.entries) {
        if (!fresh.containsKey(entry.key) ||
            !_sameNestedData(entry.value, fresh[entry.key])) {
          return false;
        }
      }
      return true;
    }
    return current == fresh;
  }

  void patchProductStock(
      int productId, int warehouseId, num newQuantity, {num? reservedQuantity}) {
    state.whenData((currentList) {
      final index = currentList.indexWhere((p) => p.id == productId);
      if (index != -1) {
        final existing = currentList[index];
        final updatedStocks = List<Map<String, dynamic>>.from(
          existing.stocks.map((s) => Map<String, dynamic>.from(s as Map)),
        );
        final stockIndex =
            updatedStocks.indexWhere((s) => s['warehouse_id'] == warehouseId);
        if (stockIndex != -1) {
          updatedStocks[stockIndex]['quantity'] = newQuantity;
          if (reservedQuantity != null) {
            updatedStocks[stockIndex]['reserved_quantity'] = reservedQuantity;
          }
        } else {
          updatedStocks.add({
            'warehouse_id': warehouseId,
            'quantity': newQuantity,
            'reserved_quantity': reservedQuantity ?? 0,
          });
        }
        final updatedList = List<ProductModel>.from(currentList);
        updatedList[index] = existing.copyWith(stocks: updatedStocks);
        state = AsyncValue.data(updatedList);
      }
    });
  }

  void upsertProductsLocally(List<ProductModel> products) {
    if (products.isEmpty) return;
    final currentList = state.valueOrNull;
    if (currentList == null) {
      state = AsyncValue.data(products);
      return;
    }
    final updatedList = List<ProductModel>.from(currentList);
    for (final item in products) {
      final index = updatedList.indexWhere((p) => p.id == item.id);
      if (index != -1) {
        updatedList[index] = item;
      } else {
        updatedList.insert(0, item);
      }
    }
    state = AsyncValue.data(updatedList);
  }

  void addProductLocally(ProductModel newProduct) {
    upsertProductsLocally([newProduct]);
  }

  void removeProductLocally(int id) {
    final currentList = state.valueOrNull;
    if (currentList != null) {
      final updatedList = currentList
          .where((p) => p.id != id)
          .map(
            (p) => p.parentId == id
                ? p.copyWith(
                    clearParentId: true,
                    clearVariantName: true,
                    useParentPrice: true,
                  )
                : p,
          )
          .toList();
      state = AsyncValue.data(updatedList);
    }
  }

  void updateCategoryNameLocally(int categoryId, String newName) {
    state.whenData((currentList) {
      bool anyUpdated = false;
      final updatedList = currentList.map((p) {
        if (p.categoryId == categoryId) {
          anyUpdated = true;
          final updatedCategory = p.category is Map
              ? {
                  ...Map<String, dynamic>.from(p.category as Map),
                  'name': newName,
                }
              : {'id': categoryId, 'name': newName};
          return p.copyWith(category: updatedCategory);
        }
        return p;
      }).toList();

      if (anyUpdated) {
        state = AsyncValue.data(updatedList);
      }
    });
  }

  @override
  void dispose() {
    _reconnectSub?.cancel();
    _pusher.unsubscribeFromChannel('private-products', _onProductEvent);
    super.dispose();
  }
}

final productsListProvider = StateNotifierProvider<ProductsListNotifier,
    AsyncValue<List<ProductModel>>>((ref) {
  ref.watch(authProvider.select((state) => state.user?.id));
  final api = ref.watch(apiClientProvider);
  final pusher = ref.watch(pusherServiceProvider);
  return ProductsListNotifier(api, pusher, ref);
});

class ProductSearchNotifier extends StateNotifier<String> {
  ProductSearchNotifier() : super('');

  void search(String query) {
    state = query;
  }
}

final productSearchProvider =
    StateNotifierProvider<ProductSearchNotifier, String>((ref) {
  return ProductSearchNotifier();
});

enum StockFilterMode { all, lessThan, greaterThan }

class StockQuantityFilter {
  final StockFilterMode mode;
  final double? threshold;

  const StockQuantityFilter({
    this.mode = StockFilterMode.all,
    this.threshold,
  });

  bool get isActive => mode != StockFilterMode.all && threshold != null;
}

final selectedCategoryFilterProvider = StateProvider<int?>((ref) => null);
final productStatusFilterProvider = StateProvider<String>((ref) => 'all');
final productStockFilterProvider = StateProvider<StockQuantityFilter>(
  (ref) => const StockQuantityFilter(),
);

final filteredProductsProvider =
    Provider<AsyncValue<List<ProductModel>>>((ref) {
  final productsAsync = ref.watch(productsListProvider);
  final searchQuery = ref.watch(productSearchProvider).toLowerCase();
  final selectedCategory = ref.watch(selectedCategoryFilterProvider);
  final statusFilter = ref.watch(productStatusFilterProvider);
  final stockFilter = ref.watch(productStockFilterProvider);

  return productsAsync.whenData((products) {
    final Map<int, List<ProductModel>> variantsByParent = {};
    for (final p in products) {
      if (p.parentId != null) {
        variantsByParent.putIfAbsent(p.parentId!, () => []).add(p);
      }
    }

    return products.where((p) {
      if (p.isVariant) return false;
      final children = p.isParent ? (variantsByParent[p.id] ?? const []) : const <ProductModel>[];

      bool matchesSingleQuery(ProductModel item) {
        return item.name.toLowerCase().contains(searchQuery) ||
            (item.variantName != null && item.variantName!.toLowerCase().contains(searchQuery)) ||
            item.barcode.toLowerCase().contains(searchQuery) ||
            (item.sku != null && item.sku!.toLowerCase().contains(searchQuery));
      }

      final matchesQuery = searchQuery.isEmpty ||
          matchesSingleQuery(p) ||
          children.any(matchesSingleQuery);

      bool matchesCategory = true;
      if (selectedCategory != null) {
        if (selectedCategory == -1) {
          // "بێ جۆر" - Products without a category
          matchesCategory = p.categoryId == null;
        } else {
          matchesCategory = p.categoryId == selectedCategory;
        }
      }

      bool matchesStatus = true;
      if (statusFilter == 'no_image') {
        matchesStatus = p.imagePath == null || p.imagePath!.trim().isEmpty;
      } else if (statusFilter == 'missing_price') {
        if (p.isParent && children.isNotEmpty) {
          matchesStatus = children.any((c) =>
              c.costPrice <= 0 || c.priceN1 <= 0 || c.priceN2 <= 0 || c.priceN3 <= 0);
        } else {
          matchesStatus = p.costPrice <= 0 ||
              p.priceN1 <= 0 ||
              p.priceN2 <= 0 ||
              p.priceN3 <= 0;
        }
      } else if (statusFilter == 'no_supplier') {
        matchesStatus = p.supplierId == null;
      } else if (statusFilter == 'no_barcode') {
        if (p.isParent && children.isNotEmpty) {
          matchesStatus = children.any((c) => c.barcode.trim().isEmpty);
        } else {
          matchesStatus = p.barcode.trim().isEmpty;
        }
      } else if (statusFilter == 'no_unit') {
        matchesStatus = p.unit == null || p.unit!.trim().isEmpty;
      }

      bool matchesStock = true;
      final effectiveStock = p.isParent
          ? children.fold<double>(0.0, (sum, c) => sum + c.totalStock)
          : p.totalStock;
      if (stockFilter.mode == StockFilterMode.lessThan &&
          stockFilter.threshold != null) {
        matchesStock = effectiveStock < stockFilter.threshold!;
      } else if (stockFilter.mode == StockFilterMode.greaterThan &&
          stockFilter.threshold != null) {
        matchesStock = effectiveStock > stockFilter.threshold!;
      }

      return matchesQuery && matchesCategory && matchesStatus && matchesStock;
    }).toList();
  });
});

final productActionsProvider = Provider<ProductActions>((ref) {
  final api = ref.watch(apiClientProvider);
  return ProductActions(api, ref);
});

class ProductActions {
  final ApiClient api;
  final Ref ref;

  ProductActions(this.api, this.ref);

  Future<ProductModel> addProduct(Map<String, dynamic> data) async {
    try {
      final response = await api.client.post('/products', data: data);
      final rawData = response.data['data'] ?? response.data;
      final newProduct = ProductModel.fromJson(
        Map<String, dynamic>.from(rawData as Map),
      );
      final toUpsert = <ProductModel>[newProduct];
      if (response.data is Map && response.data['variants'] is List) {
        for (final v in response.data['variants'] as List) {
          if (v is Map) {
            toUpsert.add(ProductModel.fromJson(Map<String, dynamic>.from(v)));
          }
        }
      }
      ref.read(productsListProvider.notifier).upsertProductsLocally(toUpsert);
      return newProduct;
    } catch (e) {
      throw Exception(api.parseError(e));
    }
  }

  Future<ProductModel> updateProduct(int id, Map<String, dynamic> data) async {
    try {
      final response = await api.client.put('/products/$id', data: data);
      final rawData = response.data['data'] ?? response.data;
      final updatedProduct = ProductModel.fromJson(
        Map<String, dynamic>.from(rawData as Map),
      );
      final toUpsert = <ProductModel>[updatedProduct];
      if (response.data is Map) {
        if (response.data['variants'] is List) {
          for (final v in response.data['variants'] as List) {
            if (v is Map) {
              toUpsert.add(ProductModel.fromJson(Map<String, dynamic>.from(v)));
            }
          }
        }
        if (response.data['detached_variants'] is List) {
          for (final v in response.data['detached_variants'] as List) {
            if (v is Map) {
              toUpsert.add(ProductModel.fromJson(Map<String, dynamic>.from(v)));
            }
          }
        }
      }
      ref.read(productsListProvider.notifier).upsertProductsLocally(toUpsert);
      return updatedProduct;
    } catch (e) {
      throw Exception(api.parseError(e));
    }
  }

  Future<ProductModel> detachVariant(int id) async {
    try {
      final response = await api.client.post('/products/$id/detach-variant');
      final rawData = response.data['data'] ?? response.data;
      final detached = ProductModel.fromJson(
        Map<String, dynamic>.from(rawData as Map),
      );
      ref.read(productsListProvider.notifier).addProductLocally(detached);
      return detached;
    } catch (e) {
      throw Exception(api.parseError(e));
    }
  }

  Future<void> deleteProduct(int id) async {
    try {
      final response = await api.client.delete('/products/$id');
      final notifier = ref.read(productsListProvider.notifier);
      notifier.removeProductLocally(id);
      if (response.data is Map && response.data['detached_variants'] is List) {
        final detached = <ProductModel>[];
        for (final v in response.data['detached_variants'] as List) {
          if (v is Map) {
            detached.add(ProductModel.fromJson(Map<String, dynamic>.from(v)));
          }
        }
        if (detached.isNotEmpty) {
          notifier.upsertProductsLocally(detached);
        }
      }
    } catch (e) {
      throw Exception(api.parseError(e));
    }
  }

  Future<String> uploadProductImage({
    required Uint8List bytes,
    required String fileName,
    String? previousUrl,
  }) async {
    try {
      final fields = <String, dynamic>{
        'image': MultipartFile.fromBytes(
          bytes,
          filename: fileName.trim().isEmpty ? 'product.jpg' : fileName.trim(),
        ),
      };
      if (previousUrl != null && previousUrl.trim().isNotEmpty) {
        fields['previous_url'] = previousUrl.trim();
      }
      final formData = FormData.fromMap(fields);
      final response = await api.client.post(
        '/products/upload-image',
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

  Future<void> deleteUnusedProductImage(String url) async {
    final trimmed = url.trim();
    if (trimmed.isEmpty) return;
    try {
      await api.client.post(
        '/products/delete-image',
        data: {'url': trimmed},
      );
    } catch (_) {
      // Best-effort cleanup of abandoned temp upload
    }
  }
}
