import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

void main() {
  test('WhatsApp menu sharing uses real line breaks and formatted course headings', () {
    final source = File('lib/features/shared/today_page.dart').readAsStringSync();
    final start = source.indexOf('Future<void> _shareMenu() async');
    final end = source.indexOf('Future<void> _shareTodayDecision()', start);
    expect(start, isNonNegative);
    expect(end, greaterThan(start));
    final shareMenu = source.substring(start, end);

    expect(shareMenu, contains("'*Mein Menü für heute*'"));
    expect(shareMenu, contains("'*Vorspeise*'"));
    expect(shareMenu, contains("'*Hauptspeise*'"));
    expect(shareMenu, contains("'*Nachtisch*'"));
    expect(shareMenu, contains("].join('\\n')"));
    expect(shareMenu, isNot(contains("].join('\\\\n')")));
  });
}
