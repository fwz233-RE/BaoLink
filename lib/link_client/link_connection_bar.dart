import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:bao_link/bao_link.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';

import '../icons/brand_logos.dart';
import '../ide/ide_spinning.dart';
import '../theme/app_theme.dart';
import '../theme/codicons.dart';
import 'link_client_controller.dart';

class LinkConnectionBar extends StatelessWidget {
  const LinkConnectionBar({
    super.key,
    required this.controller,
    this.onOpenSettings,
    this.settingsOpen = false,
  });

  final LinkClientController controller;
  final VoidCallback? onOpenSettings;
  final bool settingsOpen;

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: controller,
      builder: (context, _) {
        final desktop = controller.activeDesktop;
        final phase = controller.phase;
        final path = controller.currentPath;

        final (Color dotColor, String statusText) = switch (phase) {
          LinkClientPhase.connected => (
            const Color(0xFF22C55E),
            _formatPath(path),
          ),
          LinkClientPhase.connecting => (const Color(0xFFF59E0B), '正在连接…'),
          LinkClientPhase.reconnecting => (const Color(0xFFF59E0B), '断线重连中…'),
          LinkClientPhase.pairing => (const Color(0xFF38BDF8), '配对验证中…'),
          LinkClientPhase.error => (
            const Color(0xFFEF4444),
            controller.errorMessage ?? '连接异常',
          ),
          _ => (AppColors.textFaint, '未连接'),
        };

        return Container(
          height: 32,
          padding: const EdgeInsets.symmetric(horizontal: 12),
          decoration: BoxDecoration(
            color: AppColors.sidebarSurface,
            border: Border(
              bottom: BorderSide(color: AppColors.border, width: 1),
            ),
          ),
          child: Row(
            children: [
              const BaoCodeLogo(size: 16, twoTone: true),
              const SizedBox(width: 8),
              Container(
                width: 7,
                height: 7,
                decoration: BoxDecoration(
                  color: dotColor,
                  shape: BoxShape.circle,
                ),
              ),
              const SizedBox(width: 7),
              Expanded(
                child: Align(
                  alignment: Alignment.centerLeft,
                  child: _StatusQuotaTrigger(
                    text: desktop == null
                        ? 'BaoLink · 未绑定远程设备'
                        : [
                            '${desktop.name}${desktop.system.isEmpty ? '' : ' (${desktop.system})'}',
                            statusText,
                            if (phase == LinkClientPhase.connected &&
                                (controller.quotaSummaryText?.isNotEmpty ??
                                    false))
                              controller.quotaSummaryText!,
                          ].join('  ·  '),
                    hasQuota: phase == LinkClientPhase.connected &&
                        (controller.quotaSummaryText?.isNotEmpty ?? false),
                    refreshing: controller.isRefreshingQuota,
                    onTap: phase == LinkClientPhase.connected
                        ? () => controller.refreshRemoteQuota()
                        : null,
                  ),
                ),
              ),
              const SizedBox(width: 10),
              if (phase == LinkClientPhase.reconnecting ||
                  phase == LinkClientPhase.error) ...[
                _BarChipButton(
                  icon: Codicons.refresh,
                  label: '立即重连',
                  onTap: controller.reconnectNow,
                ),
                const SizedBox(width: 6),
              ],
              if (desktop != null) ...[
                _ModeSegmentedSwitch(
                  mode: controller.mainMode,
                  remoteScreenAllowed: controller.canUseRemoteScreen,
                  onChanged: controller.setMainMode,
                ),
                const SizedBox(width: 8),
              ],
              _BarChipButton(
                icon: Codicons.remote,
                label: desktop == null ? '配对设备' : '切换 / 配对',
                accent: desktop == null,
                onTap: controller.openPairingModal,
              ),
              if (onOpenSettings != null) ...[
                const SizedBox(width: 6),
                _BarIconButton(
                  icon: Codicons.settingsGear,
                  tooltip: '设置',
                  accent: settingsOpen,
                  onTap: onOpenSettings!,
                ),
              ],
            ],
          ),
        );
      },
    );
  }

  static String _formatPath(LinkPath path) {
    final kindLabel = switch (path.kind) {
      LinkPathKind.lan => '同 Wi-Fi 局域网直连',
      LinkPathKind.direct => 'P2P 加密直连',
      LinkPathKind.relay => '端到端加密中继',
      LinkPathKind.none => '已连接',
    };
    final rtt = path.rtt;
    return rtt == null ? kindLabel : '$kindLabel · ${rtt.inMilliseconds} ms';
  }
}

class _ModeSegmentedSwitch extends StatefulWidget {
  const _ModeSegmentedSwitch({
    required this.mode,
    required this.remoteScreenAllowed,
    required this.onChanged,
  });

  final BaoLinkMainMode mode;
  final bool remoteScreenAllowed;
  final ValueChanged<BaoLinkMainMode> onChanged;

  @override
  State<_ModeSegmentedSwitch> createState() => _ModeSegmentedSwitchState();
}

class _ModeSegmentedSwitchState extends State<_ModeSegmentedSwitch>
    with SingleTickerProviderStateMixin {
  late final AnimationController _anim;
  bool _bouncing = false;
  double _switchFrom = 0.0;
  double _switchTo = 0.0;

  static const Duration _kSwitchDuration = Duration(milliseconds: 230);
  static const Duration _kBounceDuration = Duration(milliseconds: 500);

  double get _targetForMode =>
      (widget.mode == BaoLinkMainMode.remoteScreen && widget.remoteScreenAllowed)
      ? 1.0
      : 0.0;

  @override
  void initState() {
    super.initState();
    _switchFrom = _targetForMode;
    _switchTo = _switchFrom;
    _anim = AnimationController(vsync: this, duration: _kSwitchDuration)
      ..value = 1.0;
  }

  @override
  void didUpdateWidget(covariant _ModeSegmentedSwitch oldWidget) {
    super.didUpdateWidget(oldWidget);
    final nextTarget = _targetForMode;
    if (_bouncing) {
      if (nextTarget == 1.0) {
        _bouncing = false;
        _switchFrom = _currentVisualState().pos;
        _switchTo = 1.0;
        _anim
          ..duration = _kSwitchDuration
          ..forward(from: 0.0);
      }
      return;
    }
    if ((nextTarget - _switchTo).abs() > 0.001) {
      _switchFrom = _currentVisualState().pos;
      _switchTo = nextTarget;
      _anim
        ..duration = _kSwitchDuration
        ..forward(from: 0.0);
    }
  }

  @override
  void dispose() {
    _anim.dispose();
    super.dispose();
  }

  void _triggerFailedJumpBounce() {
    setState(() {
      _bouncing = true;
      _switchFrom = 0.0;
      _switchTo = 0.0;
    });
    _anim
      ..duration = _kBounceDuration
      ..forward(from: 0.0).whenCompleteOrCancel(() {
        if (!mounted) return;
        if (_bouncing && _anim.value >= 0.999) {
          setState(() => _bouncing = false);
        }
      });
  }

  void _handleTap(BaoLinkMainMode target) {
    if (target == BaoLinkMainMode.remoteScreen && !widget.remoteScreenAllowed) {
      _triggerFailedJumpBounce();
      return;
    }
    if (_bouncing) {
      setState(() => _bouncing = false);
    }
    widget.onChanged(target);
  }

  ({double pos, double stretch, double impact, double targetShake})
  _currentVisualState() {
    if (!_bouncing) {
      final t = Curves.easeOutBack.transform(_anim.value.clamp(0.0, 1.0));
      final pos = ui.lerpDouble(_switchFrom, _switchTo, t) ?? _switchTo;
      final velocityStretch =
          4.0 *
          (_switchTo - _switchFrom).abs() *
          math.sin(_anim.value.clamp(0.0, 1.0) * math.pi);
      return (
        pos: pos,
        stretch: velocityStretch,
        impact: 0.0,
        targetShake: 0.0,
      );
    }

    final u = _anim.value.clamp(0.0, 1.0);
    if (u <= 0.27) {
      // Phase 1: Eager leap rightward toward "远程屏幕直控".
      final s = u / 0.27;
      return (
        pos: 0.52 * Curves.easeOutCubic.transform(s),
        stretch: 11.0 * math.sin(s * math.pi),
        impact: s > 0.6 ? (s - 0.6) / 0.4 : 0.0,
        targetShake: 0.0,
      );
    }
    if (u <= 0.36) {
      // Phase 2: Mid-air collision & squash before failing to land.
      final s = (u - 0.27) / 0.09;
      return (
        pos: 0.52 + 0.025 * math.sin(s * math.pi),
        stretch: -4.5 * math.sin(s * math.pi),
        impact: 1.0,
        targetShake: 2.6 * math.sin(s * math.pi),
      );
    }
    // Phase 3: Underdamped spring snap-back into "工作台" with cushion recoil.
    final s = (u - 0.36) / 0.64;
    final envelope = math.exp(-5.0 * s) * (1.0 - s * s * s);
    return (
      pos: 0.52 * envelope * math.cos(2.4 * math.pi * s),
      stretch: -5.5 * envelope * math.sin(2.4 * math.pi * s),
      impact: (1.0 - s * 2.6).clamp(0.0, 1.0),
      targetShake: -2.2 * math.exp(-7.0 * s) * math.sin(3.0 * math.pi * s),
    );
  }

  @override
  Widget build(BuildContext context) {
    return AnimatedBuilder(
      animation: _anim,
      builder: (context, _) {
        final visual = _currentVisualState();
        final effectivePos = visual.pos.clamp(0.0, 1.0);

        Widget buildTab({
          required Key key,
          required BaoLinkMainMode target,
          required IconData icon,
          required String label,
          required double highlightWeight,
          double shakeDx = 0.0,
          String? tooltip,
        }) {
          final iconColor = Color.lerp(
            AppColors.textMuted,
            const Color(0xFF38BDF8),
            highlightWeight,
          )!;
          final textColor = Color.lerp(
            AppColors.textMuted,
            AppColors.textPrimary,
            highlightWeight,
          )!;
          final activeLike = highlightWeight >= 0.55;

          Widget content = GestureDetector(
            key: key,
            behavior: HitTestBehavior.opaque,
            onTap: () => _handleTap(target),
            child: MouseRegion(
              cursor: SystemMouseCursors.click,
              child: Transform.translate(
                offset: Offset(shakeDx, 0),
                child: Padding(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 9,
                    vertical: 3,
                  ),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Icon(icon, size: 13, color: iconColor),
                      const SizedBox(width: 5),
                      Text(
                        label,
                        style: TextStyle(
                          fontSize: 11.5,
                          fontWeight: activeLike
                              ? FontWeight.w600
                              : FontWeight.w400,
                          color: textColor,
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          );

          if (tooltip != null && tooltip.isNotEmpty) {
            content = Tooltip(
              message: tooltip,
              waitDuration: const Duration(milliseconds: 350),
              child: content,
            );
          }
          return content;
        }

        return Container(
          padding: const EdgeInsets.all(2),
          decoration: BoxDecoration(
            color: AppColors.windowCanvas.withValues(alpha: 0.55),
            borderRadius: BorderRadius.circular(7),
            border: Border.all(color: AppColors.border, width: 1),
          ),
          child: _SlidingPillSegmentedTrack(
            key: const Key('baolink_mode_pill_track'),
            progress: visual.pos,
            stretch: visual.stretch,
            impact: visual.impact,
            gap: 2.0,
            children: [
              buildTab(
                key: const Key('baolink_tab_workbench'),
                target: BaoLinkMainMode.workbench,
                icon: Codicons.commentDiscussion,
                label: '工作台',
                highlightWeight: (1.0 - effectivePos).clamp(0.0, 1.0),
              ),
              buildTab(
                key: const Key('baolink_tab_remote_screen'),
                target: BaoLinkMainMode.remoteScreen,
                icon: Codicons.deviceDesktop,
                label: '远程屏幕直控',
                highlightWeight: widget.remoteScreenAllowed
                    ? effectivePos
                    : (effectivePos * 0.65).clamp(0.0, 0.45),
                shakeDx: visual.targetShake,
                tooltip: widget.remoteScreenAllowed
                    ? null
                    : '仅同 Wi-Fi 局域网可用（远程连接已禁用屏幕直控）',
              ),
            ],
          ),
        );
      },
    );
  }
}

class _SlidingPillSegmentedTrack extends MultiChildRenderObjectWidget {
  const _SlidingPillSegmentedTrack({
    super.key,
    required this.progress,
    required this.stretch,
    required this.impact,
    required this.gap,
    required super.children,
  });

  final double progress;
  final double stretch;
  final double impact;
  final double gap;

  @override
  RenderObject createRenderObject(BuildContext context) {
    return _RenderSlidingPillSegmentedTrack(
      progress: progress,
      stretch: stretch,
      impact: impact,
      gap: gap,
    );
  }

  @override
  void updateRenderObject(
    BuildContext context,
    covariant _RenderSlidingPillSegmentedTrack renderObject,
  ) {
    renderObject
      ..progress = progress
      ..stretch = stretch
      ..impact = impact
      ..gap = gap;
  }
}

class _SlidingPillParentData extends ContainerBoxParentData<RenderBox> {}

@visibleForTesting
class RenderSlidingPillTrackAccess {
  const RenderSlidingPillTrackAccess._();

  static double? pillProgressOf(RenderObject? ro) =>
      ro is _RenderSlidingPillSegmentedTrack ? ro.progress : null;
}

class _RenderSlidingPillSegmentedTrack extends RenderBox
    with
        ContainerRenderObjectMixin<RenderBox, _SlidingPillParentData>,
        RenderBoxContainerDefaultsMixin<RenderBox, _SlidingPillParentData> {
  _RenderSlidingPillSegmentedTrack({
    required double progress,
    required double stretch,
    required double impact,
    required double gap,
  }) {
    _progress = progress;
    _stretch = stretch;
    _impact = impact;
    _gap = gap;
  }

  double _progress = 0.0;
  double get progress => _progress;
  set progress(double value) {
    if (_progress == value) return;
    _progress = value;
    markNeedsPaint();
  }

  double _stretch = 0.0;
  set stretch(double value) {
    if (_stretch == value) return;
    _stretch = value;
    markNeedsPaint();
  }

  double _impact = 0.0;
  set impact(double value) {
    if (_impact == value) return;
    _impact = value;
    markNeedsPaint();
  }

  double _gap = 2.0;
  set gap(double value) {
    if (_gap == value) return;
    _gap = value;
    markNeedsLayout();
  }

  @override
  void setupParentData(RenderBox child) {
    if (child.parentData is! _SlidingPillParentData) {
      child.parentData = _SlidingPillParentData();
    }
  }

  @override
  void performLayout() {
    final first = firstChild;
    if (first == null) {
      size = constraints.smallest;
      return;
    }
    final second = childAfter(first);
    final loose = BoxConstraints(maxHeight: constraints.maxHeight);
    first.layout(loose, parentUsesSize: true);
    final s0 = first.size;
    var totalW = s0.width;
    var maxH = s0.height;
    Size s1 = Size.zero;
    if (second != null) {
      second.layout(loose, parentUsesSize: true);
      s1 = second.size;
      totalW += _gap + s1.width;
      maxH = math.max(maxH, s1.height);
    }
    size = constraints.constrain(Size(totalW, maxH));
    (first.parentData! as _SlidingPillParentData).offset = Offset(
      0,
      (size.height - s0.height) / 2,
    );
    if (second != null) {
      (second.parentData! as _SlidingPillParentData).offset = Offset(
        s0.width + _gap,
        (size.height - s1.height) / 2,
      );
    }
  }

  @override
  void paint(PaintingContext context, Offset offset) {
    final first = firstChild;
    final second = first == null ? null : childAfter(first);
    if (first != null && second != null) {
      final w0 = first.size.width;
      final w1 = second.size.width;
      final travel = w0 + _gap;
      final clampedT = _progress.clamp(0.0, 1.0);
      final baseLeft = travel * _progress;
      final baseWidth = ui.lerpDouble(w0, w1, clampedT) ?? w0;

      // Apply forward/rebound horizontal stretch & subtle volume-preserving vertical squash.
      final pillWidth = (baseWidth + _stretch).clamp(24.0, w0 + _gap + w1);
      final leftAdjust = _stretch >= 0 ? -_stretch * 0.18 : -_stretch * 0.5;
      final pillLeft = (baseLeft + leftAdjust).clamp(
        -2.0,
        math.max(0.0, size.width - pillWidth + 2.0),
      );
      final verticalInset = (_stretch * 0.06).clamp(-1.0, 1.2);

      final pillRect = Rect.fromLTWH(
        offset.dx + pillLeft,
        offset.dy + verticalInset,
        pillWidth,
        (size.height - verticalInset * 2).clamp(4.0, size.height + 2.0),
      );
      final rrect = RRect.fromRectAndRadius(pillRect, const Radius.circular(5));

      final fillPaint = Paint()
        ..style = PaintingStyle.fill
        ..color = Color.lerp(
          const Color(0xFF38BDF8).withValues(alpha: 0.16),
          const Color(0xFF38BDF8).withValues(alpha: 0.28),
          _impact.clamp(0.0, 1.0),
        )!;
      context.canvas.drawRRect(rrect, fillPaint);

      final borderPaint = Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = 1.0
        ..color = Color.lerp(
          const Color(0xFF38BDF8).withValues(alpha: 0.28),
          const Color(0xFF7DD3FC).withValues(alpha: 0.78),
          _impact.clamp(0.0, 1.0),
        )!;
      context.canvas.drawRRect(rrect, borderPaint);
    }

    defaultPaint(context, offset);
  }

  @override
  bool hitTestChildren(BoxHitTestResult result, {required Offset position}) {
    return defaultHitTestChildren(result, position: position);
  }
}

class _StatusQuotaTrigger extends StatefulWidget {
  const _StatusQuotaTrigger({
    required this.text,
    required this.hasQuota,
    required this.refreshing,
    required this.onTap,
  });

  final String text;
  final bool hasQuota;
  final bool refreshing;
  final VoidCallback? onTap;

  @override
  State<_StatusQuotaTrigger> createState() => _StatusQuotaTriggerState();
}

class _StatusQuotaTriggerState extends State<_StatusQuotaTrigger> {
  bool _hovered = false;
  bool _pressed = false;

  @override
  Widget build(BuildContext context) {
    final interactive = widget.onTap != null && !widget.refreshing;
    return MouseRegion(
      cursor: widget.onTap != null
          ? SystemMouseCursors.click
          : MouseCursor.defer,
      onEnter: (_) => setState(() => _hovered = true),
      onExit: (_) => setState(() {
        _hovered = false;
        _pressed = false;
      }),
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTapDown: interactive ? (_) => setState(() => _pressed = true) : null,
        onTapUp: interactive ? (_) => setState(() => _pressed = false) : null,
        onTapCancel: () => setState(() => _pressed = false),
        onTap: interactive ? widget.onTap : null,
        child: AnimatedScale(
          scale: _pressed ? 0.985 : 1.0,
          duration: const Duration(milliseconds: 90),
          child: AnimatedContainer(
            duration: const Duration(milliseconds: 120),
            padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 3),
            decoration: BoxDecoration(
              color: _pressed
                  ? const Color(0xFF38BDF8).withValues(alpha: 0.14)
                  : (_hovered && widget.onTap != null)
                  ? AppColors.windowCanvas.withValues(alpha: 0.55)
                  : Colors.transparent,
              borderRadius: BorderRadius.circular(5),
            ),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Flexible(
                  child: Text(
                    widget.text,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      color: AppColors.textPrimary,
                      fontSize: 12,
                      fontWeight: FontWeight.w500,
                    ),
                  ),
                ),
                if (widget.refreshing) ...[
                  const SizedBox(width: 6),
                  const IdeSpinning(
                    Icon(
                      Codicons.sync,
                      size: 12,
                      color: Color(0xFF38BDF8),
                    ),
                  ),
                ] else if (_hovered && widget.hasQuota) ...[
                  const SizedBox(width: 5),
                  Icon(
                    Codicons.refresh,
                    size: 11.5,
                    color: AppColors.textMuted,
                  ),
                ],
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _BarChipButton extends StatefulWidget {
  const _BarChipButton({
    required this.icon,
    required this.label,
    required this.onTap,
    this.accent = false,
  });

  final IconData icon;
  final String label;
  final VoidCallback onTap;
  final bool accent;

  @override
  State<_BarChipButton> createState() => _BarChipButtonState();
}

class _BarChipButtonState extends State<_BarChipButton> {
  bool _hovered = false;
  bool _pressed = false;

  @override
  Widget build(BuildContext context) {
    final activeAccent = widget.accent;
    final fg = activeAccent
        ? const Color(0xFF38BDF8)
        : (_hovered ? AppColors.textPrimary : AppColors.textMuted);
    final iconWidget = Icon(widget.icon, size: 12.5, color: fg);
    return MouseRegion(
      cursor: SystemMouseCursors.click,
      onEnter: (_) => setState(() => _hovered = true),
      onExit: (_) => setState(() {
        _hovered = false;
        _pressed = false;
      }),
      child: GestureDetector(
        onTapDown: (_) => setState(() => _pressed = true),
        onTapUp: (_) => setState(() => _pressed = false),
        onTapCancel: () => setState(() => _pressed = false),
        onTap: widget.onTap,
        child: AnimatedScale(
          scale: _pressed ? 0.95 : 1.0,
          duration: const Duration(milliseconds: 90),
          child: AnimatedContainer(
            duration: const Duration(milliseconds: 120),
            padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
            decoration: BoxDecoration(
              color: _pressed
                  ? const Color(0xFF38BDF8).withValues(alpha: 0.22)
                  : activeAccent
                  ? const Color(0xFF38BDF8).withValues(alpha: 0.14)
                  : _hovered
                  ? AppColors.windowCanvas.withValues(alpha: 0.78)
                  : AppColors.windowCanvas.withValues(alpha: 0.4),
              borderRadius: BorderRadius.circular(5),
              border: Border.all(
                color: activeAccent
                    ? const Color(0xFF38BDF8).withValues(alpha: 0.45)
                    : _hovered
                    ? AppColors.textFaint.withValues(alpha: 0.45)
                    : AppColors.border,
              ),
            ),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                iconWidget,
                const SizedBox(width: 5),
                Text(
                  widget.label,
                  style: TextStyle(
                    fontSize: 11.5,
                    color: (activeAccent || _hovered)
                        ? AppColors.textPrimary
                        : AppColors.textMuted,
                    fontWeight: activeAccent ? FontWeight.w600 : FontWeight.w400,
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _BarIconButton extends StatefulWidget {
  const _BarIconButton({
    required this.icon,
    required this.tooltip,
    required this.onTap,
    this.accent = false,
  });

  final IconData icon;
  final String tooltip;
  final VoidCallback onTap;
  final bool accent;

  @override
  State<_BarIconButton> createState() => _BarIconButtonState();
}

class _BarIconButtonState extends State<_BarIconButton> {
  bool _hovered = false;
  bool _pressed = false;

  @override
  Widget build(BuildContext context) {
    final fg = widget.accent
        ? const Color(0xFF38BDF8)
        : (_hovered ? AppColors.textPrimary : AppColors.textMuted);
    return Tooltip(
      message: widget.tooltip,
      child: MouseRegion(
        cursor: SystemMouseCursors.click,
        onEnter: (_) => setState(() => _hovered = true),
        onExit: (_) => setState(() {
          _hovered = false;
          _pressed = false;
        }),
        child: GestureDetector(
          onTapDown: (_) => setState(() => _pressed = true),
          onTapUp: (_) => setState(() => _pressed = false),
          onTapCancel: () => setState(() => _pressed = false),
          onTap: widget.onTap,
          child: AnimatedScale(
            scale: _pressed ? 0.94 : 1.0,
            duration: const Duration(milliseconds: 90),
            child: AnimatedContainer(
              duration: const Duration(milliseconds: 120),
              padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 4),
              decoration: BoxDecoration(
                color: _pressed
                    ? const Color(0xFF38BDF8).withValues(alpha: 0.22)
                    : widget.accent
                    ? const Color(0xFF38BDF8).withValues(alpha: 0.14)
                    : _hovered
                    ? AppColors.windowCanvas.withValues(alpha: 0.78)
                    : AppColors.windowCanvas.withValues(alpha: 0.4),
                borderRadius: BorderRadius.circular(5),
                border: Border.all(
                  color: widget.accent
                      ? const Color(0xFF38BDF8).withValues(alpha: 0.45)
                      : _hovered
                      ? AppColors.textFaint.withValues(alpha: 0.45)
                      : AppColors.border,
                ),
              ),
              child: Icon(widget.icon, size: 13.5, color: fg),
            ),
          ),
        ),
      ),
    );
  }
}
