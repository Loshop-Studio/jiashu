import 'dart:convert';
import 'package:http/http.dart' as http;
import 'data.dart';
import 'protocol.dart';

class SchoolApi {
  final Session session;
  final http.Client client;
  SchoolApi(this.session, {http.Client? client})
    : client = client ?? http.Client();
  static Future<Session> login(
    String school,
    String username,
    String password,
    String role,
    bool allowHttp,
  ) async {
    if (!RegExp(r'^[a-zA-Z0-9_-]{1,40}$').hasMatch(school)) {
      throw const ApiFailure('请输入正确的学校代码');
    }
    final client = http.Client();
    try {
      final discovery = await client
          .get(Uri.https('hagateway.zyai.cc', '/api/discovery/$school'))
          .timeout(const Duration(seconds: 20));
      if (discovery.statusCode != 200) throw const ApiFailure('未找到学校，请检查学校代码');
      final data = jsonDecode(utf8.decode(discovery.bodyBytes));
      final base = Uri.tryParse('${data['server']}');
      if (base == null ||
          !['http', 'https'].contains(base.scheme) ||
          base.userInfo.isNotEmpty ||
          !(base.host.endsWith('.zykj.org') ||
              base.host.endsWith('.zyai.cc')) ||
          base.query.isNotEmpty) {
        throw const ApiFailure('学校网关返回了未识别的服务器地址');
      }
      if (base.scheme == 'http' && !allowHttp) {
        throw const ApiFailure('该学校仅提供 HTTP，请先阅读并确认登录页的传输说明');
      }
      final request = http.Request('POST', base.resolve('/api/TokenAuth/Login'))
        ..followRedirects = false
        ..headers.addAll({
          'Content-Type': 'application/json',
          'AppName': 'WebClient',
          'AppVersion': '0',
          'ClientCode': '',
        })
        ..body = jsonEncode({
          'userName': username,
          'password': password,
          'clientType': 1,
        });
      final response = await http.Response.fromStream(
        await client.send(request).timeout(const Duration(seconds: 20)),
      );
      final result = unwrap(
        response.statusCode,
        jsonDecode(utf8.decode(response.bodyBytes)),
      );
      if (result is! Map ||
          result['roleType'] != 1 ||
          result['accessToken'] is! String) {
        throw const ApiFailure('需要有效的学生账号');
      }
      if (result['needSmsVerification'] == true ||
          result['needChangePwd'] == true) {
        throw const ApiFailure('请先在官方 App 完成验证或修改密码');
      }
      final token = result['accessToken'] as String;
      return Session(
        school: school,
        username: username,
        role: role,
        base: base.toString().replaceAll(RegExp(r'/$'), ''),
        token: token,
        client: '${result['clientCode'] ?? ''}',
        userId: principalFromToken(token),
      );
    } finally {
      client.close();
    }
  }

  Future<dynamic> call(String path, {Object? body, bool notes = false}) async {
    final codec = notes ? NotesCodec() : null;
    final request =
        http.Request(
            body == null ? 'GET' : 'POST',
            Uri.parse('${session.base}$path'),
          )
          ..followRedirects = false
          ..headers.addAll({
            'Authorization': 'Bearer ${session.token}',
            'AppName': 'WebClient',
            'AppVersion': '0',
            'ClientCode': session.client,
            'Content-Type': 'application/json',
          });
    if (body != null) {
      request.body = notes ? codec!.encode(jsonEncode(body)) : jsonEncode(body);
    }
    final response = await (() async => http.Response.fromStream(
      await client.send(request),
    ))().timeout(const Duration(seconds: 25));
    dynamic envelope;
    try {
      envelope = jsonDecode(utf8.decode(response.bodyBytes));
    } catch (_) {
      throw ApiFailure('服务器响应无法解析（HTTP ${response.statusCode}）');
    }
    return unwrap(response.statusCode, envelope, codec: codec);
  }

  Future<List<Map<String, dynamic>>> allNotes() async {
    final d = await call('/CloudNotes/api/Notes/GetAll', notes: true);
    if (d is! Map ||
        '${d['userId']}' != session.userId ||
        d['noteList'] is! List) {
      throw const ApiFailure('云笔记账号身份不匹配');
    }
    return (d['noteList'] as List)
        .map((e) => Map<String, dynamic>.from(e))
        .where((e) => e['isRecycleBin'] != true && e['isRecycleBin'] != 1)
        .toList();
  }

  Future<void> addFolder(String id, String parent, String title) async {
    await call(
      '/CloudNotes/api/Notes/AddOrUpdate',
      body: {
        'fileId': id,
        'fileName': title,
        'fileUrl': '',
        'parentId': parent,
        'type': '0',
      },
      notes: true,
    );
  }

  Future<List<String>> previews(String id) async {
    final query = NotesCodec().encode('fileId=$id');
    final d = await call(
      '/CloudNotes/api/Resources/GetByFileId?$query',
      notes: true,
    );
    if (d is! Map ||
        '${d['userId']}' != session.userId ||
        d['resourceList'] is! List) {
      throw const ApiFailure('笔记页面身份不匹配');
    }
    final rows =
        (d['resourceList'] as List)
            .where((e) => '${e['resourceType']}' == '2')
            .toList()
          ..sort(
            (a, b) => (int.tryParse('${a['pageIndex']}') ?? 0).compareTo(
              int.tryParse('${b['pageIndex']}') ?? 0,
            ),
          );
    final images = <String>[];
    for (final r in rows) {
      if ('${r['fileId']}' != id || '${r['userId']}' != session.userId) {
        throw const ApiFailure('笔记资源身份不匹配');
      }
      final u = Uri.tryParse('${r['ossImageUrl']}');
      // Resource requests contain no school bearer token. Require an official OSS origin.
      if (u == null ||
          u.userInfo.isNotEmpty ||
          !RegExp(
            r'^ezy-[a-z0-9-]+\.oss-cn-[a-z0-9-]+\.aliyuncs\.com$',
          ).hasMatch(u.host)) {
        throw const ApiFailure('笔记图片地址不在已验证的存储范围');
      }
      images.add(u.replace(scheme: 'https', port: 443).toString());
    }
    return images;
  }

  Future<int> columnPagesCount() async {
    final catalogs = await call(
      '/api/services/app/AppWebSite/GetSpecialCatalogAsync',
    );
    if (catalogs is! List) throw const ApiFailure('在线专栏目录格式尚未支持');
    var count = 0;
    for (final catalog in catalogs.take(5)) {
      final id = catalog['id'];
      if (id == null) continue;
      final pages = await call(
        '/api/services/app/AppWebSite/GetMyCatalogPagesAsync?catalogId=${Uri.encodeQueryComponent('$id')}&skipCount=0&maxResultCount=20',
      );
      if (pages is! Map || pages['items'] is! List) {
        throw const ApiFailure('在线专栏页面格式尚未支持');
      }
      count += (pages['items'] as List).length;
    }
    return count;
  }

  void close() => client.close();
}

/// Documented adapter boundary. Not enabled until a dedicated page's audience,
/// response schema and child reply route have been verified with a real sample.
class ColumnsAdapter {
  final SchoolApi api;
  ColumnsAdapter(this.api);
  Future<dynamic> read(int verifiedPageId, int skip) => api.call(
    '/api/services/app/AppWebSite/GetPagedCommentsAndRepliesAsync',
    body: {
      'pageId': verifiedPageId,
      'skipCount': skip,
      'maxResultCount': 50,
      'publicOnly': false,
      'myOnly': true,
    },
  );
  Future<void> send(
    int verifiedPageId,
    String content, {
    required bool audienceVerified,
  }) async {
    if (!audienceVerified) throw const ApiFailure('专栏接收范围尚未验证，消息保留在本机');
    await api.call(
      '/api/services/app/AppWebSite/CreateCommentAsync',
      body: {'specialPageId': verifiedPageId, 'content': content},
    );
  }
}
