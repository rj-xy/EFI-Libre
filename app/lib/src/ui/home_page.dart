import 'package:flutter/material.dart';
import 'package:url_launcher/url_launcher.dart';

import '../app_info.dart';
import '../core/protocol.dart';
import 'device_controller.dart';
import 'disclaimer.dart';

class HomePage extends StatefulWidget {
  const HomePage({super.key, required this.controller});

  final DeviceController controller;

  @override
  State<HomePage> createState() => _HomePageState();
}

class _HomePageState extends State<HomePage> {
  DeviceController get c => widget.controller;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) => showDisclaimer(context));
  }

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: c,
      builder: (context, _) => Scaffold(
        appBar: AppBar(
          title: const Text('EFI Libre'),
          actions: [
            IconButton(
              key: const Key('source-link'),
              tooltip: 'Source code on GitHub',
              icon: const Icon(Icons.code),
              onPressed: () => launchUrl(Uri.parse(sourceUrl), mode: LaunchMode.externalApplication),
            ),
            IconButton(
              tooltip: 'About and disclaimer',
              icon: const Icon(Icons.info_outline),
              onPressed: () => showDisclaimer(context, force: true),
            ),
          ],
        ),
        body: SafeArea(
          child: Center(
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 900),
              child: ListView(
                padding: const EdgeInsets.all(16),
                children: [
                  const _WarningCard(),
                  if (!c.platform.isSupported)
                    _MessageCard(text: c.platform.unsupportedReason, error: true)
                  else
                    _ConnectionCard(controller: c),
                  if (c.error != null) _MessageCard(text: c.error!, error: true),
                  if (c.notice != null) _MessageCard(text: c.notice!),
                  if (c.busy == Busy.downloading) _ProgressCard(controller: c),
                  if (c.connected) _FolderCard(controller: c),
                  _LogCard(controller: c),
                  const SizedBox(height: 8),
                  Text(
                    'EFI Libre $appVersion · AGPL-3.0-or-later · not made or endorsed by EFILive Limited',
                    textAlign: TextAlign.center,
                    style: Theme.of(context).textTheme.bodySmall,
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _WarningCard extends StatelessWidget {
  const _WarningCard();

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Card(
      color: scheme.tertiaryContainer,
      child: const ListTile(
        leading: Icon(Icons.warning_amber),
        title: Text('Read-only, educational use, at your own risk'),
        subtitle: Text(
          'Lists and copies files off an EFILive AutoCal V2. It cannot change the device. '
          'Not yet tested on a real AutoCal.',
        ),
      ),
    );
  }
}

class _MessageCard extends StatelessWidget {
  const _MessageCard({required this.text, this.error = false});

  final String text;
  final bool error;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Card(
      color: error ? scheme.errorContainer : scheme.secondaryContainer,
      child: ListTile(
        leading: Icon(error ? Icons.error_outline : Icons.check_circle_outline),
        title: SelectableText(text),
      ),
    );
  }
}

class _ConnectionCard extends StatelessWidget {
  const _ConnectionCard({required this.controller});

  final DeviceController controller;

  @override
  Widget build(BuildContext context) {
    final c = controller;
    final info = c.info;
    if (info == null) {
      return Card(
        child: Padding(
          padding: const EdgeInsets.all(16),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              FilledButton.icon(
                key: const Key('connect'),
                onPressed: c.isBusy ? null : c.connect,
                icon: c.busy == Busy.connecting
                    ? const SizedBox.square(dimension: 18, child: CircularProgressIndicator(strokeWidth: 2))
                    : const Icon(Icons.usb),
                label: const Text('Connect AutoCal'),
              ),
              const SizedBox(height: 12),
              const Text('Plug the AutoCal V2 in by USB, then press Connect.'),
              const SizedBox(height: 4),
              Text(
                '• Linux: install the udev rule once (see the README), then replug.\n'
                '• Android: use a USB-OTG cable or adapter.\n'
                '• Windows: the EFILive driver owns the device, so the browser cannot use it.',
                style: Theme.of(context).textTheme.bodySmall,
              ),
            ],
          ),
        ),
      );
    }
    final details = [
      'Model ${info.modelName} (${info.modelCode})',
      'Firmware ${info.firmwareVersion}',
      if (c.usbDetails['usbId'] != null) 'USB ${c.usbDetails['usbId']}',
      if (c.usbDetails['serial'] != null) 'Serial ${c.usbDetails['serial']}',
    ];
    return Card(
      child: ListTile(
        leading: const Icon(Icons.usb),
        title: const Text('Connected'),
        subtitle: Text(details.join(' · ')),
        trailing: TextButton(onPressed: c.isBusy ? null : c.disconnect, child: const Text('Disconnect')),
      ),
    );
  }
}

class _ProgressCard extends StatelessWidget {
  const _ProgressCard({required this.controller});

  final DeviceController controller;

  @override
  Widget build(BuildContext context) {
    final received = controller.progressReceived ?? 0;
    final total = controller.progressTotal;
    final fraction = (total != null && total > 0) ? (received / total).clamp(0.0, 1.0) : null;
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text('Downloading: ${formatSize(received)}${total != null ? ' of ${formatSize(total)}' : ''}'),
            const SizedBox(height: 8),
            LinearProgressIndicator(value: fraction),
          ],
        ),
      ),
    );
  }
}

class _FolderCard extends StatelessWidget {
  const _FolderCard({required this.controller});

  final DeviceController controller;

  @override
  Widget build(BuildContext context) {
    final c = controller;
    final listing = c.listing;
    final entries = (listing?.entries ?? const <DirectoryEntry>[]).where((e) => !e.isDotEntry).toList()
      ..sort((a, b) => a.isDir == b.isDir ? a.name.toLowerCase().compareTo(b.name.toLowerCase()) : (a.isDir ? -1 : 1));
    return Card(
      child: Padding(
        padding: const EdgeInsets.symmetric(vertical: 8),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 16),
              child: Wrap(
                spacing: 8,
                children: [
                  for (final MapEntry(key: path, value: label) in rootFolders.entries)
                    ChoiceChip(
                      label: Text(label),
                      selected: c.folder == path || c.folder.startsWith('$path\\'),
                      onSelected: c.isBusy ? null : (_) => c.openFolder(path),
                    ),
                ],
              ),
            ),
            ListTile(
              leading: IconButton(
                tooltip: 'Up one folder',
                icon: const Icon(Icons.arrow_upward),
                onPressed: c.canGoUp && !c.isBusy ? c.goUp : null,
              ),
              title: SelectableText(c.folder, style: const TextStyle(fontFamily: 'monospace')),
              trailing: IconButton(
                tooltip: 'Refresh',
                icon: const Icon(Icons.refresh),
                onPressed: c.isBusy ? null : c.refresh,
              ),
            ),
            const Divider(height: 1),
            if (c.busy == Busy.listing || listing == null)
              const Padding(padding: EdgeInsets.all(24), child: Center(child: CircularProgressIndicator()))
            else if (entries.isEmpty)
              const ListTile(title: Text('This folder is empty.'))
            else
              for (final entry in entries)
                ListTile(
                  key: Key('entry-${entry.name}'),
                  leading: Icon(entry.isDir ? Icons.folder_outlined : Icons.insert_drive_file_outlined),
                  title: Text(entry.name),
                  subtitle: entry.isDir ? null : Text(formatSize(entry.size)),
                  trailing: entry.isDir ? const Icon(Icons.chevron_right) : const Icon(Icons.download),
                  enabled: !c.isBusy,
                  onTap: () => c.openEntry(entry),
                ),
            if (listing != null && !listing.endedNormally)
              Padding(
                padding: const EdgeInsets.all(16),
                child: Text(
                  'The listing ended on device code '
                  '0x${(listing.endErrorCode ?? 0).toRadixString(16).padLeft(4, '0').toUpperCase()}'
                  '${listing.endErrorDescription != null ? ' (${listing.endErrorDescription})' : ''}, '
                  'so it may be incomplete.',
                  style: TextStyle(color: Theme.of(context).colorScheme.error),
                ),
              ),
          ],
        ),
      ),
    );
  }
}

class _LogCard extends StatelessWidget {
  const _LogCard({required this.controller});

  final DeviceController controller;

  @override
  Widget build(BuildContext context) {
    final lines = controller.log.lines;
    final shown = lines.length > 300 ? lines.sublist(lines.length - 300) : lines;
    return Card(
      child: ExpansionTile(
        leading: const Icon(Icons.receipt_long),
        title: const Text('Frame log'),
        subtitle: Text('${lines.length} lines: every message sent and received. Attach it to bug reports.'),
        children: [
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 16),
            child: Align(
              alignment: Alignment.centerLeft,
              child: OutlinedButton.icon(
                onPressed: lines.isEmpty ? null : controller.saveLog,
                icon: const Icon(Icons.save_alt),
                label: const Text('Save log'),
              ),
            ),
          ),
          Container(
            height: 240,
            margin: const EdgeInsets.all(16),
            padding: const EdgeInsets.all(8),
            color: Theme.of(context).colorScheme.surfaceContainerHighest,
            child: SingleChildScrollView(
              reverse: true,
              child: SelectableText(
                shown.isEmpty ? '(empty)' : shown.join('\n'),
                style: const TextStyle(fontFamily: 'monospace', fontSize: 11),
              ),
            ),
          ),
        ],
      ),
    );
  }
}

String formatSize(int bytes) {
  if (bytes < 1024) return '$bytes B';
  if (bytes < 1024 * 1024) return '${(bytes / 1024).toStringAsFixed(1)} KB';
  return '${(bytes / (1024 * 1024)).toStringAsFixed(1)} MB';
}
