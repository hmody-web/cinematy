import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../core/theme/app_theme.dart';

/// Lightweight iOS-style jiggle wrapper that creates ZERO AnimationControllers
/// when [jiggling] is false, and uses a GPU-isolated RepaintBoundary when active.
class TvJiggleWrapper extends StatelessWidget {
  const TvJiggleWrapper({
    super.key,
    required this.jiggling,
    required this.index,
    required this.child,
  });

  final bool jiggling;
  final int index;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    if (!jiggling) return child;
    return _ActiveJiggle(index: index, child: child);
  }
}

class _ActiveJiggle extends StatefulWidget {
  const _ActiveJiggle({required this.index, required this.child});

  final int index;
  final Widget child;

  @override
  State<_ActiveJiggle> createState() => _ActiveJiggleState();
}

class _ActiveJiggleState extends State<_ActiveJiggle>
    with SingleTickerProviderStateMixin {
  late final AnimationController _controller;

  @override
  void initState() {
    super.initState();
    _controller = AnimationController(
      vsync: this,
      duration: Duration(milliseconds: 280 + (widget.index % 3) * 40),
    )..repeat(reverse: true);
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final phaseSign = widget.index.isEven ? 1.0 : -1.0;
    return RepaintBoundary(
      child: AnimatedBuilder(
        animation: _controller,
        child: widget.child,
        builder: (context, child) {
          final angle = ((_controller.value - 0.5) * 2.0) * 0.022 * phaseSign;
          return Transform.rotate(
            angle: angle,
            child: child,
          );
        },
      ),
    );
  }
}

/// Banner displayed while drag-to-reorder jiggle mode is active.
class TvReorderBanner extends StatelessWidget {
  const TvReorderBanner({
    super.key,
    required this.onDone,
    this.onReset,
  });

  final VoidCallback onDone;
  final VoidCallback? onReset;

  @override
  Widget build(BuildContext context) {
    return Container(
      margin: const EdgeInsets.fromLTRB(18, 0, 18, 12),
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
      decoration: BoxDecoration(
        color: AppColors.redBright.withOpacity(.14),
        borderRadius: BorderRadius.circular(16),
        border: Border.all(color: AppColors.redBright.withOpacity(.38)),
      ),
      child: Row(
        children: [
          const Icon(Icons.drag_indicator_rounded,
              color: AppColors.redBright, size: 20),
          const SizedBox(width: 8),
          const Expanded(
            child: Text(
              'وضع الترتيب — اسحب أي مجلد أو قناة لترتيبها',
              style: TextStyle(fontSize: 12, fontWeight: FontWeight.w800),
            ),
          ),
          if (onReset != null) ...[
            TextButton(
              onPressed: () {
                HapticFeedback.lightImpact();
                onReset!();
              },
              style: TextButton.styleFrom(
                padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
                minimumSize: Size.zero,
                tapTargetSize: MaterialTapTargetSize.shrinkWrap,
              ),
              child: Text(
                'افتراضي',
                style: TextStyle(
                  fontSize: 11,
                  fontWeight: FontWeight.w800,
                  color: Colors.white.withOpacity(.78),
                ),
              ),
            ),
            const SizedBox(width: 4),
          ],
          FilledButton(
            onPressed: () {
              HapticFeedback.lightImpact();
              onDone();
            },
            style: FilledButton.styleFrom(
              backgroundColor: AppColors.redBright,
              padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 7),
              minimumSize: Size.zero,
              tapTargetSize: MaterialTapTargetSize.shrinkWrap,
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(999),
              ),
            ),
            child: const Text(
              'تم',
              style: TextStyle(fontSize: 12, fontWeight: FontWeight.w900),
            ),
          ),
        ],
      ),
    );
  }
}

/// Smooth 60fps DragTarget + Draggable tile:
/// - Zero animation overhead when not in edit mode.
/// - RepaintBoundary-isolated drag feedback without expensive dynamic shadows.
/// - Instant non-animated target highlight so dragging never stutters.
class TvDraggableGridTile<T extends Object> extends StatelessWidget {
  const TvDraggableGridTile({
    super.key,
    required this.itemId,
    required this.index,
    required this.editMode,
    required this.onEnterEditMode,
    required this.onReorder,
    required this.child,
  });

  final T itemId;
  final int index;
  final bool editMode;
  final VoidCallback onEnterEditMode;
  final void Function(T draggedId, T targetId) onReorder;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    if (!editMode) {
      return RepaintBoundary(
        child: GestureDetector(
          onLongPress: () {
            HapticFeedback.mediumImpact();
            onEnterEditMode();
          },
          child: child,
        ),
      );
    }

    return DragTarget<T>(
      onWillAcceptWithDetails: (details) => details.data != itemId,
      onAcceptWithDetails: (details) {
        HapticFeedback.selectionClick();
        onReorder(details.data, itemId);
      },
      builder: (context, candidateData, rejectedData) {
        final isHighlighted = candidateData.isNotEmpty;
        return LayoutBuilder(
          builder: (context, constraints) {
            return Draggable<T>(
              data: itemId,
              onDragStarted: () => HapticFeedback.lightImpact(),
              feedback: RepaintBoundary(
                child: Material(
                  color: Colors.transparent,
                  child: SizedBox(
                    width: constraints.maxWidth,
                    height: constraints.maxHeight,
                    child: DecoratedBox(
                      decoration: BoxDecoration(
                        borderRadius: BorderRadius.circular(20),
                        border: Border.all(
                          color: AppColors.redBright.withOpacity(.85),
                          width: 2,
                        ),
                      ),
                      child: child,
                    ),
                  ),
                ),
              ),
              childWhenDragging: Opacity(
                opacity: 0.25,
                child: child,
              ),
              child: DecoratedBox(
                position: DecorationPosition.foreground,
                decoration: BoxDecoration(
                  borderRadius: BorderRadius.circular(20),
                  border: isHighlighted
                      ? Border.all(color: AppColors.redBright, width: 2.2)
                      : null,
                ),
                child: TvJiggleWrapper(
                  jiggling: true,
                  index: index,
                  child: child,
                ),
              ),
            );
          },
        );
      },
    );
  }
}
