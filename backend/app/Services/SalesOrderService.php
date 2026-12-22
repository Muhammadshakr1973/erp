<?php

namespace App\Services;

use App\Models\Customer;
use App\Models\Product;
use App\Models\SalesOrder;
use App\Models\Warehouse;
use App\Models\WarehouseStock;
use App\Models\StockTransaction;
use App\Models\PurchaseRequirement;
use App\Models\CustomerLedger;
use App\Models\SalesReturn;
use App\Models\SalesReturnItem;
use Illuminate\Support\Facades\DB;
use Illuminate\Support\Str;
use Illuminate\Validation\ValidationException;

class SalesOrderService
{
    private const STOCK_TYPE_UNPACKED = 'UNPACKED';

    protected array $validTransitions = [
        SalesOrder::STATUS_PACKING => [SalesOrder::STATUS_READY, SalesOrder::STATUS_CANCELLED],
        SalesOrder::STATUS_READY => [SalesOrder::STATUS_IN_DELIVERY, SalesOrder::STATUS_CANCELLED],
        SalesOrder::STATUS_IN_DELIVERY => [SalesOrder::STATUS_DELIVERED, SalesOrder::STATUS_READY, SalesOrder::STATUS_CANCELLED],
        SalesOrder::STATUS_DELIVERED => [],
        SalesOrder::STATUS_CANCELLED => [],
        // Legacy fallbacks for historical database records
        SalesOrder::STATUS_DRAFT => [SalesOrder::STATUS_PACKING, SalesOrder::STATUS_CANCELLED],
        SalesOrder::STATUS_CONFIRMED => [SalesOrder::STATUS_PACKING, SalesOrder::STATUS_READY, SalesOrder::STATUS_CANCELLED],
    ];
    /**
     * دروستکردنی پسوڵەی فرۆشتن بە شێوەی تۆکمە و سەلامەت
     */
    public function createOrder(array $data, $user): SalesOrder
    {
        // Check if there is a shared key indicating cooperative dual entry
        $sharedKey = $data['shared_key'] ?? null;
        if ($sharedKey) {
            $existingSharedOrder = SalesOrder::where('shared_key', $sharedKey)->first();
            if ($existingSharedOrder) {
                return $this->updateSharedOrder($existingSharedOrder, $data, $user);
            }
        }

        // If customer creates an order while they already have an active DRAFT order, update that draft instead
        if ($user && method_exists($user, 'isCustomer') && $user->isCustomer()) {
            $portalCustomerId = (int) ($user->customer?->id ?? -1);
            $existingDraft = SalesOrder::where('customer_id', $portalCustomerId)
                ->where('status', SalesOrder::STATUS_DRAFT)
                ->latest('id')
                ->first();
            if ($existingDraft) {
                $updated = $this->updateOrder($existingDraft, $data, $user);
                $updated->wasRecentlyCreated = false;
                return $updated;
            }
        }

        // ١. پاراستنی لایەنی یەکسانی (Idempotency) بۆ ڕێگری لە دروستکردنی پسوڵەی دووبارە بەهۆی دووجار کلیککردن
        // Bypass time-based heuristic if request has a true Idempotency-Key, as the middleware guarantees uniqueness
        $hasTrueIdempotency = request()->hasHeader('X-Idempotency-Key') || request()->hasHeader('Idempotency-Key');
        if (!$hasTrueIdempotency) {
            $existingOrder = $this->checkIdempotency($data['customer_id'], $data['warehouse_id'], $data['items']);
            if ($existingOrder) {
                return $existingOrder;
            }
        }

        $order = WarehouseStock::deferBroadcasts(function () use ($data, $user) {
            return AuditService::deferBroadcasts(function () use ($data, $user) {
                return DB::transaction(function () use ($data, $user) {
            // ٢. قفڵکردنی ڕیزی کڕیار بۆ ڕێگری لە گۆڕانکاری هاوکات
            $customer = $this->getCustomerForOrder($data['customer_id']);

            // ٣. دڵنیابوونەوە لەوەی کە کڕیارەکە بۆ ئەم مەندوبە دەستنیشان کراوە (Authorization & Assignment)
            $this->checkCustomerAssignment($customer, $user);

            if ($user && method_exists($user, 'isCashVan') && $user->isCashVan()) {
                $vanWarehouseId = $user->warehouse_id;
                if (!$vanWarehouseId) {
                    throw ValidationException::withMessages([
                        'warehouse' => 'هیچ کۆگایەکی ئۆتۆمبێل (کاشڤان) بۆ ئەم مەندوبە دیاری نەکراوە.'
                    ]);
                }
                $data['warehouse_id'] = $vanWarehouseId;
            }

            // ۴. دڵنیابوونەوە لەوەی کە کۆگاکە یەدەگ نییە (Reserve warehouse cannot be used for direct sales)
            $targetWarehouse = Warehouse::find($data['warehouse_id']);
            if (!$targetWarehouse) {
                throw ValidationException::withMessages([
                    'warehouse' => 'کۆگای دیاریکراو بوونی نییە.'
                ]);
            }
            if ($targetWarehouse->isReserve()) {
                throw ValidationException::withMessages([
                    'warehouse' => 'ناتوانرێت لە کۆگای یەدەگەوە فرۆش ئەنجام بدرێت. ئەم کۆگایە تەنها بۆ پڕکردنەوەی کۆگاکانی ترە.'
                ]);
            }
            $isCashVanDirectOrder = $user
                && method_exists($user, 'isCashVan')
                && $user->isCashVan()
                && $targetWarehouse->isVan();
            $isCustomerOrder = $user && method_exists($user, 'isCustomer') && $user->isCustomer();
            $allowedCategoryIds = $isCustomerOrder ? $customer->getNormalizedAllowedCategoryIds() : [];

            $itemsData = array_values($data['items'] ?? []);
            if ($isCustomerOrder && empty($itemsData)) {
                throw ValidationException::withMessages([
                    'items' => 'تکایە لایەنی کەم کاڵایەک هەڵبژێرە.'
                ]);
            }

            // دروستکردنی ژمارەی تایبەت بۆ پسوڵە بە پێی ساڵ و زنجیرە (YY-N وەک 26-1, 26-2)
            $orderNumber = SalesOrder::generateOrderNumber($data['order_date'] ?? now()->toDateString());

            // Customer orders start as DRAFT; cash-van goes straight to delivery; others enter packing.
            $initialStatus = $isCustomerOrder
                ? SalesOrder::STATUS_DRAFT
                : ($isCashVanDirectOrder ? SalesOrder::STATUS_IN_DELIVERY : SalesOrder::STATUS_PACKING);

            $order = SalesOrder::create([
                'order_number' => $orderNumber,
                'shared_key' => $data['shared_key'] ?? null,
                'version' => 1,
                'customer_id' => $customer->id,
                'salesman_id' => $user->id,
                'warehouse_id' => $data['warehouse_id'],
                'order_date' => now()->toDateString(),
                'status' => $initialStatus,
                'confirmed_at' => $isCustomerOrder ? null : now(),
                'notes' => $data['notes'] ?? null,
                'created_by' => $user->id,
                'subtotal' => 0,
                'permanent_discount_percent' => 0,
                'permanent_discount_amount' => 0,
                'discount_percent' => 0,
                'discount_amount' => 0,
                'discount_type' => 'PERCENT',
                'total_amount' => 0,
                'total_profit' => 0,
            ]);

            $subtotal = 0;
            $totalProfit = 0;

            // قفڵکردنی ڕیزی ستۆکی پەیوەندیدار بە ڕیزبەندی product_id بۆ پێشگرتن لە Deadlock
            $productsById = [];
            $lockedStocks = [];
            $sortedProductIds = collect($itemsData)
                ->pluck('product_id')
                ->map(fn ($id) => (int) $id)
                ->unique()
                ->sort()
                ->values();

            $productsById = $this->loadProductsOrFail($sortedProductIds->all());
            foreach ($sortedProductIds as $pid) {
                $product = $productsById[$pid];
                if ($product->is_parent) {
                    throw ValidationException::withMessages([
                        'items' => "کاڵای '{$product->name}' کاڵایەکی سەرەکی فرە-جۆرە؛ تکایە یەکێک لە جۆرەکانی هەڵبژێرە."
                    ]);
                }
                if ($isCustomerOrder && (!$product->is_active || !in_array((int) $product->category_id, $allowedCategoryIds, true))) {
                    throw ValidationException::withMessages([
                        'items' => "کاڵای '{$product->name}' لە کاتیگۆرییە ڕێگەپێدراوەکانی تۆدا نییە."
                    ]);
                }
            }
            $lockedStocks = $this->lockWarehouseStocks((int) $order->warehouse_id, $sortedProductIds->all());
            $specialPricesByProduct = $customer->specialPrices()
                ->whereIn('product_id', $sortedProductIds->all())
                ->get()
                ->keyBy('product_id');

            // پاشەکەوتکردنی کاڵاکان بە هەمان ڕیزبەندی نێردراو و کەمکردنەوەی ڕاستەوخۆ لە ستۆکی کۆگا
            foreach ($itemsData as $item) {
                $quantity = (float) $item['quantity'];
                if ($quantity <= 0) {
                    throw ValidationException::withMessages([
                        'items' => 'بڕی کاڵا دەبێت لە ٠ زیاتر بێت.'
                    ]);
                }

                $pid = (int) $item['product_id'];
                $product = $productsById[$pid];
                $warehouseStock = $lockedStocks[$pid];

                $availQty = (float) $warehouseStock->quantity;
                if ($availQty < $quantity) {
                    throw ValidationException::withMessages([
                        'items' => "بڕی پێویست لە ستۆکی کۆگا بەردەست نییە بۆ کاڵای '{$product->name}'. بەردەست لە کۆگا: {$availQty}، داواکراو: {$quantity}."
                    ]);
                }

                // دیاریکردنی نرخ بەپێی یاسای کڕیار (تایبەت پێشینەیە مەگەر بە دەست گۆڕدرابێت)
                $priceInfo = $this->determineItemPriceAndType($customer, $product, $data, $specialPricesByProduct);
                $unitPrice = $priceInfo['price'];
                $priceType = $priceInfo['price_type'];
                $costPrice = (int) $product->cost_price; // Snapshot نرخی کڕین

                $lineTotal = $unitPrice * $quantity;
                $profit = ($unitPrice - $costPrice) * $quantity;

                $orderItem = $order->items()->create([
                    'product_id' => $product->id,
                    'quantity' => $quantity,
                    'unit_price' => $unitPrice,
                    'cost_price' => $costPrice, // Snapshot
                    'price_type' => $priceType,
                    'discount_percent' => 0,
                    'discount_amount' => 0,
                    'line_total' => $lineTotal,
                    'total_price' => $lineTotal,
                    'profit' => $profit,
                    'is_packed' => $isCashVanDirectOrder,
                    'packed_at' => $isCashVanDirectOrder ? now() : null,
                    'packed_by' => $isCashVanDirectOrder ? $user->id : null,
                    'notes' => $item['notes'] ?? null,
                ]);

                // کەمکردنەوەی ڕاستەوخۆ لە ستۆک لە کاتی زیادکردنی کاڵا بۆ پسوڵە
                $warehouseStock->adjustStock(
                    -$quantity,
                    StockTransaction::TYPE_DELIVERY,
                    $user->id,
                    'sales_order_item',
                    $orderItem->id,
                    "فرۆشتنی کاڵا لە پسوڵەی #{$order->order_number}"
                );

                $subtotal += $lineTotal;
                $totalProfit += $profit;
            }

            // ١. داشکاندنی بەردەوامی کڕیار (Permanent Customer Discount)
            $permDiscountPercent = max(0, min(100, (float) ($customer->permanent_discount ?? 0)));
            $permDiscountAmount = 0;
            if ($permDiscountPercent > 0) {
                $permDiscountAmount = (int) round(($subtotal * $permDiscountPercent) / 100);
            }
            $amountAfterPermDiscount = max(0, $subtotal - $permDiscountAmount);

            // ٢. داشکاندنی تایبەت بەم پسوڵەیە (Invoice / Order Discount)
            $discountType = strtoupper($data['discount_type'] ?? 'PERCENT');
            $invoiceDiscountPercent = isset($data['discount_percent']) ? max(0, min(100, (float) $data['discount_percent'])) : 0.0;
            $invoiceDiscountAmount = 0;

            if ($discountType === 'FIXED' || (isset($data['discount_amount']) && (int)$data['discount_amount'] > 0 && $invoiceDiscountPercent == 0)) {
                $discountType = 'FIXED';
                $fixedAmount = (int) ($data['discount_amount'] ?? 0);
                $invoiceDiscountAmount = min($amountAfterPermDiscount, max(0, $fixedAmount));
            } elseif ($invoiceDiscountPercent > 0) {
                $discountType = 'PERCENT';
                $invoiceDiscountAmount = (int) round(($amountAfterPermDiscount * $invoiceDiscountPercent) / 100);
            }

            $totalAmount = max(0, $amountAfterPermDiscount - $invoiceDiscountAmount);
            $netTotalProfit = $totalProfit - $permDiscountAmount - $invoiceDiscountAmount;

            $order->update([
                'subtotal' => $subtotal,
                'permanent_discount_percent' => $permDiscountPercent,
                'permanent_discount_amount' => $permDiscountAmount,
                'discount_percent' => $invoiceDiscountPercent,
                'discount_amount' => $invoiceDiscountAmount,
                'discount_type' => $discountType,
                'total_amount' => $totalAmount,
                'total_profit' => $netTotalProfit,
            ]);

            $this->logActivity($order, null, $order->status, $user);

            // تۆمارکردنی کاڵای گەڕاوە لە هەمان پسوڵە ئەگەر هەبێت
            if (isset($data['returned_items'])) {
                $this->syncOrderReturns($order, $data['returned_items'], $user);
            }

            return $order;
                });
            });
        });

        // Notify new order created AFTER database commit if not DRAFT
        if ($order->status !== SalesOrder::STATUS_DRAFT) {
            $this->dispatchOrderNotification($order, $user);
        }

        try {
            event(new \App\Events\SalesOrderUpdated($order, 'create'));
        } catch (\Throwable $e) {
            \Illuminate\Support\Facades\Log::warning("Event broadcast failed for new order: " . $e->getMessage());
        }

        $order->wasRecentlyCreated = true;
        return $order;
    }

    public function updateOrder(SalesOrder $order, array $data, $user): SalesOrder
    {
        if ($order->shared_key || isset($data['shared_key']) || isset($data['version'])) {
            return $this->updateSharedOrder($order, $data, $user);
        }

        $order->loadMissing('warehouse');
        $isCashVanOrder = $user
            && method_exists($user, 'isCashVan')
            && $user->isCashVan()
            && method_exists($user, 'isSalesman')
            && $user->isSalesman()
            && $order->salesman_id === $user->id
            && $order->warehouse?->isVan();

        $isCustomerOrder = $user && method_exists($user, 'isCustomer') && $user->isCustomer();
        if ($isCustomerOrder) {
            if ((int) $order->customer_id !== (int) ($user->customer?->id ?? -1)) {
                throw ValidationException::withMessages([
                    'customer_id' => 'تۆ ڕێگەپێدراو نیت بۆ دەستکاریکردنی ئەم پسوڵەیە.'
                ]);
            }
            if ($order->status !== SalesOrder::STATUS_DRAFT) {
                throw ValidationException::withMessages([
                    'status' => 'تەنها پسوڵەی کاتی (DRAFT) دەتوانرێت لەلایەن کڕیارەوە دەستکاری بکرێت.'
                ]);
            }
        }

        if (!in_array($order->status, [SalesOrder::STATUS_PACKING, SalesOrder::STATUS_DRAFT, SalesOrder::STATUS_CONFIRMED])
            && !($isCashVanOrder && $order->status === SalesOrder::STATUS_IN_DELIVERY)) {
            throw ValidationException::withMessages([
                'status' => 'تەنها پسوڵەی PACKING دەتوانرێت دەستکاری بکرێت.'
            ]);
        }

        $previousItemCount = 0;
        $newItemCount = 0;

        $updatedOrder = WarehouseStock::deferBroadcasts(function () use ($order, $data, $user, $isCashVanOrder, $isCustomerOrder, &$previousItemCount, &$newItemCount) {
            return AuditService::deferBroadcasts(function () use ($order, $data, $user, $isCashVanOrder, $isCustomerOrder, &$previousItemCount, &$newItemCount) {
                return DB::transaction(function () use ($order, $data, $user, $isCashVanOrder, $isCustomerOrder, &$previousItemCount, &$newItemCount) {
                    $customerId = $data['customer_id'] ?? $order->customer_id;
                    $customer = $this->getCustomerForOrder($customerId);

                    $this->checkCustomerAssignment($customer, $user);
                    $allowedCategoryIds = $isCustomerOrder ? $customer->getNormalizedAllowedCategoryIds() : [];
                    $targetWarehouseId = (int) ($data['warehouse_id'] ?? $order->warehouse_id);

                    $syncResult = $this->syncOrderItemsAndStock(
                        $order,
                        $customer,
                        $targetWarehouseId,
                        $data,
                        $user,
                        $isCashVanOrder,
                        $isCustomerOrder,
                        $allowedCategoryIds,
                        "گەڕاندنەوەی ستۆک بۆ دەستکاریکردنی پسوڵەی #{$order->order_number}",
                        "فرۆشتنی کاڵا لە دەستکاریکردنی پسوڵەی #{$order->order_number}"
                    );
                    $previousItemCount = $syncResult['previous_item_count'];
                    $newItemCount = $syncResult['new_item_count'];
                    $subtotal = $syncResult['subtotal'];
                    $totalProfit = $syncResult['total_profit'];

                    // ١. داشکاندنی بەردەوامی کڕیار (Permanent Customer Discount)
                    $permDiscountPercent = max(0, min(100, (float) ($customer->permanent_discount ?? 0)));
                    $permDiscountAmount = 0;
                    if ($permDiscountPercent > 0) {
                        $permDiscountAmount = (int) round(($subtotal * $permDiscountPercent) / 100);
                    }
                    $amountAfterPermDiscount = max(0, $subtotal - $permDiscountAmount);

                    // ٢. داشکاندنی تایبەت بەم پسوڵەیە (Invoice / Order Discount)
                    $discountType = strtoupper($data['discount_type'] ?? ($order->discount_type ?? 'PERCENT'));
                    $invoiceDiscountPercent = isset($data['discount_percent']) ? max(0, min(100, (float) $data['discount_percent'])) : max(0, min(100, (float) $order->discount_percent));
                    $invoiceDiscountAmount = 0;

                    if ($discountType === 'FIXED' || (isset($data['discount_amount']) && (int)$data['discount_amount'] > 0 && $invoiceDiscountPercent == 0)) {
                        $discountType = 'FIXED';
                        $fixedAmount = isset($data['discount_amount']) ? (int)$data['discount_amount'] : (int)$order->discount_amount;
                        $invoiceDiscountAmount = min($amountAfterPermDiscount, max(0, $fixedAmount));
                    } elseif ($invoiceDiscountPercent > 0) {
                        $discountType = 'PERCENT';
                        $invoiceDiscountAmount = (int) round(($amountAfterPermDiscount * $invoiceDiscountPercent) / 100);
                    }

                    $totalAmount = max(0, $amountAfterPermDiscount - $invoiceDiscountAmount);
                    $netTotalProfit = $totalProfit - $permDiscountAmount - $invoiceDiscountAmount;

                    $order->update([
                        'customer_id' => $customer->id,
                        'notes' => $data['notes'] ?? $order->notes,
                        'warehouse_id' => $targetWarehouseId,
                        'subtotal' => $subtotal,
                        'permanent_discount_percent' => $permDiscountPercent,
                        'permanent_discount_amount' => $permDiscountAmount,
                        'discount_percent' => $invoiceDiscountPercent,
                        'discount_amount' => $invoiceDiscountAmount,
                        'discount_type' => $discountType,
                        'total_amount' => $totalAmount,
                        'total_profit' => $netTotalProfit,
                        'version' => ((int) ($order->version ?? 1)) + 1,
                    ]);

                    $requestedStatus = $data['status'] ?? $order->status;
                    if ($requestedStatus !== $order->status && !in_array($requestedStatus, [SalesOrder::STATUS_DRAFT, SalesOrder::STATUS_PACKING])) {
                        $order = $this->transitionTo($order, $requestedStatus, $user);
                    }

                    // تۆمارکردنی کاڵای گەڕاوە لە هەمان پسوڵە ئەگەر هەبێت
                    if (isset($data['returned_items'])) {
                        $this->syncOrderReturns($order, $data['returned_items'], $user);
                    }

                    return $order;
                });
            });
        });

        try {
            event(new \App\Events\SalesOrderUpdated($updatedOrder, 'update'));
        } catch (\Throwable $e) {
            \Illuminate\Support\Facades\Log::warning("Event broadcast failed for order update: " . $e->getMessage());
        }
        if ($updatedOrder->status !== SalesOrder::STATUS_DRAFT && $previousItemCount === 0 && $newItemCount > 0) {
            $this->dispatchOrderNotification($updatedOrder, $user);
        }

        return $updatedOrder;
    }

    /**
     * جێبەجێکردنی گواستنەوەی دۆخی پسوڵەکان بە شێوەی دەوڵەتی (State Machine)
     */
    public function transitionTo(SalesOrder $order, string $newStatus, $user, array $options = []): SalesOrder
    {
        $oldStatus = null;
        $updatedOrder = DB::transaction(function () use ($order, $newStatus, $user, $options, &$oldStatus) {
            // Lock order for update to prevent race conditions and concurrent transitions (Idempotency)
            $lockedOrder = SalesOrder::lockForUpdate()->findOrFail($order->id);
            $lockedOrder->loadMissing('warehouse');
            $currentStatus = $lockedOrder->status;
            $oldStatus = $currentStatus;

            if ($currentStatus === $newStatus) {
                return $lockedOrder;
            }

            $isCashVanDirectDelivery = $newStatus === SalesOrder::STATUS_DELIVERED
                && $currentStatus === SalesOrder::STATUS_IN_DELIVERY
                && $user
                && method_exists($user, 'isCashVan')
                && $user->isCashVan()
                && method_exists($user, 'isSalesman')
                && $user->isSalesman()
                && $lockedOrder->salesman_id === $user->id
                && $lockedOrder->warehouse?->isVan();

            // ١. دڵنیابوونەوە لەوەی کە گواستنەوەکە یاساییە بەپێی نەخشەی گواستنەوەی دۆخەکان
            if ((!isset($this->validTransitions[$currentStatus]) || !in_array($newStatus, $this->validTransitions[$currentStatus]))
                && !$isCashVanDirectDelivery) {
                throw ValidationException::withMessages([
                    'status' => "گواستنەوەی دۆخەکە نادروستە. ناتوانرێت لە دۆخی {$currentStatus} بگۆڕدرێت بۆ {$newStatus}."
                ]);
            }

            // ٢. سەپاندنی دەسەڵاتەکان و مۆڵەتەکان بەپێی دۆخی نوێ لەناو خودی سێرڤسەکەدا بۆ پاراستنی هێمنیی سیستەمەکە
            if (in_array($newStatus, [SalesOrder::STATUS_DRAFT, SalesOrder::STATUS_CONFIRMED, SalesOrder::STATUS_PACKING])) {
                if (!$user->hasPermission('orders.create') && !$user->hasPermission('stock.pack')) {
                    throw ValidationException::withMessages([
                        'status' => 'تۆ ڕێگەپێدراو نیت بۆ گۆڕینی دۆخی پسوڵە بۆ ' . $newStatus
                    ]);
                }
            } elseif ($newStatus === SalesOrder::STATUS_READY) {
                if (!$user->hasPermission('stock.pack')) {
                    throw ValidationException::withMessages([
                        'status' => 'تۆ ڕێگەپێدراو نیت بۆ گۆڕینی دۆخی پسوڵە بۆ ' . $newStatus
                    ]);
                }
            } elseif (in_array($newStatus, [SalesOrder::STATUS_IN_DELIVERY, SalesOrder::STATUS_DELIVERED])) {
                if ($isCashVanDirectDelivery) {
                    if (!$user->hasPermission('orders.create')) {
                        throw ValidationException::withMessages([
                            'status' => 'تۆ ڕێگەپێدراو نیت بۆ تەواوکردنی پسوڵەی کاشڤان.'
                        ]);
                    }
                } elseif (!$user->hasPermission('delivery.update')) {
                    throw ValidationException::withMessages([
                        'status' => 'تۆ ڕێگەپێدراو نیت بۆ گۆڕینی دۆخی پسوڵە بۆ ' . $newStatus
                    ]);
                }
            } elseif ($newStatus === SalesOrder::STATUS_CANCELLED) {
                $canCancel = $user->hasPermission('orders.create')
                    || ($user->hasPermission('stock.pack') && ($currentStatus === SalesOrder::STATUS_CONFIRMED || $currentStatus === SalesOrder::STATUS_PACKING || $currentStatus === SalesOrder::STATUS_READY))
                    || ($user->hasPermission('delivery.update') && $currentStatus === SalesOrder::STATUS_IN_DELIVERY)
                    || $user->isAdmin()
                    || $user->isOwner();

                if (!$canCancel) {
                    throw ValidationException::withMessages([
                        'status' => 'تۆ ڕێگەپێدراو نیت بۆ هەڵوەشاندنەوەی ئەم پسوڵەیە.'
                    ]);
                }

                // ڕێگری لە هەڵوەشاندنەوەی پسوڵەیەک کە کۆمسیۆنی چالاکی بۆ هەژمارکراوە
                $hasActiveCommission = \App\Models\SalesmanCommissionDetail::where('sales_order_id', $lockedOrder->id)
                    ->whereHas('commission', function ($q) {
                        $q->whereIn('status', [
                            \App\Models\SalesmanCommission::STATUS_CALCULATED,
                            \App\Models\SalesmanCommission::STATUS_APPROVED,
                            \App\Models\SalesmanCommission::STATUS_PAID,
                        ]);
                    })
                    ->exists();

                if ($hasActiveCommission) {
                    throw ValidationException::withMessages([
                        'status' => 'ناتوانرێت پسوڵە هەڵبوەشێنرێتەوە چونکە لە کۆمسیۆنێکی چالاکدا بەکارهاتووە. تکایە سەرەتا کۆمسیۆنەکە هەڵوەشێنەرەوە.',
                    ]);
                }
            }

            // ٣. ئەنجامدانی کردارە لۆجیکییە پەیوەندیدارەکان بە هەر دۆخێکەوە
            if ($isCashVanDirectDelivery) {
                $checkedItemIds = $options['checked_item_ids'] ?? null;
                $orderItemIds = $lockedOrder->items()->orderBy('id')->pluck('id')->map(fn ($id) => (int) $id)->all();
                $checkedItemIds = is_array($checkedItemIds)
                    ? array_map('intval', $checkedItemIds)
                    : [];
                sort($checkedItemIds);

                if (empty($orderItemIds) || $checkedItemIds !== $orderItemIds) {
                    throw ValidationException::withMessages([
                        'checked_item_ids' => 'پێویستە هەموو کاڵاکانی پسوڵەکە پشکنین بکرێن.'
                    ]);
                }

                if (!array_key_exists('discount_amount', $options)) {
                    throw ValidationException::withMessages([
                        'discount_amount' => 'بڕی داشکاندنی پسوڵە دیاری بکە.'
                    ]);
                }

                $lockedOrder->items()->update(['is_packed' => true]);
                $discountableAmount = max(0, (int) $lockedOrder->subtotal - (int) $lockedOrder->permanent_discount_amount);
                $invoiceDiscountAmount = min($discountableAmount, max(0, (int) $options['discount_amount']));
                $totalProfitBeforeInvoiceDiscount = (int) $lockedOrder->items()->sum('profit')
                    - (int) $lockedOrder->permanent_discount_amount;

                $lockedOrder->update([
                    'discount_type' => 'FIXED',
                    'discount_percent' => 0,
                    'discount_amount' => $invoiceDiscountAmount,
                    'total_amount' => max(0, $discountableAmount - $invoiceDiscountAmount),
                    'total_profit' => $totalProfitBeforeInvoiceDiscount - $invoiceDiscountAmount,
                ]);
            }

            switch ($newStatus) {
                case SalesOrder::STATUS_CONFIRMED:
                    $lockedOrder->confirmed_at = now();
                    break;

                case SalesOrder::STATUS_PACKING:
                    if ($oldStatus === SalesOrder::STATUS_DRAFT) {
                        if ($lockedOrder->items()->count() === 0) {
                            throw ValidationException::withMessages([
                                'items' => 'ناتوانرێت پسوڵەی بەتاڵ تەواو بکرێت، تکایە سەرەتا کاڵا زیاد بکە.'
                            ]);
                        }
                        $lockedOrder->confirmed_at = now();
                    }
                    break;

                case SalesOrder::STATUS_READY:
                    // If transitioning directly to READY, auto-mark all items as packed if none are already packed!
                    if (in_array($oldStatus, [SalesOrder::STATUS_CONFIRMED, SalesOrder::STATUS_PACKING])) {
                        $hasPacked = $lockedOrder->items()->where('is_packed', true)->exists();
                        if (!$hasPacked) {
                            $lockedOrder->items()->update(['is_packed' => true]);
                        }
                    }

                    // Count packed items
                    $packedCount = $lockedOrder->items()->where('is_packed', true)->count();
                    if ($packedCount === 0) {
                        throw ValidationException::withMessages(['status' => 'ناتوانرێت پسوڵە بە ئامادەکراو دابنرێت ئەگەر هیچ کاڵایەکی پاکەت نەکراوە.']);
                    }

                    // گەڕاندنەوەی ستۆکی ئەو کاڵایانەی پاکەت نەکراون (Partial packing) بۆ ناو ستۆکی کۆگا پێش سڕینەوەیان لە پسوڵە
                    $unpackedItems = $lockedOrder->items()->where('is_packed', false)->reorder('product_id', 'asc')->get();
                    foreach ($unpackedItems as $item) {
                        $warehouseStock = WarehouseStock::lockForUpdate()->where([
                            'warehouse_id' => $lockedOrder->warehouse_id,
                            'product_id' => $item->product_id
                        ])->first();

                        if ($warehouseStock) {
                            $warehouseStock->adjustStock(
                                (float) $item->quantity,
                                StockTransaction::TYPE_RETURN,
                                $user->id,
                                'sales_order_item',
                                $item->id,
                                "گەڕاندنەوەی کاڵای پاکەتنەکراو بۆ کۆگا لە پسوڵەی #{$lockedOrder->order_number}"
                            );
                        }
                        $item->delete();
                    }

                    // Recalculate order totals if any items were deleted
                    if ($unpackedItems->count() > 0) {
                        $remainingItems = $lockedOrder->items()->where('is_packed', true)->get();
                        $subtotal = 0;
                        $totalProfit = 0;
                        foreach ($remainingItems as $item) {
                            $subtotal += $item->line_total;
                            $totalProfit += $item->profit;
                        }

                        $permDiscountAmount = 0;
                        if ($lockedOrder->permanent_discount_percent > 0) {
                            $permDiscountAmount = (int) round(($subtotal * $lockedOrder->permanent_discount_percent) / 100);
                        }
                        $amountAfterPermDiscount = max(0, $subtotal - $permDiscountAmount);

                        $invoiceDiscountAmount = 0;
                        if ($lockedOrder->discount_type === 'FIXED') {
                            $invoiceDiscountAmount = min($amountAfterPermDiscount, (int) $lockedOrder->discount_amount);
                        } elseif ($lockedOrder->discount_percent > 0) {
                            $invoiceDiscountAmount = (int) round(($amountAfterPermDiscount * $lockedOrder->discount_percent) / 100);
                        }
                        $totalAmount = max(0, $amountAfterPermDiscount - $invoiceDiscountAmount);
                        $netTotalProfit = $totalProfit - $permDiscountAmount - $invoiceDiscountAmount;

                        $lockedOrder->update([
                            'subtotal' => $subtotal,
                            'permanent_discount_amount' => $permDiscountAmount,
                            'discount_amount' => $invoiceDiscountAmount,
                            'total_amount' => $totalAmount,
                            'total_profit' => $netTotalProfit,
                        ]);
                    }

                    $lockedOrder->ready_at = now();
                    break;

                case SalesOrder::STATUS_IN_DELIVERY:
                    break;

                case SalesOrder::STATUS_DELIVERED:
                    $this->postToCustomerLedger($lockedOrder, $user);
                    $lockedOrder->delivered_at = now();
                    // Delivery Synchronization
                    $this->syncDeliveryOnDelivery($lockedOrder);
                    break;

                case SalesOrder::STATUS_CANCELLED:
                    // گەڕاندنەوەی تەواوی ستۆکی کاڵاکان بۆ ناو کۆگا بەهۆی هەڵوەشاندنەوەی پسوڵە
                    $this->restoreStockForOrder($lockedOrder, $user, "گەڕاندنەوەی ستۆک بەهۆی هەڵوەشاندنەوەی پسوڵەی #{$lockedOrder->order_number}");

                    // Close any open purchase requirements linked to this cancelled order
                    PurchaseRequirement::where('sales_order_id', $lockedOrder->id)
                        ->where('status', 'OPEN')
                        ->update(['status' => 'CLOSED']);
                    // Delivery Synchronization
                    $this->syncDeliveryOnCancellation($lockedOrder);
                    break;

                default:
                    throw ValidationException::withMessages(['status' => 'دۆخێکی نەناسراو دیاریکراوە.']);
            }

            // ئەگەر پسوڵەکە لێرە ئەبدەیت کرا
            $lockedOrder->status = $newStatus;
            $lockedOrder->version = ((int) ($lockedOrder->version ?? 1)) + 1;
            $lockedOrder->save();

            // تۆمارکردنی مێژووی چالاکی بۆ سیستەم (Audit Logging)
            $this->logActivity($lockedOrder, $currentStatus, $newStatus, $user);

            return $lockedOrder;
        });

        if ($oldStatus !== $newStatus) {
            if ($oldStatus === SalesOrder::STATUS_DRAFT && $newStatus === SalesOrder::STATUS_PACKING) {
                try {
                    app(NotificationService::class)->notifyNewOrderCreated($updatedOrder, $user);
                } catch (\Throwable $e) {
                    \Illuminate\Support\Facades\Log::warning("Notification dispatch failed for submitted draft order: " . $e->getMessage());
                }
            } elseif ($newStatus === SalesOrder::STATUS_READY) {
                try {
                    app(NotificationService::class)->notifyOrderReadyForDelivery($updatedOrder, $user);
                } catch (\Throwable $e) {
                    \Illuminate\Support\Facades\Log::warning("Notification dispatch failed for ready order: " . $e->getMessage());
                }
            }
        }

        try {
            event(new \App\Events\SalesOrderUpdated($updatedOrder, 'status_change'));
            if ($newStatus === SalesOrder::STATUS_DELIVERED && $oldStatus !== $newStatus) {
                event(new \App\Events\CustomerAccountUpdated(null, 'balance_updated', $updatedOrder->customer_id));
            }
        } catch (\Throwable $e) {
            \Illuminate\Support\Facades\Log::warning("Event broadcast failed for order status change: " . $e->getMessage());
        }

        return $updatedOrder;
    }

    /**
     * گەڕاندنەوەی تەواوی ستۆکی کاڵاکانی پسوڵەیەک بۆ کۆگا لە کاتی دەستکاری، سڕینەوە، یان هەڵوەشاندنەوە
     */
    public function restoreStockForOrder(SalesOrder $order, $user, string $notes = ''): void
    {
        $items = $order->items()->reorder('product_id', 'asc')->get();
        $this->restoreStockForItems($order, $items, $user, $notes);
    }

    /**
     * Batched stock restoration for a collection of SalesOrderItem rows belonging to an order.
     */
    private function restoreStockForItems(SalesOrder $order, $items, $user, string $notes = '', ?array $preloadedStocks = null): void
    {
        if ($items->isEmpty()) {
            return;
        }

        $productIds = $items->pluck('product_id')->map(fn ($id) => (int) $id)->unique()->sort()->values()->all();
        $itemIds = $items->pluck('id')->map(fn ($id) => (int) $id)->unique()->values()->all();

        $deductedByItem = StockTransaction::where('warehouse_id', $order->warehouse_id)
            ->whereIn('product_id', $productIds)
            ->where('reference_type', 'sales_order_item')
            ->whereIn('reference_id', $itemIds)
            ->whereIn('type', [StockTransaction::TYPE_DELIVERY, StockTransaction::TYPE_SALE, StockTransaction::TYPE_PACKED, 'out'])
            ->selectRaw('reference_id, product_id, SUM(quantity_change) as total')
            ->groupBy('reference_id', 'product_id')
            ->get()
            ->mapWithKeys(fn ($row) => ["{$row->reference_id}:{$row->product_id}" => (float) $row->total]);

        $deductedByOrder = StockTransaction::where('warehouse_id', $order->warehouse_id)
            ->whereIn('product_id', $productIds)
            ->where('reference_type', 'sales_order')
            ->where('reference_id', $order->id)
            ->whereIn('type', [StockTransaction::TYPE_DELIVERY, StockTransaction::TYPE_SALE, StockTransaction::TYPE_PACKED, 'out'])
            ->selectRaw('product_id, SUM(quantity_change) as total')
            ->groupBy('product_id')
            ->pluck('total', 'product_id');

        $returnedByItem = StockTransaction::where('warehouse_id', $order->warehouse_id)
            ->whereIn('product_id', $productIds)
            ->where('reference_type', 'sales_order_item')
            ->whereIn('reference_id', $itemIds)
            ->whereIn('type', [StockTransaction::TYPE_RETURN, self::STOCK_TYPE_UNPACKED])
            ->selectRaw('reference_id, product_id, SUM(quantity_change) as total')
            ->groupBy('reference_id', 'product_id')
            ->get()
            ->mapWithKeys(fn ($row) => ["{$row->reference_id}:{$row->product_id}" => (float) $row->total]);

        $lockedStocks = $preloadedStocks ?? $this->lockWarehouseStocks((int) $order->warehouse_id, $productIds);

        foreach ($items as $item) {
            $pid = (int) $item->product_id;
            $key = "{$item->id}:{$pid}";
            $deductedSales = (float) ($deductedByItem[$key] ?? 0.0) + (float) ($deductedByOrder[$pid] ?? 0.0);
            $alreadyReturned = (float) ($returnedByItem[$key] ?? 0.0);

            $netDeducted = abs($deductedSales) - $alreadyReturned;
            $qtyToRestore = $netDeducted > 0 ? $netDeducted : ($deductedSales < 0 ? 0 : (float) $item->quantity);

            $warehouseStock = $lockedStocks[$pid] ?? WarehouseStock::lockForUpdate()->firstOrCreate(
                ['warehouse_id' => $order->warehouse_id, 'product_id' => $pid],
                ['quantity' => 0, 'reserved_quantity' => 0]
            );

            if ($qtyToRestore > 0) {
                $warehouseStock->adjustStock(
                    $qtyToRestore,
                    StockTransaction::TYPE_RETURN,
                    $user->id,
                    'sales_order_item',
                    $item->id,
                    $notes ?: "گەڕاندنەوەی ستۆکی پسوڵەی #{$order->order_number}"
                );
            }

            // ئازادکردنی هەر بڕێکی کۆنی حجزکراو ئەگەر هەبووبێت
            if ($warehouseStock->reserved_quantity > 0) {
                $warehouseStock->releaseStock(min((float) $item->quantity, (float) $warehouseStock->reserved_quantity), $user->id, 'sales_order', $order->id, 'Legacy reservation release');
            }
        }
    }

    /**
     * Batch-loads products by ID and fails with ModelNotFoundException if any are missing.
     *
     * @param  array<int, int>  $productIds
     * @return array<int, Product>
     */
    private function loadProductsOrFail(array $productIds): array
    {
        if (empty($productIds)) {
            return [];
        }

        $products = Product::whereIn('id', $productIds)->get()->keyBy('id');
        $result = [];
        foreach ($productIds as $pid) {
            if (!$products->has($pid)) {
                throw (new \Illuminate\Database\Eloquent\ModelNotFoundException())->setModel(Product::class, [$pid]);
            }
            $result[$pid] = $products->get($pid);
        }

        return $result;
    }

    /**
     * Locks WarehouseStock rows for the given warehouse and product IDs in ascending product_id order
     * to prevent deadlocks and minimize round-trip queries.
     *
     * @param  array<int, int>  $productIds
     * @return array<int, WarehouseStock>
     */
    private function lockWarehouseStocks(int $warehouseId, array $productIds): array
    {
        if (empty($productIds)) {
            return [];
        }

        sort($productIds);
        $locked = WarehouseStock::where('warehouse_id', $warehouseId)
            ->whereIn('product_id', $productIds)
            ->orderBy('product_id', 'asc')
            ->lockForUpdate()
            ->get()
            ->keyBy('product_id');

        $result = [];
        foreach ($productIds as $pid) {
            if ($locked->has($pid)) {
                $result[$pid] = $locked->get($pid);
            } else {
                $result[$pid] = WarehouseStock::lockForUpdate()->firstOrCreate(
                    ['warehouse_id' => $warehouseId, 'product_id' => $pid],
                    ['quantity' => 0, 'reserved_quantity' => 0]
                );
            }
        }

        return $result;
    }

    /**
     * Syncs order items and warehouse stock using delta updates when the warehouse is unchanged.
     * Unchanged items trigger zero stock adjustments, zero stock transactions, zero audit logs, and zero broadcasts.
     */
    private function syncOrderItemsAndStock(
        SalesOrder $order,
        Customer $customer,
        int $targetWarehouseId,
        array $data,
        $user,
        bool $isCashVanOrder,
        bool $isCustomerOrder,
        array $allowedCategoryIds,
        string $restoreNote,
        string $deductNote
    ): array {
        $existingItems = $order->items()->reorder('id', 'asc')->get();
        $previousItemCount = $existingItems->count();
        $rawItems = array_values($data['items'] ?? []);

        // Aggregate incoming items by product_id while preserving first-seen order
        $aggregatedItems = [];
        foreach ($rawItems as $item) {
            $quantity = (float) $item['quantity'];
            if ($quantity <= 0) {
                throw ValidationException::withMessages([
                    'items' => 'بڕی کاڵا دەبێت لە ٠ زیاتر بێت.'
                ]);
            }
            $pid = (int) $item['product_id'];
            if (!isset($aggregatedItems[$pid])) {
                $aggregatedItems[$pid] = [
                    'product_id' => $pid,
                    'quantity' => $quantity,
                    'notes' => $item['notes'] ?? null,
                ];
            } else {
                $aggregatedItems[$pid]['quantity'] += $quantity;
                if (array_key_exists('notes', $item) && $item['notes'] !== null && $item['notes'] !== '') {
                    $aggregatedItems[$pid]['notes'] = $item['notes'];
                }
            }
        }

        $incomingProductIds = array_keys($aggregatedItems);
        $sortedIncomingIds = $incomingProductIds;
        sort($sortedIncomingIds);

        $productsById = $this->loadProductsOrFail($sortedIncomingIds);
        foreach ($sortedIncomingIds as $pid) {
            $product = $productsById[$pid];
            if ($product->is_parent) {
                throw ValidationException::withMessages([
                    'items' => "کاڵای '{$product->name}' کاڵایەکی سەرەکی فرە-جۆرە؛ تکایە یەکێک لە جۆرەکانی هەڵبژێرە."
                ]);
            }
            if ($isCustomerOrder && (!$product->is_active || !in_array((int) $product->category_id, $allowedCategoryIds, true))) {
                throw ValidationException::withMessages([
                    'items' => "کاڵای '{$product->name}' لە کاتیگۆرییە ڕێگەپێدراوەکانی تۆدا نییە."
                ]);
            }
        }

        $specialPricesByProduct = empty($sortedIncomingIds)
            ? collect()
            : $customer->specialPrices()
                ->whereIn('product_id', $sortedIncomingIds)
                ->get()
                ->keyBy('product_id');

        $subtotal = 0;
        $totalProfit = 0;
        $warehouseChanged = (int) $order->warehouse_id !== $targetWarehouseId;

        if ($warehouseChanged) {
            $this->restoreStockForItems($order, $existingItems, $user, $restoreNote);
            $order->items()->forceDelete();
            $lockedStocks = $this->lockWarehouseStocks($targetWarehouseId, $sortedIncomingIds);

            foreach ($aggregatedItems as $pid => $item) {
                $quantity = (float) $item['quantity'];
                $product = $productsById[$pid];
                $warehouseStock = $lockedStocks[$pid];

                $availQty = (float) $warehouseStock->quantity;
                if ($availQty < $quantity) {
                    throw ValidationException::withMessages([
                        'items' => "بڕی پێویست لە ستۆکی کۆگا بەردەست نییە بۆ کاڵای '{$product->name}'. ستۆکی بەردەست: {$availQty}، داواکراو: {$quantity}."
                    ]);
                }

                $priceInfo = $this->determineItemPriceAndType($customer, $product, $data, $specialPricesByProduct);
                $unitPrice = $priceInfo['price'];
                $priceType = $priceInfo['price_type'];
                $costPrice = (int) $product->cost_price;

                $lineTotal = $unitPrice * $quantity;
                $profit = ($unitPrice - $costPrice) * $quantity;

                $orderItem = $order->items()->create([
                    'product_id' => $product->id,
                    'quantity' => $quantity,
                    'unit_price' => $unitPrice,
                    'cost_price' => $costPrice,
                    'price_type' => $priceType,
                    'discount_percent' => 0,
                    'discount_amount' => 0,
                    'line_total' => $lineTotal,
                    'total_price' => $lineTotal,
                    'profit' => $profit,
                    'is_packed' => $isCashVanOrder,
                    'packed_at' => $isCashVanOrder ? now() : null,
                    'packed_by' => $isCashVanOrder ? $user->id : null,
                    'notes' => $item['notes'],
                ]);

                $warehouseStock->adjustStock(
                    -$quantity,
                    StockTransaction::TYPE_DELIVERY,
                    $user->id,
                    'sales_order_item',
                    $orderItem->id,
                    $deductNote
                );

                $subtotal += $lineTotal;
                $totalProfit += $profit;
            }

            return [
                'previous_item_count' => $previousItemCount,
                'new_item_count' => count($aggregatedItems),
                'subtotal' => $subtotal,
                'total_profit' => $totalProfit,
            ];
        }

        // Same warehouse: lock union of existing + incoming product IDs in sorted order (deadlock-safe)
        $existingByProduct = $existingItems->groupBy('product_id');
        $allProductIds = array_values(array_unique(array_merge(
            $existingItems->pluck('product_id')->map(fn ($id) => (int) $id)->all(),
            $sortedIncomingIds
        )));
        sort($allProductIds);

        $lockedStocks = $this->lockWarehouseStocks($targetWarehouseId, $allProductIds);

        // 1. Restore & remove items no longer in the order
        $removedItems = $existingItems->filter(fn ($it) => !isset($aggregatedItems[(int) $it->product_id]))->values();
        if ($removedItems->isNotEmpty()) {
            $this->restoreStockForItems($order, $removedItems, $user, $restoreNote, $lockedStocks);
            $order->items()->whereIn('id', $removedItems->pluck('id')->all())->forceDelete();
        }

        // 2. Apply deltas for retained/updated items and create new items
        foreach ($aggregatedItems as $pid => $item) {
            $quantity = (float) $item['quantity'];
            $product = $productsById[$pid];
            $warehouseStock = $lockedStocks[$pid];
            $existingGroup = $existingByProduct->get($pid);

            $priceInfo = $this->determineItemPriceAndType($customer, $product, $data, $specialPricesByProduct);
            $unitPrice = $priceInfo['price'];
            $priceType = $priceInfo['price_type'];

            if ($existingGroup && $existingGroup->count() === 1) {
                $existingItem = $existingGroup->first();
                $oldQty = (float) $existingItem->quantity;
                $delta = $quantity - $oldQty;

                if ($delta > 1e-6) {
                    $availQty = (float) $warehouseStock->quantity;
                    if ($availQty < $delta) {
                        $totalAvail = $availQty + $oldQty;
                        throw ValidationException::withMessages([
                            'items' => "بڕی پێویست لە ستۆکی کۆگا بەردەست نییە بۆ کاڵای '{$product->name}'. ستۆکی بەردەست: {$totalAvail}، داواکراو: {$quantity}."
                        ]);
                    }
                    $warehouseStock->adjustStock(
                        -$delta,
                        StockTransaction::TYPE_DELIVERY,
                        $user->id,
                        'sales_order_item',
                        $existingItem->id,
                        $deductNote
                    );
                } elseif ($delta < -1e-6) {
                    $warehouseStock->adjustStock(
                        abs($delta),
                        StockTransaction::TYPE_RETURN,
                        $user->id,
                        'sales_order_item',
                        $existingItem->id,
                        $restoreNote
                    );
                }

                $costPrice = $existingItem->cost_price !== null ? (int) $existingItem->cost_price : (int) $product->cost_price;
                $lineTotal = (int) round($unitPrice * $quantity);
                $profit = (int) round(($unitPrice - $costPrice) * $quantity);
                $nextIsPacked = $isCashVanOrder ? true : (bool) $existingItem->is_packed;
                $nextNotes = $item['notes'];

                $hasChanges = abs($delta) > 1e-6
                    || (int) $existingItem->unit_price !== $unitPrice
                    || (int) $existingItem->cost_price !== $costPrice
                    || (string) $existingItem->price_type !== (string) $priceType
                    || (int) $existingItem->line_total !== $lineTotal
                    || (int) $existingItem->total_price !== $lineTotal
                    || (int) $existingItem->profit !== $profit
                    || (bool) $existingItem->is_packed !== $nextIsPacked
                    || ($existingItem->notes ?? null) !== $nextNotes;

                if ($hasChanges) {
                    $updateFields = [
                        'quantity' => $quantity,
                        'unit_price' => $unitPrice,
                        'cost_price' => $costPrice,
                        'price_type' => $priceType,
                        'line_total' => $lineTotal,
                        'total_price' => $lineTotal,
                        'profit' => $profit,
                        'is_packed' => $nextIsPacked,
                        'notes' => $nextNotes,
                    ];
                    if ($isCashVanOrder && !$existingItem->is_packed) {
                        $updateFields['packed_at'] = now();
                        $updateFields['packed_by'] = $user->id;
                    }
                    $existingItem->update($updateFields);
                }

                $subtotal += $lineTotal;
                $totalProfit += $profit;
                continue;
            }

            // Legacy duplicate rows for the same product_id: consolidate safely
            if ($existingGroup && $existingGroup->count() > 1) {
                $this->restoreStockForItems($order, $existingGroup, $user, $restoreNote, $lockedStocks);
                $order->items()->whereIn('id', $existingGroup->pluck('id')->all())->forceDelete();
                $warehouseStock->refresh();
            }

            $availQty = (float) $warehouseStock->quantity;
            if ($availQty < $quantity) {
                throw ValidationException::withMessages([
                    'items' => "بڕی پێویست لە ستۆکی کۆگا بەردەست نییە بۆ کاڵای '{$product->name}'. ستۆکی بەردەست: {$availQty}، داواکراو: {$quantity}."
                ]);
            }

            $costPrice = (int) $product->cost_price;
            $lineTotal = (int) round($unitPrice * $quantity);
            $profit = (int) round(($unitPrice - $costPrice) * $quantity);

            $orderItem = $order->items()->create([
                'product_id' => $product->id,
                'quantity' => $quantity,
                'unit_price' => $unitPrice,
                'cost_price' => $costPrice,
                'price_type' => $priceType,
                'discount_percent' => 0,
                'discount_amount' => 0,
                'line_total' => $lineTotal,
                'total_price' => $lineTotal,
                'profit' => $profit,
                'is_packed' => $isCashVanOrder,
                'packed_at' => $isCashVanOrder ? now() : null,
                'packed_by' => $isCashVanOrder ? $user->id : null,
                'notes' => $item['notes'],
            ]);

            $warehouseStock->adjustStock(
                -$quantity,
                StockTransaction::TYPE_DELIVERY,
                $user->id,
                'sales_order_item',
                $orderItem->id,
                $deductNote
            );

            $subtotal += $lineTotal;
            $totalProfit += $profit;
        }

        return [
            'previous_item_count' => $previousItemCount,
            'new_item_count' => count($aggregatedItems),
            'subtotal' => $subtotal,
            'total_profit' => $totalProfit,
        ];
    }

    public function setItemPacked(SalesOrder $order, \App\Models\SalesOrderItem $item, bool $packed, $user): void
    {
        if ($item->is_packed === $packed) {
            return;
        }

        $item->is_packed = $packed;
        $item->packed_at = $packed ? now() : null;
        $item->packed_by = $packed ? $user->id : null;
        $item->save();
    }

    private function reserveStock(SalesOrder $order, $user): void
    {
        // Reservation is deprecated and removed; stock is directly deducted on order item creation.
    }

    private function releaseStock(SalesOrder $order, $user): void
    {
        $this->restoreStockForOrder($order, $user, "گەڕاندنەوەی ستۆک بۆ پسوڵەی #{$order->order_number}");
    }

    private function finalizeStockSale(SalesOrder $order, $user): void
    {
        // Stock is already directly deducted at order creation.
    }

    private function ensurePackedStock(SalesOrder $order, \App\Models\SalesOrderItem $item, $user): void
    {
        // Stock is already directly deducted at order creation.
    }

    /**
     * تۆمارکردنی پسوڵەی فرۆشتن لە دەفتەری دارایی کڕیار (Customer Ledger)
     */
    private function postToCustomerLedger(SalesOrder $order, $user): void
    {
        $customer = Customer::lockForUpdate()->findOrFail($order->customer_id);

        $previousBalance = $customer->current_balance;
        $newBalance = $previousBalance + $order->total_amount;

        CustomerLedger::create([
            'customer_id' => $customer->id,
            'entry_type' => 'SALE',
            'type' => 'debit',
            'debit' => $order->total_amount,
            'credit' => 0,
            'amount' => $order->total_amount,
            'balance_before' => $previousBalance,
            'balance_after' => $newBalance,
            'reference_type' => 'sales_order',
            'reference_id' => $order->id,
            'description' => "پسوڵەی فرۆشتنی ژمارە {$order->order_number}",
            'created_by' => $user->id,
        ]);

        $customer->update(['current_balance' => $newBalance]);

        // پشکنینی کاڵای گەڕاوەی پەیوەست بەم پسوڵەیە ئەگەر هەبێت
        $salesReturn = $order->salesReturns()->whereIn('status', [SalesReturn::STATUS_COMPLETED, SalesReturn::STATUS_COMPLETED_LOWER])->first();
        if ($salesReturn && $salesReturn->total_return_amount > 0) {
            $retAmount = $salesReturn->total_return_amount;
            $balanceBeforeRet = $newBalance;
            $newBalance = $newBalance - $retAmount;

            CustomerLedger::create([
                'customer_id'    => $customer->id,
                'entry_type'     => 'RETURN',
                'type'           => 'credit',
                'debit'          => 0,
                'credit'         => $retAmount,
                'amount'         => $retAmount,
                'balance_before' => $balanceBeforeRet,
                'balance_after'  => $newBalance,
                'reference_type' => 'sales_return',
                'reference_id'   => $salesReturn->id,
                'description'    => "گەڕانەوەی کاڵا بۆ پسوڵەی فرۆشتنی ژمارە #{$order->order_number}",
                'created_by'     => $user->id,
            ]);

            $customer->update(['current_balance' => $newBalance]);

            // زیادکردنەوەی ستۆکی کاڵا گەڕاوەکان بۆ کۆگا
            foreach ($salesReturn->items as $retItem) {
                $warehouseStock = WarehouseStock::lockForUpdate()->where([
                    'warehouse_id' => $order->warehouse_id,
                    'product_id'   => $retItem->product_id
                ])->first();

                if (!$warehouseStock) {
                    $warehouseStock = WarehouseStock::create([
                        'warehouse_id'      => $order->warehouse_id,
                        'product_id'        => $retItem->product_id,
                        'quantity'          => 0,
                        'reserved_quantity' => 0,
                        'average_cost'      => $retItem->product?->cost_price ?? 0,
                    ]);
                    $warehouseStock = WarehouseStock::lockForUpdate()->find($warehouseStock->id);
                }

                $warehouseStock->adjustStock(
                    $retItem->quantity,
                    'RETURN',
                    $user->id,
                    'sales_return',
                    $salesReturn->id,
                    "گەڕانەوەی کاڵا بۆ پسوڵەی #{$order->order_number}"
                );
            }
        }
    }

    /**
     * هاوکاتکردنی کاڵا گەڕاوەکان لە هەمان پسوڵەدا
     */
    public function syncOrderReturns(SalesOrder $order, array $returnedItems, $user): void
    {
        $salesReturn = SalesReturn::where('sales_order_id', $order->id)->first();

        if (empty($returnedItems)) {
            if ($salesReturn) {
                $salesReturn->items()->delete();
                $salesReturn->delete();
            }
            return;
        }

        if (!$salesReturn) {
            $salesReturn = SalesReturn::create([
                'return_number'       => 'RET-' . strtoupper(Str::random(8)),
                'sales_order_id'      => $order->id,
                'customer_id'         => $order->customer_id,
                'reason'              => 'کاڵای گەڕاوە لەگەڵ پسوڵە',
                'status'              => SalesReturn::STATUS_COMPLETED,
                'total_return_amount' => 0,
                'created_by'          => $user->id,
            ]);
        } else {
            $salesReturn->update([
                'customer_id' => $order->customer_id,
            ]);
        }

        $existingItems = $salesReturn->items()->get()->keyBy('product_id');
        $keepProductIds = [];
        $totalReturnAmount = 0;

        foreach ($returnedItems as $retItem) {
            $productId = (int)$retItem['product_id'];
            $qty = (float)$retItem['quantity'];
            if ($qty <= 0) continue;

            $keepProductIds[] = $productId;
            $product = Product::find($productId);
            if (!$product || $product->is_parent) continue;

            if (isset($retItem['unit_price']) && (float)$retItem['unit_price'] > 0) {
                $unitPrice = (int)$retItem['unit_price'];
            } else {
                // هێنانی نرخ لە کۆتا پسوڵەی ئەم کڕیارە کە ئەم کاڵایەی تێدایە
                $lastOrderItem = SalesOrderItem::where('product_id', $productId)
                    ->whereHas('order', function ($q) use ($order) {
                        $q->where('customer_id', $order->customer_id)
                          ->where('id', '!=', $order->id)
                          ->where('status', '!=', SalesOrder::STATUS_CANCELLED);
                    })
                    ->latest('id')
                    ->first();

                if ($lastOrderItem && (int)$lastOrderItem->unit_price > 0) {
                    $unitPrice = (int)$lastOrderItem->unit_price;
                } else {
                    $unitPrice = (int)($product->selling_price ?: ($product->price_n2 ?: $product->cost_price));
                }
            }

            $itemTotal = $qty * $unitPrice;
            $totalReturnAmount += $itemTotal;

            if ($existingItems->has($productId)) {
                $existing = $existingItems->get($productId);
                $existing->update([
                    'quantity'   => $qty,
                    'unit_price' => $unitPrice,
                    'total'      => $itemTotal,
                    'reason'     => $retItem['reason'] ?? $existing->reason ?? 'کاڵای گەڕاوە لەگەڵ پسوڵە',
                ]);
            } else {
                SalesReturnItem::create([
                    'sales_return_id'     => $salesReturn->id,
                    'sales_order_item_id' => null,
                    'product_id'          => $productId,
                    'quantity'            => $qty,
                    'unit_price'          => $unitPrice,
                    'total'               => $itemTotal,
                    'reason'              => $retItem['reason'] ?? 'کاڵای گەڕاوە لەگەڵ پسوڵە',
                ]);
            }
        }

        // سڕینەوەی ئەو ئایتمانەی کە لابراون لە لیستەکە
        $salesReturn->items()->whereNotIn('product_id', $keepProductIds)->delete();

        $salesReturn->update([
            'total_return_amount' => $totalReturnAmount,
        ]);
    }

    /**
     * فلتەرکردنی پاراستنی یەکپارچەیی فرۆشتن (Idempotency Helper)
     */
    private function checkIdempotency(int $customerId, int $warehouseId, array $items): ?SalesOrder
    {
        $recentOrder = SalesOrder::where('customer_id', $customerId)
            ->where('warehouse_id', $warehouseId)
            ->where('created_at', '>=', now()->subSeconds(90))
            ->orderBy('id', 'desc')
            ->first();

        if ($recentOrder) {
            $existingItems = $recentOrder->items()->pluck('quantity', 'product_id')->toArray();
            $newItems = [];
            foreach ($items as $item) {
                $newItems[$item['product_id']] = $item['quantity'];
            }

            if ($existingItems === $newItems) {
                return $recentOrder;
            }
        }

        return null;
    }

    /**
     * دڵنیابوونەوە لە دەستنیشانکردنی کڕیار بۆ مەندوب
     */
    private function checkCustomerAssignment(Customer $customer, $user): void
    {
        if ($user && method_exists($user, 'isCustomer') && $user->isCustomer()) {
            if ((int) ($user->customer?->id ?? -1) === (int) $customer->id) {
                return;
            }
            throw ValidationException::withMessages([
                'customer_id' => 'ڕێگەپێدراو نییە. تەنها دەتوانیت بۆ هەژماری خۆت کڕین ئەنجام بدەیت.'
            ]);
        }

        if ($customer->id == 0) {
            return;
        }

        if ($user->isAdmin() || $user->isOwner()) {
            return;
        }

        // دیاریکردنی ڕاستەوخۆ
        $hasDirectAssignment = DB::table('customer_assignments')
            ->where('customer_id', $customer->id)
            ->where('salesman_id', $user->id)
            ->where('assigned_from', '<=', now()->toDateString())
            ->where(function ($q) {
                $q->whereNull('assigned_until')
                  ->orWhere('assigned_until', '>=', now()->toDateString());
            })
            ->exists();

        if ($hasDirectAssignment) {
            return;
        }

        // دیاریکردنی بەپێی گەڕەک (Route)
        $hasRouteAssignment = DB::table('route_salesmen')
            ->where('route_id', $customer->route_id)
            ->where('salesman_id', $user->id)
            ->where(function ($q) {
                $q->where('is_active', true)
                  ->orWhere('work_date', now()->toDateString());
            })
            ->exists();

        if ($hasRouteAssignment) {
            return;
        }

        throw ValidationException::withMessages([
            'customer_id' => 'ڕێگەپێدراو نییە. ئەم کڕیارە بۆ ئەم مەندوبە دەستنیشان نەکراوە.'
        ]);
    }

    /**
     * تۆمارکردنی دەفتەری مێژوویی کار چالاکییەکان (Audit activity log)
     */
    private function logActivity(SalesOrder $order, ?string $oldStatus, string $newStatus, $user): void
    {
        $description = $oldStatus 
            ? "دۆخی پسوڵەی فرۆشتن {$order->order_number} گۆڕدرا لە [{$oldStatus}] بۆ [{$newStatus}]"
            : "پسوڵەی فرۆشتنی نوێ {$order->order_number} دروستکرا بە دۆخی [{$newStatus}]";

        app(AuditService::class)->log([
            'action'      => 'STATUS_CHANGE',
            'entity_type' => 'SalesOrder',
            'entity_id'   => $order->id,
            'table_name'  => 'sales_orders',
            'old_values'  => [
                'status'       => $oldStatus,
                'order_number' => $order->order_number,
            ],
            'new_values'  => [
                'status'       => $newStatus,
                'order_number' => $order->order_number,
                'total_amount' => $order->total_amount,
            ],
            'description' => $description,
            'user'        => $user,
        ]);
    }

    /**
     * Synchronize delivery trip orders when sales order is delivered directly
     */
    private function syncDeliveryOnDelivery(SalesOrder $order): void
    {
        DB::table('delivery_trip_orders')
            ->where('sales_order_id', $order->id)
            ->where('status', 'PENDING')
            ->update([
                'status' => 'DELIVERED',
                'delivered_at' => now(),
                'received_amount' => $order->total_amount,
            ]);
    }

    /**
     * Synchronize delivery trip orders when sales order is cancelled
     */
    private function syncDeliveryOnCancellation(SalesOrder $order): void
    {
        DB::table('delivery_trip_orders')
            ->where('sales_order_id', $order->id)
            ->whereIn('status', ['PENDING', 'DELIVERED'])
            ->update([
                'status' => 'FAILED',
                'failed_reason' => 'Cancelled via Sales Order',
            ]);
    }

    /**
     * Cooperative dual-entry update of a shared order identity.
     * Integrates optimistic locking (versioning) and robust validation.
     */
    public function updateSharedOrder(SalesOrder $order, array $data, $user): SalesOrder
    {
        $order->loadMissing('warehouse');
        $isCashVanOrder = $user
            && method_exists($user, 'isCashVan')
            && $user->isCashVan()
            && method_exists($user, 'isSalesman')
            && $user->isSalesman()
            && $order->salesman_id === $user->id
            && $order->warehouse?->isVan();

        $isCustomerOrder = $user && method_exists($user, 'isCustomer') && $user->isCustomer();

        $previousItemCount = 0;
        $newItemCount = 0;

        $updatedOrder = WarehouseStock::deferBroadcasts(function () use ($order, $data, $user, $isCashVanOrder, $isCustomerOrder, &$previousItemCount, &$newItemCount) {
            return AuditService::deferBroadcasts(function () use ($order, $data, $user, $isCashVanOrder, $isCustomerOrder, &$previousItemCount, &$newItemCount) {
                return DB::transaction(function () use ($order, $data, $user, $isCashVanOrder, $isCustomerOrder, &$previousItemCount, &$newItemCount) {
                    // Lock order for update to prevent concurrent race conditions
                    $order = SalesOrder::lockForUpdate()->findOrFail($order->id);

                    if ($isCustomerOrder) {
                        if ((int) $order->customer_id !== (int) ($user->customer?->id ?? -1)) {
                            throw ValidationException::withMessages([
                                'customer_id' => 'تۆ ڕێگەپێدراو نیت بۆ دەستکاریکردنی ئەم پسوڵەیە.'
                            ]);
                        }
                        if ($order->status !== SalesOrder::STATUS_DRAFT) {
                            throw ValidationException::withMessages([
                                'status' => 'تەنها پسوڵەی کاتی (DRAFT) دەتوانرێت لەلایەن کڕیارەوە دەستکاری بکرێت.'
                            ]);
                        }
                    }

                    // Status consistency check: Shared order can only be edited while it is in PACKING, DRAFT, or CONFIRMED status
                    if (!in_array($order->status, [SalesOrder::STATUS_PACKING, SalesOrder::STATUS_DRAFT, SalesOrder::STATUS_CONFIRMED])
                        && !($isCashVanOrder && $order->status === SalesOrder::STATUS_IN_DELIVERY)) {
                        throw new \RuntimeException('ناتوانرێت دەستکاری پسوڵەی هاوبەش بکرێت چونکە پێشتر ئامادەکراوە یان لە پرۆسەدایە.');
                    }

                    // Concurrent edit validation (optimistic locking / stale client check)
                    $clientVersion = isset($data['version']) ? (int) $data['version'] : null;
                    $currentVersion = (int) ($order->version ?? 1);
                    if ($clientVersion !== null && $clientVersion > 0 && $currentVersion > 0 && $currentVersion > $clientVersion) {
                        throw new \App\Exceptions\ConcurrencyConflictException($order);
                    }

                    // Lock customer row
                    $customerId = $data['customer_id'] ?? $order->customer_id;
                    $customer = $this->getCustomerForOrder($customerId);
                    $this->checkCustomerAssignment($customer, $user);
                    $allowedCategoryIds = $isCustomerOrder ? $customer->getNormalizedAllowedCategoryIds() : [];
                    $targetWarehouseId = (int) ($data['warehouse_id'] ?? $order->warehouse_id);

                    $syncResult = $this->syncOrderItemsAndStock(
                        $order,
                        $customer,
                        $targetWarehouseId,
                        $data,
                        $user,
                        $isCashVanOrder,
                        $isCustomerOrder,
                        $allowedCategoryIds,
                        "گەڕاندنەوەی ستۆک بۆ دەستکاریکردنی پسوڵەی هاوبەش #{$order->order_number}",
                        "فرۆشتنی کاڵا لە دەستکاریکردنی پسوڵەی هاوبەش #{$order->order_number}"
                    );
                    $previousItemCount = $syncResult['previous_item_count'];
                    $newItemCount = $syncResult['new_item_count'];
                    $subtotal = $syncResult['subtotal'];
                    $totalProfit = $syncResult['total_profit'];

                    $permDiscountPercent = max(0, min(100, (float) ($customer->permanent_discount ?? 0)));
                    $permDiscountAmount = 0;
                    if ($permDiscountPercent > 0) {
                        $permDiscountAmount = (int) round(($subtotal * $permDiscountPercent) / 100);
                    }
                    $amountAfterPermDiscount = max(0, $subtotal - $permDiscountAmount);

                    $discountType = strtoupper($data['discount_type'] ?? ($order->discount_type ?? 'PERCENT'));
                    $invoiceDiscountPercent = isset($data['discount_percent']) ? max(0, min(100, (float) $data['discount_percent'])) : max(0, min(100, (float) $order->discount_percent));
                    $invoiceDiscountAmount = 0;

                    if ($discountType === 'FIXED' || (isset($data['discount_amount']) && (int)$data['discount_amount'] > 0 && $invoiceDiscountPercent == 0)) {
                        $discountType = 'FIXED';
                        $fixedAmount = isset($data['discount_amount']) ? (int) $data['discount_amount'] : (int) $order->discount_amount;
                        $invoiceDiscountAmount = min($amountAfterPermDiscount, max(0, $fixedAmount));
                    } elseif ($invoiceDiscountPercent > 0) {
                        $discountType = 'PERCENT';
                        $invoiceDiscountAmount = (int) round(($amountAfterPermDiscount * $invoiceDiscountPercent) / 100);
                    }

                    $totalAmount = max(0, $amountAfterPermDiscount - $invoiceDiscountAmount);
                    $netTotalProfit = $totalProfit - $permDiscountAmount - $invoiceDiscountAmount;

                    // Increment version and save order
                    $order->update([
                        'customer_id' => $customer->id,
                        'warehouse_id' => $targetWarehouseId,
                        'notes' => $data['notes'] ?? $order->notes,
                        'subtotal' => $subtotal,
                        'permanent_discount_percent' => $permDiscountPercent,
                        'permanent_discount_amount' => $permDiscountAmount,
                        'discount_percent' => $invoiceDiscountPercent,
                        'discount_amount' => $invoiceDiscountAmount,
                        'discount_type' => $discountType,
                        'total_amount' => $totalAmount,
                        'total_profit' => $netTotalProfit,
                        'version' => $order->version + 1,
                    ]);

                    $requestedStatus = $data['status'] ?? $order->status;
                    if ($requestedStatus !== $order->status && !in_array($requestedStatus, [SalesOrder::STATUS_DRAFT, SalesOrder::STATUS_PACKING])) {
                        $order = $this->transitionTo($order, $requestedStatus, $user);
                    }

                    // تۆمارکردنی کاڵای گەڕاوە لە هەمان پسوڵە ئەگەر هەبێت
                    if (isset($data['returned_items'])) {
                        $this->syncOrderReturns($order, $data['returned_items'], $user);
                    }

                    return $order;
                });
            });
        });

        try {
            event(new \App\Events\SalesOrderUpdated($updatedOrder, 'update'));
            if ($updatedOrder->status !== SalesOrder::STATUS_DRAFT && $previousItemCount === 0 && $newItemCount > 0) {
                $this->dispatchOrderNotification($updatedOrder, $user);
            }
        } catch (\Throwable $e) {
            \Illuminate\Support\Facades\Log::warning("Event broadcast failed for shared order update: " . $e->getMessage());
        }

        return $updatedOrder;
    }

    /**
     * Helper to safely get or create Customer for order creation/updates (including temporary customer ID 0)
     */
    private function getCustomerForOrder($customerId): Customer
    {
        $id = (int) $customerId;
        if ($id === 0) {
            $customer = Customer::where('id', 0)->first();
            if (!$customer) {
                $defaultRoute = \App\Models\Route::firstOrCreate(
                    ['name' => 'گشتی'],
                    ['color' => '#888888', 'is_active' => true]
                );
                \Illuminate\Support\Facades\DB::statement('SET SESSION sql_mode = "NO_AUTO_VALUE_ON_ZERO";');
                $customer = Customer::create([
                    'id' => 0,
                    'name' => 'کڕیاری کاتی (بێ ناو)',
                    'phone' => '00000000000',
                    'route_id' => $defaultRoute->id,
                    'price_type' => 'N3',
                    'current_balance' => 0,
                    'is_active' => true,
                ]);
            }
            return $customer;
        }

        return Customer::lockForUpdate()->findOrFail($id);
    }

    /**
     * Helper to dispatch warehouse notification when order contains items and has not been notified yet
     */
    private function dispatchOrderNotification(SalesOrder $order, $user): void
    {
        try {
            app(NotificationService::class)->notifyNewOrderCreated($order, $user);
        } catch (\Throwable $e) {
            \Illuminate\Support\Facades\Log::warning("Notification dispatch failed for order #{$order->id}: " . $e->getMessage());
        }
    }

    /**
     * سڕینەوەی پسوڵەی فرۆشتن بە شێوەیەکی سەلامەت و ئازادکردنی ستۆک
     */
    public function deleteOrder(SalesOrder $order, $user): void
    {
        $deletedOrder = WarehouseStock::deferBroadcasts(function () use ($order, $user) {
            return AuditService::deferBroadcasts(function () use ($order, $user) {
                return DB::transaction(function () use ($order, $user) {
                    $lockedOrder = SalesOrder::lockForUpdate()->findOrFail($order->id);

                    // Limit deletion of completed/delivered/in-delivery orders to preserve integrity
                    if (in_array($lockedOrder->status, [SalesOrder::STATUS_IN_DELIVERY, SalesOrder::STATUS_DELIVERED])) {
                        throw ValidationException::withMessages([
                            'status' => 'ناتوانرێت پسوڵەیەک بسڕێتەوە کە لە ڕێگەی گەیاندندایە یان گەیشتووە.'
                        ]);
                    }

                    // گەڕاندنەوەی تەواوی ستۆکی کاڵاکان بۆ ناو کۆگا بەهۆی سڕینەوەی پسوڵە
                    $this->restoreStockForOrder($lockedOrder, $user, "گەڕاندنەوەی ستۆک بەهۆی سڕینەوەی پسوڵەی #{$lockedOrder->order_number}");

                    // Close linked purchase requirements
                    PurchaseRequirement::where('sales_order_id', $lockedOrder->id)
                        ->where('status', 'OPEN')
                        ->update(['status' => 'CLOSED']);

                    // Soft delete the order
                    $lockedOrder->delete();

                    // Log the activity
                    app(AuditService::class)->log([
                        'action'      => 'DELETE',
                        'entity_type' => 'SalesOrder',
                        'entity_id'   => $lockedOrder->id,
                        'table_name'  => 'sales_orders',
                        'old_values'  => [
                            'order_number' => $lockedOrder->order_number,
                            'status'       => $lockedOrder->status,
                            'total_amount' => $lockedOrder->total_amount,
                        ],
                        'new_values'  => [],
                        'description' => "پسوڵەی فرۆشتنی ژمارە {$lockedOrder->order_number} سڕایەوە (Soft Delete)",
                        'user'        => $user,
                    ]);

                    return $lockedOrder;
                });
            });
        });

        try {
            event(new \App\Events\SalesOrderUpdated($deletedOrder, 'delete'));
        } catch (\Throwable $e) {
            \Illuminate\Support\Facades\Log::warning("Event broadcast failed for order deletion: " . $e->getMessage());
        }

        // Dispatch order deletion notification to salesman and admins/owner (skip unsubmitted DRAFTs)
        if ($deletedOrder->status !== SalesOrder::STATUS_DRAFT) {
            try {
                app(NotificationService::class)->notifyOrderDeleted($deletedOrder, $user);
            } catch (\Throwable $e) {
                \Illuminate\Support\Facades\Log::warning("Notification dispatch failed for order deletion: " . $e->getMessage());
            }
        }
    }

    /**
     * دیاریکردنی نرخ و جۆری نرخ بەپێی یاسای کڕیار و دەستکاریکردنی دەستی (Manual Override)
     * - ئەگەر کاشڤان یان مەندوب بە دەست جۆری نرخ هەڵبژێرێت (is_manual_price_type)، هەموو کاڵاکان بەو نرخە دەبن.
     * - ئەگەر بە دەست هەڵنەبژێردرابێت (Default/Automatic):
     *   ١. ئەگەر کڕیارەکە نرخی تایبەتی هەبوو بۆ کاڵاکە، سەرەتا نرخی تایبەتەکەی وەردەگیرێت.
     *   ٢. ئەگەر نرخی تایبەتی نەبوو، بەپێی جۆری نرخی کڕیار یان هەڵبژێردراو دەبێت.
     */
    protected function determineItemPriceAndType(Customer $customer, Product $product, array $data, ?\Illuminate\Support\Collection $specialPricesByProduct = null): array
    {
        $isManualOverride = filter_var($data['is_manual_price_type'] ?? false, FILTER_VALIDATE_BOOLEAN)
            || filter_var($data['override_price_type'] ?? false, FILTER_VALIDATE_BOOLEAN);

        if ($isManualOverride && !empty($data['price_type'])) {
            $requestedType = strtoupper($data['price_type']);
            $priceType = in_array($requestedType, ['N1', 'N2', 'N3']) ? $requestedType : 'N3';
            $unitPrice = (int) $product->getPriceForType($priceType);
            return [
                'price' => $unitPrice,
                'price_type' => $priceType,
            ];
        }

        // Automatic / Default: سەرەتا پشکنین بۆ نرخی تایبەتی کڕیار دەکرێت
        $special = $specialPricesByProduct !== null
            ? $specialPricesByProduct->get($product->id)
            : $customer->specialPrices()->where('product_id', $product->id)->first();
        if ($special) {
            return [
                'price' => (int) $special->price,
                'price_type' => 'SPECIAL',
            ];
        }

        // ئەگەر نرخی تایبەت نەبوو، بەپێی جۆری نرخی کڕیار/هەڵبژێردراو
        $requestedType = !empty($data['price_type']) ? strtoupper($data['price_type']) : strtoupper($customer->price_type ?? 'N3');
        $priceType = in_array($requestedType, ['N1', 'N2', 'N3']) ? $requestedType : 'N3';
        $unitPrice = (int) $product->getPriceForType($priceType);

        return [
            'price' => $unitPrice,
            'price_type' => $priceType,
        ];
    }
}
