import 'package:flutter_test/flutter_test.dart';
import 'package:mpvson/data/repositories/app_preferences_repository.dart';
import 'package:mpvson/data/services/open_request_coordinator.dart';
import 'package:mpvson/domain/models/open_request.dart';

void main() {
  test('explicit enqueue uses the append command when idle', () async {
    final preferences = AppPreferencesRepository();
    addTearDown(preferences.dispose);
    final commands = <bool>[];
    const url = 'https://example.org/video.mp4';
    final coordinator = OpenRequestCoordinator(
      preferences: preferences,
      isPlaybackActive: () => false,
      showPreferenceDialog: () => throw StateError('Unexpected prompt'),
      executePlaybackCommand: ({required paths, required playNow}) async {
        expect(paths, [url]);
        commands.add(playNow);
      },
    );

    final result = await coordinator.handleOpenRequest(
      const OpenRequest(
        id: 'enqueue',
        sources: [url],
        intent: OpenIntent.enqueue,
      ),
    );

    expect(result.status, OpenStatus.accepted);
    expect(commands, [false]);
  });
}
