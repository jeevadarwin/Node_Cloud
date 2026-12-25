import 'package:flutter_test/flutter_test.dart';
import 'package:local_cloud_app/main.dart';

void main() {
  testWidgets('App boots smoke test', (WidgetTester tester) async {
    await tester.pumpWidget(const NodeCloudApp());
    expect(find.text('Apps'), findsOneWidget);
    expect(find.text('Settings'), findsOneWidget);
  });
}
