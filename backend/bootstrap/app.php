<?php

use Illuminate\Foundation\Application;
use Illuminate\Foundation\Configuration\Exceptions;
use Illuminate\Foundation\Configuration\Middleware;
use Illuminate\Http\Request;

return Application::configure(basePath: dirname(__DIR__))
    ->withRouting(
        web: __DIR__.'/../routes/web.php',
        api: __DIR__.'/../routes/api.php',
        commands: __DIR__.'/../routes/console.php',
        channels: __DIR__.'/../routes/channels.php',
        health: '/up',
    )
    ->withMiddleware(function (Middleware $middleware): void {
        $middleware->api(append: [
            \App\Http\Middleware\AppendServerDomainHeader::class,
        ]);
        $middleware->alias([
            'permission' => \App\Http\Middleware\EnsureHasPermission::class,
            'owner' => \App\Http\Middleware\EnsureOwner::class,
            'active' => \App\Http\Middleware\CheckActiveUser::class,
            'idempotent' => \App\Http\Middleware\Idempotency::class,
        ]);
    })
    ->withExceptions(function (Exceptions $exceptions): void {
        $exceptions->shouldRenderJsonWhen(
            fn (Request $request) => $request->is('api/*') || $request->expectsJson(),
        );

        $exceptions->render(function (\App\Exceptions\ConcurrencyConflictException $e, Request $request) {
            $order = $e->getOrder();
            return response()->json([
                'error' => 'CONFLICT_VERSION',
                'message' => $e->getMessage(),
                'current_version' => $order->version,
                'conflict_data' => [
                    'order_id' => $order->id,
                    'version' => $order->version,
                    'total_amount' => $order->total_amount,
                    'subtotal' => $order->subtotal,
                ]
            ], 409);
        });

        $exceptions->render(function (\Throwable $e, Request $request) {
            if (!($request->is('api/*') || $request->expectsJson())) {
                return null;
            }

            $isDbException =
                $e instanceof \Illuminate\Database\QueryException ||
                $e instanceof \PDOException ||
                $e->getPrevious() instanceof \PDOException;

            if (!$isDbException) {
                return null;
            }

            $msg = strtolower($e->getMessage() . ' ' . ($e->getPrevious()?->getMessage() ?? ''));
            $isTransientConnectionError =
                str_contains($msg, '[2002]') ||
                str_contains($msg, '[2006]') ||
                str_contains($msg, '[1040]') ||
                str_contains($msg, '[1203]') ||
                str_contains($msg, '[1226]') ||
                str_contains($msg, 'operation not permitted') ||
                str_contains($msg, 'too many connections') ||
                str_contains($msg, 'max_user_connections') ||
                str_contains($msg, 'server has gone away') ||
                str_contains($msg, 'connection refused') ||
                str_contains($msg, 'lost connection') ||
                str_contains($msg, 'no such file or directory');

            if (!$isTransientConnectionError) {
                return null;
            }

            \Illuminate\Support\Facades\Log::error('Database connection error on API request', [
                'path' => $request->path(),
                'message' => $e->getMessage(),
            ]);

            return response()->json([
                'message' => 'سێرڤەر لە ئێستادا سەرقاڵە یان پەیوەندی بە بنکەی دراوەوە پچڕاوە. تکایە دووبارە هەوڵبدەرەوە.',
                'error' => 'DATABASE_UNAVAILABLE',
            ], 503);
        });
    })->create();
