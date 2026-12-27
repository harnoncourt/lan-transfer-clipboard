import 'package:flutter/services.dart';

const _files = MethodChannel('app.local.lan_transfer_clipboard/files');
const _platform = MethodChannel('app.local.lan_transfer_clipboard/platform');

Future<Map<String, String>?> saveToDownloads(String sourcePath, String name) =>
    _files.invokeMapMethod<String, String>('saveToDownloads', {
      'sourcePath': sourcePath,
      'fileName': name,
      'relativePath': 'Download/LAN Transfer',
    });

Future<int> availableBytes(String path) async =>
    await _platform.invokeMethod<int>('availableBytes', path) ?? 0;

Future<String?> getWifiIpv4Address() =>
    _platform.invokeMethod<String>('getWifiIpv4Address');

Future<List<String>?> getBroadcastAddresses() =>
    _platform.invokeListMethod<String>('getBroadcastAddresses');
