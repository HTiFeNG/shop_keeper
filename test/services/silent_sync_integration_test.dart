// 静默同步的端到端测试：进程内起一个假 WebDAV 服务端，走真实 HTTP 路径。
//
// 覆盖「打开 App → silentSync → 云端更新 → 自动下载并导入本机」整条链路。
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:shop_keeper/models/product.dart';
import 'package:shop_keeper/services/nutstore_sync.dart';
import 'package:shop_keeper/services/store_service.dart';

import '../helpers/store_test_env.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late HttpServer server;
  late String remoteBody;
  DateTime? remoteModified;
  var putCount = 0;

  setUpAll(() async {
    // flutter_test 默认把所有 HTTP 拦成 400；这里要连真实的本机端口
    HttpOverrides.global = null;
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    server.listen((req) async {
      if (req.method == 'GET') {
        if (remoteBody.isEmpty) {
          req.response.statusCode = 404;
        } else {
          req.response.headers.set('last-modified',
              (remoteModified ?? DateTime.now().toUtc()).toUtc().toString());
          req.response.write(remoteBody);
        }
      } else if (req.method == 'PUT') {
        putCount++;
        remoteBody = await utf8.decoder.bind(req).join();
        remoteModified = DateTime.now().toUtc();
        req.response.statusCode = 201;
      } else if (req.method == 'MKCOL') {
        req.response.statusCode = 405; // 目录已存在
      } else if (req.method == 'PROPFIND') {
        req.response.statusCode = 207;
        req.response.headers.contentType =
            ContentType('application', 'xml', charset: 'utf-8');
        if (remoteBody.isNotEmpty) {
          req.response.write('<d:multistatus><d:response><d:propstat><d:prop>'
              '<d:getlastmodified>${(remoteModified ?? DateTime.now().toUtc()).toUtc().toIso8601String()}</d:getlastmodified>'
              '</d:prop></d:propstat></d:response></d:multistatus>');
        } else {
          req.response.statusCode = 404;
        }
      } else {
        req.response.statusCode = 405;
      }
      await req.response.close();
    });
  });

  tearDownAll(() async {
    await server.close(force: true);
  });

  NutstoreConfig cfg() => NutstoreConfig(
        baseUrl: 'http://127.0.0.1:${server.port}',
        account: 'a@b.com',
        appPassword: 'p',
        autoSync: true,
      );

  setUp(() async {
    remoteBody = '';
    remoteModified = null;
    putCount = 0;
    await resetStore();
  });

  /// 用另一台设备的视角导出一份备份放进「云端」
  Future<void> seedRemoteWithNewProduct() async {
    final store = StoreService.instance;
    store.addProduct(Product(id: 'SP0001', name: '云端的烟'));
    remoteBody = store.exportBackup(at: DateTime(2027, 1, 2, 12));
    remoteModified = DateTime.now().toUtc();
    await resetStore(); // 模拟本机为空（新手机）
  }

  group('启动静默同步（真实 HTTP）', () {
    test('本机为空、云端有备份 → 自动下载并导入', () async {
      await seedRemoteWithNewProduct();
      final store = StoreService.instance;
      store.syncConfig = cfg();
      store.lastSyncedExportedAt = null;
      store.localDirty = false;

      await store.silentSync();

      expect(store.products.map((p) => p.name), contains('云端的烟'));
      expect(store.localDirty, isFalse);
      expect(putCount, 0, reason: '只是下载，不该上传');
      expect(store.lastSyncedExportedAt, isNotNull);
    });

    test('本机改过数据（云端没变）→ 自动上传', () async {
      final store = StoreService.instance;
      store.addProduct(Product(id: 'SP0001', name: '本机的酒'));
      store.syncConfig = cfg();
      store.localDirty = true;
      store.lastLocalChangeAt = DateTime.now();

      await store.silentSync();

      expect(putCount, 1);
      expect(store.localDirty, isFalse);
      expect(remoteBody, contains('本机的酒'));
    });

    test('云端被另一台设备改过、本机没改 → 下载云端', () async {
      await seedRemoteWithNewProduct();
      final store = StoreService.instance;
      store.addProduct(Product(id: 'SP0009', name: '旧本机数据'));
      store.syncConfig = cfg();
      // 上次同步过的是更早的一份
      store.lastSyncedExportedAt =
          DateTime(2027, 1, 1, 9).toIso8601String();
      store.localDirty = false;

      await store.silentSync();

      expect(store.products.map((p) => p.name), contains('云端的烟'));
      expect(store.products.map((p) => p.name), isNot(contains('旧本机数据')));
      expect(putCount, 0);
    });

    test('云端就是上次同步过的那份、本机没改 → 不动（不发 PUT）', () async {
      await seedRemoteWithNewProduct();
      final store = StoreService.instance;
      store.addProduct(Product(id: 'SP0001', name: '云端的烟'));
      store.syncConfig = cfg();
      store.lastSyncedExportedAt = '2027-01-02T12:00:00.000';
      store.localDirty = false;

      await store.silentSync();

      expect(putCount, 0);
      expect(store.products.length, 1);
    });
  });

  group('打开软件 syncOnOpen：云端优先，下载覆盖本地', () {
    test('云端与本地时间新老不确定，云端不是上次同步那份 → 一律下载覆盖本地', () async {
      await seedRemoteWithNewProduct();
      final store = StoreService.instance;
      // 本机有一份「看着更新」的数据（改动时间比云端还晚），也必须被云端覆盖
      store.addProduct(Product(id: 'SP0009', name: '本机较新的数据'));
      store.syncConfig = cfg();
      store.lastSyncedExportedAt = '2027-01-01T09:00:00.000';
      store.localDirty = true;
      store.lastLocalChangeAt = DateTime(2027, 1, 3, 18);

      await store.syncOnOpen();

      expect(store.products.map((p) => p.name), ['云端的烟']);
      expect(store.products.map((p) => p.name), isNot(contains('本机较新的数据')));
      expect(putCount, 0, reason: '以云端为准，不该上传');
      expect(store.localDirty, isFalse);
    });

    test('云端从没同步过（新装/换机）→ 下载覆盖本地', () async {
      await seedRemoteWithNewProduct();
      final store = StoreService.instance;
      store.addProduct(Product(id: 'SP0009', name: '旧数据'));
      store.syncConfig = cfg();
      store.lastSyncedExportedAt = null;
      store.localDirty = false;

      await store.syncOnOpen();

      expect(store.products.map((p) => p.name), ['云端的烟']);
    });

    test('云端就是上次同步那份，但本地有未上传改动 → 上传本地，不拿旧云端覆盖', () async {
      await seedRemoteWithNewProduct(); // 云端 exportedAt = 2027-01-02 12:00
      final store = StoreService.instance;
      store.addProduct(Product(id: 'SP0009', name: '刚记的新商品'));
      store.syncConfig = cfg();
      store.lastSyncedExportedAt = '2027-01-02T12:00:00.000';
      store.localDirty = true;
      store.lastLocalChangeAt = DateTime(2027, 1, 2, 18);

      await store.syncOnOpen();

      expect(putCount, 1);
      expect(remoteBody, contains('刚记的新商品'));
      expect(store.products.map((p) => p.name), contains('刚记的新商品'));
    });

    test('云端就是上次同步那份，本地干净 → 不下载也不上传', () async {
      await seedRemoteWithNewProduct();
      final store = StoreService.instance;
      store.addProduct(Product(id: 'SP0001', name: '云端的烟'));
      store.syncConfig = cfg();
      store.lastSyncedExportedAt = '2027-01-02T12:00:00.000';
      store.localDirty = false;

      await store.syncOnOpen();

      expect(putCount, 0);
      expect(store.products.single.name, '云端的烟');
    });

    test('云端还没有备份 → 本机有数据就上传', () async {
      remoteBody = '';
      final store = StoreService.instance;
      store.addProduct(Product(id: 'SP0001', name: '本机的酒'));
      store.syncConfig = cfg();
      store.localDirty = true;
      store.lastLocalChangeAt = DateTime.now();

      await store.syncOnOpen();

      expect(putCount, 1);
      expect(remoteBody, contains('本机的酒'));
    });
  });
}
