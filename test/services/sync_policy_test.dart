// 静默同步判定（SyncPolicy.decide）的纯逻辑测试。
//
// 这组用例锁住的是同步最容易出错的几个分支：
// - 两边一致 / 只有一边变了 / 两边都变了（分叉）
// - 本地没有数据时不上传空备份
// - 旧版迁移：本地改过但改动时间未知
import 'package:flutter_test/flutter_test.dart';
import 'package:shop_keeper/services/sync_policy.dart';

void main() {
  final t1 = DateTime(2027, 1, 1, 10, 0, 0);
  final t2 = DateTime(2027, 1, 1, 10, 5, 0);
  final t3 = DateTime(2027, 1, 1, 10, 10, 0);

  group('云端还没有备份', () {
    test('本机有数据 → 上传', () {
      expect(
        SyncPolicy.decide(
          remoteExists: false,
          remoteExportedAt: null,
          baseExportedAt: null,
          localDirty: false,
          localChangeAt: null,
          hasLocalData: true,
        ),
        SyncAction.upload,
      );
    });

    test('本机也没数据 → 不动', () {
      expect(
        SyncPolicy.decide(
          remoteExists: false,
          remoteExportedAt: null,
          baseExportedAt: null,
          localDirty: false,
          localChangeAt: null,
          hasLocalData: false,
        ),
        SyncAction.none,
      );
    });
  });

  group('云端仍是上次同步的那一份（base == remote）', () {
    test('本地没改动 → 不动（不会反复下载同一份）', () {
      expect(
        SyncPolicy.decide(
          remoteExists: true,
          remoteExportedAt: t1,
          baseExportedAt: t1,
          localDirty: false,
          localChangeAt: null,
          hasLocalData: true,
        ),
        SyncAction.none,
      );
    });

    test('本地改过 → 上传', () {
      expect(
        SyncPolicy.decide(
          remoteExists: true,
          remoteExportedAt: t1,
          baseExportedAt: t1,
          localDirty: true,
          localChangeAt: t2,
          hasLocalData: true,
        ),
        SyncAction.upload,
      );
    });

    test('本地改过但数据已被清空 → 不上传空备份', () {
      expect(
        SyncPolicy.decide(
          remoteExists: true,
          remoteExportedAt: t1,
          baseExportedAt: t1,
          localDirty: true,
          localChangeAt: t2,
          hasLocalData: false,
        ),
        SyncAction.none,
      );
    });
  });

  group('云端不是上次同步的那一份', () {
    test('本地干净 → 下载（另一台设备改过 / 新机重装）', () {
      expect(
        SyncPolicy.decide(
          remoteExists: true,
          remoteExportedAt: t2,
          baseExportedAt: t1,
          localDirty: false,
          localChangeAt: null,
          hasLocalData: true,
        ),
        SyncAction.download,
      );
    });

    test('从未同步过且本地干净 → 以云端为准', () {
      expect(
        SyncPolicy.decide(
          remoteExists: true,
          remoteExportedAt: t2,
          baseExportedAt: null,
          localDirty: false,
          localChangeAt: null,
          hasLocalData: false,
        ),
        SyncAction.download,
      );
    });

    test('两边都变了，云端更新 → 下载', () {
      expect(
        SyncPolicy.decide(
          remoteExists: true,
          remoteExportedAt: t3,
          baseExportedAt: t1,
          localDirty: true,
          localChangeAt: t2,
          hasLocalData: true,
        ),
        SyncAction.download,
      );
    });

    test('两边都变了，本地更新 → 上传', () {
      expect(
        SyncPolicy.decide(
          remoteExists: true,
          remoteExportedAt: t2,
          baseExportedAt: t1,
          localDirty: true,
          localChangeAt: t3,
          hasLocalData: true,
        ),
        SyncAction.upload,
      );
    });

    test('两边都变了，本地已无数据 → 不动（不拿空数据覆盖云端）', () {
      expect(
        SyncPolicy.decide(
          remoteExists: true,
          remoteExportedAt: t2,
          baseExportedAt: t1,
          localDirty: true,
          localChangeAt: t3,
          hasLocalData: false,
        ),
        SyncAction.none,
      );
    });

    test('云端那份没有时间戳（老备份）且本地改过 → 上传', () {
      expect(
        SyncPolicy.decide(
          remoteExists: true,
          remoteExportedAt: null,
          baseExportedAt: null,
          localDirty: true,
          localChangeAt: t2,
          hasLocalData: true,
        ),
        SyncAction.upload,
      );
    });

    test('本地改过但改动时间未知 → 以云端为准', () {
      expect(
        SyncPolicy.decide(
          remoteExists: true,
          remoteExportedAt: t2,
          baseExportedAt: t3,
          localDirty: true,
          localChangeAt: null,
          hasLocalData: true,
        ),
        SyncAction.download,
      );
    });
  });
}
