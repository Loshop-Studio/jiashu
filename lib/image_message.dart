import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'protocol.dart';

sealed class PickedAttachment {
  final String title;
  PickedAttachment(this.title);

  static Future<PickedAttachment?> pick() async {
    final result = await const MethodChannel(
      'cn.jiashu/attachment',
    ).invokeMapMethod<String, dynamic>('pick');
    if (result == null) return null;
    if (result['kind'] == 'pdf') {
      final filename = (result['name'] as String).split(RegExp(r'[/\\]')).last;
      return PickedPdf(
        filename.trim().isEmpty ? 'PDF 文档' : filename,
        result['uri'] as String,
      );
    }
    return PickedPhoto(result['png'] as Uint8List);
  }
}

class PickedPhoto extends PickedAttachment {
  final Uint8List png;
  PickedPhoto(this.png) : super(photoTitle);
}

class PickedPdf extends PickedAttachment {
  final String uri;
  PickedPdf(super.title, this.uri);
}

class PhotoPreview extends StatelessWidget {
  final PickedPhoto photo;
  const PhotoPreview(this.photo, {super.key});

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(title: const Text('发送图片')),
    body: SafeArea(
      child: Column(
        children: [
          Expanded(
            child: Center(
              child: InteractiveViewer(child: Image.memory(photo.png)),
            ),
          ),
          Padding(
            padding: const EdgeInsets.all(16),
            child: FilledButton(
              onPressed: () => Navigator.pop(context, photo.title),
              child: const Text('发送'),
            ),
          ),
        ],
      ),
    ),
  );
}
