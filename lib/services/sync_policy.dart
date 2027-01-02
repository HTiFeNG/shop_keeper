/// 自动同步的判定逻辑（纯函数，不碰网络、不碰存储）。
///
/// 为什么单独抽出来：同步「该上传还是该下载」是整个静默同步里最容易出错、
/// 也最该被反复验证的一步。放进 StoreService 里就只能靠真实网络测了。
///
/// 判定依据不是「两台设备的时钟谁大」，而是**内容标识（exportedAt）+ 本地
/// 是否有未同步改动**：
/// - `baseExportedAt`：上一次同步成功时记住的那份备份的 exportedAt；
/// - `remoteExportedAt`：这次从云端读到的备份的 exportedAt；
/// - 两者相同 → 云端就是我们上次同步过的那份，没变；
/// - `localDirty`：本机自上次同步以来有没有改过数据。
///
/// 只要「云端没变」且「本地没改」→ 什么也不做。
/// 只有一边变了 → 让变了的那边赢（不需要比时钟）。
/// 两边都变了（分叉）才退而求其次比时间，谁新用谁 —— 这是整文件同步
/// 无法避免的最后手段，正常情况下走不到。
library;

enum SyncAction {
  /// 两边一致（或没有可同步的内容）→ 什么也不做
  none,

  /// 本地较新 / 本地有未上传的改动 → 上传
  upload,

  /// 云端较新（或本地干净而云端变了）→ 下载并恢复
  download,
}

abstract final class SyncPolicy {
  static SyncAction decide({
    /// 云端是否已有备份文件
    required bool remoteExists,

    /// 云端那份备份的 exportedAt（解析失败 / 旧备份没有该字段时为 null）
    required DateTime? remoteExportedAt,

    /// 上次同步成功时那份备份的 exportedAt（从没同步过为 null）
    required DateTime? baseExportedAt,

    /// 本机自上次同步以来是否改过数据
    required bool localDirty,

    /// 本机最近一次改动的时间（dirty 为 false 时忽略）
    required DateTime? localChangeAt,

    /// 本机是否有业务数据（商品 / 营业额 / 欠账任意一项）
    required bool hasLocalData,
  }) {
    // 云端还没有备份：本机有数据就传上去（第一次使用 / 换云端路径）
    if (!remoteExists) {
      return hasLocalData ? SyncAction.upload : SyncAction.none;
    }

    // 云端仍是上次同步过的那一份（内容标识一致）
    final sameAsBase = baseExportedAt != null &&
        remoteExportedAt != null &&
        remoteExportedAt.isAtSameMomentAs(baseExportedAt);
    if (sameAsBase) {
      // 本地有改动才上传；没改动就什么都不做。
      // 本机没有数据时不上传空备份（会把云端的有效数据标记成「空的」）。
      return (localDirty && hasLocalData)
          ? SyncAction.upload
          : SyncAction.none;
    }

    // 云端不是上次同步的那一份（或从没同步过）
    if (!localDirty) {
      // 本地干净 → 直接跟随云端（另一台设备改过，或新机 / 重装）
      return SyncAction.download;
    }

    // 本地也改过，但本机已没有任何数据（例如被清空）：不上传空备份，
    // 也不自动用云端把「清空」这个动作覆盖掉 —— 交给用户到备份页处理
    if (!hasLocalData) return SyncAction.none;

    // 两边都变了 → 谁新用谁
    if (remoteExportedAt == null) return SyncAction.upload;
    if (localChangeAt == null) return SyncAction.download;
    return remoteExportedAt.isAfter(localChangeAt)
        ? SyncAction.download
        : SyncAction.upload;
  }
}
