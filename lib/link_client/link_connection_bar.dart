import 'package:bao_link/bao_link.dart';
import 'package:flutter/material.dart';

import '../icons/brand_logos.dart';
import '../ide/ide_spinning.dart';
import '../theme/app_theme.dart';
import '../theme/codicons.dart';
import 'link_client_controller.dart';

class LinkConnectionBar extends StatelessWidget {
  const LinkConnectionBar({
    super.key,
    required this.controller,
    this.onRefreshWorkspace,
    this.onOpenSettings,
    this.settingsOpen = false,
  });

  final LinkClientController controller;
  final VoidCallback? onRefreshWorkspace;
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
                  onChanged: controller.setMainMode,
                ),
                const SizedBox(width: 8),
              ],
              if (controller.isConnected && onRefreshWorkspace != null) ...[
                _BarChipButton(
                  icon: Codicons.sync,
                  label: controller.isSyncingWorkspace ? '同步中' : '同步',
                  spinning: controller.isSyncingWorkspace,
                  onTap: onRefreshWorkspace!,
                ),
                const SizedBox(width: 6),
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

class _ModeSegmentedSwitch extends StatelessWidget {
  const _ModeSegmentedSwitch({
    required this.mode,
    required this.onChanged,
  });

  final BaoLinkMainMode mode;
  final ValueChanged<BaoLinkMainMode> onChanged;

  @override
  Widget build(BuildContext context) {
    Widget tab(BaoLinkMainMode target, IconData icon, String label) {
      final active = mode == target;
      return GestureDetector(
        onTap: () => onChanged(target),
        child: MouseRegion(
          cursor: SystemMouseCursors.click,
          child: Container(
            padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 3),
            decoration: BoxDecoration(
              color: active
                  ? const Color(0xFF38BDF8).withValues(alpha: 0.16)
                  : Colors.transparent,
              borderRadius: BorderRadius.circular(5),
            ),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Icon(
                  icon,
                  size: 13,
                  color: active
                      ? const Color(0xFF38BDF8)
                      : AppColors.textMuted,
                ),
                const SizedBox(width: 5),
                Text(
                  label,
                  style: TextStyle(
                    fontSize: 11.5,
                    fontWeight: active ? FontWeight.w600 : FontWeight.w400,
                    color: active
                        ? AppColors.textPrimary
                        : AppColors.textMuted,
                  ),
                ),
              ],
            ),
          ),
        ),
      );
    }

    return Container(
      padding: const EdgeInsets.all(2),
      decoration: BoxDecoration(
        color: AppColors.windowCanvas.withValues(alpha: 0.55),
        borderRadius: BorderRadius.circular(7),
        border: Border.all(color: AppColors.border, width: 1),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          tab(
            BaoLinkMainMode.workbench,
            Codicons.commentDiscussion,
            'BaoCode 桌面工作台',
          ),
          const SizedBox(width: 2),
          tab(
            BaoLinkMainMode.remoteScreen,
            Codicons.deviceDesktop,
            '远程屏幕直控',
          ),
        ],
      ),
    );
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
    this.spinning = false,
  });

  final IconData icon;
  final String label;
  final VoidCallback onTap;
  final bool accent;
  final bool spinning;

  @override
  State<_BarChipButton> createState() => _BarChipButtonState();
}

class _BarChipButtonState extends State<_BarChipButton> {
  bool _hovered = false;
  bool _pressed = false;

  @override
  Widget build(BuildContext context) {
    final activeAccent = widget.accent || widget.spinning;
    final fg = activeAccent
        ? const Color(0xFF38BDF8)
        : (_hovered ? AppColors.textPrimary : AppColors.textMuted);
    final iconWidget = Icon(widget.icon, size: 12.5, color: fg);
    return MouseRegion(
      cursor: widget.spinning ? MouseCursor.defer : SystemMouseCursors.click,
      onEnter: (_) => setState(() => _hovered = true),
      onExit: (_) => setState(() {
        _hovered = false;
        _pressed = false;
      }),
      child: GestureDetector(
        onTapDown: widget.spinning
            ? null
            : (_) => setState(() => _pressed = true),
        onTapUp: widget.spinning
            ? null
            : (_) => setState(() => _pressed = false),
        onTapCancel: () => setState(() => _pressed = false),
        onTap: widget.spinning ? null : widget.onTap,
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
                if (widget.spinning)
                  IdeSpinning(iconWidget)
                else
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
