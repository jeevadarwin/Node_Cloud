import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:local_cloud_app/main.dart';

void main() {
  testWidgets('App boots smoke test', (WidgetTester tester) async {
    await tester.pumpWidget(const NodeCloudApp());
    expect(find.byIcon(Icons.add_rounded), findsOneWidget);
  });
}
