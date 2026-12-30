import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../core/theme/app_theme.dart';

/// Wraps any TV card or folder tile with an iOS-style jiggle/wobble animation
/// when [jiggling] is true.
class TvJiggleWrapper extends StatefulWidget {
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
  State<TvJiggleWrapper> createState() => _TvJiggleWrapperState();
}

class _TvJiggleWrapperState extends State<TvJiggleWrapper>
    with SingleTickerProviderStateMixin {
  late final AnimationController _controller;

  @override
  void initState() {
    super.initState();
    _controller = AnimationController(
      vsync: this,
      duration: Duration(milliseconds: 240 + (widget.index % 3) * 35),
    );
    if (widget.jiggling) {
      _controller.repeat(reverse: true);
    }
  }

  @override
  void didUpdateWidget(covariant TvJiggleWrapper oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.jiggling && !_controller.isAnimating) {
      _controller.repeat(reverse: true);
    } else if (!widget.jiggling && _controller.isAnimating) {
      _controller.stop();
      _controller.value = 0.5;
    }
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    if (!widget.jiggling) return widget.child;
    final phaseSign = widget.index.isEven ? 1.0 : -1.0;
    return AnimatedBuilder(
      animation: _controller,
      child: widget.child,
      builder: (context, child) {
        final angle = ((_controller.value - 0.5) * 2.0) * 0.026 * phaseSign;
        final dy = math.sin(_controller.value * math.pi * 2) * 0.9;
        return Transform.translate(
          offset: Offset(0, dy),
          child: Transform.rotate(
            angle: angle,
            child: child,
          ),
        );
      },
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

/// Wraps a grid tile with DragTarget + Draggable support during edit mode,
/// and triggers edit mode via long-press when not yet editing.
class TvDraggableGridTile<T extends Object> extends StatefulWidget {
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
  State<TvDraggableGridTile<T>> createState() => _TvDraggableGridTileState<T>();
}

class _TvDraggableGridTileState<T extends Object>
    extends State<TvDraggableGridTile<T>> {
  bool _hovered = false;

  @override
  Widget build(BuildContext context) {
    if (!widget.editMode) {
      return GestureDetector(
        onLongPress: () {
          HapticFeedback.mediumImpact();
          widget.onEnterEditMode();
        },
        child: widget.child,
      );
    }

    return DragTarget<T>(
      onWillAcceptWithDetails: (details) {
        final accept = details.data != widget.itemId;
        if (accept && !_hovered) {
          setState(() => _hovered = true);
        }
        return accept;
      },
      onLeave: (_) {
        if (_hovered) setState(() => _hovered = false);
      },
      onAcceptWithDetails: (details) {
        if (_hovered) setState(() => _hovered = false);
        HapticFeedback.selectionClick();
        widget.onReorder(details.data, widget.itemId);
      },
      builder: (context, candidateData, rejectedData) {
        final isHighlighted = _hovered || candidateData.isNotEmpty;
        return LayoutBuilder(
          builder: (context, constraints) {
            return Draggable<T>(
              data: widget.itemId,
              onDragStarted: () => HapticFeedback.lightImpact(),
              feedback: Material(
                color: Colors.transparent,
                elevation: 14,
                borderRadius: BorderRadius.circular(20),
                child: SizedBox(
                  width: constraints.maxWidth,
                  height: constraints.maxHeight,
                  child: Transform.scale(
                    scale: 1.05,
                    child: Opacity(opacity: 0.94, child: widget.child),
                  ),
                ),
              ),
              childWhenDragging: Opacity(
                opacity: 0.28,
                child: widget.child,
              ),
              child: AnimatedContainer(
                duration: const Duration(milliseconds: 160),
                decoration: BoxDecoration(
                  borderRadius: BorderRadius.circular(22),
                  border: isHighlighted
                      ? Border.all(color: AppColors.redBright, width: 2.2)
                      : null,
                ),
                child: TvJiggleWrapper(
                  jiggling: widget.editMode,
                  index: widget.index,
                  child: widget.child,
                ),
              ),
            );
          },
        );
      },
    );
  }
}
