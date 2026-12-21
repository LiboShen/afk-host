/// Tests that the identity recovery screen explains each failure and offers
/// only recoveries that can help, with reset behind an explicit confirmation.
library;

import 'package:afk_host/services/device_storage.dart';
import 'package:afk_host/theme/app_theme.dart';
import 'package:afk_host/ui/identity_recovery_view.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  late int retries;
  late int resets;
  late int quits;

  setUp(() {
    retries = 0;
    resets = 0;
    quits = 0;
  });

  Future<void> show(
    WidgetTester tester,
    IdentityProblem problem, {
    int pairedPhoneCount = 7,
  }) async {
    tester.view.physicalSize = const Size(560, 400);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      MaterialApp(
        theme: AppTheme.dark,
        home: Scaffold(
          body: IdentityRecoveryView(
            error: IdentityKeyException('test failure', problem: problem),
            pairedPhoneCount: pairedPhoneCount,
            onRetry: () async => retries++,
            onReset: () async => resets++,
            onQuit: () => quits++,
          ),
        ),
      ),
    );
  }

  testWidgets('a mismatched key explains the problem and offers reset', (
    tester,
  ) async {
    await show(tester, IdentityProblem.mismatch);

    expect(find.text('AFK Host can\'t start'), findsOneWidget);
    expect(
      find.text('Saved key doesn\'t match this Mac\'s identity'),
      findsOneWidget,
    );
    expect(find.text('7 paired phones'), findsOneWidget);
    expect(find.text('Try Again'), findsOneWidget);
    expect(find.text('Reset and Re-pair…'), findsOneWidget);
    expect(tester.takeException(), isNull, reason: 'fits the window');
  });

  testWidgets('unavailable storage offers only retrying', (tester) async {
    await show(tester, IdentityProblem.unavailable);

    expect(find.textContaining('Keychain'), findsWidgets);
    expect(find.text('Try Again'), findsOneWidget);
    expect(find.text('Reset and Re-pair…'), findsNothing);

    await tester.tap(find.text('Try Again'));
    await tester.pumpAndSettle();
    expect(retries, 1);
  });

  testWidgets('reset requires confirmation and can be cancelled', (
    tester,
  ) async {
    await show(tester, IdentityProblem.corrupt);

    await tester.tap(find.text('Reset and Re-pair…'));
    await tester.pumpAndSettle();
    expect(find.text('Reset this Mac\'s identity?'), findsOneWidget);
    expect(find.textContaining('7 paired phones will be removed'), findsOne);

    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();
    expect(resets, 0);

    await tester.tap(find.text('Reset and Re-pair…'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Reset'));
    await tester.pumpAndSettle();
    expect(resets, 1);
  });

  testWidgets('quit is always available', (tester) async {
    await show(tester, IdentityProblem.missing, pairedPhoneCount: 1);

    expect(find.text('1 paired phone'), findsOneWidget);
    await tester.tap(find.text('Quit'));
    expect(quits, 1);
  });
}
