import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:linksy/app/activity.dart';
import 'package:linksy/app/linksy_controller.dart';
import 'package:linksy/app/scope.dart';
import 'package:linksy/core/demo_node.dart';
import 'package:linksy/core/models.dart';
import 'package:linksy/features/sharing/display_screen.dart';
import 'package:linksy/l10n/app_localizations.dart';
import 'package:linksy/ui/sig.dart';

void main() {
  testWidgets('DisplayScreen control renders dock', (tester) async {
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      const MethodChannel('org.kde.superconnectify/platform'),
      (call) async => call.method == 'startDisplay' ? 1 : null,
    );
    tester.view
      ..physicalSize = const Size(2712, 1220)
      ..devicePixelRatio = 3.0;
    addTearDown(tester.view.reset);

    final c = LinksyController(
      DemoNode(name: 'Test Phone', downloadDir: '/downloads'),
      ActivityStore(null),
    );
    await c.start();
    await tester.pump();
    final peer = c.devices.first.device;
    final session = SessionStarted(
      session: 'test-session',
      peer: peer,
      kind: SessionKind.control,
      sharing: false,
    );
    c.displays['test-session'] = session;

    await tester.pumpWidget(
      LinksyScope(
        controller: c,
        child: MaterialApp(
          theme: buildTheme(Brightness.dark),
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: DisplayScreen(session: session),
        ),
      ),
    );
    await tester.pump(const Duration(milliseconds: 300));

    expect(find.text('Direct'), findsOneWidget);
    expect(find.text('Mouse'), findsOneWidget);

    await tester.pumpWidget(const SizedBox());
    c.dispose();
    await tester.pump(const Duration(seconds: 6));
  });
}
