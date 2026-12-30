import 'package:baka/services/offline_share/offline_pairing_roles.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  late Duration elapsed;
  OfflineRoleSession fresh() => OfflineRoleSession(elapsed: () => elapsed);
  setUp(() => elapsed = Duration.zero);

  for (final local in OfflineMediaRole.values) {
    test('both phones can be the provider: ${local.name}', () {
      final remote = local == OfflineMediaRole.provide
          ? OfflineMediaRole.receive
          : OfflineMediaRole.provide;
      final s = fresh();
      expect(s.phase, OfflineRolePhase.waiting);
      expect(s.chooseLocal(local), true);
      expect(s.confirmLocal(expectedRevision: s.revision), false);
      expect(s.chooseRemote(remote, expectedRevision: s.revision), true);
      final rev = s.revision;
      expect(s.confirmLocal(expectedRevision: rev), true);
      expect(s.canProvide || s.canReceive, false);
      expect(s.confirmRemote(expectedRevision: rev), true);
      expect(s.phase, OfflineRolePhase.ready);
      expect(s.canProvide, local == OfflineMediaRole.provide);
      expect(s.canReceive, local == OfflineMediaRole.receive);
      expect(s.chooseLocal(remote), false);
      expect(s.confirmRemote(expectedRevision: rev), true);
      elapsed = const Duration(minutes: 50);
      expect(s.phase, OfflineRolePhase.ready);
      s.cancel();
      expect(s.canProvide || s.canReceive, false);
      expect(s.phase, OfflineRolePhase.cancelled);
    });
  }

  test('conflicts and stale confirmations cannot expose media', () {
    final s = fresh();
    s.chooseLocal(OfflineMediaRole.provide);
    s.chooseRemote(OfflineMediaRole.provide, expectedRevision: s.revision);
    expect(s.phase, OfflineRolePhase.conflict);
    expect(s.confirmLocal(expectedRevision: s.revision), false);
    s.chooseRemote(OfflineMediaRole.receive, expectedRevision: s.revision);
    final previous = s.revision;
    s.confirmLocal(expectedRevision: previous);
    s.chooseRemote(OfflineMediaRole.provide, expectedRevision: previous);
    expect(s.hasLocalConfirmation, false);
    expect(s.confirmRemote(expectedRevision: previous), false);
    expect(
      s.chooseRemote(OfflineMediaRole.receive, expectedRevision: previous),
      false,
    );
    s.chooseRemote(OfflineMediaRole.receive, expectedRevision: s.revision);
    elapsed = const Duration(minutes: 3);
    expect(s.phase, OfflineRolePhase.expired);
    expect(s.confirmLocal(expectedRevision: s.revision), false);
    expect(s.canProvide || s.canReceive, false);
  });
}
