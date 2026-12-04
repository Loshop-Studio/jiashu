import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

sealed class PickedAttachment {
  final String title;
  PickedAttachment(this.title);

  static Future<PickedAttachment?> pick() async {
    final result = await const MethodChannel(
      'cn.jiashu/attachment',
    ).invokeMapMethod<String, dynamic>('pick');
    if (result == null) return null;
    final filename = (result['name'] as String).split(RegExp(r'[/\\]')).last;
    if (result['kind'] == 'pdf') {
      return PickedPdf(
        filename.trim().isEmpty ? 'PDF 文档' : filename,
        result['uri'] as String,
      );
    }
    final stem = filename
        .replaceFirst(RegExp(r'\.[^.]+$'), '')
        .replaceAll(RegExp(r'[\x00-\x1f]'), ' ')
        .trim();
    return PickedPhoto(
      stem.isEmpty ? '图片' : String.fromCharCodes(stem.runes.take(60)),
      result['png'] as Uint8List,
    );
  }
}

class PickedPhoto extends PickedAttachment {
  final Uint8List png;
  PickedPhoto(super.title, this.png);
}

class PickedPdf extends PickedAttachment {
  final String uri;
  PickedPdf(super.title, this.uri);
}

class PhotoPreview extends StatefulWidget {
  final PickedPhoto photo;
  const PhotoPreview(this.photo, {super.key});

  @override
  State<PhotoPreview> createState() => _PhotoPreviewState();
}

class _PhotoPreviewState extends State<PhotoPreview> {
  late String title = widget.photo.title;

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(title: const Text('发送图片')),
    body: SafeArea(
      child: Column(
        children: [
          Expanded(
            child: Center(
              child: InteractiveViewer(child: Image.memory(widget.photo.png)),
            ),
          ),
          Padding(
            padding: const EdgeInsets.all(16),
            child: Row(
              children: [
                Expanded(
                  child: TextFormField(
                    initialValue: title,
                    maxLength: 60,
                    inputFormatters: [
                      FilteringTextInputFormatter.deny(RegExp(r'[\x00-\x1f]')),
                    ],
                    decoration: const InputDecoration(labelText: '笔记标题'),
                    onChanged: (value) => setState(() => title = value.trim()),
                  ),
                ),
                const SizedBox(width: 12),
                FilledButton(
                  onPressed: title.isEmpty || title.runes.length > 60
                      ? null
                      : () => Navigator.pop(context, title),
                  child: const Text('发送'),
                ),
              ],
            ),
          ),
        ],
      ),
    ),
  );
}
