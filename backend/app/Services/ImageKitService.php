<?php

namespace App\Services;

use Illuminate\Http\UploadedFile;
use Illuminate\Support\Facades\Http;
use Illuminate\Support\Facades\Log;

class ImageKitService
{
    private const UPLOAD_ENDPOINT = 'https://upload.imagekit.io/api/v1/files/upload';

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
        $configHasSection = is_array(config('services.imagekit'));
        $configPrivateKey = (string) config('services.imagekit.private_key', '');
        $envPrivateKey = $configPrivateKey === '' ? (string) env('IMAGEKIT_PRIVATE_KEY', '') : '';
        $privateKey = trim($configPrivateKey !== '' ? $configPrivateKey : $envPrivateKey, " \t\n\r\0\x0B\"'");

        if ($privateKey === '') {
            $envPath = base_path('.env');
            $envExists = is_file($envPath);
            $envHasKey = $envExists && str_contains((string) @file_get_contents($envPath), 'IMAGEKIT_PRIVATE_KEY=');
            $configCached = app()->configurationIsCached();
            $diagnostic = sprintf(
                '[services_imagekit=%s | env_exists=%s | env_has_key=%s | config_cached=%s | folder=%s]',
                $configHasSection ? 'yes' : 'no',
                $envExists ? 'yes' : 'no',
                $envHasKey ? 'yes' : 'no',
                $configCached ? 'yes' : 'no',
                basename(base_path())
            );

            throw new \RuntimeException(
                'کلیلی ImageKit لە سێرڤەر ڕێکنەخراوە. ' . $diagnostic,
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

        $extension = self::ALLOWED_MIME_EXTENSIONS[$mimeType];
        $fileName = 'product_' . time() . '_' . bin2hex(random_bytes(4)) . '.' . $extension;
        $folder = $this->normalizeFolder((string) config('services.imagekit.folder', '/products'));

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
