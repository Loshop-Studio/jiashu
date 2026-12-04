import 'dart:async';
import 'dart:io';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'api.dart';
import 'data.dart';
import 'pdf_original.dart';
import 'protocol.dart';

class PdfReader extends StatefulWidget {
  final String title;
  final ({Message note, Store store, Session session})? remote;
  final String? pickedUri;
  final Future<void> Function()? onRead;
  PdfReader({
    super.key,
    required Message note,
    required Store store,
    required Session session,
    this.onRead,
  }) : remote = (note: note, store: store, session: session),
       title = note.text,
       pickedUri = null;

  const PdfReader.local({super.key, required this.title, required String uri})
    : pickedUri = uri,
      remote = null,
      onRead = null;

  @override
  State<PdfReader> createState() => _PdfReaderState();
}

class _PdfReaderState extends State<PdfReader> {
  static const channel = MethodChannel('cn.jiashu/pdf');
  Directory? directory;
  File? document;
  SchoolApi? api;
  late Future<void> work;
  String? digest, error, comparison;
  int page = 0, count = 0;
  int requestedPage = 0;
  Uint8List? png;
  bool busy = true, comparing = false, saving = false, read = false;

  @override
  void initState() {
    super.initState();
    work = load(0);
  }

  Future<void> load(int index) async {
    requestedPage = index;
    try {
      if (document == null) {
        final cache = await channel.invokeMethod<String>('cacheDir');
        directory ??= await Directory(cache!).createTemp('jiashu-pdf-');
        if (!mounted) return;
        final file = File('${directory!.path}/original.pdf');
        final remote = widget.remote;
        if (remote == null) {
          await channel.invokeMethod<void>('copyPicked', {
            'uri': widget.pickedUri,
            'path': file.path,
          });
        } else {
          final saved = await Vault.read();
          if (saved == null ||
              saved.account != remote.session.account ||
              saved.loginId != remote.session.loginId) {
            throw const ApiFailure('登录状态已改变，请重新进入聊天');
          }
          if (!mounted) return;
          final client = api = SchoolApi(saved);
          try {
            digest = await downloadPdfOriginal(
              client,
              remote.note,
              await remote.store.setting('folder') ?? '',
              file,
              hidden: await remote.store.hiddenMessages(),
            );
          } finally {
            client.close();
            api = null;
          }
        }
        document = file;
      }
      if (!mounted) return;
      final result = (await channel.invokeMapMethod<String, dynamic>('render', {
        'path': document!.path,
        'index': index,
      }))!;
      if (!mounted) return;
      setState(() {
        png = result['png'] as Uint8List;
        page = index;
        count = result['pages'] as int;
        busy = false;
      });
      if (!read) {
        read = true;
        await widget.onRead?.call();
      }
    } catch (e) {
      if (mounted) {
        setState(() {
          busy = false;
          error = e is PlatformException
              ? e.message ?? '无法读取这份 PDF'
              : e is ApiFailure
              ? e.message
              : widget.remote == null
              ? '无法打开这份本机 PDF，请重新选择文件'
              : '读取 PDF 失败，请检查网络后重试';
        });
      }
    }
  }

  void showPage(int index) {
    if (busy) return;
    setState(() {
      busy = true;
      error = null;
    });
    work = load(index);
  }

  Future<void> compare() async {
    setState(() {
      comparing = true;
      comparison = null;
    });
    try {
      final local = await channel.invokeMethod<String>('pickDigest');
      if (mounted && local != null) {
        setState(() {
          comparison = local == digest
              ? '与所选文件完全一致（SHA-256 相同）'
              : '与所选文件内容不同（SHA-256 不同）';
        });
      }
    } on PlatformException catch (e) {
      if (mounted) setState(() => comparison = e.message ?? '无法读取所选文件');
    } finally {
      if (mounted) setState(() => comparing = false);
    }
  }

  Future<void> saveOriginal() async {
    setState(() => saving = true);
    final title = widget.title.replaceAll(
      RegExp(r'[\\/:*?"<>|\x00-\x1f]'),
      '_',
    );
    try {
      final saved = await channel.invokeMethod<bool>('saveOriginal', {
        'path': '${directory!.path}/original.pdf',
        'name': title.toLowerCase().endsWith('.pdf') ? title : '$title.pdf',
      });
      if (saved == true && mounted) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(const SnackBar(content: Text('已保存 PDF 原件')));
      }
    } on PlatformException catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(SnackBar(content: Text(e.message ?? '保存失败')));
      }
    } finally {
      if (mounted) setState(() => saving = false);
    }
  }

  @override
  void dispose() {
    api?.close();
    unawaited(
      work.whenComplete(() async {
        final temp = directory;
        if (temp != null && await temp.exists()) {
          await temp.delete(recursive: true);
        }
      }),
    );
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(
      title: Text(widget.title),
      actions: [
        if (digest != null)
          IconButton(
            tooltip: '保存 PDF 原件',
            onPressed: saving || comparing ? null : saveOriginal,
            icon: const Icon(Icons.file_download_outlined),
          ),
      ],
    ),
    body: SafeArea(
      child: Column(
        children: [
          Expanded(
            child: Center(
              child: busy
                  ? const CircularProgressIndicator()
                  : error != null
                  ? Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Text(error!, textAlign: TextAlign.center),
                        TextButton(
                          onPressed: () => showPage(requestedPage),
                          child: const Text('重新读取'),
                        ),
                      ],
                    )
                  : InteractiveViewer(
                      key: ValueKey(page),
                      child: Image.memory(png!),
                    ),
            ),
          ),
          if (digest != null) ...[
            if (comparison != null)
              Text(comparison!, textAlign: TextAlign.center),
            TextButton.icon(
              onPressed: comparing || saving ? null : compare,
              icon: const Icon(Icons.compare),
              label: Text(comparing ? '正在核对…' : '与本机 PDF 核对'),
            ),
          ],
          if (widget.remote == null)
            const Padding(
              padding: EdgeInsets.all(8),
              child: Text('本机预览 · PDF 原件发送暂未开放'),
            ),
          if (count > 0)
            Row(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                IconButton(
                  tooltip: '上一页',
                  onPressed: busy || page == 0
                      ? null
                      : () => showPage(page - 1),
                  icon: const Icon(Icons.chevron_left),
                ),
                Text('${page + 1}/$count'),
                IconButton(
                  tooltip: '下一页',
                  onPressed: busy || page + 1 >= count
                      ? null
                      : () => showPage(page + 1),
                  icon: const Icon(Icons.chevron_right),
                ),
              ],
            ),
        ],
      ),
    ),
  );
}
