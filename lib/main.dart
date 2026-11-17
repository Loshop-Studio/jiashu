import 'dart:async';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_background_service/flutter_background_service.dart';
import 'alerts.dart';
import 'api.dart';
import 'data.dart';
import 'protocol.dart';
import 'sync.dart';

const ink = Color(0xFF203E38),
    paper = Color(0xFFF7F4ED),
    muted = Color(0xFF758078);

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  await Alerts.init();
  await configureBackground();
  Session? session;
  try {
    session = await Vault.read();
  } catch (_) {
    await Vault.clear();
  }
  runApp(JiashuApp(initial: session));
}

class JiashuApp extends StatefulWidget {
  final Session? initial;
  const JiashuApp({super.key, this.initial});
  @override
  State<JiashuApp> createState() => _JiashuAppState();
}

class _JiashuAppState extends State<JiashuApp> {
  late Session? session = widget.initial;
  @override
  Widget build(BuildContext context) => MaterialApp(
    title: '家书',
    debugShowCheckedModeBanner: false,
    theme: ThemeData(
      useMaterial3: true,
      colorScheme: ColorScheme.fromSeed(seedColor: ink, surface: paper),
      scaffoldBackgroundColor: paper,
      fontFamilyFallback: const ['Noto Sans CJK SC', 'sans-serif'],
      appBarTheme: const AppBarTheme(
        backgroundColor: paper,
        foregroundColor: ink,
        centerTitle: false,
      ),
      inputDecorationTheme: InputDecorationTheme(
        filled: true,
        fillColor: Colors.white,
        border: OutlineInputBorder(
          borderRadius: BorderRadius.circular(16),
          borderSide: BorderSide.none,
        ),
      ),
      filledButtonTheme: FilledButtonThemeData(
        style: FilledButton.styleFrom(
          minimumSize: const Size(0, 52),
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(16),
          ),
        ),
      ),
    ),
    home: session == null
        ? LoginPage(onLogin: (s) => setState(() => session = s))
        : ChatPage(
            key: ValueKey(session!.account),
            session: session!,
            onLogout: () => setState(() => session = null),
          ),
  );
}

class LoginPage extends StatefulWidget {
  final ValueChanged<Session> onLogin;
  const LoginPage({super.key, required this.onLogin});
  @override
  State<LoginPage> createState() => _LoginPageState();
}

class _LoginPageState extends State<LoginPage> {
  final school = TextEditingController(),
      username = TextEditingController(),
      password = TextEditingController();
  String role = 'dad', error = '';
  bool allowHttp = false, busy = false, obscure = true;
  @override
  void dispose() {
    school.dispose();
    username.dispose();
    password.dispose();
    super.dispose();
  }

  Future<void> login() async {
    if (busy) return;
    if (username.text.trim().isEmpty || password.text.isEmpty) {
      setState(() => error = '请填写学生账号和密码');
      return;
    }
    setState(() {
      busy = true;
      error = '';
    });
    try {
      final s = await SchoolApi.login(
        school.text.trim().toLowerCase(),
        username.text.trim(),
        password.text,
        role,
        allowHttp,
      );
      await Vault.save(s, password: password.text, allowHttp: allowHttp);
      await Alerts.plugin.cancel(101);
      password.clear();
      if (mounted) widget.onLogin(s);
    } catch (e) {
      if (mounted) setState(() => error = safeError(e));
    } finally {
      if (mounted) setState(() => busy = false);
    }
  }

  @override
  Widget build(BuildContext context) => Scaffold(
    body: SafeArea(
      child: Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 460),
          child: SingleChildScrollView(
            padding: const EdgeInsets.symmetric(horizontal: 28, vertical: 30),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Container(
                  width: 64,
                  height: 64,
                  decoration: BoxDecoration(
                    color: ink,
                    borderRadius: BorderRadius.circular(22),
                  ),
                  child: const Icon(
                    Icons.mark_email_unread_outlined,
                    color: paper,
                    size: 32,
                  ),
                ),
                const SizedBox(height: 24),
                const Text(
                  '家书',
                  style: TextStyle(
                    fontSize: 40,
                    fontWeight: FontWeight.w700,
                    color: ink,
                    letterSpacing: 6,
                  ),
                ),
                const SizedBox(height: 8),
                const Text(
                  '把日常，说给彼此听。',
                  style: TextStyle(fontSize: 18, color: muted),
                ),
                const SizedBox(height: 30),
                const Text(
                  '这封家书，来自',
                  style: TextStyle(color: ink, fontWeight: FontWeight.w600),
                ),
                const SizedBox(height: 12),
                SegmentedButton<String>(
                  segments: const [
                    ButtonSegment(
                      value: 'dad',
                      label: Text('爸爸'),
                      icon: Icon(Icons.person_outline),
                    ),
                    ButtonSegment(
                      value: 'mom',
                      label: Text('妈妈'),
                      icon: Icon(Icons.favorite_border),
                    ),
                  ],
                  selected: {role},
                  onSelectionChanged: busy
                      ? null
                      : (v) => setState(() => role = v.first),
                ),
                const SizedBox(height: 22),
                TextField(
                  controller: school,
                  enabled: !busy,
                  autocorrect: false,
                  decoration: const InputDecoration(
                    labelText: '学校代码',
                    hintText: '例如 sxz',
                    prefixIcon: Icon(Icons.school_outlined),
                  ),
                ),
                const SizedBox(height: 14),
                TextField(
                  controller: username,
                  enabled: !busy,
                  autocorrect: false,
                  decoration: const InputDecoration(
                    labelText: '学生账号',
                    prefixIcon: Icon(Icons.account_circle_outlined),
                  ),
                ),
                const SizedBox(height: 14),
                TextField(
                  controller: password,
                  enabled: !busy,
                  obscureText: obscure,
                  autocorrect: false,
                  enableSuggestions: false,
                  onSubmitted: (_) => login(),
                  decoration: InputDecoration(
                    labelText: '学生密码',
                    prefixIcon: const Icon(Icons.lock_outline),
                    suffixIcon: IconButton(
                      onPressed: () => setState(() => obscure = !obscure),
                      icon: Icon(
                        obscure
                            ? Icons.visibility_outlined
                            : Icons.visibility_off_outlined,
                      ),
                    ),
                  ),
                ),
                const SizedBox(height: 12),
                CheckboxListTile(
                  contentPadding: EdgeInsets.zero,
                  controlAffinity: ListTileControlAffinity.leading,
                  value: allowHttp,
                  onChanged: busy
                      ? null
                      : (v) => setState(() => allowHttp = v ?? false),
                  title: const Text(
                    '学校只提供 HTTP 时，允许明文连接',
                    style: TextStyle(fontSize: 13),
                  ),
                  subtitle: const Text(
                    '密码和消息可能被网络中间方读取。本机密码加密保存，用于自动登录。',
                    style: TextStyle(fontSize: 12),
                  ),
                ),
                if (error.isNotEmpty)
                  Padding(
                    padding: const EdgeInsets.only(bottom: 12),
                    child: Text(
                      error,
                      style: const TextStyle(color: Colors.red),
                    ),
                  ),
                SizedBox(
                  width: double.infinity,
                  child: FilledButton(
                    onPressed: busy ? null : login,
                    child: busy
                        ? const SizedBox(
                            width: 22,
                            height: 22,
                            child: CircularProgressIndicator(strokeWidth: 2),
                          )
                        : const Text('打开家书'),
                  ),
                ),
                const SizedBox(height: 20),
                const Text(
                  '使用孩子的学生账号。爸爸 / 妈妈是消息署名，并非学校账号角色。家书是独立客户端。',
                  style: TextStyle(fontSize: 12, color: muted, height: 1.6),
                ),
              ],
            ),
          ),
        ),
      ),
    ),
  );
}

class ChatPage extends StatefulWidget {
  final Session session;
  final VoidCallback onLogout;
  const ChatPage({super.key, required this.session, required this.onLogout});
  @override
  State<ChatPage> createState() => _ChatPageState();
}

class _ChatPageState extends State<ChatPage> with WidgetsBindingObserver {
  Store? store;
  final composer = TextEditingController(), scroll = ScrollController();
  Timer? timer;
  StreamSubscription? backgroundEvents;
  List<Message> messages = [];
  String notesStatus = '正在连接云笔记…', columnsStatus = '在线专栏待检查', lastSync = '尚未同步';
  bool syncing = false,
      foreground = true,
      background = false,
      notified = false,
      active = true;
  int unread = 0;
  Session get session => widget.session;
  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    init();
  }

  Future<void> init() async {
    store = await Store.open(session.account);
    await refresh();
    background = await store!.setting('background') == '1';
    if (background) await FlutterBackgroundService().startService();
    backgroundEvents = FlutterBackgroundService().on('updated').listen((
      event,
    ) async {
      if (event?['account'] != session.account || !mounted || !active) return;
      final count = (event?['incoming'] as int?) ?? 0;
      await refresh();
      if (count > 0 && foreground) announce(count);
    });
    await sync(checkColumns: true);
    timer = Timer.periodic(const Duration(seconds: 30), (_) async {
      if (!foreground || !active) return;
      final next = int.tryParse(await store!.setting('nextSync') ?? '0') ?? 0;
      if (next <= DateTime.now().millisecondsSinceEpoch) await sync();
      await refresh();
    });
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    foreground = state == AppLifecycleState.resumed;
    if (foreground && active) {
      refresh();
      sync();
    }
  }

  @override
  void dispose() {
    active = false;
    timer?.cancel();
    backgroundEvents?.cancel();
    WidgetsBinding.instance.removeObserver(this);
    composer.dispose();
    scroll.dispose();
    super.dispose();
  }

  Future<void> refresh() async {
    if (store == null) return;
    final list = await store!.messages();
    final ns = await store!.setting('notesStatus'),
        cs = await store!.setting('columnsStatus'),
        ls = await store!.setting('lastSync');
    if (!mounted || !active) return;
    setState(() {
      messages = list;
      unread = list.where((m) => m.unread).length;
      notesStatus = ns ?? notesStatus;
      columnsStatus = cs ?? columnsStatus;
      lastSync = ls == null
          ? '尚未同步'
          : timeLabel(DateTime.parse(ls).millisecondsSinceEpoch);
    });
  }

  Future<void> sync({bool checkColumns = false}) async {
    if (store == null || syncing || !active) return;
    setState(() => syncing = true);
    try {
      final result = await SyncEngine(
        session,
        store!,
        isActive: () => active,
      ).run(checkColumns: checkColumns);
      if (!active) return;
      await Alerts.authentication(session, store!, result);
      await refresh();
      if (result.incoming > 0) {
        await Alerts.incoming(result.incoming);
        if (foreground) announce(result.incoming);
      }
    } finally {
      if (mounted && active) setState(() => syncing = false);
    }
  }

  void announce(int count) {
    if (!mounted) return;
    setState(() => notified = true);
    HapticFeedback.mediumImpact();
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text('孩子发来了 $count 条新家书'),
        duration: const Duration(seconds: 6),
      ),
    );
  }

  Future<void> send() async {
    if (store == null || composer.text.trim().isEmpty) return;
    try {
      await SyncEngine(session, store!).enqueue(composer.text.trim());
      composer.clear();
      await refresh();
      scrollBottom();
      await sync();
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(SnackBar(content: Text(safeError(e))));
      }
    }
  }

  void scrollBottom() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (scroll.hasClients) {
        scroll.animateTo(
          scroll.position.maxScrollExtent,
          duration: const Duration(milliseconds: 250),
          curve: Curves.easeOut,
        );
      }
    });
  }

  Future<void> markRead() async {
    await store?.markRead();
    await Alerts.plugin.cancel(100);
    await refresh();
    if (mounted) setState(() => notified = false);
    scrollBottom();
  }

  Future<void> toggleBackground(bool value) async {
    if (store == null) return;
    if (value && !await Alerts.permission()) {
      if (mounted) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(const SnackBar(content: Text('系统通知未获允许，请在手机设置中允许家书通知')));
      }
      return;
    }
    await store!.set('background', value ? '1' : '0');
    if (value) {
      await FlutterBackgroundService().startService();
    } else {
      FlutterBackgroundService().invoke('stop');
    }
    if (mounted) setState(() => background = value);
  }

  Future<void> logout() async {
    active = false;
    timer?.cancel();
    await store?.set('background', '0');
    FlutterBackgroundService().invoke('stop');
    await Vault.clear();
    await Alerts.plugin.cancel(100);
    await Alerts.plugin.cancel(101);
    if (mounted) widget.onLogout();
  }

  void settings() => showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    showDragHandle: true,
    builder: (context) => StatefulBuilder(
      builder: (context, update) => SafeArea(
        child: SingleChildScrollView(
          padding: const EdgeInsets.fromLTRB(24, 4, 24, 24),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: MainAxisSize.min,
            children: [
              const Text(
                '家书设置',
                style: TextStyle(
                  fontSize: 24,
                  fontWeight: FontWeight.bold,
                  color: ink,
                ),
              ),
              const SizedBox(height: 10),
              Text(
                '${session.username} · ${session.school} · ${session.roleName}',
                style: const TextStyle(color: muted),
              ),
              const Padding(
                padding: EdgeInsets.only(top: 10),
                child: Text(
                  '密码加密保存在本机，用于登录过期后自动恢复。退出登录会清除保存的密码。旧版升级后请先重新登录一次。',
                  style: TextStyle(fontSize: 12, color: muted, height: 1.6),
                ),
              ),
              SwitchListTile(
                contentPadding: EdgeInsets.zero,
                title: const Text('后台接收与新消息提醒'),
                subtitle: const Text('通知栏持续显示接收状态，约每分钟检查'),
                value: background,
                onChanged: (v) async {
                  await toggleBackground(v);
                  update(() {});
                },
              ),
              const Text(
                '打开聊天时约每 30 秒检查；失败会延长间隔。孩子需要在云笔记保存并同步。手机限制后台、断网或强行停止应用时，不能保证及时提醒。',
                style: TextStyle(fontSize: 12, color: muted, height: 1.6),
              ),
              const Divider(height: 32),
              const Text(
                '两条通路',
                style: TextStyle(fontWeight: FontWeight.bold, fontSize: 17),
              ),
              ListTile(
                contentPadding: EdgeInsets.zero,
                leading: const Icon(Icons.cloud_outlined),
                title: const Text('中育云笔记'),
                subtitle: Text(notesStatus),
              ),
              ListTile(
                contentPadding: EdgeInsets.zero,
                leading: const Icon(Icons.article_outlined),
                title: const Text('在线专栏 · 待接通'),
                subtitle: Text('$columnsStatus\n尚未验证私有页面与回信格式，此版本不向专栏发送消息。'),
              ),
              OutlinedButton.icon(
                onPressed: syncing
                    ? null
                    : () async {
                        await sync(checkColumns: true);
                        update(() {});
                      },
                icon: const Icon(Icons.refresh),
                label: const Text('重新检查通路'),
              ),
              const Divider(height: 32),
              const Text(
                '孩子怎么回复？',
                style: TextStyle(fontSize: 17, fontWeight: FontWeight.bold),
              ),
              const SizedBox(height: 10),
              const Text(
                '1. 打开中育云笔记，刷新 / 同步。\n2. 进入根目录里的「家书」。\n3. 打开爸爸 / 妈妈的笔记阅读正文，末尾编号可忽略。\n4. 回复短文字：新建文件夹，把回复写在名称里。\n5. 回复手写或长内容：在「家书」内新建笔记，保存并同步。家书会显示其页面图片。\n\n请在「家书」第一层新建回信，不要直接改写家长的笔记。旧版本的目录短笺仍可读取。',
                style: TextStyle(height: 1.7, color: ink),
              ),
              const SizedBox(height: 16),
              const Text(
                '状态“服务器已保存”不代表孩子已看见。两个通路共用学校账号；账号整体被限制时，两者都可能不可用。',
                style: TextStyle(fontSize: 12, color: muted, height: 1.6),
              ),
              const SizedBox(height: 16),
              TextButton.icon(
                onPressed: () {
                  Navigator.pop(context);
                  logout();
                },
                icon: const Icon(Icons.logout),
                label: const Text('退出登录（本机聊天记录保留）'),
              ),
            ],
          ),
        ),
      ),
    ),
  );
  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(
      title: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const Text(
            '家书',
            style: TextStyle(fontWeight: FontWeight.w700, letterSpacing: 3),
          ),
          Text(
            '与孩子的日常 · ${session.roleName}',
            style: const TextStyle(fontSize: 12, color: muted),
          ),
        ],
      ),
      actions: [
        IconButton(
          tooltip: '同步',
          onPressed: syncing ? null : () => sync(),
          icon: syncing
              ? const SizedBox(
                  width: 20,
                  height: 20,
                  child: CircularProgressIndicator(strokeWidth: 2),
                )
              : const Icon(Icons.sync),
        ),
        IconButton(
          tooltip: '设置与孩子回复说明',
          onPressed: settings,
          icon: const Icon(Icons.tune),
        ),
      ],
    ),
    body: SafeArea(
      child: Column(
        children: [
          InkWell(
            onTap: settings,
            child: Container(
              width: double.infinity,
              padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 10),
              color: const Color(0xFFEAEDE5),
              child: Row(
                children: [
                  const Icon(Icons.cloud_outlined, size: 16, color: ink),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      '$notesStatus\n最后成功同步 $lastSync',
                      style: const TextStyle(
                        fontSize: 11,
                        color: ink,
                        height: 1.6,
                      ),
                    ),
                  ),
                  const Icon(Icons.chevron_right, size: 18),
                ],
              ),
            ),
          ),
          if (unread > 0 || notified)
            Material(
              color: const Color(0xFFE2ECDC),
              child: ListTile(
                dense: true,
                leading: const Icon(Icons.mark_email_unread, color: ink),
                title: Text(
                  '$unread 条未读家书',
                  style: const TextStyle(fontWeight: FontWeight.bold),
                ),
                trailing: TextButton(
                  onPressed: markRead,
                  child: const Text('查看并已读'),
                ),
              ),
            ),
          Expanded(
            child: messages.isEmpty
                ? Center(
                    child: Padding(
                      padding: const EdgeInsets.all(32),
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          const Icon(
                            Icons.mail_outline,
                            size: 68,
                            color: muted,
                          ),
                          const SizedBox(height: 20),
                          const Text(
                            '第一封家书，从一句问候开始',
                            textAlign: TextAlign.center,
                            style: TextStyle(
                              fontSize: 20,
                              color: ink,
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                          const SizedBox(height: 12),
                          const Text(
                            '消息会以笔记出现在孩子的云笔记「家书」目录。\n点击右上角设置，查看孩子的回复方式。',
                            textAlign: TextAlign.center,
                            style: TextStyle(color: muted, height: 1.7),
                          ),
                          const SizedBox(height: 16),
                          TextButton(
                            onPressed: settings,
                            child: const Text('查看通路与使用说明'),
                          ),
                        ],
                      ),
                    ),
                  )
                : ListView.builder(
                    controller: scroll,
                    padding: const EdgeInsets.fromLTRB(18, 20, 18, 18),
                    itemCount: messages.length,
                    itemBuilder: (context, i) => bubble(messages[i]),
                  ),
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(18, 8, 18, 4),
            child: Row(
              children: [
                Expanded(
                  child: TextField(
                    controller: composer,
                    minLines: 1,
                    maxLines: 3,
                    maxLength: 60,
                    inputFormatters: [
                      FilteringTextInputFormatter.deny(RegExp(r'[\r\n]')),
                    ],
                    decoration: const InputDecoration(
                      hintText: '写一句想对孩子说的话…',
                      counterText: '',
                    ),
                  ),
                ),
                const SizedBox(width: 10),
                FilledButton(
                  onPressed: store == null ? null : send,
                  style: FilledButton.styleFrom(
                    minimumSize: const Size(52, 52),
                    padding: const EdgeInsets.all(14),
                  ),
                  child: const Icon(Icons.arrow_upward),
                ),
              ],
            ),
          ),
          const Padding(
            padding: EdgeInsets.only(bottom: 9),
            child: Text(
              '云笔记正文发送 · 每条最多 60 字 · 在线专栏待接通',
              style: TextStyle(fontSize: 10, color: muted),
            ),
          ),
        ],
      ),
    ),
  );
  Widget bubble(Message m) {
    final mine = m.role == session.role, child = m.role == 'child';
    final name = child
        ? '孩子'
        : m.role == 'dad'
        ? '爸爸'
        : '妈妈';
    final label = m.status == 'queued'
        ? '等待发送'
        : m.status == 'uncertain'
        ? '结果待核对 · 会自动重试'
        : m.status == 'conflict'
        ? '远端消息已改动 · 已停止重发'
        : '服务器已保存';
    return Align(
      alignment: mine ? Alignment.centerRight : Alignment.centerLeft,
      child: Container(
        constraints: BoxConstraints(
          maxWidth: MediaQuery.sizeOf(context).width * .8,
        ),
        margin: const EdgeInsets.only(bottom: 20),
        child: Column(
          crossAxisAlignment: mine
              ? CrossAxisAlignment.end
              : CrossAxisAlignment.start,
          children: [
            Padding(
              padding: const EdgeInsets.only(bottom: 6, left: 4, right: 4),
              child: Text(
                '$name  ·  ${timeLabel(m.time)}${m.unread ? '  ●' : ''}',
                style: const TextStyle(color: muted, fontSize: 11),
              ),
            ),
            Container(
              padding: const EdgeInsets.all(16),
              decoration: BoxDecoration(
                color: mine ? ink : Colors.white,
                borderRadius: BorderRadius.circular(18),
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  SelectableText(
                    m.text,
                    style: TextStyle(
                      fontSize: 16,
                      color: mine ? Colors.white : ink,
                      height: 1.6,
                    ),
                  ),
                  for (final image in m.images)
                    Padding(
                      padding: const EdgeInsets.only(top: 10),
                      child: InkWell(
                        onTap: () => Navigator.of(context).push(
                          MaterialPageRoute(
                            builder: (_) => Scaffold(
                              appBar: AppBar(title: const Text('孩子的笔记')),
                              body: Center(
                                child: InteractiveViewer(
                                  minScale: .5,
                                  maxScale: 5,
                                  child: Image.network(
                                    image,
                                    errorBuilder: (_, _, _) =>
                                        const Text('图片加载失败，请检查网络'),
                                  ),
                                ),
                              ),
                            ),
                          ),
                        ),
                        child: Image.network(
                          image,
                          cacheWidth: 800,
                          loadingBuilder: (context, child, loading) =>
                              loading == null
                              ? child
                              : const Padding(
                                  padding: EdgeInsets.all(20),
                                  child: LinearProgressIndicator(),
                                ),
                          errorBuilder: (_, _, _) => const Text('页面图片加载失败'),
                        ),
                      ),
                    ),
                ],
              ),
            ),
            Padding(
              padding: const EdgeInsets.only(top: 5, right: 4, left: 4),
              child: Text(
                '${m.source} · $label',
                style: TextStyle(
                  fontSize: 10,
                  color: m.status == 'synced' ? muted : Colors.deepOrange,
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

String timeLabel(int milliseconds) {
  final d = DateTime.fromMillisecondsSinceEpoch(milliseconds);
  return '${d.month}/${d.day} ${d.hour.toString().padLeft(2, '0')}:${d.minute.toString().padLeft(2, '0')}';
}
