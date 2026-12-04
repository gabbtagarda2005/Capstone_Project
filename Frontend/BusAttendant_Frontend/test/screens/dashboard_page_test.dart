import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:bus_attendant_app/screens/dashboard_page.dart';
import 'package:bus_attendant_app/services/api_client.dart';

ApiDashboardSummary _summary({String? scheduledDeparture}) => ApiDashboardSummary(
      busNumber: 'BUK-101',
      todayTickets: 4,
      todayRevenue: 180,
      activePassengers: 4,
      topRoute: 'Malaybalay → Valencia',
      scheduledDeparture: scheduledDeparture,
    );

Widget _wrap(Widget child) => MaterialApp(home: Scaffold(body: child));

void main() {
  testWidgets('shows the formatted scheduled departure time (TC-TD-04)', (tester) async {
    await tester.pumpWidget(
      _wrap(
        DashboardPage(
          displayName: 'Ana',
          authToken: 'tok',
          ticketingToken: 'tick',
          onSos: () {},
          summaryFuture: Future.value(_summary(scheduledDeparture: '06:00')),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.textContaining('Scheduled departure: 6:00 AM'), findsOneWidget);
  });

  testWidgets('shows "Not scheduled" when no departure time is set (TC-TD-04)', (tester) async {
    await tester.pumpWidget(
      _wrap(
        DashboardPage(
          displayName: 'Ana',
          authToken: 'tok',
          ticketingToken: 'tick',
          onSos: () {},
          summaryFuture: Future.value(_summary(scheduledDeparture: null)),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.textContaining('Scheduled departure: Not scheduled'), findsOneWidget);
  });

  testWidgets('never substitutes a different label when departure is unset', (tester) async {
    await tester.pumpWidget(
      _wrap(
        DashboardPage(
          displayName: 'Ana',
          authToken: 'tok',
          ticketingToken: 'tick',
          onSos: () {},
          summaryFuture: Future.value(_summary(scheduledDeparture: '')),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.textContaining('Scheduled departure: Not scheduled'), findsOneWidget);
    expect(find.textContaining('12:00 AM'), findsNothing);
  });
}
