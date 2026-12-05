import 'dart:convert';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:http/http.dart' as http;

const _channel = MethodChannel('cn.jiashu/update');
const _release = 'https://github.com/nickfox395/jiashu/releases/download/';
typedef Update = ({String version, int code, String url});

Update releaseApk(Map<String, dynamic> release) {
  final tag = release['tag_name'];
  if (release['draft'] != false || release['prerelease'] != false) {
    throw const FormatException();
  }
  final candidates = <Update>[];
  for (final asset in release['assets'] as List) {
    final name = asset['name'] as String;
    final m = RegExp(
      r'^jiashu-(\d+\.\d+\.\d+)-arm64-v8a-(\d+)\.apk$',
    ).firstMatch(name);
    if (m == null || tag != 'v${m[1]}') continue;
    final url = '$_release$tag/$name';
    if (asset['browser_download_url'] != url || asset['state'] != 'uploaded') {
      continue;
    }
    candidates.add((version: m[1]!, code: int.parse(m[2]!), url: url));
  }
  if (candidates.length != 1) throw const FormatException();
  return candidates.single;
}

class OnlineUpdate extends StatefulWidget {
  const OnlineUpdate({super.key});
  @override
  State<OnlineUpdate> createState() => _OnlineUpdateState();
}

class _OnlineUpdateState extends State<OnlineUpdate> {
  bool busy = false;
  String? status;
  Future<void> check() async {
    setState(() {
      busy = true;
      status = '正在检查…';
    });
    final client = http.Client();
    try {
      final installed = (await _channel.invokeMapMethod<String, dynamic>(
        'installed',
      ))!;
      if (installed['arm64'] != true) {
        status = '目前仅提供 ARM64 更新';
        return;
      }
      final response = await client
          .get(
            Uri.parse(
              'https://api.github.com/repos/nickfox395/jiashu/releases/latest',
            ),
            headers: {
              'Accept': 'application/vnd.github+json',
              'User-Agent': 'Jiashu-Android',
            },
          )
          .timeout(const Duration(seconds: 15));
      if (response.statusCode != 200) throw Exception();
      final next = releaseApk(jsonDecode(utf8.decode(response.bodyBytes)));
      if (!mounted) return;
      final code = installed['code'] as int;
      status = '当前 ${installed["name"]} ($code)';
      if (next.code <= code) {
        status = '$status · 暂无新版本';
        return;
      }
      final download = await showDialog<bool>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: Text('更新到 ${next.version} (${next.code})？'),
          content: Text('$status\n下载完成后，打开 APK 并确认覆盖安装。'),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx, false),
              child: const Text('稍后'),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(ctx, true),
              child: const Text('下载更新'),
            ),
          ],
        ),
      );
      if (mounted && download == true) {
        await _channel.invokeMethod('open', next.url);
      }
    } on FormatException {
      status = '发布页没有可确认的 ARM64 安装包';
    } catch (_) {
      status = '更新失败，请检查网络、GitHub 连接和浏览器后重试';
    } finally {
      client.close();
      if (mounted) setState(() => busy = false);
    }
  }

  @override
  Widget build(BuildContext context) => ListTile(
    contentPadding: EdgeInsets.zero,
    leading: const Icon(Icons.system_update),
    title: const Text('检查更新'),
    subtitle: status == null ? null : Text(status!),
    onTap: busy ? null : check,
  );
}
