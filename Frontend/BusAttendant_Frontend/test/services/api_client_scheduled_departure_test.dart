import 'package:flutter_test/flutter_test.dart';
import 'package:bus_attendant_app/services/api_client.dart';

void main() {
  group('formatScheduledDeparture', () {
    test('formats a morning time', () {
      expect(formatScheduledDeparture('06:00'), '6:00 AM');
    });

    test('formats an afternoon time', () {
      expect(formatScheduledDeparture('14:30'), '2:30 PM');
    });

    test('formats midnight and noon correctly', () {
      expect(formatScheduledDeparture('00:00'), '12:00 AM');
      expect(formatScheduledDeparture('12:00'), '12:00 PM');
    });

    test('null, blank, or unparsable input falls back to "Not scheduled"', () {
      expect(formatScheduledDeparture(null), 'Not scheduled');
      expect(formatScheduledDeparture(''), 'Not scheduled');
      expect(formatScheduledDeparture('  '), 'Not scheduled');
      expect(formatScheduledDeparture('not-a-time'), 'Not scheduled');
      expect(formatScheduledDeparture('25:99'), 'Not scheduled');
    });
  });

  group('ApiDashboardSummary.scheduledDeparture parsing shape', () {
    test('a populated field round-trips as the raw HH:mm string', () {
      const summary = ApiDashboardSummary(
        busNumber: 'BUK-101',
        todayTickets: 3,
        todayRevenue: 150,
        activePassengers: 3,
        topRoute: 'Malaybalay → Valencia',
        scheduledDeparture: '06:00',
      );
      expect(summary.scheduledDeparture, '06:00');
      expect(formatScheduledDeparture(summary.scheduledDeparture), '6:00 AM');
    });

    test('an absent field defaults to null, displayed as "Not scheduled"', () {
      const summary = ApiDashboardSummary(
        busNumber: 'BUK-101',
        todayTickets: 0,
        todayRevenue: 0,
        activePassengers: 0,
        topRoute: 'No routes yet',
      );
      expect(summary.scheduledDeparture, isNull);
      expect(formatScheduledDeparture(summary.scheduledDeparture), 'Not scheduled');
    });
  });
}
