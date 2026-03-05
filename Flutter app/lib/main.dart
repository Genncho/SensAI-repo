import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_blue_plus/flutter_blue_plus.dart';
import 'package:permission_handler/permission_handler.dart';

// ✅ Sound
import 'package:audioplayers/audioplayers.dart';

void main() {
  runApp(const MaterialApp(debugShowCheckedModeBanner: false, home: BleHitCounter()));
}

class BleHitCounter extends StatefulWidget {
  const BleHitCounter({super.key});

  @override
  State<BleHitCounter> createState() => _BleHitCounterState();
}

class _BleHitCounterState extends State<BleHitCounter> {
  // 🔢 Change this when you change code so you can see which build is installed
  static const String appVersion = "v1.0.4-sound-fixed";

  // ESP32 info
  static const String targetName = "ESP32_MPU6050_BLE";
  static final Guid serviceUuid = Guid("6e400001-b5a3-f393-e0a9-e50e24dcca9e");
  static final Guid notifyCharUuid = Guid("6e400003-b5a3-f393-e0a9-e50e24dcca9e");

  // UI state
  int counter = 0;
  bool flashGreen = false;

  String adapterStateText = "-";
  String scanStateText = "idle";
  String foundDeviceText = "-";
  String connectionStateText = "-";
  String notifyCharText = "-";
  String notifyEnabledText = "-";
  String lastChunkText = "-";
  String lastLineText = "-";
  String lastDataText = "-";
  String lastErrorText = "-";

  // logs (last 5)
  final List<String> uiLogs = [];

  // BLE state
  BluetoothDevice? device;
  BluetoothCharacteristic? notifyChar;

  StreamSubscription<BluetoothAdapterState>? adapterSub;
  StreamSubscription<bool>? scanningSub;
  StreamSubscription<List<ScanResult>>? scanResultsSub;
  StreamSubscription<BluetoothConnectionState>? connSub;
  StreamSubscription<List<int>>? notifySub;

  final StringBuffer rxBuffer = StringBuffer();
  Timer? flashTimer;

  // ✅ Sound (preloaded) + app-side debounce
  AudioPool? _hitPool;
  int _lastSoundMs = 0;
  static const int _soundDebounceMs = 100; // 0.1s

  @override
  void initState() {
    super.initState();
    _wireAdapterState();
    _log("App started - $appVersion");
    _initSound();
  }

  Future<void> _initSound() async {
    try {
      // ✅ FIX: AssetSource is NOT const in your version, so do NOT use const here
      _hitPool = await AudioPool.create(
        source: AssetSource("sounds/hit.mp3"),
        maxPlayers: 1,
      );
      _log("Sound preloaded: assets/sounds/hit.mp3");
    } catch (e, st) {
      _setError("Sound init failed: $e", st);
    }
  }

  Future<void> _playHitSound() async {
    final pool = _hitPool;
    if (pool == null) return;

    final now = DateTime.now().millisecondsSinceEpoch;
    if (now - _lastSoundMs < _soundDebounceMs) return;
    _lastSoundMs = now;

    try {
      await pool.start();
    } catch (e) {
      _log("Sound play error (ignored): $e");
    }
  }

  @override
  void dispose() {
    flashTimer?.cancel();
    adapterSub?.cancel();
    scanningSub?.cancel();
    scanResultsSub?.cancel();
    connSub?.cancel();
    notifySub?.cancel();
    _disconnect();
    _hitPool?.dispose();
    super.dispose();
  }

  void _log(String msg) {
    debugPrint("[LOG] $msg");
    if (!mounted) return;
    setState(() {
      uiLogs.insert(0, "${DateTime.now().toIso8601String().substring(11, 19)}  $msg");
      if (uiLogs.length > 5) uiLogs.removeLast();
    });
  }

  void _setError(Object e, [StackTrace? st]) {
    debugPrint("[ERROR] $e");
    if (st != null) debugPrint(st.toString());
    _log("ERROR: $e");
    if (!mounted) return;
    setState(() => lastErrorText = e.toString());
  }

  void _wireAdapterState() {
    adapterSub?.cancel();
    adapterSub = FlutterBluePlus.adapterState.listen((s) {
      if (!mounted) return;
      setState(() => adapterStateText = s.toString());
    });

    scanningSub?.cancel();
    scanningSub = FlutterBluePlus.isScanning.listen((isScanning) {
      if (!mounted) return;
      setState(() => scanStateText = isScanning ? "scanning" : "idle");
    });
  }

  Future<bool> _ensureBlePermissions() async {
    _log("Requesting permissions...");

    final statuses = await <Permission>[
      Permission.bluetoothScan,
      Permission.bluetoothConnect,
      Permission.locationWhenInUse, // helps on many phones/ROMs
    ].request();

    final scanOk = statuses[Permission.bluetoothScan]?.isGranted ?? false;
    final connOk = statuses[Permission.bluetoothConnect]?.isGranted ?? false;
    final locOk = statuses[Permission.locationWhenInUse]?.isGranted ?? false;

    _log("Perms: scan=$scanOk connect=$connOk location=$locOk");

    if (!scanOk || !connOk) {
      if (await Permission.bluetoothScan.isPermanentlyDenied ||
          await Permission.bluetoothConnect.isPermanentlyDenied) {
        _log("Permissions permanently denied -> opening app settings");
        await openAppSettings();
      }
      if (!mounted) return false;
      setState(() {
        lastErrorText = "Missing permissions. scan=$scanOk connect=$connOk location=$locOk";
      });
      return false;
    }

    return true;
  }

  Future<void> _scanAndConnect() async {
    try {
      _log("Scan+Connect pressed");

      setState(() {
        lastErrorText = "-";
        foundDeviceText = "-";
        connectionStateText = "-";
        notifyCharText = "-";
        notifyEnabledText = "-";
        lastChunkText = "-";
        lastLineText = "-";
        lastDataText = "-";
      });

      final ok = await _ensureBlePermissions();
      if (!ok) return;

      final state = await FlutterBluePlus.adapterState.first;
      _log("Adapter state=$state");
      if (state != BluetoothAdapterState.on) {
        if (!mounted) return;
        setState(() {
          adapterStateText = state.toString();
          lastErrorText = "Bluetooth is not ON";
        });
        _log("Bluetooth is not ON");
        return;
      }

      await FlutterBluePlus.stopScan();

      // IMPORTANT: subscribe BEFORE starting scan
      scanResultsSub?.cancel();
      scanResultsSub = FlutterBluePlus.scanResults.listen((results) async {
        if (!mounted) return;

        // show how many results you're getting
        setState(() => foundDeviceText = "scan results: ${results.length}");

        for (final r in results) {
          final advName = r.advertisementData.advName;
          final platformName = r.device.platformName;
          final name = advName.isNotEmpty ? advName : platformName;

          final hasService = r.advertisementData.serviceUuids.contains(serviceUuid);
          final isNameMatch = name.trim() == targetName;

          setState(() {
            foundDeviceText = "last seen: '$name' id=${r.device.remoteId} (svc=$hasService)";
          });

          if (hasService || isNameMatch) {
            _log("FOUND target: '$name' id=${r.device.remoteId} svc=$hasService");
            await FlutterBluePlus.stopScan();
            await scanResultsSub?.cancel();

            device = r.device;

            connSub?.cancel();
            connSub = device!.connectionState.listen((cs) {
              if (!mounted) return;
              setState(() => connectionStateText = cs.toString());
              _log("ConnectionState: $cs");
            });

            try {
              _log("Connecting...");
              await device!.connect(timeout: const Duration(seconds: 12));
            } catch (e) {
              // often "already connected"
              _log("connect() threw (ok sometimes): $e");
            }

            await _discoverAndSubscribe();
            return;
          }
        }
      });

      _log("Starting scan (filter by service UUID)...");
      await FlutterBluePlus.startScan(
        timeout: const Duration(seconds: 12),
        withServices: [serviceUuid],
      );
    } catch (e, st) {
      _setError(e, st);
    }
  }

  Future<void> _discoverAndSubscribe() async {
    try {
      if (device == null) return;

      _log("Discovering services...");
      final services = await device!.discoverServices();
      _log("Services discovered: ${services.length}");

      BluetoothCharacteristic? found;
      for (final s in services) {
        if (s.uuid == serviceUuid) {
          for (final c in s.characteristics) {
            if (c.uuid == notifyCharUuid) {
              found = c;
              break;
            }
          }
        }
        if (found != null) break;
      }

      if (found == null) {
        if (!mounted) return;
        setState(() {
          notifyCharText = "NOT found (UUID mismatch?)";
          notifyEnabledText = "-";
        });
        _log("Notify characteristic NOT found (UUID mismatch?)");
        return;
      }

      notifyChar = found;
      if (!mounted) return;
      setState(() => notifyCharText = "found notify char");
      _log("Notify characteristic found");

      _log("Enabling notifications...");
      await notifyChar!.setNotifyValue(true);

      if (!mounted) return;
      setState(() => notifyEnabledText = "enabled");
      _log("Notifications enabled");

      notifySub?.cancel();
      notifySub = notifyChar!.lastValueStream.listen(_onNotifyValue);
      _log("Listening to notify stream");
    } catch (e, st) {
      _setError(e, st);
    }
  }

  void _onNotifyValue(List<int> bytes) {
    final chunk = utf8.decode(bytes, allowMalformed: true);

    if (!mounted) return;
    setState(() {
      lastChunkText = chunk.replaceAll("\n", "\\n").replaceAll("\r", "\\r");
    });

    // buffer chunks until we have whole lines
    rxBuffer.write(chunk);
    final text = rxBuffer.toString();

    final lines = text.split(RegExp(r"\r?\n"));
    final endsWithNewline = text.endsWith("\n") || text.endsWith("\r\n");

    rxBuffer.clear();
    if (!endsWithNewline) {
      rxBuffer.write(lines.removeLast());
    }

    for (final raw in lines) {
      final line = raw.trim();
      if (line.isEmpty) continue;

      if (!mounted) return;
      setState(() => lastLineText = line);
      _log("RX line: $line");

      final upper = line.toUpperCase();

      // ✅ Primary: DATA:<number>  (ESP now sends DATA:linMag,delta)
      final idx = upper.indexOf("DATA:");
      if (idx >= 0) {
        final after = line.substring(idx + "DATA:".length).trim();
        final token = after.split(",").first.trim(); // grab linMag before comma
        final parsed = double.tryParse(token);

        if (mounted) {
          setState(() => lastDataText = parsed?.toString() ?? "parse failed: '$token'");
        }

        _hitDetected();
        continue;
      }

      // ✅ Fallback: any "HIT ..." line
      if (upper.contains("HIT")) {
        if (mounted) setState(() => lastDataText = "-");
        _hitDetected();
        continue;
      }
    }
  }

  void _hitDetected() {
    if (!mounted) return;

    // ✅ play sound on hit (debounced)
    _playHitSound();

    setState(() {
      counter += 1;
      flashGreen = true;
    });
    _log("HIT -> counter=$counter");

    flashTimer?.cancel();
    flashTimer = Timer(const Duration(milliseconds: 250), () {
      if (!mounted) return;
      setState(() => flashGreen = false);
    });
  }

  Future<void> _disconnect() async {
    _log("Disconnect pressed");

    try {
      await notifyChar?.setNotifyValue(false);
    } catch (_) {}

    try {
      await device?.disconnect();
    } catch (_) {}

    if (!mounted) return;
    setState(() {
      device = null;
      notifyChar = null;
      connectionStateText = "disconnected";
      notifyCharText = "-";
      notifyEnabledText = "-";
    });
  }

  @override
  Widget build(BuildContext context) {
    final bg = flashGreen ? Colors.green : Colors.white;

    return Scaffold(
      body: Stack(
        children: [
          AnimatedContainer(
            duration: const Duration(milliseconds: 120),
            color: bg,
            child: SafeArea(
              child: Column(
                children: [
                  const SizedBox(height: 18),
                  Expanded(
                    child: Center(
                      child: Text(
                        "$counter",
                        style: const TextStyle(
                          fontSize: 96,
                          fontWeight: FontWeight.w600,
                          color: Colors.black,
                        ),
                      ),
                    ),
                  ),

                  Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 12),
                    child: Row(
                      children: [
                        Expanded(
                          child: ElevatedButton(
                            onPressed: _scanAndConnect,
                            child: const Text("Scan + Connect"),
                          ),
                        ),
                        const SizedBox(width: 8),
                        Expanded(
                          child: ElevatedButton(
                            onPressed: _disconnect,
                            child: const Text("Disconnect"),
                          ),
                        ),
                        const SizedBox(width: 8),
                        Expanded(
                          child: ElevatedButton(
                            onPressed: () => setState(() => counter = 0),
                            child: const Text("Reset"),
                          ),
                        ),
                      ],
                    ),
                  ),
                  const SizedBox(height: 10),

                  Container(
                    width: double.infinity,
                    padding: const EdgeInsets.all(10),
                    margin: const EdgeInsets.symmetric(horizontal: 12),
                    decoration: BoxDecoration(
                      color: Colors.black.withOpacity(0.06),
                      borderRadius: BorderRadius.circular(10),
                      border: Border.all(color: Colors.black12),
                    ),
                    child: DefaultTextStyle(
                      style: const TextStyle(fontSize: 12, color: Colors.black87),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          const Text("Logs (last 5):", style: TextStyle(fontWeight: FontWeight.w600)),
                          const SizedBox(height: 6),
                          for (final l in uiLogs) Text(l),
                        ],
                      ),
                    ),
                  ),

                  const SizedBox(height: 10),

                  Container(
                    width: double.infinity,
                    padding: const EdgeInsets.all(12),
                    decoration: BoxDecoration(
                      color: Colors.black.withOpacity(0.06),
                      border: const Border(top: BorderSide(color: Colors.black12)),
                    ),
                    child: DefaultTextStyle(
                      style: const TextStyle(fontSize: 12, color: Colors.black87),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text("Adapter: $adapterStateText"),
                          Text("Scan: $scanStateText"),
                          Text("Found: $foundDeviceText"),
                          Text("Connection: $connectionStateText"),
                          Text("Notify char: $notifyCharText"),
                          Text("Notify enabled: $notifyEnabledText"),
                          Text("Last chunk: $lastChunkText"),
                          Text("Last line: $lastLineText"),
                          Text("Last DATA: $lastDataText"),
                          if (lastErrorText != "-") Text("Error: $lastErrorText"),
                        ],
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),

          // Version badge (top-left)
          Positioned(
            top: 8,
            left: 8,
            child: Container(
              padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
              decoration: BoxDecoration(
                color: Colors.black.withOpacity(0.6),
                borderRadius: BorderRadius.circular(4),
              ),
              child: const Text(
                appVersion,
                style: TextStyle(
                  color: Colors.white,
                  fontSize: 12,
                  fontWeight: FontWeight.bold,
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }
}