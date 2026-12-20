import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../icons/brand_logos.dart';
import '../theme/app_theme.dart';
import '../theme/codicons.dart';
import 'link_client_controller.dart';

export 'link_connection_bar.dart';

class LinkPairingView extends StatefulWidget {
  const LinkPairingView({
    super.key,
    required this.controller,
    this.asModal = false,
  });

  final LinkClientController controller;
  final bool asModal;

  @override
  State<LinkPairingView> createState() => _LinkPairingViewState();
}

class _LinkPairingViewState extends State<LinkPairingView> {
  final TextEditingController _offerController = TextEditingController();
  final TextEditingController _directIpController = TextEditingController();
  final TextEditingController _directKeyController = TextEditingController();
  bool _showDirectForm = false;

  LinkClientController get _ctrl => widget.controller;

  @override
  void dispose() {
    _offerController.dispose();
    _directIpController.dispose();
    _directKeyController.dispose();
    super.dispose();
  }

  Future<void> _pasteAndPair() async {
    final data = await Clipboard.getData(Clipboard.kTextPlain);
    final text = data?.text?.trim() ?? '';
    if (text.isNotEmpty) {
      _offerController.text = text;
      await _ctrl.pairWithOffer(text);
    }
  }

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: _ctrl,
      builder: (context, _) {
        final pending = _ctrl.pendingPairing;
        return Material(
          color: widget.asModal
              ? Colors.black.withValues(alpha: 0.58)
              : AppColors.windowCanvas,
          child: Center(
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 660),
              child: Container(
                margin: const EdgeInsets.all(24),
                padding: const EdgeInsets.all(24),
                decoration: BoxDecoration(
                  color: AppColors.sidebarSurface,
                  borderRadius: BorderRadius.circular(12),
                  border: Border.all(color: AppColors.border),
                  boxShadow: [
                    BoxShadow(
                      color: Colors.black.withValues(alpha: 0.25),
                      blurRadius: 28,
                      offset: const Offset(0, 12),
                    ),
                  ],
                ),
                child: SingleChildScrollView(
                  child: pending != null
                      ? _buildSafetyCodeConfirmation(pending)
                      : _buildMainDiscoveryAndInput(),
                ),
              ),
            ),
          ),
        );
      },
    );
  }

  Widget _buildSafetyCodeConfirmation(PendingPairing pending) {
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            const Icon(Codicons.shield, size: 22, color: Color(0xFF38BDF8)),
            const SizedBox(width: 10),
            Expanded(
              child: Text(
                '核对安全码 · 正在连接 ${pending.device.name}',
                style: TextStyle(
                  color: AppColors.textPrimary,
                  fontSize: 16,
                  fontWeight: FontWeight.w600,
                ),
              ),
            ),
          ],
        ),
        const SizedBox(height: 10),
        Text(
          pending.requiresHostApproval
              ? '请确认被控电脑 BaoCode 弹窗上的 4 组数字与下方完全一致，并在被控电脑上点击「允许」：'
              : '请核对本机与被控电脑上的安全码一致，点击「确认绑定」即可接管对方完整桌面工作台：',
          style: TextStyle(
            color: AppColors.textMuted,
            fontSize: 12.5,
            height: 1.5,
          ),
        ),
        const SizedBox(height: 20),
        Center(
          child: Wrap(
            spacing: 12,
            runSpacing: 12,
            children: [
              for (final group in pending.safetyDigits)
                Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 18,
                    vertical: 12,
                  ),
                  decoration: BoxDecoration(
                    color: AppColors.windowCanvas,
                    borderRadius: BorderRadius.circular(8),
                    border: Border.all(
                      color: const Color(0xFF38BDF8).withValues(alpha: 0.45),
                    ),
                  ),
                  child: Text(
                    group,
                    style: TextStyle(
                      color: AppColors.textPrimary,
                      fontSize: 24,
                      fontWeight: FontWeight.w700,
                      letterSpacing: 3,
                      fontFamily: AppFonts.mono,
                      fontFamilyFallback: AppFonts.monoFallbacks,
                    ),
                  ),
                ),
            ],
          ),
        ),
        if (pending.error != null) ...[
          const SizedBox(height: 14),
          Text(
            pending.error!,
            style: const TextStyle(color: Color(0xFFEF4444), fontSize: 12),
          ),
        ],
        const SizedBox(height: 22),
        Row(
          mainAxisAlignment: MainAxisAlignment.end,
          children: [
            _ActionButton(label: '取消', onTap: _ctrl.cancelPairing),
            const SizedBox(width: 10),
            _ActionButton(
              label: pending.confirming
                  ? (pending.requiresHostApproval ? '等待被控电脑允许…' : '正在绑定…')
                  : '确认安全码并绑定',
              primary: true,
              onTap: pending.confirming ? null : _ctrl.confirmPairing,
            ),
          ],
        ),
      ],
    );
  }

  Widget _buildMainDiscoveryAndInput() {
    final paired = _ctrl.desktops;
    final pairedIds = {for (final host in paired) host.id};
    final nearby = _ctrl.nearby
        .where((adv) => !pairedIds.contains(adv.id))
        .toList();

    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            const BaoCodeLogo(size: 28, twoTone: true),
            const SizedBox(width: 12),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    'BaoLink · 远程桌面工作台',
                    style: TextStyle(
                      color: AppColors.textPrimary,
                      fontSize: 17,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                  const SizedBox(height: 3),
                  Text(
                    '连接同 Wi-Fi 或跨网的另一台电脑，完整投射并操控其 BaoCode 界面与远程桌面',
                    style: TextStyle(color: AppColors.textMuted, fontSize: 12),
                  ),
                ],
              ),
            ),
            if (widget.asModal || paired.isNotEmpty)
              IconButton(
                icon: Icon(Codicons.close, size: 16, color: AppColors.textMuted),
                tooltip: '关闭',
                onPressed: _ctrl.closePairingModal,
              ),
          ],
        ),
        if (_ctrl.errorMessage != null) ...[
          const SizedBox(height: 14),
          Container(
            width: double.infinity,
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 9),
            decoration: BoxDecoration(
              color: const Color(0xFFEF4444).withValues(alpha: 0.12),
              borderRadius: BorderRadius.circular(7),
              border: Border.all(
                color: const Color(0xFFEF4444).withValues(alpha: 0.35),
              ),
            ),
            child: Text(
              _ctrl.errorMessage!,
              style: const TextStyle(color: Color(0xFFFCA5A5), fontSize: 12),
            ),
          ),
        ],
        if (paired.isNotEmpty) ...[
          const SizedBox(height: 20),
          Text(
            '已配对的电脑',
            style: TextStyle(
              color: AppColors.textPrimary,
              fontSize: 12.5,
              fontWeight: FontWeight.w600,
            ),
          ),
          const SizedBox(height: 8),
          for (final host in paired)
            Container(
              margin: const EdgeInsets.only(bottom: 8),
              padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
              decoration: BoxDecoration(
                color: AppColors.windowCanvas,
                borderRadius: BorderRadius.circular(8),
                border: Border.all(
                  color: _ctrl.activeDesktop?.id == host.id
                      ? const Color(0xFF38BDF8).withValues(alpha: 0.55)
                      : AppColors.border,
                ),
              ),
              child: Row(
                children: [
                  Icon(
                    Codicons.deviceDesktop,
                    size: 16,
                    color: _ctrl.activeDesktop?.id == host.id
                        ? const Color(0xFF38BDF8)
                        : AppColors.textMuted,
                  ),
                  const SizedBox(width: 10),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          host.name,
                          style: TextStyle(
                            color: AppColors.textPrimary,
                            fontSize: 13,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                        const SizedBox(height: 2),
                        Text(
                          [
                            if (host.system.isNotEmpty) host.system,
                            if (host.addrs.isNotEmpty) host.addrs.first,
                            'ID ${host.id.substring(0, 8)}…',
                          ].join(' · '),
                          style: TextStyle(
                            color: AppColors.textFaint,
                            fontSize: 11,
                            fontFamily: AppFonts.mono,
                            fontFamilyFallback: AppFonts.monoFallbacks,
                          ),
                        ),
                      ],
                    ),
                  ),
                  _ActionButton(
                    label: _ctrl.activeDesktop?.id == host.id &&
                            _ctrl.isConnected
                        ? '当前已连'
                        : '连接',
                    primary: _ctrl.activeDesktop?.id != host.id ||
                        !_ctrl.isConnected,
                    onTap: () => _ctrl.selectDesktop(host.id),
                  ),
                  const SizedBox(width: 8),
                  _ActionButton(
                    label: '解除配对',
                    onTap: () => _ctrl.unpairDesktop(host.id),
                  ),
                ],
              ),
            ),
        ],
        const SizedBox(height: 18),
        Row(
          children: [
            Text(
              '同 Wi-Fi 自动发现的电脑 (_baocode._tcp)',
              style: TextStyle(
                color: AppColors.textPrimary,
                fontSize: 12.5,
                fontWeight: FontWeight.w600,
              ),
            ),
            const Spacer(),
            GestureDetector(
              onTap: _ctrl.refreshDiscovery,
              child: MouseRegion(
                cursor: SystemMouseCursors.click,
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Icon(Codicons.refresh, size: 12, color: AppColors.textMuted),
                    const SizedBox(width: 4),
                    Text(
                      '重新扫描',
                      style: TextStyle(color: AppColors.textMuted, fontSize: 11.5),
                    ),
                  ],
                ),
              ),
            ),
          ],
        ),
        const SizedBox(height: 8),
        if (nearby.isEmpty)
          Container(
            width: double.infinity,
            padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 14),
            decoration: BoxDecoration(
              color: AppColors.windowCanvas.withValues(alpha: 0.65),
              borderRadius: BorderRadius.circular(8),
              border: Border.all(color: AppColors.border),
            ),
            child: Text(
              paired.isNotEmpty
                  ? '局域网内暂无未配对的新电脑（已配对的电脑请直接从上方列表连接；离开同 Wi-Fi 后也会自动通过 P2P / 跨网中继直连）。'
                  : '正在扫描同一局域网下的 BaoCode 电脑…\n提示：请在被控电脑打开 BaoCode →「设置 → 手机连接」并开启连接开关；也可直接在下方粘贴配对链接。',
              style: TextStyle(
                color: AppColors.textMuted,
                fontSize: 12,
                height: 1.5,
              ),
            ),
          )
        else
          for (final adv in nearby)
            Container(
              margin: const EdgeInsets.only(bottom: 8),
              padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
              decoration: BoxDecoration(
                color: AppColors.windowCanvas,
                borderRadius: BorderRadius.circular(8),
                border: Border.all(color: AppColors.border),
              ),
              child: Row(
                children: [
                  const Icon(
                    Codicons.broadcast,
                    size: 16,
                    color: Color(0xFF2DD4BF),
                  ),
                  const SizedBox(width: 10),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Row(
                          children: [
                            Text(
                              adv.name,
                              style: TextStyle(
                                color: AppColors.textPrimary,
                                fontSize: 13,
                                fontWeight: FontWeight.w600,
                              ),
                            ),
                            if (adv.pairing) ...[
                              const SizedBox(width: 8),
                              Container(
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 6,
                                  vertical: 1.5,
                                ),
                                decoration: BoxDecoration(
                                  color: const Color(0xFF22C55E)
                                      .withValues(alpha: 0.16),
                                  borderRadius: BorderRadius.circular(4),
                                ),
                                child: const Text(
                                  '正在等待配对',
                                  style: TextStyle(
                                    color: Color(0xFF4ADE80),
                                    fontSize: 10.5,
                                    fontWeight: FontWeight.w600,
                                  ),
                                ),
                              ),
                            ],
                          ],
                        ),
                        const SizedBox(height: 2),
                        Text(
                          adv.addrs.isEmpty
                              ? 'UDP 端口 ${adv.port}'
                              : adv.addrs.join(', '),
                          style: TextStyle(
                            color: AppColors.textFaint,
                            fontSize: 11,
                            fontFamily: AppFonts.mono,
                            fontFamilyFallback: AppFonts.monoFallbacks,
                          ),
                        ),
                      ],
                    ),
                  ),
                  _ActionButton(
                    label: '连接配对',
                    primary: true,
                    onTap: () => _ctrl.pairWithNearby(adv),
                  ),
                ],
              ),
            ),
        const SizedBox(height: 18),
        Text(
          '通过配对链接直连（支持同 Wi-Fi 与跨网中继）',
          style: TextStyle(
            color: AppColors.textPrimary,
            fontSize: 12.5,
            fontWeight: FontWeight.w600,
          ),
        ),
        const SizedBox(height: 4),
        Text(
          '在被控电脑打开 BaoCode →「设置 → 手机连接 → 配对新设备」，点击二维码下方的「复制链接」后粘贴到此处：',
          style: TextStyle(color: AppColors.textMuted, fontSize: 11.5),
        ),
        const SizedBox(height: 8),
        Row(
          children: [
            Expanded(
              child: SizedBox(
                height: 34,
                child: TextField(
                  controller: _offerController,
                  style: TextStyle(
                    color: AppColors.textPrimary,
                    fontSize: 12,
                    fontFamily: AppFonts.mono,
                    fontFamilyFallback: AppFonts.monoFallbacks,
                  ),
                  decoration: InputDecoration(
                    hintText: 'baocode://pair?d=...',
                    hintStyle: TextStyle(color: AppColors.textFaint, fontSize: 12),
                    filled: true,
                    fillColor: AppColors.windowCanvas,
                    contentPadding: const EdgeInsets.symmetric(
                      horizontal: 10,
                      vertical: 8,
                    ),
                    enabledBorder: OutlineInputBorder(
                      borderRadius: BorderRadius.circular(6),
                      borderSide: BorderSide(color: AppColors.border),
                    ),
                    focusedBorder: OutlineInputBorder(
                      borderRadius: BorderRadius.circular(6),
                      borderSide: const BorderSide(color: Color(0xFF38BDF8)),
                    ),
                  ),
                  onSubmitted: _ctrl.pairWithOffer,
                ),
              ),
            ),
            const SizedBox(width: 8),
            _ActionButton(label: '粘贴并连接', onTap: _pasteAndPair),
            const SizedBox(width: 8),
            _ActionButton(
              label: '立即配对',
              primary: true,
              onTap: () => _ctrl.pairWithOffer(_offerController.text),
            ),
          ],
        ),
        const SizedBox(height: 14),
        GestureDetector(
          onTap: () => setState(() => _showDirectForm = !_showDirectForm),
          child: MouseRegion(
            cursor: SystemMouseCursors.click,
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Icon(
                  _showDirectForm
                      ? Codicons.chevronDown
                      : Codicons.chevronRight,
                  size: 13,
                  color: AppColors.textMuted,
                ),
                const SizedBox(width: 4),
                Text(
                  '高级：手动输入局域网 IP:端口 与设备公钥 ID',
                  style: TextStyle(color: AppColors.textMuted, fontSize: 11.5),
                ),
              ],
            ),
          ),
        ),
        if (_showDirectForm) ...[
          const SizedBox(height: 8),
          Row(
            children: [
              SizedBox(
                width: 190,
                height: 32,
                child: TextField(
                  controller: _directIpController,
                  style: TextStyle(
                    color: AppColors.textPrimary,
                    fontSize: 12,
                    fontFamily: AppFonts.mono,
                  ),
                  decoration: InputDecoration(
                    hintText: '192.168.1.10:47100',
                    hintStyle: TextStyle(color: AppColors.textFaint, fontSize: 11.5),
                    filled: true,
                    fillColor: AppColors.windowCanvas,
                    contentPadding: const EdgeInsets.symmetric(
                      horizontal: 10,
                      vertical: 6,
                    ),
                    enabledBorder: OutlineInputBorder(
                      borderRadius: BorderRadius.circular(6),
                      borderSide: BorderSide(color: AppColors.border),
                    ),
                    focusedBorder: OutlineInputBorder(
                      borderRadius: BorderRadius.circular(6),
                      borderSide: const BorderSide(color: Color(0xFF38BDF8)),
                    ),
                  ),
                ),
              ),
              const SizedBox(width: 8),
              Expanded(
                child: SizedBox(
                  height: 32,
                  child: TextField(
                    controller: _directKeyController,
                    style: TextStyle(
                      color: AppColors.textPrimary,
                      fontSize: 12,
                      fontFamily: AppFonts.mono,
                    ),
                    decoration: InputDecoration(
                      hintText: '64位十六进制或 Base64 公钥',
                      hintStyle: TextStyle(color: AppColors.textFaint, fontSize: 11.5),
                      filled: true,
                      fillColor: AppColors.windowCanvas,
                      contentPadding: const EdgeInsets.symmetric(
                        horizontal: 10,
                        vertical: 6,
                      ),
                      enabledBorder: OutlineInputBorder(
                        borderRadius: BorderRadius.circular(6),
                        borderSide: BorderSide(color: AppColors.border),
                      ),
                      focusedBorder: OutlineInputBorder(
                        borderRadius: BorderRadius.circular(6),
                        borderSide: const BorderSide(color: Color(0xFF38BDF8)),
                      ),
                    ),
                  ),
                ),
              ),
              const SizedBox(width: 8),
              _ActionButton(
                label: '请求直连',
                onTap: () => _ctrl.pairWithDirectHost(
                  hostPort: _directIpController.text,
                  publicKeyText: _directKeyController.text,
                ),
              ),
            ],
          ),
        ],
      ],
    );
  }
}

class _ActionButton extends StatelessWidget {
  const _ActionButton({
    required this.label,
    required this.onTap,
    this.primary = false,
  });

  final String label;
  final VoidCallback? onTap;
  final bool primary;

  @override
  Widget build(BuildContext context) {
    final disabled = onTap == null;
    final bg = primary
        ? (disabled
              ? const Color(0xFF0284C7).withValues(alpha: 0.45)
              : const Color(0xFF0284C7))
        : AppColors.windowCanvas;
    final fg = primary
        ? Colors.white
        : (disabled ? AppColors.textFaint : AppColors.textPrimary);

    return GestureDetector(
      onTap: onTap,
      child: MouseRegion(
        cursor: disabled ? SystemMouseCursors.basic : SystemMouseCursors.click,
        child: Container(
          height: 32,
          padding: const EdgeInsets.symmetric(horizontal: 13),
          alignment: Alignment.center,
          decoration: BoxDecoration(
            color: bg,
            borderRadius: BorderRadius.circular(6),
            border: primary ? null : Border.all(color: AppColors.border),
          ),
          child: Text(
            label,
            style: TextStyle(
              color: fg,
              fontSize: 12,
              fontWeight: primary ? FontWeight.w600 : FontWeight.w500,
            ),
          ),
        ),
      ),
    );
  }
}
