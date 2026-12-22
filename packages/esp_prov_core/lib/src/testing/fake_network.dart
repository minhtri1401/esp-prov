import 'dart:convert';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:esp_prov_core/src/crypto/bytes.dart';
import 'package:esp_prov_core/src/errors/prov_exception.dart';
import 'package:esp_prov_core/src/flows/thread_models.dart';
import 'package:esp_prov_core/src/proto/constants.pb.dart' as pb;
import 'package:esp_prov_core/src/proto/network_config.pb.dart' as pb;
import 'package:esp_prov_core/src/proto/network_constants.pb.dart' as pb;
import 'package:esp_prov_core/src/proto/network_ctrl.pb.dart' as pb;
import 'package:esp_prov_core/src/proto/network_scan.pb.dart' as pb;
import 'package:esp_prov_core/src/testing/fake_access_point.dart';

/// Connection attempts that fail with a wrong passphrase before the device
/// gives up.
const _wifiRetries = 2;

/// The `prov-scan`, `prov-config` and `prov-ctrl` side of a fake device.
/// Requests and responses are the decrypted protobuf bytes.
final class FakeNetwork {
  /// Creates the network state of a device that sees [accessPoints] and
  /// [threadNetworks] and attaches with [threadDataset] only.
  new({
    required this.accessPoints,
    required this.threadNetworks,
    required this.threadDataset,
    required this.statusPolls,
  });

  /// Visible Wi-Fi networks.
  final List<FakeAccessPoint> accessPoints;

  /// Visible Thread networks.
  final List<ThreadNetwork> threadNetworks;

  /// The only dataset that attaches.
  final Uint8List? threadDataset;

  /// Status polls answered "in progress" before the result.
  final int statusPolls;

  pb.CmdSetWifiConfig? _wifiConfig;
  pb.CmdSetWifiConfig? _wifiApplied;
  int _wifiPolls = 0;
  int _retries = 0;
  Uint8List? _threadConfig;
  Uint8List? _threadApplied;
  int _threadPolls = 0;

  /// Handles a `prov-scan` request.
  Uint8List scan(Uint8List request) {
    final cmd = pb.NetworkScanPayload.fromBuffer(request);
    pb.NetworkScanPayload reply(pb.NetworkScanMsgType msg) =>
        pb.NetworkScanPayload(msg: msg, status: pb.Status.Success);
    final response = switch (cmd.msg) {
      pb.NetworkScanMsgType.TypeCmdScanWifiStart => reply(
        pb.NetworkScanMsgType.TypeRespScanWifiStart,
      ),
      pb.NetworkScanMsgType.TypeCmdScanThreadStart => reply(
        pb.NetworkScanMsgType.TypeRespScanThreadStart,
      ),
      pb.NetworkScanMsgType.TypeCmdScanWifiStatus =>
        reply(pb.NetworkScanMsgType.TypeRespScanWifiStatus)
          ..respScanWifiStatus = pb.RespScanWifiStatus(
            scanFinished: true,
            resultCount: accessPoints.length,
          ),
      pb.NetworkScanMsgType.TypeCmdScanThreadStatus =>
        reply(pb.NetworkScanMsgType.TypeRespScanThreadStatus)
          ..respScanThreadStatus = pb.RespScanThreadStatus(
            scanFinished: true,
            resultCount: threadNetworks.length,
          ),
      pb.NetworkScanMsgType.TypeCmdScanWifiResult => reply(
        pb.NetworkScanMsgType.TypeRespScanWifiResult,
      )..respScanWifiResult = _wifiPage(cmd.cmdScanWifiResult),
      pb.NetworkScanMsgType.TypeCmdScanThreadResult => reply(
        pb.NetworkScanMsgType.TypeRespScanThreadResult,
      )..respScanThreadResult = _threadPage(cmd.cmdScanThreadResult),
      _ => throw TransportException('Unexpected scan command ${cmd.msg.name}'),
    };
    return response.writeToBuffer();
  }

  pb.RespScanWifiResult _wifiPage(pb.CmdScanWifiResult page) {
    final end = math.min(page.startIndex + page.count, accessPoints.length);
    return pb.RespScanWifiResult(
      entries: [for (var i = page.startIndex; i < end; i++) _wifiEntry(i)],
    );
  }

  pb.RespScanThreadResult _threadPage(pb.CmdScanThreadResult page) {
    final end = math.min(page.startIndex + page.count, threadNetworks.length);
    return pb.RespScanThreadResult(
      entries: [
        for (final n in threadNetworks.sublist(page.startIndex, end))
          pb.ThreadScanResult(
            panId: n.panId,
            channel: n.channel,
            rssi: n.rssi,
            lqi: n.lqi,
            extAddr: n.extAddr,
            networkName: n.networkName,
            extPanId: n.extPanId,
          ),
      ],
    );
  }

  pb.WiFiScanResult _wifiEntry(int index) {
    final ap = accessPoints[index];
    return pb.WiFiScanResult(
      ssid: utf8.encode(ap.ssid),
      channel: ap.channel,
      rssi: ap.rssi,
      // Locally administered address, unique per entry.
      bssid: _bssid(index),
      auth: pb.WifiAuthMode.valueOf(ap.authMode.index),
    );
  }

  List<int> _bssid(int index) => [2, 0, 0, 0, index >> 8, index & 0xff];

  /// Handles a `prov-config` request.
  Uint8List config(Uint8List request) {
    final cmd = pb.NetworkConfigPayload.fromBuffer(request);
    final response = switch (cmd.msg) {
      pb.NetworkConfigMsgType.TypeCmdSetWifiConfig => _setWifi(
        cmd.cmdSetWifiConfig,
      ),
      pb.NetworkConfigMsgType.TypeCmdApplyWifiConfig => _applyWifi(),
      pb.NetworkConfigMsgType.TypeCmdGetWifiStatus => pb.NetworkConfigPayload(
        msg: pb.NetworkConfigMsgType.TypeRespGetWifiStatus,
        respGetWifiStatus: _wifiStatus(),
      ),
      pb.NetworkConfigMsgType.TypeCmdSetThreadConfig => _setThread(
        cmd.cmdSetThreadConfig,
      ),
      pb.NetworkConfigMsgType.TypeCmdApplyThreadConfig => _applyThread(),
      pb.NetworkConfigMsgType.TypeCmdGetThreadStatus => pb.NetworkConfigPayload(
        msg: pb.NetworkConfigMsgType.TypeRespGetThreadStatus,
        respGetThreadStatus: _threadStatus(),
      ),
      _ => throw TransportException(
        'Unexpected config command ${cmd.msg.name}',
      ),
    };
    return response.writeToBuffer();
  }

  pb.NetworkConfigPayload _setWifi(pb.CmdSetWifiConfig config) {
    _wifiConfig = config;
    return pb.NetworkConfigPayload(
      msg: pb.NetworkConfigMsgType.TypeRespSetWifiConfig,
      respSetWifiConfig: pb.RespSetWifiConfig(status: pb.Status.Success),
    );
  }

  pb.NetworkConfigPayload _applyWifi() {
    final config = _wifiConfig;
    if (config != null) {
      _wifiApplied = config;
      _wifiPolls = 0;
      _retries = _wifiRetries;
    }
    return pb.NetworkConfigPayload(
      msg: pb.NetworkConfigMsgType.TypeRespApplyWifiConfig,
      respApplyWifiConfig: pb.RespApplyWifiConfig(
        status: config == null ? pb.Status.InternalError : pb.Status.Success,
      ),
    );
  }

  // Connected and AuthError are the zero values on the wire, so every reply
  // sets its state explicitly.
  pb.RespGetWifiStatus _wifiStatus() {
    pb.RespGetWifiStatus state(pb.WifiStationState value) =>
        pb.RespGetWifiStatus(status: pb.Status.Success, wifiStaState: value);
    pb.RespGetWifiStatus failed(pb.WifiConnectFailedReason reason) =>
        state(pb.WifiStationState.ConnectionFailed)..wifiFailReason = reason;

    final config = _wifiApplied;
    if (config == null) return state(pb.WifiStationState.Disconnected);
    if (_wifiPolls < statusPolls) {
      _wifiPolls++;
      return state(pb.WifiStationState.Connecting);
    }
    var found = false;
    for (var i = 0; i < accessPoints.length; i++) {
      final ap = accessPoints[i];
      if (!constantTimeEquals(utf8.encode(ap.ssid), config.ssid)) continue;
      found = true;
      if (!constantTimeEquals(utf8.encode(ap.passphrase), config.passphrase)) {
        continue;
      }
      return state(pb.WifiStationState.Connected)
        ..wifiConnected = pb.WifiConnectedState(
          // TEST-NET-1, reserved for documentation (RFC 5737).
          ip4Addr: '192.0.2.10',
          authMode: pb.WifiAuthMode.valueOf(ap.authMode.index),
          ssid: config.ssid,
          bssid: _bssid(i),
          channel: ap.channel,
        );
    }
    if (!found) return failed(pb.WifiConnectFailedReason.WifiNetworkNotFound);
    if (_retries > 0) {
      return state(pb.WifiStationState.Connecting)
        ..attemptFailed = pb.WifiAttemptFailed(attemptsRemaining: _retries--);
    }
    return failed(pb.WifiConnectFailedReason.AuthError);
  }

  pb.NetworkConfigPayload _setThread(pb.CmdSetThreadConfig config) {
    _threadConfig = Uint8List.fromList(config.dataset);
    return pb.NetworkConfigPayload(
      msg: pb.NetworkConfigMsgType.TypeRespSetThreadConfig,
      respSetThreadConfig: pb.RespSetThreadConfig(status: pb.Status.Success),
    );
  }

  pb.NetworkConfigPayload _applyThread() {
    final config = _threadConfig;
    if (config != null) {
      _threadApplied = config;
      _threadPolls = 0;
    }
    return pb.NetworkConfigPayload(
      msg: pb.NetworkConfigMsgType.TypeRespApplyThreadConfig,
      respApplyThreadConfig: pb.RespApplyThreadConfig(
        status: config == null ? pb.Status.InternalError : pb.Status.Success,
      ),
    );
  }

  // Attached and DatasetInvalid are the zero values on the wire.
  pb.RespGetThreadStatus _threadStatus() {
    pb.RespGetThreadStatus state(pb.ThreadNetworkState value) =>
        pb.RespGetThreadStatus(status: pb.Status.Success, threadState: value);

    final applied = _threadApplied;
    if (applied == null) return state(pb.ThreadNetworkState.Dettached);
    if (_threadPolls < statusPolls) {
      _threadPolls++;
      return state(pb.ThreadNetworkState.Attaching);
    }
    final accepted = threadDataset;
    if (accepted == null || !constantTimeEquals(accepted, applied)) {
      return state(pb.ThreadNetworkState.AttachingFailed)
        ..threadFailReason = pb.ThreadAttachFailedReason.DatasetInvalid;
    }
    final joined = threadNetworks.firstOrNull;
    return state(pb.ThreadNetworkState.Attached)
      ..threadAttached = pb.ThreadAttachState(
        panId: joined?.panId ?? 0x1234,
        extPanId: joined?.extPanId ?? List.filled(8, 1),
        channel: joined?.channel ?? 15,
        name: joined?.networkName ?? 'FakeThread',
      );
  }

  /// Handles a `prov-ctrl` request.
  Uint8List ctrl(Uint8List request) {
    final cmd = pb.NetworkCtrlPayload.fromBuffer(request);
    pb.NetworkCtrlPayload resetWifi(pb.NetworkCtrlPayload done) {
      _wifiConfig = null;
      _wifiApplied = null;
      return done;
    }

    pb.NetworkCtrlPayload resetThread(pb.NetworkCtrlPayload done) {
      _threadConfig = null;
      _threadApplied = null;
      return done;
    }

    pb.NetworkCtrlPayload reply(pb.NetworkCtrlMsgType msg) =>
        pb.NetworkCtrlPayload(msg: msg, status: pb.Status.Success);

    final response = switch (cmd.msg) {
      pb.NetworkCtrlMsgType.TypeCmdCtrlWifiReset => resetWifi(
        reply(pb.NetworkCtrlMsgType.TypeRespCtrlWifiReset)
          ..respCtrlWifiReset = pb.RespCtrlWifiReset(),
      ),
      pb.NetworkCtrlMsgType.TypeCmdCtrlWifiReprov => resetWifi(
        reply(pb.NetworkCtrlMsgType.TypeRespCtrlWifiReprov)
          ..respCtrlWifiReprov = pb.RespCtrlWifiReprov(),
      ),
      pb.NetworkCtrlMsgType.TypeCmdCtrlThreadReset => resetThread(
        reply(pb.NetworkCtrlMsgType.TypeRespCtrlThreadReset)
          ..respCtrlThreadReset = pb.RespCtrlThreadReset(),
      ),
      pb.NetworkCtrlMsgType.TypeCmdCtrlThreadReprov => resetThread(
        reply(pb.NetworkCtrlMsgType.TypeRespCtrlThreadReprov)
          ..respCtrlThreadReprov = pb.RespCtrlThreadReprov(),
      ),
      _ => throw TransportException('Unexpected ctrl command ${cmd.msg.name}'),
    };
    return response.writeToBuffer();
  }
}
