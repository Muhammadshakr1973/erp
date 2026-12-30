<?php

namespace App\Services;

use App\Models\DeviceToken;
use Illuminate\Support\Facades\Cache;
use Illuminate\Support\Facades\Http;
use Illuminate\Support\Facades\Log;

class PushNotificationService
{
    private const OAUTH_TOKEN_URL = 'https://oauth2.googleapis.com/token';
    private const FCM_SCOPE = 'https://www.googleapis.com/auth/firebase.messaging';
    private const DEFAULT_ANDROID_CHANNEL_ID = 'gardi_notifications';

    /**
     * Send push notification to users' active registered devices via FCM HTTP v1.
     */
    public function sendToUsers(array|int $userIds, string $title, string $body, array $data = []): array
    {
        $userIds = is_array($userIds) ? $userIds : [$userIds];
        $userIds = array_values(array_unique(array_filter($userIds)));

        if (empty($userIds)) {
            return [
                'sent_count' => 0,
                'status' => 'EMPTY_USERS',
            ];
        }

        $tokens = DeviceToken::whereIn('user_id', $userIds)
            ->where('is_active', true)
            ->pluck('token')
            ->filter()
            ->unique()
            ->values()
            ->all();

        if (empty($tokens)) {
            return [
                'sent_count' => 0,
                'status' => 'NO_ACTIVE_TOKENS',
            ];
        }

        return $this->sendToTokens($tokens, $title, $body, $data);
    }

    /**
     * Send push notification to specific device tokens via FCM HTTP v1 API.
     */
    public function sendToTokens(array $tokenStrings, string $title, string $body, array $data = []): array
    {
        $tokens = array_values(array_unique(array_filter(
            array_map(fn ($t) => is_string($t) ? trim($t) : '', $tokenStrings)
        )));

        if (empty($tokens)) {
            return ['sent_count' => 0, 'status' => 'EMPTY_TOKENS'];
        }

        $credentials = $this->resolveCredentials();
        if ($credentials === null) {
            Log::info("FCM HTTP v1 Push Notification Skipped (Credentials Not Configured): [{$title}]", [
                'token_count' => count($tokens),
            ]);

            return [
                'sent_count' => 0,
                'status' => 'UNCONFIGURED_FCM_V1',
                'message' => 'FCM HTTP v1 service account credentials are not configured on the server.',
            ];
        }

        $accessToken = $this->getAccessToken($credentials);
        if (!$accessToken) {
            return [
                'sent_count' => 0,
                'failure_count' => count($tokens),
                'status' => 'AUTH_FAILED',
                'message' => 'Failed to obtain Google OAuth2 access token for FCM HTTP v1.',
            ];
        }

        $projectId = $credentials['project_id'];
        $endpoint = "https://fcm.googleapis.com/v1/projects/{$projectId}/messages:send";
        $normalizedData = $this->normalizeDataPayload($data);

        $sentCount = 0;
        $failureCount = 0;

        foreach ($tokens as $token) {
            $payload = [
                'message' => [
                    'token' => $token,
                    'notification' => [
                        'title' => $title,
                        'body' => $body,
                    ],
                    'data' => $normalizedData,
                    'android' => [
                        'priority' => 'HIGH',
                        'notification' => [
                            'channel_id' => self::DEFAULT_ANDROID_CHANNEL_ID,
                            'sound' => 'default',
                        ],
                    ],
                    'apns' => [
                        'payload' => [
                            'aps' => [
                                'sound' => 'default',
                            ],
                        ],
                    ],
                ],
            ];

            try {
                $response = Http::withToken($accessToken)
                    ->acceptJson()
                    ->timeout(10)
                    ->post($endpoint, $payload);

                if ($response->successful()) {
                    $sentCount++;
                    continue;
                }

                $failureCount++;
                $errorJson = $response->json();

                if ($this->shouldDeactivateToken($response->status(), is_array($errorJson) ? $errorJson : [])) {
                    DeviceToken::where('token', $token)->update(['is_active' => false]);
                } else {
                    Log::error('FCM HTTP v1 Request Failed', [
                        'status' => $response->status(),
                        'error' => $errorJson['error']['status'] ?? $errorJson['error']['message'] ?? 'UNKNOWN',
                    ]);
                }
            } catch (\Throwable $e) {
                $failureCount++;
                Log::error('FCM HTTP v1 Exception: ' . $e->getMessage());
            }
        }

        return [
            'sent_count' => $sentCount,
            'failure_count' => $failureCount,
            'status' => $failureCount === 0 ? 'SUCCESS' : ($sentCount > 0 ? 'PARTIAL_SUCCESS' : 'FAILED'),
        ];
    }

    /**
     * Load and validate Firebase service account credentials from server config/env.
     */
    private function resolveCredentials(): ?array
    {
        $rawJson = null;

        $path = config('services.fcm.credentials_path') ?? env('FCM_CREDENTIALS_PATH');
        if (is_string($path) && trim($path) !== '') {
            $trimmedPath = trim($path);
            $resolvedPath = $this->isAbsolutePath($trimmedPath)
                ? $trimmedPath
                : base_path($trimmedPath);

            if (!is_file($resolvedPath) || !is_readable($resolvedPath)) {
                Log::error('FCM credentials file not found or not readable.');
                return null;
            }

            $rawJson = file_get_contents($resolvedPath);
        } else {
            $envJson = config('services.fcm.credentials_json') ?? env('FCM_SERVICE_ACCOUNT_JSON');
            if (is_string($envJson) && trim($envJson) !== '') {
                $rawJson = trim($envJson);
            }
        }

        if (!$rawJson) {
            return null;
        }

        $decoded = json_decode($rawJson, true);
        if (!is_array($decoded)) {
            Log::error('FCM service account JSON is invalid.');
            return null;
        }

        $projectId = trim((string) (config('services.fcm.project_id') ?: ($decoded['project_id'] ?? '')));
        $clientEmail = trim((string) ($decoded['client_email'] ?? ''));
        $privateKey = (string) ($decoded['private_key'] ?? '');

        if ($projectId === '' || $clientEmail === '' || $privateKey === '') {
            Log::error('FCM service account JSON is missing required fields (project_id, client_email, or private_key).');
            return null;
        }

        if (!preg_match('/^[a-z0-9-]+$/i', $projectId)) {
            Log::error('FCM project_id contains invalid characters.');
            return null;
        }

        return [
            'project_id' => $projectId,
            'client_email' => $clientEmail,
            'private_key' => $privateKey,
        ];
    }

    /**
     * Mint and cache a short-lived Google OAuth2 access token using RS256 JWT assertion.
     */
    private function getAccessToken(array $credentials): ?string
    {
        $cacheKey = 'fcm_v1_access_token_' . sha1($credentials['project_id'] . '|' . $credentials['client_email']);

        $cached = Cache::get($cacheKey);
        if (is_string($cached) && $cached !== '') {
            return $cached;
        }

        if (!function_exists('openssl_sign')) {
            Log::error('PHP OpenSSL extension is required for FCM HTTP v1 authentication.');
            return null;
        }

        $now = time();
        $header = $this->base64UrlEncode(json_encode([
            'alg' => 'RS256',
            'typ' => 'JWT',
        ]));

        $claims = $this->base64UrlEncode(json_encode([
            'iss' => $credentials['client_email'],
            'scope' => self::FCM_SCOPE,
            'aud' => self::OAUTH_TOKEN_URL,
            'iat' => $now,
            'exp' => $now + 3600,
        ]));

        $signingInput = $header . '.' . $claims;
        $signature = '';

        $signed = openssl_sign($signingInput, $signature, $credentials['private_key'], OPENSSL_ALGO_SHA256);
        if (!$signed) {
            Log::error('Failed to sign JWT assertion for FCM HTTP v1.');
            return null;
        }

        $assertion = $signingInput . '.' . $this->base64UrlEncode($signature);

        try {
            $response = Http::asForm()
                ->timeout(10)
                ->post(self::OAUTH_TOKEN_URL, [
                    'grant_type' => 'urn:ietf:params:oauth:grant-type:jwt-bearer',
                    'assertion' => $assertion,
                ]);

            if (!$response->successful()) {
                Log::error('Google OAuth2 token exchange failed for FCM HTTP v1.', [
                    'status' => $response->status(),
                ]);
                return null;
            }

            $token = $response->json('access_token');
            $expiresIn = (int) ($response->json('expires_in') ?? 3600);

            if (!is_string($token) || $token === '') {
                Log::error('Google OAuth2 response did not include an access token for FCM HTTP v1.');
                return null;
            }

            // Cache slightly shorter than expiry to avoid race conditions at expiration boundary.
            $ttl = max(60, $expiresIn - 300);
            Cache::put($cacheKey, $token, now()->addSeconds($ttl));

            return $token;
        } catch (\Throwable $e) {
            Log::error('Google OAuth2 exception for FCM HTTP v1: ' . $e->getMessage());
            return null;
        }
    }

    /**
     * FCM HTTP v1 requires every value inside message.data to be a string.
     */
    private function normalizeDataPayload(array $data): array
    {
        $normalized = [];

        foreach ($data as $key => $value) {
            if ($value === null) {
                continue;
            }

            $strKey = (string) $key;
            if (is_bool($value)) {
                $normalized[$strKey] = $value ? 'true' : 'false';
            } elseif (is_array($value) || is_object($value)) {
                $encoded = json_encode($value, JSON_UNESCAPED_UNICODE);
                $normalized[$strKey] = $encoded === false ? '' : $encoded;
            } else {
                $normalized[$strKey] = (string) $value;
            }
        }

        return $normalized;
    }

    private function shouldDeactivateToken(int $httpStatus, array $errorJson): bool
    {
        $error = $errorJson['error'] ?? [];
        $status = strtoupper((string) ($error['status'] ?? ''));

        if ($httpStatus === 404 || $status === 'UNREGISTERED') {
            return true;
        }

        $details = $error['details'] ?? [];
        if (is_array($details)) {
            foreach ($details as $detail) {
                if (!is_array($detail)) {
                    continue;
                }
                if (strtoupper((string) ($detail['errorCode'] ?? '')) === 'UNREGISTERED') {
                    return true;
                }
                if (isset($detail['fieldViolations']) && is_array($detail['fieldViolations'])) {
                    foreach ($detail['fieldViolations'] as $violation) {
                        if (is_array($violation) && str_contains((string) ($violation['field'] ?? ''), 'token')) {
                            return true;
                        }
                    }
                }
            }
        }

        $message = strtolower((string) ($error['message'] ?? ''));
        return $httpStatus === 400 && str_contains($message, 'registration token');
    }

    private function base64UrlEncode(string $value): string
    {
        return rtrim(strtr(base64_encode($value), '+/', '-_'), '=');
    }

    private function isAbsolutePath(string $path): bool
    {
        return str_starts_with($path, '/') || (bool) preg_match('/^[A-Za-z]:[\\\\\/]/', $path);
    }
}
