import 'package:connectivity_plus/connectivity_plus.dart';

/// What kind of network the phone is on, for 「只在 Wi‑Fi 上傳圖片與影片」 (sync_engine.dart).
abstract final class Network {
  static bool _unmetered(List<ConnectivityResult> now) =>
      now.contains(ConnectivityResult.wifi) || now.contains(ConnectivityResult.ethernet);

  /// Whether the phone is on Wi‑Fi (or a cable) now. false when that can't be told: holding an
  /// upload back costs nothing, sending it over mobile data is what the setting is there to stop.
  static Future<bool> onWifi() async {
    try {
      return _unmetered(await Connectivity().checkConnectivity());
    } catch (_) {
      return false;
    }
  }

  /// Fires each time the phone gets onto Wi‑Fi (or a cable).
  static Stream<void> get wifiArrived => Connectivity().onConnectivityChanged.where(_unmetered);
}
