import 'package:flutter/material.dart';

import '../app_info.dart';

/// Same terms as DISCLAIMER.md in the repository.
const disclaimerText = '''EFI Libre is provided for educational purposes only. It is not made, endorsed or supported by EFILive Limited.

You use EFI Libre entirely at your own risk. To the maximum extent permitted by law, the authors and contributors accept no responsibility or liability for any loss or damage of any kind, including damage to an EFILive device or any other device, damage to a vehicle or any of its parts, loss of data, injury or death, and any consequence of driving or otherwise using a vehicle.

Have all work on a car or other vehicle, including tuning, flashing, diagnostics and repairs, done by a licensed mechanic.

EFI Libre is read-only: it can only list and copy files off an AutoCal V2. It has not yet been tested on a real device.''';

bool _acceptedThisSession = false;

/// Shown once per app start, and again from the info button. The app is
/// usable only after "I understand".
Future<void> showDisclaimer(BuildContext context, {bool force = false}) async {
  if (_acceptedThisSession && !force) return;
  await showDialog<void>(
    context: context,
    barrierDismissible: false,
    builder: (context) => AlertDialog(
      title: const Text('Use at your own risk'),
      content: SingleChildScrollView(
        child: Text('$disclaimerText\n\nVersion $appVersion. Licence: AGPL-3.0-or-later. Source: $sourceUrl'),
      ),
      actions: [
        FilledButton(
          key: const Key('accept-disclaimer'),
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('I understand'),
        ),
      ],
    ),
  );
  _acceptedThisSession = true;
}
