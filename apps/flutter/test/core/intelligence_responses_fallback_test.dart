import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:pebble/src/core/intelligence.dart';

void main() {
  OpenAiCompatibleConfig config(LlmMode mode) => OpenAiCompatibleConfig(
    endpoint: 'https://gateway.example.com/v1',
    apiKey: 'secret',
    model: 'a-model',
    mode: mode,
  );

  test('detects replies that never received the text', () {
    expect(
      looksLikeMissingInput(
        'No email was provided to summarize. Please paste the email text you would like summarized.',
      ),
      isTrue,
    );
    expect(looksLikeMissingInput('No content was provided.'), isTrue);
    expect(looksLikeMissingInput('Please paste the text to translate.'), isTrue);
    expect(looksLikeMissingInput('- 会议改到周四\n- 需要回复确认'), isFalse);
  });

  test('responses mode falls back to chat completions when input is ignored', () async {
    final urls = <String>[];
    final client = MockClient((request) async {
      urls.add(request.url.toString());
      if (request.url.path.endsWith('/responses')) {
        // 网关收下了请求但忽略 `input`：模型只看到 instructions。
        return http.Response(
          jsonEncode({
            'output': [
              {
                'content': [
                  {
                    'type': 'output_text',
                    'text':
                        'No email was provided to summarize. Please paste the email text you would like summarized.',
                  },
                ],
              },
            ],
          }),
          200,
          headers: {'content-type': 'application/json'},
        );
      }
      final body = jsonDecode(request.body) as Map<String, dynamic>;
      final messages = body['messages'] as List;
      expect(messages.last['content'], contains('EMAIL BODY'));
      return http.Response(
        jsonEncode({
          'choices': [
            {
              'message': {'content': 'Real summary'},
            },
          ],
        }),
        200,
        headers: {'content-type': 'application/json'},
      );
    });

    final text = await AiService(
      client,
    ).summarize(config(LlmMode.responses), 'EMAIL BODY', 'en');

    expect(text, 'Real summary');
    expect(urls, [
      'https://gateway.example.com/v1/responses',
      'https://gateway.example.com/v1/chat/completions',
    ]);
  });

  test('a normal responses reply is returned without a second request', () async {
    var calls = 0;
    final client = MockClient((request) async {
      calls++;
      return http.Response(
        jsonEncode({
          'output': [
            {
              'content': [
                {'type': 'output_text', 'text': '- 要点一\n- 要点二'},
              ],
            },
          ],
        }),
        200,
        headers: {'content-type': 'application/json'},
      );
    });

    final text = await AiService(
      client,
    ).summarize(config(LlmMode.responses), 'EMAIL BODY', 'zh');

    expect(text, '- 要点一\n- 要点二');
    expect(calls, 1);
  });
}
