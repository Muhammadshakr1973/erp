<?php

namespace App\Providers;

use Illuminate\Cache\RateLimiting\Limit;
use Illuminate\Http\Request;
use Illuminate\Support\Facades\RateLimiter;
use Illuminate\Support\ServiceProvider;

class AppServiceProvider extends ServiceProvider
{
    /**
     * Register any application services.
     */
    public function register(): void
    {
        //
    }

    /**
     * Bootstrap any application services.
     */
    public function boot(): void
    {
        $rateLimitResponse = static function (Request $request, array $headers) {
            return response()->json([
                'message' => 'داواکارییەکان زۆرن، تکایە چەند چرکەیەک چاوەڕێ بکە و دووبارە هەوڵبدەرەوە.',
                'error' => 'TOO_MANY_REQUESTS',
            ], 429, $headers);
        };

        RateLimiter::for('api', static function (Request $request) use ($rateLimitResponse) {
            $key = $request->user()?->id
                ? 'user:' . $request->user()->id
                : 'ip:' . $request->ip();

            return Limit::perMinute(600)->by($key)->response($rateLimitResponse);
        });

        RateLimiter::for('broadcasting', static function (Request $request) use ($rateLimitResponse) {
            $key = $request->user()?->id
                ? 'bcast:user:' . $request->user()->id
                : 'bcast:ip:' . $request->ip();

            return Limit::perMinute(300)->by($key)->response($rateLimitResponse);
        });

        try {
            $cache = \Illuminate\Support\Facades\Cache::store('file');
            if ($cache->get('walkin_customer_zero_ready') === true) {
                return;
            }

            if (\Illuminate\Support\Facades\Schema::hasTable('customers')) {
                $exists = \Illuminate\Support\Facades\DB::table('customers')->where('id', 0)->exists();
                if (!$exists) {
                    $defaultRoute = \Illuminate\Support\Facades\DB::table('routes')->first();
                    if (!$defaultRoute) {
                        $defaultRouteId = \Illuminate\Support\Facades\DB::table('routes')->insertGetId([
                            'name' => 'گشتی',
                            'color' => '#888888',
                            'is_active' => 1,
                            'created_at' => now(),
                            'updated_at' => now(),
                        ]);
                    } else {
                        $defaultRouteId = $defaultRoute->id;
                    }

                    \Illuminate\Support\Facades\DB::statement('SET SESSION sql_mode = "NO_AUTO_VALUE_ON_ZERO";');
                    \Illuminate\Support\Facades\DB::table('customers')->insert([
                        'id' => 0,
                        'name' => 'کڕیاری کاتی (بێ ناو)',
                        'phone' => '00000000000',
                        'customer_name' => null,
                        'route_id' => $defaultRouteId,
                        'price_type' => 'N3',
                        'current_balance' => 0,
                        'is_active' => 1,
                        'created_by' => null,
                        'created_at' => now(),
                        'updated_at' => now(),
                    ]);
                }

                $cache->forever('walkin_customer_zero_ready', true);
            }
        } catch (\Throwable $e) {
            // Silence failure if DB tables aren't fully migrated yet or file cache is unavailable
        }
    }
}
