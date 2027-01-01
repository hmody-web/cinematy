import 'package:cached_network_image/cached_network_image.dart';
import 'package:flutter/material.dart';

import '../core/network/image_cache.dart';
import '../core/theme/app_theme.dart';

String _stableImageCacheKey(String url) {
  final uri = Uri.tryParse(url.trim());
  if (uri == null || !uri.hasAuthority) return url.trim();
  // Akwam/CDN mirrors may append changing query parameters to the same poster.
  // Cache the actual image path as one object so returning to a screen is instant.
  return uri.replace(query: '', fragment: '').toString();
}

class CinematyNetworkImage extends StatelessWidget {
  const CinematyNetworkImage({
    super.key,
    required this.url,
    this.fit = BoxFit.cover,
    this.borderRadius = BorderRadius.zero,
    this.memCacheWidth = 480,
    this.fallbackPreviewUrl,
    this.fallbackMemCacheWidth = 320,
  });

  final String url;
  final BoxFit fit;
  final BorderRadius borderRadius;
  final int memCacheWidth;

  /// Optional already-cached lower-res image (e.g. posterUrl when loading
  /// backdropUrl on DetailsScreen) displayed instantly on frame 0 so the user
  /// never sees a blank loading box while the high-res cover arrives.
  final String? fallbackPreviewUrl;
  final int fallbackMemCacheWidth;

  @override
  Widget build(BuildContext context) {
    final trimmed = url.trim();
    final preview = fallbackPreviewUrl?.trim();
    final hasPreview =
        preview != null && preview.isNotEmpty && preview != trimmed;

    Widget buildPlaceholder() {
      if (hasPreview) {
        return CachedNetworkImage(
          imageUrl: preview,
          cacheKey: _stableImageCacheKey(preview),
          cacheManager: CinematyImageCacheManager.instance,
          fit: fit,
          fadeInDuration: Duration.zero,
          fadeOutDuration: Duration.zero,
          memCacheWidth: fallbackMemCacheWidth,
          imageBuilder: (_, provider) => Image(
            image: provider,
            fit: fit,
            gaplessPlayback: true,
            filterQuality: FilterQuality.low,
          ),
          placeholder: (_, __) => const _StaticPlaceholder(),
          errorWidget: (_, __, ___) => const _StaticPlaceholder(),
        );
      }
      return const _StaticPlaceholder();
    }

    final child = trimmed.isEmpty
        ? buildPlaceholder()
        : CachedNetworkImage(
            imageUrl: trimmed,
            cacheKey: _stableImageCacheKey(trimmed),
            cacheManager: CinematyImageCacheManager.instance,
            fit: fit,
            useOldImageOnUrlChange: true,
            fadeInDuration: Duration.zero,
            fadeOutDuration: Duration.zero,
            memCacheWidth: memCacheWidth,
            maxWidthDiskCache: 1200,
            maxHeightDiskCache: 1800,
            imageBuilder: (_, provider) => Image(
              image: provider,
              fit: fit,
              gaplessPlayback: true,
              filterQuality: FilterQuality.low,
            ),
            placeholder: (_, __) => buildPlaceholder(),
            errorWidget: (_, __, ___) =>
                hasPreview ? buildPlaceholder() : const _StaticPlaceholder(error: true),
          );

    if (borderRadius == BorderRadius.zero) return child;
    return ClipRRect(borderRadius: borderRadius, child: child);
  }
}

class _StaticPlaceholder extends StatelessWidget {
  const _StaticPlaceholder({this.error = false});
  final bool error;

  @override
  Widget build(BuildContext context) {
    return DecoratedBox(
      decoration: const BoxDecoration(color: AppColors.surfaceHigh),
      child: error
          ? Center(
              child: Icon(
                Icons.movie_creation_outlined,
                color: Colors.white.withOpacity(.16),
                size: 28,
              ),
            )
          : const SizedBox.expand(),
    );
  }
}
