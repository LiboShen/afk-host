/// Tests the copy and answers of the three lifecycle confirmations, which are
/// what tell a user whether an action stops their work.
library;

import 'package:afk_host/ui/lifecycle_prompts.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  /// Opens [prompt] from a mounted app and returns what it answered.
  Future<T> ask<T>(
    WidgetTester tester,
    Future<T> Function(BuildContext) prompt, {
    required Future<void> Function(WidgetTester) respond,
  }) async {
    late Future<T> answer;
    await tester.pumpWidget(
      MaterialApp(
        home: Builder(
          builder: (context) => TextButton(
            onPressed: () => answer = prompt(context),
            child: const Text('open'),
          ),
        ),
      ),
    );
    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();
    await respond(tester);
    await tester.pumpAndSettle();
    return answer;
  }

  Future<void> Function(WidgetTester) tapping(String label) =>
      (tester) async => tester.tap(find.text(label));

  group('close notice', () {
    testWidgets('says sessions keep running and where to find them', (
      tester,
    ) async {
      final answer = await ask(
        tester,
        showCloseWindowNotice,
        respond: tapping('Keep Running'),
      );

      expect(answer.proceed, isTrue);
      expect(answer.dontShowAgain, isFalse);
    });

    testWidgets('offers to stop explaining', (tester) async {
      final answer = await ask(
        tester,
        showCloseWindowNotice,
        respond: (tester) async {
          await tester.tap(find.text('Don’t show this again'));
          await tester.pumpAndSettle();
          await tester.tap(find.text('Keep Running'));
        },
      );

      expect(answer.proceed, isTrue);
      expect(answer.dontShowAgain, isTrue);
    });

    testWidgets('cancelling answers no', (tester) async {
      final answer = await ask(
        tester,
        showCloseWindowNotice,
        respond: tapping('Cancel'),
      );

      expect(answer.proceed, isFalse);
    });

    testWidgets('names the consequence rather than the mechanism', (
      tester,
    ) async {
      await ask(
        tester,
        showCloseWindowNotice,
        respond: (tester) async {
          expect(find.text('Keep terminal sessions running?'), findsOneWidget);
          expect(
            find.textContaining('available from AFK and your paired devices'),
            findsOneWidget,
          );
          await tester.tap(find.text('Cancel'));
        },
      );
    });
  });

  group('quit warning', () {
    testWidgets('counts the sessions it is about to end', (tester) async {
      final confirmed = await ask(
        tester,
        (context) => showQuitWarning(context, sessionCount: 3),
        respond: (tester) async {
          expect(
            find.text('Quit AFK and end 3 terminal sessions?'),
            findsOneWidget,
          );
          expect(
            find.text(
              'Running shells, commands, and agents in AFK Terminal will stop.',
            ),
            findsOneWidget,
          );
          await tester.tap(find.text('Quit & End Sessions'));
        },
      );

      expect(confirmed, isTrue);
    });

    testWidgets('reads naturally for a single session', (tester) async {
      final confirmed = await ask(
        tester,
        (context) => showQuitWarning(context, sessionCount: 1),
        respond: (tester) async {
          expect(
            find.text('Quit AFK and end 1 terminal session?'),
            findsOneWidget,
          );
          await tester.tap(find.text('Cancel'));
        },
      );

      expect(confirmed, isFalse);
    });
  });

  group('end session confirmation', () {
    testWidgets('names the session and what stops with it', (tester) async {
      final confirmed = await ask(
        tester,
        (context) => showEndSessionConfirmation(context, sessionTitle: 'Pi'),
        respond: (tester) async {
          expect(find.text('End “Pi”?'), findsOneWidget);
          expect(
            find.textContaining('any commands or agents running'),
            findsOneWidget,
          );
          await tester.tap(find.text('End Session'));
        },
      );

      expect(confirmed, isTrue);
    });

    testWidgets('cancelling answers no', (tester) async {
      final confirmed = await ask(
        tester,
        (context) => showEndSessionConfirmation(context, sessionTitle: 'Pi'),
        respond: tapping('Cancel'),
      );

      expect(confirmed, isFalse);
    });
  });
}
