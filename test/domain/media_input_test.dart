import 'package:flutter_test/flutter_test.dart';
import 'package:mpvson/domain/models/media_source.dart';
import 'package:mpvson/utils/cli_arguments.dart';

void main() {
  test('CLI preserves file URIs alongside relative paths and options', () {
    final parsed = parseCliArguments(
      ['-e', 'FILE:/C:/My%20Movie.mp4', '--', '-clip.mkv'],
      isWindows: true,
      workingDirectory: r'C:\Videos',
    );
    expect(parsed.enqueue, isTrue);
    expect(parsed.sources, ['FILE:/C:/My%20Movie.mp4', r'C:\Videos\-clip.mkv']);
  });

  test('diagnostics redact complete headers and preserve following lines', () {
    expect(
      MediaSource.redactText(
        'Cookie: a=1; session=private\r\nAuthorization: Digest a=b, c=d\nEnd',
      ),
      'Cookie: [REDACTED]\r\nAuthorization: [REDACTED]\nEnd',
    );
  });

  test('malformed stream addresses do not expose user information', () {
    final redacted = MediaSource.redact('https://a@private@host:bad/path');
    expect(redacted, isNot(contains('private')));
    expect(redacted, isNot(contains('/path')));
  });
}
