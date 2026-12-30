<?php

namespace App\Services;

use Illuminate\Http\UploadedFile;
use Illuminate\Support\Facades\Http;
use Illuminate\Support\Facades\Log;

class ImageKitService
{
    private const UPLOAD_ENDPOINT = 'https://upload.imagekit.io/api/v1/files/upload';
    private const FILES_API_ENDPOINT = 'https://api.imagekit.io/v1/files';

    private const ALLOWED_MIME_EXTENSIONS = [
        'image/jpeg' => 'jpg',
        'image/png' => 'png',
        'image/webp' => 'webp',
        'image/gif' => 'gif',
    ];

    /**
     * Upload a validated product image to ImageKit and return the hosted URL metadata.
     *
     * @throws \RuntimeException
     */
    public function uploadProductImage(UploadedFile $file): array
    {
        $folder = (string) config('services.imagekit.folder', '/products');
        return $this->uploadImage($file, $folder, 'product');
    }

    /**
     * Upload a validated customer image to ImageKit and return the hosted URL metadata.
     *
     * @throws \RuntimeException
     */
    public function uploadCustomerImage(UploadedFile $file): array
    {
        $folder = (string) config('services.imagekit.customers_folder', '/customers');
        return $this->uploadImage($file, $folder, 'customer');
    }

    /**
     * Upload a validated user image to ImageKit and return the hosted URL metadata.
     *
     * @throws \RuntimeException
     */
    public function uploadUserImage(UploadedFile $file): array
    {
        $folder = (string) config('services.imagekit.users_folder', '/users');
        return $this->uploadImage($file, $folder, 'user');
    }

    /**
     * Upload a validated image to the given ImageKit folder and return hosted URL metadata.
     *
     * @throws \RuntimeException
     */
    public function uploadImage(UploadedFile $file, string $targetFolder = '/products', string $prefix = 'image'): array
    {
        $privateKey = $this->resolvePrivateKey();
        if ($privateKey === '') {
            throw new \RuntimeException(
                'کلیلی ImageKit لە سێرڤەر ڕێکنەخراوە. تکایە IMAGEKIT_PRIVATE_KEY لە فایلی .env زیاد بکە.',
                503
            );
        }

        if (!$file->isValid()) {
            throw new \RuntimeException('فایلی وێنەکە بە دروستی نەگەیشتە سێرڤەر.', 422);
        }

        $mimeType = strtolower((string) $file->getMimeType());
        if (!isset(self::ALLOWED_MIME_EXTENSIONS[$mimeType])) {
            throw new \RuntimeException(
                'تەنها فۆرماتەکانی JPG, PNG, WEBP, GIF قبووڵ دەکرێن.',
                422
            );
        }

        $realPath = $file->getRealPath();
        if ($realPath === false) {
            throw new \RuntimeException('نەتوانرا فایلی وێنەکە بخوێندرێتەوە.', 422);
        }

        $contents = file_get_contents($realPath);
        if ($contents === false || $contents === '') {
            throw new \RuntimeException('فایلی وێنەکە بەتاڵە یان ناخوێندرێتەوە.', 422);
        }

        $safePrefix = preg_replace('/[^a-z0-9_-]/', '', strtolower($prefix)) ?: 'image';
        $extension = self::ALLOWED_MIME_EXTENSIONS[$mimeType];
        $fileName = $safePrefix . '_' . time() . '_' . bin2hex(random_bytes(4)) . '.' . $extension;
        $folder = $this->normalizeFolder($targetFolder);

        try {
            $response = Http::timeout(30)
                ->withBasicAuth($privateKey, '')
                ->attach('file', $contents, $fileName)
                ->post(self::UPLOAD_ENDPOINT, [
                    'fileName' => $fileName,
                    'folder' => $folder,
                    'useUniqueFileName' => 'true',
                ]);
        } catch (\Throwable $e) {
            Log::error('ImageKit upload connection error', [
                'exception' => $e::class,
                'message' => $e->getMessage(),
            ]);
            throw new \RuntimeException(
                'پەیوەندی بە سێرڤەری وێنە (ImageKit) سەرکەوتوو نەبوو.',
                502
            );
        }

        if (!$response->successful()) {
            $upstreamStatus = $response->status();
            $upstreamMessage = (string) ($response->json('message') ?? '');
            Log::error('ImageKit upload failed', [
                'status' => $upstreamStatus,
                'message' => $upstreamMessage,
            ]);

            if ($upstreamStatus === 401 || $upstreamStatus === 403) {
                throw new \RuntimeException(
                    'کلیلی IMAGEKIT_PRIVATE_KEY هەڵەیە یان مۆڵەتی ئەپڵۆدی نییە.',
                    502
                );
            }

            throw new \RuntimeException(
                'ئەپڵۆدکردنی وێنە بۆ ImageKit سەرکەوتوو نەبوو. تکایە دووبارە هەوڵبدەرەوە.',
                502
            );
        }

        $payload = $response->json();
        $url = is_array($payload) ? trim((string) ($payload['url'] ?? '')) : '';
        if (!$this->isSafeHttpUrl($url)) {
            Log::error('ImageKit returned invalid URL', [
                'has_url' => $url !== '',
            ]);
            throw new \RuntimeException(
                'لینکی وێنەی گەڕاوە لە ImageKit نادروستە.',
                502
            );
        }

        $thumbnailUrl = is_array($payload) ? trim((string) ($payload['thumbnailUrl'] ?? '')) : '';
        if (!$this->isSafeHttpUrl($thumbnailUrl)) {
            $thumbnailUrl = $url;
        }

        return [
            'url' => $url,
            'thumbnail_url' => $thumbnailUrl,
            'file_id' => is_array($payload) ? ($payload['fileId'] ?? null) : null,
            'file_path' => is_array($payload) ? ($payload['filePath'] ?? null) : null,
        ];
    }

    /**
     * Check whether a URL belongs to this application's configured ImageKit endpoint.
     */
    public function isManagedUrl(?string $url): bool
    {
        return $this->extractFilePath($url) !== null;
    }

    /**
     * Delete an ImageKit asset by its public URL. Never throws so product mutations stay resilient.
     */
    public function deleteByUrl(?string $url): bool
    {
        $privateKey = $this->resolvePrivateKey();
        if ($privateKey === '') {
            return false;
        }

        $filePath = $this->extractFilePath($url);
        if ($filePath === null) {
            return false;
        }

        $fileName = basename($filePath);
        if ($fileName === '' || $fileName === '.' || $fileName === '..') {
            return false;
        }

        $folder = dirname($filePath);
        if ($folder === '.' || $folder === '\\' || $folder === '') {
            $folder = '/';
        }
        if (!str_starts_with($folder, '/')) {
            $folder = '/' . $folder;
        }

        try {
            $searchResponse = Http::timeout(15)
                ->withBasicAuth($privateKey, '')
                ->get(self::FILES_API_ENDPOINT, [
                    'path' => $folder,
                    'name' => $fileName,
                    'limit' => 10,
                ]);

            if (!$searchResponse->successful()) {
                Log::warning('ImageKit file lookup failed before delete', [
                    'status' => $searchResponse->status(),
                    'file_path' => $filePath,
                ]);
                return false;
            }

            $items = $searchResponse->json();
            if (!is_array($items) || empty($items)) {
                return false;
            }

            $targetFileId = null;
            foreach ($items as $item) {
                if (!is_array($item)) {
                    continue;
                }
                $itemPath = '/' . ltrim((string) ($item['filePath'] ?? ''), '/');
                if ($itemPath === $filePath && !empty($item['fileId'])) {
                    $targetFileId = (string) $item['fileId'];
                    break;
                }
            }

            if ($targetFileId === null) {
                return false;
            }

            $deleteResponse = Http::timeout(15)
                ->withBasicAuth($privateKey, '')
                ->delete(self::FILES_API_ENDPOINT . '/' . urlencode($targetFileId));

            if ($deleteResponse->successful() || $deleteResponse->status() === 404) {
                return true;
            }

            Log::warning('ImageKit file delete failed', [
                'status' => $deleteResponse->status(),
                'file_id' => $targetFileId,
            ]);
            return false;
        } catch (\Throwable $e) {
            Log::warning('ImageKit delete exception', [
                'exception' => $e::class,
                'message' => $e->getMessage(),
                'file_path' => $filePath,
            ]);
            return false;
        }
    }

    /**
     * Extract the ImageKit filePath (e.g. /products/file.jpg) if the URL matches our endpoint.
     */
    private function extractFilePath(?string $url): ?string
    {
        $trimmed = trim((string) $url);
        if (!$this->isSafeHttpUrl($trimmed)) {
            return null;
        }

        $endpoint = rtrim(trim((string) config('services.imagekit.url_endpoint', 'https://ik.imagekit.io/gardi')), '/');
        if (!$this->isSafeHttpUrl($endpoint)) {
            return null;
        }

        $urlParts = parse_url($trimmed);
        $endpointParts = parse_url($endpoint);
        if (!is_array($urlParts) || !is_array($endpointParts)) {
            return null;
        }

        $urlHost = strtolower((string) ($urlParts['host'] ?? ''));
        $endpointHost = strtolower((string) ($endpointParts['host'] ?? ''));
        if ($urlHost === '' || $urlHost !== $endpointHost) {
            return null;
        }

        $urlPath = (string) ($urlParts['path'] ?? '');
        $endpointPath = rtrim((string) ($endpointParts['path'] ?? ''), '/');
        if ($urlPath === '' || str_contains($urlPath, '..')) {
            return null;
        }

        if ($endpointPath !== '') {
            if (!str_starts_with($urlPath, $endpointPath . '/')) {
                return null;
            }
            $relativePath = substr($urlPath, strlen($endpointPath));
        } else {
            $relativePath = $urlPath;
        }

        $relativePath = '/' . ltrim(urldecode($relativePath), '/');
        if ($relativePath === '/' || str_contains($relativePath, '..') || str_contains($relativePath, "\0")) {
            return null;
        }

        return $relativePath;
    }

    private function resolvePrivateKey(): string
    {
        $configPrivateKey = (string) config('services.imagekit.private_key', '');
        $raw = $configPrivateKey !== '' ? $configPrivateKey : (string) env('IMAGEKIT_PRIVATE_KEY', '');
        return trim($raw, " \t\n\r\0\x0B\"'");
    }

    private function normalizeFolder(string $rawFolder): string
    {
        $folder = trim($rawFolder);
        if ($folder === '' || str_contains($folder, '..')) {
            return '/products';
        }
        $folder = '/' . ltrim($folder, '/');
        $folder = rtrim($folder, '/');
        if ($folder === '' || preg_match('/^\/[a-zA-Z0-9_\/-]+$/', $folder) !== 1) {
            return '/products';
        }
        return $folder;
    }

    private function isSafeHttpUrl(string $url): bool
    {
        if ($url === '' || filter_var($url, FILTER_VALIDATE_URL) === false) {
            return false;
        }
        $scheme = strtolower((string) parse_url($url, PHP_URL_SCHEME));
        return $scheme === 'https' || $scheme === 'http';
    }
}
