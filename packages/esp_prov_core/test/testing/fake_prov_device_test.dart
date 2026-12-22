import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:esp_prov_core/esp_prov_core.dart';
import 'package:esp_prov_core/testing.dart';
import 'package:test/test.dart';

const _sec2 = ProvCredentials.security2(
  username: 'wifiprov',
  password: 'abcd1234',
);
const _tick = Duration(milliseconds: 1);

Future<EspSession> _open(FakeProvDevice device) =>
    EspSession.open(device, credentials: _sec2);

Future<List<WifiProvisionState>> _join(
  EspSession session, {
  String ssid = 'HomeNetwork',
  String passphrase = 'password123',
}) => session.wifi
    .provision(ssid: ssid, passphrase: passphrase, pollInterval: _tick)
    .toList();

final _dataset = Uint8List.fromList([1, 2, 3, 4]);

// A bare apply command on the wire, with no config sent first, and the reply
// with status InternalError.
const _applyWifi = [0x08, 0x04, 0x72, 0x00];
const _applyWifiRefused = [0x08, 0x05, 0x7a, 0x02, 0x08, 0x05];
const _applyThread = [0x08, 0x0a, 0xa2, 0x01, 0x00];
const _applyThreadRefused = [0x08, 0x0b, 0xaa, 0x01, 0x02, 0x08, 0x05];

Future<Uint8List> _rawConfig(EspSession session, List<int> command) =>
    session.request('prov-config', Uint8List.fromList(command));

ThreadNetwork _threadNetwork(String name, int rssi) => ThreadNetwork(
  panId: 0x1234,
  channel: 15,
  rssi: rssi,
  lqi: 200,
  extAddr: Uint8List.fromList([1, 2, 3, 4, 5, 6, 7, 8]),
  networkName: name,
  extPanId: Uint8List.fromList([8, 7, 6, 5, 4, 3, 2, 1]),
);

void main() {
  group('security', () {
    for (final (version, patch, credentials) in [
      (0, 0, const ProvCredentials.none()),
      (1, 0, const ProvCredentials.pop('abcd1234')),
      (2, 0, _sec2),
      (2, 1, _sec2),
    ]) {
      test('full flow with Security $version patch $patch', () async {
        final device = FakeProvDevice(
          securityVersion: version,
          securityPatchVersion: patch,
        );
        final session = await EspSession.open(device, credentials: credentials);
        expect(session.securityVersion, version);
        expect(await session.wifi.scan(), isNotEmpty);
        final states = await _join(session);
        expect(states.last, isA<WifiConnected>());
        await session.close();
        expect(device.isConnected, isFalse);
      });
    }

    test('Security 1 with an empty pop needs no credentials', () async {
      final session = await EspSession.open(
        FakeProvDevice(securityVersion: 1, pop: ''),
      );
      expect(session.info.hasCapability('no_pop'), isTrue);
      expect((await _join(session)).last, isA<WifiConnected>());
    });

    test('wrong pop throws PopMismatch and drops the link', () async {
      final device = FakeProvDevice(securityVersion: 1);
      await expectLater(
        EspSession.open(device, credentials: const ProvCredentials.pop('nope')),
        throwsA(isA<PopMismatch>()),
      );
      expect(device.isConnected, isFalse);
    });

    test('wrong username or password throws PopMismatch', () async {
      for (final credentials in const [
        ProvCredentials.security2(username: 'wifiprov', password: 'nope'),
        ProvCredentials.security2(username: 'nope', password: 'abcd1234'),
      ]) {
        await expectLater(
          EspSession.open(FakeProvDevice(), credentials: credentials),
          throwsA(isA<PopMismatch>()),
        );
      }
    });

    test('rejects an unknown security version', () {
      expect(() => FakeProvDevice(securityVersion: 3), throwsArgumentError);
    });
  });

  group('Wi-Fi', () {
    test('scan returns every access point across pages', () async {
      final session = await _open(
        FakeProvDevice(
          accessPoints: [
            for (var i = 0; i < 10; i++)
              FakeAccessPoint(ssid: 'net$i', rssi: -40 - i, channel: i + 1),
            const FakeAccessPoint(
              ssid: 'far',
              rssi: -90,
              authMode: WifiAuthMode.wpa3Psk,
            ),
          ],
        ),
      );
      final networks = await session.wifi.scan();
      expect(networks.map((n) => n.ssid), [
        for (var i = 0; i < 10; i++) 'net$i',
        'far',
      ]);
      expect(networks[2].rssi, -42);
      expect(networks[2].channel, 3);
      expect(networks.last.authMode, WifiAuthMode.wpa3Psk);
    });

    test('right passphrase connects', () async {
      final session = await _open(FakeProvDevice());
      final states = await _join(session);
      expect(states.map((s) => s.runtimeType), [
        WifiApplying,
        WifiConnecting,
        WifiConnected,
      ]);
      final connected = states.last as WifiConnected;
      expect(connected.ip4, '192.0.2.10');
      expect(connected.ssid, 'HomeNetwork');
      expect(connected.authMode, WifiAuthMode.wpa2Psk);
    });

    test('wrong passphrase counts down attempts, then authError', () async {
      final session = await _open(FakeProvDevice());
      final states = await _join(session, passphrase: 'wrong');
      expect(
        states.whereType<WifiAttemptFailed>().map((s) => s.attemptsRemaining),
        [2, 1],
      );
      expect((states.last as WifiFailed).reason, WifiFailureReason.authError);
    });

    test('unknown SSID ends in networkNotFound', () async {
      final session = await _open(FakeProvDevice());
      final states = await _join(session, ssid: 'Nowhere');
      expect(
        (states.last as WifiFailed).reason,
        WifiFailureReason.networkNotFound,
      );
    });

    test('statusPolls delays the result', () async {
      final session = await _open(FakeProvDevice(statusPolls: 1000000));
      final states = await session.wifi
          .provision(
            ssid: 'HomeNetwork',
            passphrase: 'password123',
            pollInterval: _tick,
            timeout: const Duration(milliseconds: 20),
          )
          .toList();
      expect((states.last as WifiFailed).reason, WifiFailureReason.timeout);
    });

    test('apply without a config returns an error status', () async {
      final session = await _open(FakeProvDevice());
      expect(await _rawConfig(session, _applyWifi), _applyWifiRefused);
    });

    test('ctrl reset and reprovision forget the credentials', () async {
      final session = await _open(FakeProvDevice());
      for (final ctrl in [
        session.ctrl.resetWifi,
        session.ctrl.reprovisionWifi,
      ]) {
        expect((await _join(session)).last, isA<WifiConnected>());
        await ctrl();
        expect(await _rawConfig(session, _applyWifi), _applyWifiRefused);
      }
    });
  });

  group('Thread', () {
    FakeProvDevice device() => FakeProvDevice(
      threadNetworks: [_threadNetwork('mesh', -55)],
      threadDataset: _dataset,
    );

    Future<ThreadProvisionState> attach(
      EspSession session,
      List<int> dataset,
    ) => session.thread
        .provision(
          datasetTlvs: Uint8List.fromList(dataset),
          pollInterval: _tick,
        )
        .last;

    test('is only advertised when configured', () async {
      final plain = await _open(FakeProvDevice());
      expect(plain.info.hasCapability('thread_prov'), isFalse);
      expect(() => plain.thread, throwsA(isA<UnsupportedCapability>()));
      final thread = await _open(device());
      expect(thread.info.hasCapability('thread_prov'), isTrue);
      expect(await thread.wifi.scan(), isNotEmpty);
    });

    test('scan returns the visible networks', () async {
      final session = await _open(
        FakeProvDevice(
          threadNetworks: [
            for (var i = 0; i < 6; i++) _threadNetwork('mesh$i', -50 - i),
          ],
        ),
      );
      final networks = await session.thread.scan();
      expect(networks.map((n) => n.networkName), [
        for (var i = 0; i < 6; i++) 'mesh$i',
      ]);
      expect(networks.first.panId, 0x1234);
    });

    test('the accepted dataset attaches', () async {
      final session = await _open(device());
      final state = await attach(session, _dataset) as ThreadAttached;
      expect(state.name, 'mesh');
      expect(state.channel, 15);
    });

    test('any other dataset is invalid', () async {
      final session = await _open(device());
      final state = await attach(session, [9, 9]) as ThreadFailed;
      expect(state.reason, ThreadFailureReason.datasetInvalid);
    });

    test('ctrl reset and reprovision forget the dataset', () async {
      final session = await _open(device());
      for (final ctrl in [
        session.ctrl.resetThread,
        session.ctrl.reprovisionThread,
      ]) {
        expect(await attach(session, _dataset), isA<ThreadAttached>());
        await ctrl();
        expect(await _rawConfig(session, _applyThread), _applyThreadRefused);
      }
    });
  });

  group('custom endpoints', () {
    test('handlers get and return plaintext', () async {
      final seen = <String>[];
      final session = await _open(
        FakeProvDevice(
          customEndpoints: {
            'custom-data': (request) {
              seen.add(utf8.decode(request));
              return utf8.encode('ok');
            },
          },
        ),
      );
      final endpoint = session.custom('custom-data');
      expect(endpoint.isAvailable, isTrue);
      expect(utf8.decode(await endpoint.send(utf8.encode('hi'))), 'ok');
      expect(seen, ['hi']);
      expect(session.custom('other').isAvailable, isFalse);
    });

    test('cannot replace a built-in endpoint', () {
      expect(
        () => FakeProvDevice(customEndpoints: {'prov-config': (r) => r}),
        throwsArgumentError,
      );
    });
  });

  group('faults', () {
    test('dropLink disconnects', () async {
      final device = FakeProvDevice();
      final session = await _open(device);
      final dropped = expectLater(session.onDisconnected, emits(null));
      expect(device.isConnected, isTrue);
      device.dropLink();
      await dropped;
      expect(device.isConnected, isFalse);
      await expectLater(
        session.wifi.scan(),
        throwsA(isA<DeviceDisconnected>()),
      );
    });

    test('dropLink during provisioning ends in deviceDisconnected', () async {
      final device = FakeProvDevice(statusPolls: 1000000);
      final session = await _open(device);
      final states = <WifiProvisionState>[];
      await for (final state in session.wifi.provision(
        ssid: 'HomeNetwork',
        passphrase: 'password123',
        pollInterval: _tick,
      )) {
        states.add(state);
        if (state is WifiConnecting) device.dropLink();
      }
      expect(
        (states.last as WifiFailed).reason,
        WifiFailureReason.deviceDisconnected,
      );
    });

    test('an unresponsive endpoint hangs until the link drops', () async {
      final device = FakeProvDevice();
      final session = await _open(device);
      device.unresponsiveEndpoints.add('prov-scan');
      var done = false;
      final scan = session.wifi.scan().whenComplete(() => done = true);
      final failed = expectLater(scan, throwsA(isA<DeviceDisconnected>()));
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(done, isFalse);
      device.dropLink();
      await failed;
    });

    test('a removed endpoint responds again', () async {
      final device = FakeProvDevice()..unresponsiveEndpoints.add('proto-ver');
      final open = expectLater(
        _open(device),
        throwsA(isA<DeviceDisconnected>()),
      );
      device.dropLink();
      await open;
      final other = FakeProvDevice()..unresponsiveEndpoints.add('prov-scan');
      other.unresponsiveEndpoints.remove('prov-scan');
      expect(await (await _open(other)).wifi.scan(), isNotEmpty);
    });
  });
}
