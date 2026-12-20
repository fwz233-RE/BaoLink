import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../ide/ide_button.dart';
import '../settings/pages/settings_widgets.dart';
import '../theme/app_theme.dart';
import '../theme/codicons.dart';
import 'link_client_controller.dart';

/// Settings → 远程连接: full CRUD management for BaoLink paired hosts, live
/// connection telemetry, LAN `_baocode._tcp` discovery, pairing URI input,
/// and local Ed25519 device identity.
class LinkRemoteSettingsPage extends StatefulWidget {
  const LinkRemoteSettingsPage({super.key, required this.controller});

  final LinkClientController controller;

  @override
  State<LinkRemoteSettingsPage> createState() => _LinkRemoteSettingsPageState();
}

class _LinkRemoteSettingsPageState extends State<LinkRemoteSettingsPage> {
  final TextEditingController _uriCtrl = TextEditingController();
  String? _editingId;
  final TextEditingController _editNameCtrl = TextEditingController();
  final TextEditingController _editAddrsCtrl = TextEditingController();
  bool _copiedId = false;
  Timer? _copyTimer;
  String? _localHint;

  @override
  void dispose() {
    _copyTimer?.cancel();
    _uriCtrl.dispose();
    _editNameCtrl.dispose();
    _editAddrsCtrl.dispose();
    super.dispose();
  }

  bool _isZh(BuildContext context) =>
      Localizations.localeOf(context).languageCode == 'zh';

  void _beginEdit(PairedDesktop d) {
    setState(() {
      _editingId = d.id;
      _editNameCtrl.text = d.name;
      _editAddrsCtrl.text = d.addrs.join(', ');
    });
  }

  Future<void> _saveEdit(PairedDesktop d) async {
    final name = _editNameCtrl.text.trim();
    final addrs = [
      for (final raw in _editAddrsCtrl.text.split(RegExp(r'[,;\s]+')))
        if (raw.trim().isNotEmpty) raw.trim(),
    ];
    await widget.controller.updateDesktopEndpoint(
      d.id,
      name: name.isEmpty ? d.name : name,
      addrs: addrs,
    );
    if (mounted) {
      setState(() {
        _editingId = null;
        _localHint = '已保存主机配置';
      });
    }
  }

  Future<void> _pasteAndPair() async {
    final clip = await Clipboard.getData(Clipboard.kTextPlain);
    final text = (clip?.text ?? '').trim();
    if (text.isNotEmpty) {
      _uriCtrl.text = text;
      await widget.controller.pairWithOffer(text);
    }
  }

  Future<void> _submitUri() async {
    final text = _uriCtrl.text.trim();
    if (text.isEmpty) return;
    await widget.controller.pairWithOffer(text);
  }

  Future<void> _copyDeviceId(String id) async {
    await Clipboard.setData(ClipboardData(text: id));
    if (!mounted) return;
    _copyTimer?.cancel();
    setState(() => _copiedId = true);
    _copyTimer = Timer(const Duration(seconds: 2), () {
      if (mounted) setState(() => _copiedId = false);
    });
  }

  String _phaseLabel(LinkClientController c, bool zh) => switch (c.phase) {
    LinkClientPhase.connected => zh ? '已连接' : 'Connected',
    LinkClientPhase.connecting => zh ? '正在连接…' : 'Connecting…',
    LinkClientPhase.reconnecting => zh ? '断线重连中…' : 'Reconnecting…',
    LinkClientPhase.pairing => zh ? '等待安全码确认' : 'Awaiting Confirmation',
    LinkClientPhase.unpaired => zh ? '未配对主机' : 'Unpaired',
    LinkClientPhase.initializing => zh ? '正在初始化节点…' : 'Initializing…',
    LinkClientPhase.error => zh ? '连接异常' : 'Connection Error',
  };

  String _pathLabel(LinkClientController c, bool zh) {
    final base = switch (c.currentPath.kind.name) {
      'lan' => zh ? '局域网直连 (LAN)' : 'LAN Direct',
      'direct' => zh ? 'P2P 直连 (Direct)' : 'P2P Direct',
      'relay' => zh ? '加密中继 (Relay)' : 'Encrypted Relay',
      _ => zh ? '未建立' : 'None',
    };
    final rtt = c.currentPath.rtt;
    return rtt == null ? base : '$base · ${rtt.inMilliseconds} ms';
  }

  InputDecoration _inputDeco(String hint) => InputDecoration(
    hintText: hint,
    hintStyle: TextStyle(color: SettingsColors.textQuaternary, fontSize: 12),
    isDense: true,
    contentPadding: const EdgeInsets.symmetric(horizontal: 10, vertical: 9),
    filled: true,
    fillColor: AppColors.windowCanvas.withValues(alpha: 0.45),
    enabledBorder: OutlineInputBorder(
      borderRadius: BorderRadius.circular(6),
      borderSide: BorderSide(color: SettingsColors.stroke),
    ),
    focusedBorder: OutlineInputBorder(
      borderRadius: BorderRadius.circular(6),
      borderSide: const BorderSide(color: Color(0xFF38BDF8)),
    ),
  );

  @override
  Widget build(BuildContext context) {
    final zh = _isZh(context);
    final ctrl = widget.controller;
    return ListenableBuilder(
      listenable: ctrl,
      builder: (context, _) {
        final active = ctrl.activeDesktop;
        final pending = ctrl.pendingPairing;
        final remote = ctrl.remoteState;
        final desktops = ctrl.desktops;
        final pairedIds = {for (final d in desktops) d.id};
        final nearby = ctrl.nearby
            .where((adv) => !pairedIds.contains(adv.id))
            .toList();
        final myId = ctrl.identity?.id ?? '';

        return SettingsPage(
          title: zh ? '远程连接' : 'Remote Hosts',
          description: zh
              ? '管理 BaoLink 已配对的被控电脑，支持同 Wi-Fi 自动发现、配对链接新增、修改主机备注与地址以及解除配对。'
              : 'Manage paired BaoCode hosts over baocode/link/2.',
          children: [
            if (pending != null)
              SettingsGroup(
                title: zh ? '安全码确认' : 'Safety Code Verification',
                description: zh
                    ? '请核对被控电脑「设置 → 手机连接」弹窗上的 4 组数字是否一致：'
                    : 'Verify the 4x3 safety digits on the target computer:',
                children: [
                  SettingsRow(
                    label: '${pending.device.name} (${pending.device.system})',
                    description: pending.safetyDigits.join('   '),
                    trailing: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        IdeButton(
                          label: zh ? '取消' : 'Cancel',
                          secondary: true,
                          onPressed: pending.confirming
                              ? null
                              : () => unawaited(ctrl.cancelPairing()),
                        ),
                        const SizedBox(width: 8),
                        IdeButton(
                          label: pending.confirming
                              ? (zh ? '确认中…' : 'Confirming…')
                              : (zh ? '确认一致并配对' : 'Confirm & Pair'),
                          icon: Codicons.check,
                          onPressed: pending.confirming
                              ? null
                              : () => unawaited(ctrl.confirmPairing()),
                        ),
                      ],
                    ),
                  ),
                ],
              ),
            SettingsGroup(
              title: zh ? '当前连接状态' : 'Active Connection',
              children: [
                SettingsRow(
                  label: active == null
                      ? (zh ? '尚未选择被控电脑' : 'No active host')
                      : '${active.name}${active.system.isEmpty ? '' : ' · ${active.system}'}',
                  description: active == null
                      ? (zh ? '请在下方扫描同 Wi-Fi 电脑或粘贴配对链接' : 'Pair a host below')
                      : '${_phaseLabel(ctrl, zh)} · ${_pathLabel(ctrl, zh)}'
                            '${remote == null ? '' : ' · ${remote.projects.length} 个项目 / ${remote.sessions.length} 个会话'}'
                            '${ctrl.errorMessage == null ? '' : '\n${ctrl.errorMessage}'}',
                  trailing: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      if (active != null)
                        IdeButton(
                          label: zh ? '重新连接' : 'Reconnect',
                          icon: Codicons.refresh,
                          secondary: true,
                          onPressed: ctrl.reconnectNow,
                        ),
                      const SizedBox(width: 8),
                      IdeButton(
                        label: zh ? '全屏配对向导' : 'Pairing Guide',
                        icon: Codicons.add,
                        onPressed: () {
                          Navigator.of(context).maybePop();
                          ctrl.openPairingModal();
                        },
                      ),
                    ],
                  ),
                ),
              ],
            ),
            SettingsGroup(
              title: zh
                  ? '已配对电脑 (${desktops.length})'
                  : 'Paired Computers (${desktops.length})',
              description: zh
                  ? '可随时切换当前操控的电脑、修改主机备注名与直连 IP 地址，或解除配对。'
                  : 'Switch, rename, edit direct addresses, or unpair saved hosts.',
              children: [
                if (desktops.isEmpty)
                  SettingsRow(
                    label: zh ? '暂无已配对电脑' : 'No paired computers yet',
                    description: zh
                        ? '配对成功后会自动保存在本地密钥库中，下次启动秒连。'
                        : 'Paired hosts will appear here.',
                  ),
                for (final d in desktops)
                  SettingsRow(
                    label:
                        '${d.name}${active?.id == d.id ? (zh ? '  [当前主机]' : '  [Active]') : ''}',
                    description:
                        '${d.system.isEmpty ? d.kind : d.system} · 指纹 ${d.fingerprint}'
                        '${d.addrs.isEmpty ? '' : '\n地址: ${d.addrs.take(3).join(', ')}'}',
                    below: _editingId == d.id
                        ? [
                            const SizedBox(height: 8),
                            TextField(
                              controller: _editNameCtrl,
                              style: SettingsText.label,
                              decoration: _inputDeco(zh ? '主机备注名称' : 'Host display name'),
                            ),
                            const SizedBox(height: 8),
                            TextField(
                              controller: _editAddrsCtrl,
                              style: SettingsText.path,
                              decoration: _inputDeco(
                                zh
                                    ? '直连 IP:端口（多个用逗号分隔，如 192.168.1.3:47100）'
                                    : 'Direct IP:port list (comma-separated)',
                              ),
                            ),
                            const SizedBox(height: 8),
                            Row(
                              children: [
                                IdeButton(
                                  label: zh ? '保存修改' : 'Save',
                                  icon: Codicons.check,
                                  onPressed: () => unawaited(_saveEdit(d)),
                                ),
                                const SizedBox(width: 8),
                                IdeButton(
                                  label: zh ? '取消' : 'Cancel',
                                  secondary: true,
                                  onPressed: () => setState(() => _editingId = null),
                                ),
                              ],
                            ),
                          ]
                        : const [],
                    trailing: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        if (active?.id != d.id) ...[
                          IdeButton(
                            label: zh ? '切换连接' : 'Connect',
                            onPressed: () => unawaited(ctrl.selectDesktop(d.id)),
                          ),
                          const SizedBox(width: 6),
                        ],
                        IdeButton(
                          label: zh ? '编辑' : 'Edit',
                          secondary: true,
                          onPressed: () => _beginEdit(d),
                        ),
                        const SizedBox(width: 6),
                        IdeButton(
                          label: zh ? '解除配对' : 'Unpair',
                          secondary: true,
                          onPressed: () => unawaited(ctrl.unpairDesktop(d.id)),
                        ),
                      ],
                    ),
                  ),
              ],
            ),
            SettingsGroup(
              title: zh ? '新增配对电脑' : 'Add New Host',
              description: zh
                  ? '在被控电脑的官方 BaoCode 中打开「设置 → 手机连接」，即可在下方自动发现或粘贴配对链接。'
                  : 'Open Settings → Mobile on the target BaoCode computer to pair.',
              children: [
                SettingsRow(
                  label: zh ? '通过配对链接添加' : 'Pair via Link',
                  description: _localHint ??
                      (zh
                          ? '支持粘贴 baocode://pair?d=... 完整配对链接'
                          : 'Paste a baocode://pair?d=... link'),
                  below: [
                    const SizedBox(height: 6),
                    Row(
                      children: [
                        Expanded(
                          child: TextField(
                            controller: _uriCtrl,
                            style: SettingsText.path,
                            onSubmitted: (_) => unawaited(_submitUri()),
                            decoration: _inputDeco('baocode://pair?d=...'),
                          ),
                        ),
                        const SizedBox(width: 8),
                        IdeButton(
                          label: zh ? '粘贴并配对' : 'Paste & Pair',
                          secondary: true,
                          onPressed: () => unawaited(_pasteAndPair()),
                        ),
                        const SizedBox(width: 8),
                        IdeButton(
                          label: zh ? '连接配对' : 'Pair',
                          onPressed: () => unawaited(_submitUri()),
                        ),
                      ],
                    ),
                  ],
                ),
                SettingsRow(
                  label: zh
                      ? '同 Wi-Fi 自动发现 (${nearby.length})'
                      : 'Nearby on Wi-Fi (${nearby.length})',
                  description: nearby.isEmpty
                      ? (zh
                            ? '暂未收到局域网广播（确认被控端已开启手机连接且处于同一局域网）'
                            : 'No mDNS broadcasts detected yet.')
                      : (zh ? '点击右侧按钮直接发起局域网配对' : 'Click to pair over LAN'),
                  trailing: IdeButton(
                    label: zh ? '刷新扫描' : 'Rescan',
                    icon: Codicons.refresh,
                    secondary: true,
                    onPressed: () => unawaited(ctrl.refreshDiscovery()),
                  ),
                ),
                for (final adv in nearby)
                  SettingsRow(
                    label: adv.name,
                    description:
                        '${adv.addrs.join(', ')}${adv.pairing ? (zh ? ' · 配对页已打开' : ' · Pairing open') : ''}',
                    trailing: IdeButton(
                      label: desktops.any((d) => d.id == adv.id)
                          ? (zh ? '已配对（切换）' : 'Connect')
                          : (zh ? '发起配对' : 'Pair'),
                      onPressed: () => unawaited(
                        desktops.any((d) => d.id == adv.id)
                            ? ctrl.selectDesktop(adv.id)
                            : ctrl.pairWithNearby(adv),
                      ),
                    ),
                  ),
              ],
            ),
            if (myId.isNotEmpty)
              SettingsGroup(
                title: zh ? '本机设备身份' : 'This BaoLink Device',
                children: [
                  SettingsRow(
                    label: zh ? '设备公钥 ID (Ed25519)' : 'Device Public Key ID',
                    description: myId,
                    trailing: IdeButton(
                      label: _copiedId
                          ? (zh ? '已复制' : 'Copied')
                          : (zh ? '复制 ID' : 'Copy ID'),
                      icon: _copiedId ? Codicons.check : Codicons.copy,
                      secondary: true,
                      onPressed: () => unawaited(_copyDeviceId(myId)),
                    ),
                  ),
                ],
              ),
          ],
        );
      },
    );
  }
}
