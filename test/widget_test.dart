import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:flutter_application_1/main.dart';

void main() {
  testWidgets('shows driver onboarding feature screen', (tester) async {
    await tester.pumpWidget(
      MaterialApp(home: IntroScreen(onFinished: () {})),
    );

    expect(find.text('Live Trip Control'), findsOneWidget);
    expect(find.text('Next'), findsOneWidget);
  });
}
