import 'package:flutter_test/flutter_test.dart';
import 'package:pebble/mailto.dart';

void main() {
  test(
    'mail links preserve plus aliases, repeated headers and literal body text',
    () {
      final draft = parseMailtoDraft(
        'MAILTO:alice+tag@example.invalid?TO=bob%40example.invalid&to=ALICE+tag%40example.invalid&Cc=copy%40example.invalid&cc=COPY%40example.invalid&bcc=private%40example.invalid&subject=A+B&body=Line%201%0ALine%202',
      )!;
      expect(draft.to, ['alice+tag@example.invalid', 'bob@example.invalid']);
      expect(draft.cc, ['copy@example.invalid']);
      expect(draft.bcc, ['private@example.invalid']);
      expect(draft.subject, 'A+B');
      expect(draft.bodyText, 'Line 1\nLine 2');
      expect(draft.attachments, isEmpty);
    },
  );

  test('only supported prefill fields decode once and never import attachments or headers', () {
    final draft = parseMailtoDraft(
      'mailto:team@example.invalid?subject=%2520&body=%3Cb%3Eliteral%3C%2Fb%3E&from=other%40example.invalid&attach=file%3A%2F%2Fprivate&in-reply-to=foreign',
    )!;
    expect(draft.subject, '%20');
    expect(draft.bodyText, '<b>literal</b>');
    expect(draft.inReplyTo, isNull);
    expect(draft.attachments, isEmpty);
  });

  test('malformed encodings, unsupported schemes and header injection are rejected', () {
    for (final value in [
      'https://example.invalid',
      'mailto://team@example.invalid',
      'mailto:team@example.invalid#fragment',
      'mailto:team@example.invalid?subject=Hello%0D%0ABcc%3Ainjected',
      'mailto:team%0Aother@example.invalid',
      'mailto:team@example.invalid?body=%00',
      'mailto:team@example.invalid?subject=%FF',
      'mailto:team@example.invalid?body=%ZZ',
      'mailto:team@example.invalid?subject=%E2%80%AEhidden',
      'mailto:team@example.invalid?body=${'a' * (64 * 1024)}',
    ]) {
      expect(
        parseMailtoDraft(value),
        isNull,
        reason: value.length < 100 ? value : 'oversized link',
      );
    }
  });
}
