import 'package:cached_network_image/cached_network_image.dart';
import 'package:flutter/material.dart';

/// Gardi Company official brand logo widget
class GardiLogo extends StatelessWidget {
  static const String _assetPath = 'assets/images/1.png';
  static const String fallbackLogoUrl =
      'https://raw.githubusercontent.com/Muhammadshakr1973/pos/refs/heads/main/logo.png';

  final double height;
  final double? width;
  final BoxFit fit;

  const GardiLogo({
    super.key,
    this.height = 36,
    this.width,
    this.fit = BoxFit.contain,
  });

  @override
  Widget build(BuildContext context) {
    return Image.asset(
      _assetPath,
      height: height,
      width: width,
      fit: fit,
      errorBuilder: (context, error, stackTrace) {
        return CachedNetworkImage(
          imageUrl: fallbackLogoUrl,
          height: height,
          width: width,
          fit: fit,
          errorWidget: (context, url, networkError) {
            return SizedBox(
              height: height,
              width: width,
              child: Center(
                child: Icon(
                  Icons.apartment_rounded,
                  size: height * 0.75,
                  color: Theme.of(context).colorScheme.primary,
                ),
              ),
            );
          },
        );
      },
    );
  }
}

/// Clickable Gardi Company logo that runs a refresh callback and shows a spinner while refreshing
class GardiRefreshLogo extends StatefulWidget {
  final Future<void> Function()? onRefresh;
  final VoidCallback? onTap;
  final double size;
  final String tooltip;
  final bool? isRefreshing;

  const GardiRefreshLogo({
    super.key,
    this.onRefresh,
    this.onTap,
    this.size = 36,
    this.tooltip = 'نوێکردنەوەی داتا',
    this.isRefreshing,
  });

  @override
  State<GardiRefreshLogo> createState() => _GardiRefreshLogoState();
}

class _GardiRefreshLogoState extends State<GardiRefreshLogo> {
  bool _internalRefreshing = false;

  bool get _isBusy => widget.isRefreshing ?? _internalRefreshing;

  Future<void> _handleTap() async {
    if (_isBusy) return;
    if (widget.onRefresh == null) {
      widget.onTap?.call();
      return;
    }
    setState(() => _internalRefreshing = true);
    try {
      await widget.onRefresh!();
    } catch (_) {
      // Provider error state handles displaying errors in the screen UI.
    } finally {
      if (mounted) {
        setState(() => _internalRefreshing = false);
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final busy = _isBusy;
    if (widget.onRefresh == null && widget.onTap == null) {
      return Padding(
        padding: const EdgeInsets.symmetric(horizontal: 2, vertical: 1),
        child: GardiLogo(
          height: widget.size,
          width: widget.size,
          fit: BoxFit.contain,
        ),
      );
    }

    final logoWidget = Tooltip(
      message: widget.tooltip,
      child: Material(
        color: Colors.transparent,
        child: InkWell(
          onTap: busy ? null : _handleTap,
          borderRadius: BorderRadius.circular(8),
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 2, vertical: 1),
            child: SizedBox(
              width: widget.size,
              height: widget.size,
              child: Stack(
                alignment: Alignment.center,
                children: [
                  AnimatedOpacity(
                    opacity: busy ? 0.35 : 1.0,
                    duration: const Duration(milliseconds: 180),
                    child: GardiLogo(
                      height: widget.size,
                      width: widget.size,
                      fit: BoxFit.contain,
                    ),
                  ),
                  if (busy)
                    SizedBox(
                      width: widget.size * 0.5,
                      height: widget.size * 0.5,
                      child: const CircularProgressIndicator(strokeWidth: 2.2),
                    ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
    return logoWidget;
  }
}

/// Reusable AppBar leading widget displaying Gardi logo (clickable refresh logo when [onRefresh] is provided, static logo otherwise) with optional back button.
/// When [showBackButton] is true, pass `leadingWidth: GardiAppBarLeading.backWithLogoWidth` on the AppBar.
class GardiAppBarLeading extends StatelessWidget {
  static const double backWithLogoWidth = 96;

  final bool showBackButton;
  final VoidCallback? onBack;
  final Future<void> Function()? onRefresh;
  final String tooltip;
  final double logoSize;

  const GardiAppBarLeading({
    super.key,
    this.showBackButton = false,
    this.onBack,
    this.onRefresh,
    this.tooltip = 'نوێکردنەوەی داتا',
    this.logoSize = 36,
  });

  Widget _buildLogo(double size) {
    if (onRefresh == null) {
      return Padding(
        padding: const EdgeInsets.symmetric(horizontal: 2, vertical: 1),
        child: GardiLogo(
          height: size,
          width: size,
          fit: BoxFit.contain,
        ),
      );
    }
    return GardiRefreshLogo(
      onRefresh: onRefresh,
      size: size,
      tooltip: tooltip,
    );
  }

  @override
  Widget build(BuildContext context) {
    if (showBackButton) {
      return Padding(
        padding: const EdgeInsetsDirectional.only(start: 2),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            BackButton(onPressed: onBack),
            _buildLogo(logoSize < 34 ? logoSize : 32),
          ],
        ),
      );
    }
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 6),
      child: Center(
        child: _buildLogo(logoSize),
      ),
    );
  }
}
