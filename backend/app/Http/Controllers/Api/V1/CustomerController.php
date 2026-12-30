<?php

namespace App\Http\Controllers\Api\V1;

use App\Http\Controllers\Controller;
use App\Http\Requests\Api\V1\Customer\StoreCustomerRequest;
use App\Http\Requests\Api\V1\Customer\UpdateCustomerRequest;
use App\Models\Customer;
use App\Models\Product;
use App\Services\CustomerService;
use App\Services\ImageKitService;
use Illuminate\Http\JsonResponse;
use Illuminate\Http\Request;

class CustomerController extends Controller
{
    protected CustomerService $customerService;

    public function __construct(CustomerService $customerService)
    {
        $this->customerService = $customerService;
    }

    public function index(Request $request): JsonResponse
    {
        $customers = $this->customerService->getAllCustomers($request->all(), $request->user());
        
        return response()->json([
            'data' => $customers
        ], 200);
    }

    public function store(StoreCustomerRequest $request): JsonResponse
    {
        if ($request->user()->isCustomer()) {
            return response()->json([
                'message' => 'تۆ ڕێگەپێدراو نیت بۆ زیادکردنی کڕیار.',
                'error' => 'Forbidden.'
            ], 403);
        }

        $customer = $this->customerService->createCustomer($request->validated(), $request->user()->id);
        
        return response()->json([
            'message' => 'کڕیار بەسەرکەوتوویی زیادکرا',
            'data' => $customer
        ], 201);
    }

    public function show(Request $request, Customer $customer): JsonResponse
    {
        if (!$request->user()->hasCustomerAccess($customer)) {
            return response()->json([
                'message' => 'تۆ ڕێگەپێدراو نیت بۆ بینینی زانیاری ئەم کڕیارە.',
                'error' => 'Forbidden.'
            ], 403);
        }

        return response()->json([
            'data' => $customer->load(['route', 'specialPrices'])
        ], 200);
    }

    public function uploadImage(Request $request, ImageKitService $imageKitService): JsonResponse
    {
        if (!$request->user() || !$request->user()->isAdmin()) {
            return response()->json([
                'message' => 'تەنها خاوەن یان ئادمین دەتوانێت وێنەی کڕیار ئەپڵۆد بکات.',
                'error' => 'Forbidden.'
            ], 403);
        }

        $request->validate([
            'image' => 'required|file|image|mimes:jpg,jpeg,png,webp,gif|max:5120',
            'previous_url' => 'nullable|string|max:2048',
        ], [
            'image.required' => 'تکایە وێنەیەک هەڵبژێرە.',
            'image.file' => 'فایلی نێردراو نادروستە.',
            'image.image' => 'تکایە تەنها فایلی وێنە (JPG, PNG, WEBP, GIF) هەڵبژێرە.',
            'image.mimes' => 'تەنها فۆرماتەکانی JPG, PNG, WEBP, GIF قبووڵ دەکرێن.',
            'image.max' => 'قەبارەی وێنە نابێت لە 5 مێگابایت زیاتر بێت.',
        ]);

        try {
            $result = $imageKitService->uploadCustomerImage($request->file('image'));

            $previousUrl = trim((string) $request->input('previous_url', ''));
            if ($previousUrl !== '' && $previousUrl !== ($result['url'] ?? '')) {
                $this->deleteUnusedImage($previousUrl, $imageKitService);
            }

            return response()->json([
                'message' => 'وێنەکە بە سەرکەوتوویی ئەپڵۆد کرا.',
                'data' => $result,
            ], 201);
        } catch (\RuntimeException $e) {
            $status = in_array($e->getCode(), [422, 502, 503], true) ? $e->getCode() : 502;

            return response()->json([
                'message' => $e->getMessage(),
            ], $status);
        }
    }

    public function deleteImage(Request $request, ImageKitService $imageKitService): JsonResponse
    {
        if (!$request->user() || !$request->user()->isAdmin()) {
            return response()->json([
                'message' => 'تەنها خاوەن یان ئادمین دەتوانێت وێنەی کڕیار بسڕێتەوە.',
                'error' => 'Forbidden.'
            ], 403);
        }

        $validated = $request->validate([
            'url' => 'required|string|max:2048',
        ]);

        $url = trim($validated['url']);
        $deleted = $this->deleteUnusedImage($url, $imageKitService);

        return response()->json([
            'message' => $deleted ? 'وێنەکە سڕدرایەوە.' : 'وێنەکە لە بەکارهێناندا یان بەردەست نییە.',
            'deleted' => $deleted,
        ]);
    }

    public function update(UpdateCustomerRequest $request, Customer $customer, ImageKitService $imageKitService): JsonResponse
    {
        if ($request->user()->isCustomer() || !$request->user()->hasCustomerAccess($customer)) {
            return response()->json([
                'message' => 'تۆ ڕێگەپێدراو نیت بۆ نوێکردنەوەی زانیاری ئەم کڕیارە.',
                'error' => 'Forbidden.'
            ], 403);
        }

        $oldImageUrl = $customer->image_url;
        $customer = $this->customerService->updateCustomer($customer, $request->validated());
        $customer->load('route');

        if ($oldImageUrl && $oldImageUrl !== $customer->image_url) {
            $this->deleteUnusedImage($oldImageUrl, $imageKitService);
        }
        
        return response()->json([
            'message' => 'زانیاری کڕیار بەسەرکەوتوویی نوێکرایەوە',
            'data' => $customer
        ], 200);
    }

    public function destroy(Request $request, Customer $customer, ImageKitService $imageKitService): JsonResponse
    {
        if ($request->user()->isCustomer() || !$request->user()->hasCustomerAccess($customer)) {
            return response()->json([
                'message' => 'تۆ ڕێگەپێدراو نیت بۆ سڕینەوەی ئەم کڕیارە.',
                'error' => 'Forbidden.'
            ], 403);
        }

        $oldImageUrl = $customer->image_url;
        $this->customerService->deleteCustomer($customer);

        if ($oldImageUrl) {
            $this->deleteUnusedImage($oldImageUrl, $imageKitService);
        }
        
        return response()->json([
            'message' => 'کڕیار بەسەرکەوتوویی سڕایەوە'
        ], 200);
    }

    private function deleteUnusedImage(?string $url, ImageKitService $imageKitService): bool
    {
        $trimmed = trim((string) $url);
        if ($trimmed === '' || !$imageKitService->isManagedUrl($trimmed)) {
            return false;
        }

        $baseUrl = strtok($trimmed, '?') ?: $trimmed;
        $escapedBase = str_replace(['\\', '%', '_'], ['\\\\', '\\%', '\\_'], $baseUrl);

        $usedByCustomer = Customer::where('image_url', $trimmed)
            ->orWhere('image_url', $baseUrl)
            ->orWhereRaw("image_url LIKE ? ESCAPE '\\\\'", [$escapedBase . '?%'])
            ->exists();
        if ($usedByCustomer) {
            return false;
        }

        $usedByProduct = Product::where('image_path', $trimmed)
            ->orWhere('image_path', $baseUrl)
            ->orWhereRaw("image_path LIKE ? ESCAPE '\\\\'", [$escapedBase . '?%'])
            ->exists();
        if ($usedByProduct) {
            return false;
        }

        return $imageKitService->deleteByUrl($trimmed);
    }

    public function ledger(Request $request, Customer $customer): JsonResponse
    {
        if ($request->user()->isCustomer() || !$request->user()->hasCustomerAccess($customer)) {
            return response()->json([
                'message' => 'تۆ ڕێگەپێدراو نیت بۆ بینینی زانیاری ئەم کڕیارە.',
                'error' => 'Forbidden.'
            ], 403);
        }

        $query = $customer->ledger()
            ->with(['customer:id,name', 'creator:id,name'])
            ->orderByDesc('created_at')
            ->orderByDesc('id');

        if ($request->filled('entry_type') && $request->entry_type !== 'ALL') {
            $query->where('entry_type', $request->entry_type);
        }

        if ($request->filled('start_date')) {
            $query->whereDate('created_at', '>=', $request->start_date);
        }

        if ($request->filled('end_date')) {
            $query->whereDate('created_at', '<=', $request->end_date);
        }

        return response()->json([
            'message' => 'مێژووی قەرز و پارەدانی کڕیار',
            'data' => $query->get()
        ], 200);
    }

    public function reconcile(Request $request, Customer $customer): JsonResponse
    {
        if ($request->user()->isCustomer() || !$request->user()->hasCustomerAccess($customer)) {
            return response()->json([
                'message' => 'تۆ ڕێگەپێدراو نیت بۆ ئەنجامدانی کردار لێرەدا.',
                'error' => 'Forbidden.'
            ], 403);
        }

        if ($request->boolean('fix') && $request->user()->isAdmin()) {
            \Illuminate\Support\Facades\DB::transaction(function () use ($customer) {
                $customer->lockForUpdate();
                $reconciliation = $customer->reconcileBalance();
                if (!$reconciliation['is_consistent']) {
                    $customer->update(['current_balance' => $reconciliation['recalculated_balance']]);
                }
            });
            $customer->refresh();
            event(new \App\Events\CustomerAccountUpdated($customer, 'balance_reconciled'));
        }

        $reconciliation = $customer->reconcileBalance();
        
        return response()->json([
            'message' => 'کڕیار لێکترازانی دارایی / Reconciliation report',
            'data' => $reconciliation
        ], 200);
    }

    public function proxyImage(Request $request)
    {
        $url = $request->query('url');
        if (!$url || !filter_var($url, FILTER_VALIDATE_URL)) {
            return response()->json(['error' => 'Invalid URL'], 400);
        }

        $scheme = parse_url($url, PHP_URL_SCHEME);
        if (!in_array(strtolower($scheme), ['http', 'https'])) {
            return response()->json(['error' => 'Invalid scheme'], 400);
        }

        try {
            $ch = curl_init();
            curl_setopt($ch, CURLOPT_URL, $url);
            curl_setopt($ch, CURLOPT_RETURNTRANSFER, true);
            curl_setopt($ch, CURLOPT_FOLLOWLOCATION, true);
            curl_setopt($ch, CURLOPT_MAXREDIRS, 5);
            curl_setopt($ch, CURLOPT_TIMEOUT, 10);
            curl_setopt($ch, CURLOPT_SSL_VERIFYPEER, false);
            curl_setopt($ch, CURLOPT_USERAGENT, 'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0.0.0 Safari/537.36');

            $content = curl_exec($ch);
            $httpCode = curl_getinfo($ch, CURLINFO_HTTP_CODE);
            $contentType = curl_getinfo($ch, CURLINFO_CONTENT_TYPE);
            curl_close($ch);

            if ($httpCode >= 200 && $httpCode < 300 && $content) {
                return response($content, 200, [
                    'Content-Type' => $contentType ?: 'image/jpeg',
                    'Cache-Control' => 'public, max-age=86400',
                    'Access-Control-Allow-Origin' => '*',
                ]);
            }

            return response()->json(['error' => 'Failed to fetch image', 'status' => $httpCode], 404);
        } catch (\Exception $e) {
            return response()->json(['error' => $e->getMessage()], 500);
        }
    }

    public function getSpecialPrices(Request $request, Customer $customer): JsonResponse
    {
        if (!$request->user()->hasCustomerAccess($customer)) {
            return response()->json([
                'message' => 'تۆ ڕێگەپێدراو نیت بۆ بینینی زانیاری ئەم کڕیارە.',
                'error' => 'Forbidden.'
            ], 403);
        }

        $specialPrices = $customer->specialPrices()->with('product')->get();

        return response()->json([
            'data' => $specialPrices
        ], 200);
    }

    public function getSpecialPriceMin(Request $request, Customer $customer, \App\Models\Product $product): JsonResponse
    {
        if ($request->user()->isCustomer() || !$request->user()->hasCustomerAccess($customer)) {
            return response()->json([
                'message' => 'تۆ ڕێگەپێدراو نیت بۆ بینینی زانیاری ئەم کڕیارە.',
                'error' => 'Forbidden.'
            ], 403);
        }

        return response()->json([
            'min_price' => (int) ($product->cost_price ?? 0),
        ], 200);
    }

    public function setSpecialPrice(Request $request, Customer $customer): JsonResponse
    {
        if ($request->user()->isCustomer() || !$request->user()->hasCustomerAccess($customer)) {
            return response()->json([
                'message' => 'تۆ ڕێگەپێدراو نیت بۆ دەستکاریکردنی ئەم کڕیارە.',
                'error' => 'Forbidden.'
            ], 403);
        }

        $validated = $request->validate([
            'product_id' => 'required|integer|exists:products,id',
            'price' => 'required|integer|min:0',
        ]);

        $product = \App\Models\Product::findOrFail($validated['product_id']);
        $costPrice = (int) ($product->cost_price ?? 0);
        if ((int) $validated['price'] <= $costPrice) {
            $formattedCost = number_format($costPrice, 0) . ' د.ع';
            $message = "دەبێت نرخی تایبەت زیاتر بێت لە {$formattedCost} .";
            return response()->json([
                'message' => $message,
                'errors' => [
                    'price' => [$message],
                ],
            ], 422);
        }

        $specialPrice = \App\Models\CustomerSpecialPrice::updateOrCreate(
            [
                'customer_id' => $customer->id,
                'product_id' => $validated['product_id'],
            ],
            [
                'price' => $validated['price'],
                'created_by' => $request->user()->id,
            ]
        );

        event(new \App\Events\CustomerAccountUpdated($customer, 'special_price_updated'));

        return response()->json([
            'message' => 'نرخی تایبەت بە سەرکەوتوویی تۆمارکرا',
            'data' => $specialPrice->load('product'),
        ], 200);
    }

    public function deleteSpecialPrice(Request $request, Customer $customer, $productId): JsonResponse
    {
        if ($request->user()->isCustomer() || !$request->user()->hasCustomerAccess($customer)) {
            return response()->json([
                'message' => 'تۆ ڕێگەپێدراو نیت بۆ دەستکاریکردنی ئەم کڕیارە.',
                'error' => 'Forbidden.'
            ], 403);
        }

        $deleted = $customer->specialPrices()->where('product_id', $productId)->delete();

        if ($deleted > 0) {
            event(new \App\Events\CustomerAccountUpdated($customer, 'special_price_deleted'));
        }

        return response()->json([
            'message' => 'نرخی تایبەت بە سەرکەوتوویی سڕایەوە',
            'deleted' => $deleted > 0,
        ], 200);
    }

    /**
     * هێنانی نرخی کاڵا لە کۆتا پسوڵەی ئەم کڕیارە بۆ گەڕاندنەوە (Returns)
     */
    public function getLastProductPrice(Request $request, Customer $customer, $productId): JsonResponse
    {
        if ($request->user()->isCustomer() || !$request->user()->hasCustomerAccess($customer)) {
            return response()->json([
                'message' => 'تۆ ڕێگەپێدراو نیت بۆ بینینی زانیاری ئەم کڕیارە.',
                'error' => 'Forbidden.'
            ], 403);
        }

        $excludeOrderId = $request->query('exclude_order_id');

        $lastItem = \App\Models\SalesOrderItem::where('product_id', $productId)
            ->whereHas('order', function ($q) use ($customer, $excludeOrderId) {
                $q->where('customer_id', $customer->id)
                  ->where('status', '!=', \App\Models\SalesOrder::STATUS_CANCELLED);
                if ($excludeOrderId) {
                    $q->where('id', '!=', $excludeOrderId);
                }
            })
            ->with('order:id,order_number,created_at')
            ->latest('id')
            ->first();

        if ($lastItem) {
            return response()->json([
                'found' => true,
                'unit_price' => (int) $lastItem->unit_price,
                'order_id' => $lastItem->order?->id,
                'order_number' => $lastItem->order?->order_number,
                'order_date' => $lastItem->order?->created_at?->toDateString(),
            ], 200);
        }

        return response()->json([
            'found' => false,
            'unit_price' => null,
            'message' => 'هیچ پسوڵەیەکی پێشوو بۆ ئەم کاڵایە لەگەڵ ئەم کڕیارە نەدۆزرایەوە',
        ], 200);
    }
}