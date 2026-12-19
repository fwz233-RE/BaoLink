import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../../ide/ide_button.dart';
import '../../l10n/l10n.dart';
import '../../link/link_host.dart';
import '../../link_client/link_client_controller.dart';
import '../../theme/app_theme.dart';
import '../../theme/codicons.dart';
import '../../tips/star_prompt.dart' show StarPrompt;
import '../../update/version.dart';
import '../../workspace/editor_launcher.dart' show openExternal;
import '../../workspace/window_header/about_dialog.dart' show aboutIconAsset;
import 'settings_widgets.dart';

/// Settings → About: BaoLink version, open-source GitHub repository,
/// release notes, issue tracker, and local Ed25519 device ID.
class AboutSettingsPage extends StatelessWidget {
  const AboutSettingsPage({super.key, this.host});

  final LinkHost? host;

  static final repository = StarPrompt.repository;
  static final releases = Uri.parse(
    'https://github.com/fwz233-RE/BaoLink/releases',
  );
  static final issues = Uri.parse(
    'https://github.com/fwz233-RE/BaoLink/issues',
  );

  void _open(Uri url) => unawaited(openExternal('$url'));

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final zh = Localizations.localeOf(context).languageCode == 'zh';
    return SettingsPage(
      title: l10n.settingsSectionAbout,
      lead: Padding(
        padding: const EdgeInsets.fromLTRB(8, 18, 8, 0),
        child: Row(
          children: [
            Image.asset(
              aboutIconAsset,
              width: 72,
              height: 72,
              filterQuality: FilterQuality.high,
            ),
            const SizedBox(width: 16),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    crossAxisAlignment: CrossAxisAlignment.baseline,
                    textBaseline: TextBaseline.alphabetic,
                    children: [
                      Text(
                        'BaoLink',
                        style: TextStyle(
                          color: AppColors.textPrimary,
                          fontSize: 17,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                      const SizedBox(width: 8),
                      Text(
                        l10n.aboutVersion(
                          currentAppVersion.marketing,
                          currentAppVersion.build,
                        ),
                        style: TextStyle(
                          color: AppColors.textFaint,
                          fontSize: 12,
                          fontFamily: AppFonts.mono,
                          fontFamilyFallback: AppFonts.monoFallbacks,
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 4),
                  Text(
                    zh
                        ? '跨平台原生远程桌面与 AI Agent 协同工作台'
                        : 'Native Cross-Platform Remote Desktop & AI Agent Workbench',
                    style: SettingsText.lead,
                  ),
                  const SizedBox(height: 6),
                  Text(
                    l10n.starPromptDetail,
                    style: TextStyle(
                      color: AppColors.textMuted,
                      fontSize: 12,
                      height: 1.5,
                    ),
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
      children: [
        SettingsCard(
          children: [
            SettingsRow(
              label: 'GitHub',
              description: l10n.aboutRepository(
                '${repository.host}${repository.path}',
              ),
              trailing: IdeButton(
                label: l10n.starPromptStar,
                icon: Codicons.star,
                onPressed: () => _open(repository),
              ),
            ),
            SettingsRow(
              label: l10n.aboutChangelog,
              description: zh
                  ? '查看 GitHub Releases 版本发布与更新说明'
                  : 'View release notes and downloads on GitHub Releases',
              trailing: IdeButton(
                label: l10n.aboutOpen,
                secondary: true,
                onPressed: () => _open(releases),
              ),
            ),
            SettingsRow(
              label: l10n.aboutFeedback,
              description: l10n.aboutFeedbackDetail,
              trailing: IdeButton(
                label: l10n.aboutOpen,
                secondary: true,
                onPressed: () => _open(issues),
              ),
            ),
            if (LinkClientController.current?.identity?.id case final id?
                when id.isNotEmpty)
              _ClientDeviceIdRow(id: id)
            else if (host case final host?)
              _DeviceIdRow(host: host),
          ],
        ),
      ],
    );
  }
}

class _DeviceIdRow extends StatefulWidget {
  const _DeviceIdRow({required this.host});

  final LinkHost host;

  @override
  State<_DeviceIdRow> createState() => _DeviceIdRowState();
}

class _DeviceIdRowState extends State<_DeviceIdRow> {
  bool _copied = false;
  Timer? _timer;

  @override
  void dispose() {
    _timer?.cancel();
    super.dispose();
  }

  Future<void> _copy(String id) async {
    await Clipboard.setData(ClipboardData(text: id));
    if (!mounted) return;
    _timer?.cancel();
    setState(() => _copied = true);
    _timer = Timer(const Duration(seconds: 2), () {
      if (mounted) setState(() => _copied = false);
    });
  }

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    return ListenableBuilder(
      listenable: widget.host,
      builder: (context, _) {
        final id = widget.host.id;
        if (id.isEmpty) return const SizedBox.shrink();
        return SettingsRow(
          label: l10n.aboutDeviceId,
          description: id,
          trailing: IdeButton(
            label: _copied ? l10n.mobilePairCopied : l10n.aboutCopy,
            icon: _copied ? Codicons.check : Codicons.copy,
            secondary: true,
            onPressed: () => _copy(id),
          ),
        );
      },
    );
  }
}

class _ClientDeviceIdRow extends StatefulWidget {
  const _ClientDeviceIdRow({required this.id});

  final String id;

  @override
  State<_ClientDeviceIdRow> createState() => _ClientDeviceIdRowState();
}

class _ClientDeviceIdRowState extends State<_ClientDeviceIdRow> {
  bool _copied = false;
  Timer? _timer;

  @override
  void dispose() {
    _timer?.cancel();
    super.dispose();
  }

  Future<void> _copy() async {
    await Clipboard.setData(ClipboardData(text: widget.id));
    if (!mounted) return;
    _timer?.cancel();
    setState(() => _copied = true);
    _timer = Timer(const Duration(seconds: 2), () {
      if (mounted) setState(() => _copied = false);
    });
  }

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    return SettingsRow(
      label: l10n.aboutDeviceId,
      description: widget.id,
      trailing: IdeButton(
        label: _copied ? l10n.mobilePairCopied : l10n.aboutCopy,
        icon: _copied ? Codicons.check : Codicons.copy,
        secondary: true,
        onPressed: _copy,
      ),
    );
  }
}
