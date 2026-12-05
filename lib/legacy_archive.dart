import 'package:flutter/material.dart';
import 'data.dart';

class LegacyArchive extends StatelessWidget {
  final Store current;
  final Session session;
  const LegacyArchive(this.current, this.session, {super.key});

  @override
  Widget build(BuildContext context) {
    final old = Store(current.db, session.studentAccount);
    return FutureBuilder<List<Message>>(
      future: old.visibleMessages(),
      builder: (context, snapshot) {
        final rows = snapshot.data
            ?.where(
              (m) =>
                  !m.isUpdate &&
                  (m.status == 'synced' || m.role == session.role),
            )
            .toList();
        if (rows == null || rows.isEmpty) return const SizedBox.shrink();
        return ListTile(
          contentPadding: EdgeInsets.zero,
          title: const Text('旧版共用聊天记录'),
          subtitle: const Text('只读 · 旧草稿和未确认的发送不会自动重发'),
          onTap: () => Navigator.push(
            context,
            MaterialPageRoute<void>(
              builder: (_) => Scaffold(
                appBar: AppBar(title: const Text('旧版记录 · 只读')),
                body: ListView.builder(
                  itemCount: rows.length,
                  itemBuilder: (context, i) {
                    final m = rows[rows.length - 1 - i];
                    return ListTile(
                      title: Text(m.text),
                      subtitle: Text(
                        '${m.role == "dad"
                            ? "爸爸"
                            : m.role == "mom"
                            ? "妈妈"
                            : "孩子"} · ${DateTime.fromMillisecondsSinceEpoch(m.time).toString().split(".").first}${m.status == "synced" ? "" : " · 未确认发送"}',
                      ),
                      onTap: () => Navigator.push(
                        context,
                        MaterialPageRoute<void>(
                          builder: (_) => Scaffold(
                            appBar: AppBar(title: Text(m.text)),
                            body: ListView(
                              children: [
                                SelectableText(m.text),
                                if (m.source == '图片' && m.status != 'synced')
                                  FutureBuilder(
                                    future: old.outgoingImage(m.id),
                                    builder: (_, s) => s.data == null
                                        ? const SizedBox.shrink()
                                        : Image.memory(s.data!),
                                  ),
                                for (var j = 0; j < m.images.length; j++)
                                  FutureBuilder(
                                    future: old.localPage(m, j),
                                    builder: (_, s) => s.data == null
                                        ? Image.network(
                                            m.images[j],
                                            errorBuilder: (_, _, _) =>
                                                const Text('原页面不可用'),
                                          )
                                        : Image.memory(s.data!.bytes),
                                  ),
                              ],
                            ),
                          ),
                        ),
                      ),
                    );
                  },
                ),
              ),
            ),
          ),
        );
      },
    );
  }
}
