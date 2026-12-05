import 'package:flutter_test/flutter_test.dart';
import 'package:jiashu/online_update.dart';

void main() {
  test('Only an unambiguous official stable ARM64 APK is offered', () {
    const name = 'jiashu-0.3.15-arm64-v8a-2019.apk';
    final asset = {
      'name': name,
      'state': 'uploaded',
      'browser_download_url':
          'https://github.com/nickfox395/jiashu/releases/download/v0.3.15/$name',
    };
    final release = {
      'tag_name': 'v0.3.15',
      'prerelease': false,
      'draft': false,
      'assets': [asset],
    };
    expect(releaseApk(release).code, 2019);
    expect(
      () => releaseApk({
        ...release,
        'assets': [asset, asset],
      }),
      throwsFormatException,
    );
    expect(
      () => releaseApk({...release, 'prerelease': true}),
      throwsFormatException,
    );
    asset['browser_download_url'] = 'https://example.com/$name';
    expect(() => releaseApk(release), throwsFormatException);
  });
}
