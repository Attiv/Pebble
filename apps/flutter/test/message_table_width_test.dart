import 'package:flutter_test/flutter_test.dart';
import 'package:pebble/message_html_view.dart';

void main() {
  test('drops small pixel widths from table cells', () {
    final out = relaxSmallTableWidths(
      '<td width="46" style="width:46px;height:28px">x</td>',
    );
    expect(out, isNot(contains('width="46"')));
    expect(out, isNot(contains('width:46px')));
    expect(out, contains('height:28px'));
  });

  test('keeps large and percent widths', () {
    const html =
        '<table width="600"><tr><td style="width:50%">x</td></tr></table>';
    expect(relaxSmallTableWidths(html), html);
  });

  test('leaves non-table tags alone', () {
    const html = '<img width="46" style="width:46px">';
    expect(relaxSmallTableWidths(html), html);
  });
}
