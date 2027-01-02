import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../data/sample_products.dart';
import '../models/credit.dart';
import '../models/monthly_stats.dart';
import '../models/product.dart';
import '../models/sale.dart';
import '../utils/csv_codec.dart';
import '../utils/date_utils.dart' as du;
import 'backup_codec.dart';
import 'nutstore_sync.dart';
import 'stats_calculator.dart';
import 'store_constants.dart';
import 'sync_policy.dart';

// 分类常量与备份结果类型的历史导入路径保持不变（页面 / 测试继续从本文件取）
export 'backup_codec.dart' show BackupPreview, RestoreResult;
export 'store_constants.dart' show kCategoryAll, kCategoryNone;

/// 数据层门面：商品 / 分类 / 销售记录 / 赊账 / 云同步 的本地持久化与编排。
///
/// 存储方案：shared_preferences + JSON 字符串（Web 端自动落 localStorage）。
/// 所有键名统一 `sk_` 前缀，与旧 product_store（ps_*）/ 旧 sales-tracker 零冲突。
/// 所有修改操作立即落盘并 notifyListeners()，页面通过 ListenableBuilder 自动刷新。
///
/// 4.0.0 起本类只保留「状态容器 + 编排 + 持久化」三件事，具体算法拆到：
/// - [StatsCalculator]  统计聚合（月 / 区间 / 年）
/// - [BackupCodec]      备份文件编解码
/// - [NutstoreSync]     坚果云 WebDAV 同步
/// - `utils/search.dart` 商品检索（拼音）
class StoreService extends ChangeNotifier {
  StoreService._();

  static final StoreService instance = StoreService._();

  static const String _kProducts = 'sk_products';
  static const String _kCategories = 'sk_categories';
  static const String _kSales = 'sk_sales';
  static const String _kCredits = 'sk_credits';
  static const String _kSeeded = 'sk_seeded';
  static const String _kNextSeq = 'sk_next_seq';
  static const String _kLastBackup = 'sk_last_backup';
  static const String _kRestoreSnapshot = 'sk_restore_snapshot';
  static const String _kRestoring = 'sk_restoring';
  static const String _kSyncConfig = 'sk_sync_config';
  static const String _kSyncLast = 'sk_sync_last';
  static const String _kSyncSeen = 'sk_sync_seen';
  static const String _kLocalState = 'sk_local_state';

  List<Product> products = [];
  List<String> categories = []; // 不含固定项「全部」「未分类」

  /// 销售记录：键为日期 `YYYY-MM-DD`
  Map<String, DailyRecord> sales = {};

  /// 赊账台账（不参与营业额统计，见 models/credit.dart 的说明）
  List<Credit> credits = [];

  bool ready = false; // 首次加载完成前为 false

  /// 是否已完成首启询问（false → UI 弹窗询问是否载入示例数据）
  bool seeded = false;

  /// 下一个商品编号序号：单调递增并持久化，**已用过的编号绝不回收**。
  ///
  /// 旧实现按「现有商品最大编号 +1」生成。删掉编号最大的商品后该编号会被
  /// 再次分配给新商品，而历史销售里指向它的 productId 仍然有效 → 老账会
  /// 静默改指到另一个商品（月度排行被合并、毛利按新商品进价重算）。
  int _nextSeq = 1;

  /// 销售记录落盘的合并窗口时长（见 [_persistSales]）。
  static const Duration _kSalesSaveWindow = Duration(milliseconds: 400);

  /// 合并窗口的定时器；null 表示当前没有待写入的改动。
  Timer? _salesSaveTimer;

  /// 商品 id → 商品 的索引，供 [findById] / [brandOf] 做 O(1) 命中。
  ///
  /// 营业额明细每一行都要取品牌（`brandOf` → `findById`），逐行线性扫商品表
  /// 就是「行数 × 商品数」，而这段是在 build 里跑的。索引由 [_persistProducts]
  /// 统一作废重建 —— 那是所有商品变更的唯一出口。
  Map<String, Product>? _productIndex;

  Map<String, Product> get _index =>
      _productIndex ??= {for (final p in products) p.id: p};

  /// 「最近常卖」的缓存（[_recentCacheDay] 记录它是哪一天算的）。
  ///
  /// 这个列表完全由销售历史 + 商品库推导，却是被 build 直接调用的 ——
  /// 不做缓存的话，编辑任意一行都要重新遍历整份销售历史。
  /// 任何销售 / 商品变更都会把它置空（见 [_persistSales] / [_persistProducts]）。
  List<Product>? _recentCache;
  String _recentCacheDay = '';

  /// 最近一次保存失败的原因（null = 一切正常）。UI 据此提示用户尽快备份。
  String? saveError;

  /// 上次成功备份（本地导出或上传云端）的时间（null = 从未备份）
  DateTime? lastBackupAt;

  /// 上次启动时因单条数据损坏而被丢弃的条目数（> 0 时 UI 应提醒用户）
  int droppedOnLoad = 0;

  /// 顶层数据整段无法解析时的标记（null = 正常）。非 null 时说明存储已损坏，
  /// UI 必须提醒用户「立即从备份恢复」，而不是把空数据当成「暂无商品」。
  String? loadError;

  /// 是否存在「恢复前快照」（可一键撤销上一次恢复）
  bool hasRestoreSnapshot = false;

  /// 上次「恢复备份」是否在写盘途中被打断、已由启动流程自动回滚到快照
  bool restoreInterrupted = false;

  /// 商品页「记一笔」→ 首页预填一行 的跨 Tab 通知（解耦）
  final ValueNotifier<SalePrefill?> salePrefill = ValueNotifier<SalePrefill?>(null);

  // ==================== 云同步状态 ====================

  NutstoreConfig syncConfig = const NutstoreConfig();

  /// 上次成功同步（上传 / 下载）的时间
  DateTime? lastSyncAt;

  /// 上次同步失败的原因（null = 正常）
  String? lastSyncError;

  /// 启动时发现「云端有没见过的一份」的待处理备份（不会自动覆盖本地）
  BackupPreview? pendingRemotePreview;
  String? _pendingRemoteText;
  DateTime? _pendingRemoteModified;

  /// 上次看到的**远端文件修改时间**。
  ///
  /// 用它判断「云端有没有被别人改过」：只拿同一个服务端给出的值跟自己比，
  /// 因此不受两台设备的时钟偏差影响。旧实现拿远端 exportedAt（对方时钟）
  /// 跟本机 lastSyncAt（本机时钟）比，时钟一偏就会误报或永不提示。
  DateTime? lastSeenRemoteMtime;

  /// true = 云端当前那份就是我们上传的（上传后读不到 mtime 时的兜底标记）
  bool remoteIsOurs = false;

  /// 上次同步（上传或恢复）的那份备份的 exportedAt。
  /// 用来确认「云端内容就是这份」，避免把自己的上传当成别人改的。
  String? lastSyncedExportedAt;

  /// 本机自上次同步以来是否改过业务数据（商品 / 分类 / 营业额 / 欠账）。
  ///
  /// 静默同步的核心依据：和 [lastSyncedExportedAt] 配合判断该上传还是下载。
  /// 旧实现拿 `lastBackupAt` 跟云端 `exportedAt` 比，有两个致命问题：
  /// ① 下载云端后 `lastBackupAt` 不更新 → 下次启动又把旧云端当「更新」再覆盖一遍；
  /// ② 本地在拉取之后的改动不改变 `lastBackupAt` → 会被旧云端静默覆盖掉。
  bool localDirty = false;

  /// 本机最近一次改动的时间（[localDirty] 为 false 时无意义）
  DateTime? lastLocalChangeAt;

  /// 业务数据版本号：每改一次 +1。用来发现在「await 网络」期间用户又改了数据，
  /// 此时不能拿云端内容覆盖（会吞掉用户刚敲进去的东西）。
  int _dataRev = 0;

  /// 是否正在执行静默同步（防重入）
  bool _syncing = false;

  /// 同步进行中又被触发：等这次结束后再跑一轮
  bool _syncQueued = false;

  /// 200 ms 内被多个入口触发（启动 + 生命周期回调）只跑一次
  DateTime? _lastSyncAttemptAt;

  /// 排队补跑时记住要用哪种模式
  bool _queuedCloudWins = false;

  /// 重试时也记住模式（打开时云端优先 / 平时谁新用谁）
  bool _retryCloudWins = false;

  /// 合并「同一次启动里连续触发的两个入口」用的节流窗口（RootPage 启动 +
  /// 生命周期 resumed）。不能设太长：用户切回前台的那次真实同步不能被挡掉。
  static const Duration _kSyncThrottle = Duration(milliseconds: 400);

  /// 本地改动后的自动上传防抖定时器
  Timer? _autoSyncDebounce;

  /// 静默同步失败后的重试定时器 + 已重试次数（启动时网络抖动兜底）
  Timer? _syncRetryTimer;
  int _syncRetryCount = 0;

  /// 失败最多自动重试几次
  static const int _kMaxSyncRetries = 2;

  /// 本地改动后多久自动同步一次（停顿这么久才传，避免打字过程中反复上传）
  static const Duration _kAutoSyncDelay = Duration(seconds: 10);

  bool get hasPendingRemote => _pendingRemoteText != null;

  /// 本机是否有可同步的业务数据
  bool get hasBusinessData =>
      products.isNotEmpty || sales.isNotEmpty || credits.isNotEmpty;

  /// 解析 JSON，失败返回 null（不抛异常、不吞掉调用方的其它错误）
  Object? _tryDecode(String raw) {
    try {
      return jsonDecode(raw);
    } catch (_) {
      return null;
    }
  }

  /// 商品编号 `SP0007` → 7；不匹配返回 0
  static final RegExp _idPattern = RegExp(r'^SP(\d+)$');
  static int _seqOf(String? id) {
    if (id == null) return 0;
    final m = _idPattern.firstMatch(id);
    return m == null ? 0 : (int.tryParse(m.group(1)!) ?? 0);
  }

  /// 应用启动时调用。
  ///
  /// 两条硬性保证：
  /// 1. **逐条解析、能救多少救多少**：任何单条记录损坏只被计入 [droppedOnLoad]，
  ///    不会让整份数据作废，更不会让启动挂掉。
  /// 2. **先全部解析完再整体赋值**：解析中途出错时内存不会被改成「清空一半」
  ///    的状态 —— 旧实现先 `products = []` 再逐段解析，一旦抛异常就留下空内存，
  ///    用户随便改一下就把空数据写回磁盘，把好数据彻底销毁。
  ///    整个流程也包在 try/catch 里：出任何意外都会置 [loadError] 并让
  ///    `ready = true`，绝不让用户卡死在闪屏页。
  Future<void> load() async {
    final prefs = await SharedPreferences.getInstance();

    // 先解析到局部变量，最后一次性赋值
    final newProducts = <Product>[];
    final newSales = <String, DailyRecord>{};
    final newCredits = <Credit>[];
    final newCategories = (prefs.getStringList(_kCategories) ?? [])
      ..remove(kCategoryAll);
    var dropped = 0;
    String? error;

    try {
      // ---- 商品 ----
      final productsRaw = prefs.getString(_kProducts);
      if (productsRaw != null && productsRaw.isNotEmpty) {
        final decoded = _tryDecode(productsRaw);
        if (decoded is List) {
          // 重复编号必须挡掉（备份解码路径已有同样的保护）：明细是按 productId
          // 关联商品的，同一编号出现两次会让 findById / updateProduct 只命中
          // 第一条，编辑和删除都会改错对象。
          final seenIds = <String>{};
          for (final e in decoded) {
            final p = e is Map<String, dynamic> ? _tryProduct(e) : null;
            // 编号和名称都为空的行没有意义，也编辑不了
            if (p == null || (p.id.isEmpty && p.name.isEmpty)) {
              dropped++;
            } else if (p.id.isNotEmpty && !seenIds.add(p.id)) {
              dropped++;
            } else {
              newProducts.add(p);
            }
          }
        } else {
          error = '商品数据已损坏，无法读取';
        }
      }

      // ---- 销售记录 ----
      final salesRaw = prefs.getString(_kSales);
      if (salesRaw != null && salesRaw.isNotEmpty) {
        final decoded = _tryDecode(salesRaw);
        if (decoded is Map) {
          decoded.forEach((k, v) {
            if (k is String && v is Map<String, dynamic>) {
              // items 里单条坏数据只跳过它自己（见 DailyRecord.fromJson）
              final rec = DailyRecord.fromJson(v, onBadItem: () => dropped++);
              // 键与记录内 date 不一致时一律以键为准，
              // 否则会出现「某天列表里看得到、月度统计里却算不到」。
              rec.date = k;
              newSales[k] = rec;
            } else {
              dropped++;
            }
          });
        } else {
          error ??= '营业额数据已损坏，无法读取';
        }
      }

      // ---- 赊账台账 ----
      final creditsRaw = prefs.getString(_kCredits);
      if (creditsRaw != null && creditsRaw.isNotEmpty) {
        final decoded = _tryDecode(creditsRaw);
        if (decoded is List) {
          for (final e in decoded) {
            final c = e is Map<String, dynamic> ? _tryCredit(e) : null;
            if (c == null || (c.customer.isEmpty && c.amount == 0)) {
              dropped++;
            } else {
              newCredits.add(c);
            }
          }
        } else {
          error ??= '欠账数据已损坏，无法读取';
        }
      }
    } catch (_) {
      // 兜底：没预料到的异常也不该让 App 卡在启动页
      error ??= '数据读取失败';
    }

    // ---- 上次「恢复备份」中途被打断 → 回滚到恢复前的快照 ----
    // importBackup 会先写快照、再置这个标记、最后才改数据；标记还在说明
    // 当时被杀了进程，磁盘上可能处于「新商品 + 旧营业额」的撕裂状态。
    // 快照是一份完整一致的数据，用它回滚是唯一可靠的修法。
    var interrupted = false;
    if (prefs.getBool(_kRestoring) ?? false) {
      final snap = prefs.getString(_kRestoreSnapshot);
      final rollback = snap == null ? null : BackupCodec.decode(snap);
      if (rollback != null) {
        newProducts
          ..clear()
          ..addAll(rollback.products);
        newSales
          ..clear()
          ..addAll(rollback.sales);
        newCredits
          ..clear()
          ..addAll(rollback.credits);
        newCategories
          ..clear()
          ..addAll(rollback.categories.where((c) => c != kCategoryAll));
        interrupted = true;
      }
      // 注意：这里**先不清** `sk_restoring` 标记。回滚结果还没落盘，此时清掉
      // 标记的话，用户一旦直接杀进程重开，磁盘上留下的仍是撕裂状态，而标记
      // 已经没了 —— 不会再回滚。是否清标记交给下面赋值之后的落盘步骤决定。
    }

    // ---- 一次性赋值 ----
    products = newProducts;
    sales = newSales;
    credits = newCredits;
    categories = newCategories;
    droppedOnLoad = dropped;
    loadError = error;
    restoreInterrupted = interrupted;

    // ---- 首启询问语义：不再自动载入示例数据 ----
    seeded = prefs.getBool(_kSeeded) ?? false;
    lastBackupAt = DateTime.tryParse(prefs.getString(_kLastBackup) ?? '');
    hasRestoreSnapshot =
        (prefs.getString(_kRestoreSnapshot) ?? '').isNotEmpty;

    // ---- 云同步配置 ----
    // 注：应用密码目前与配置一起存在 shared_preferences（应用私有目录）。
    // 不参与 Android 自动备份（见 AndroidManifest 的 allowBackup=false），
    // 因此不会被复制到 Google Drive。Web 端不提供填写入口，不会落盘。
    final syncRaw = prefs.getString(_kSyncConfig);
    if (syncRaw != null && syncRaw.isNotEmpty) {
      final decoded = _tryDecode(syncRaw);
      if (decoded is Map<String, dynamic>) {
        // 一次性迁移（5.5.1）：5.3.x 及以前 `autoSync` 默认是 false，
        // 用户只要在设置页填过账号，保存下来的配置里就是 `autoSync: false`
        // → 升级后自动同步被永久关掉，启动一次请求都不发。
        // 老配置（没有 v 字段）统一开启一次；之后用户再手动关闭会带上 v，不再覆盖。
        var migrated = false;
        if (decoded['v'] == null && decoded['autoSync'] != true) {
          decoded['autoSync'] = true;
          migrated = true;
        }
        syncConfig = NutstoreConfig.fromJson(decoded);
        if (migrated) _persistSyncConfig();
      }
    }
    lastSyncAt = DateTime.tryParse(prefs.getString(_kSyncLast) ?? '');
    // 云端「已阅」标记（版本令牌 + 内容标识 + 是否是自己写的）
    final seenRaw = prefs.getString(_kSyncSeen);
    if (seenRaw != null && seenRaw.isNotEmpty) {
      final seen = _tryDecode(seenRaw);
      if (seen is Map<String, dynamic>) {
        lastSeenRemoteMtime =
            DateTime.tryParse(seen['mtime'] as String? ?? '');
        remoteIsOurs = seen['ours'] as bool? ?? false;
        lastSyncedExportedAt = seen['expo'] as String?;
      }
    }

    // ---- 本地改动状态（决定静默同步该上传还是下载）----
    final localRaw = prefs.getString(_kLocalState);
    if (localRaw != null && localRaw.isNotEmpty) {
      final decoded = _tryDecode(localRaw);
      if (decoded is Map<String, dynamic>) {
        localDirty = decoded['dirty'] as bool? ?? false;
        lastLocalChangeAt =
            DateTime.tryParse(decoded['at'] as String? ?? '');
      }
    } else {
      // 老版本（5.4.x 及以前）没有这份状态：按老逻辑估算一次，之后由精确
      // 的改动追踪接管。未备份过 → 视为干净（以云端为准）；备份过 → 视为
      // 可能有未上传的改动，改动时间取上次备份时间。
      localDirty = lastBackupAt != null;
      lastLocalChangeAt = lastBackupAt;
    }
    _dataRev = 0;
    _syncing = false;
    _syncQueued = false;
    _lastSyncAttemptAt = null;
    _autoSyncDebounce?.cancel();
    _autoSyncDebounce = null;
    _syncRetryTimer?.cancel();
    _syncRetryTimer = null;
    _syncRetryCount = 0;

    // ---- 编号序列 ----
    // 必须大于「现有商品 ∪ 历史销售引用过」的最大编号，
    // 否则升级后新建商品的编号会撞上老账里的悬空引用。
    _nextSeq = prefs.getInt(_kNextSeq) ?? 1;
    _syncSeq();

    // ---- 中断自愈：回滚结果必须**落回磁盘**才算真的修好 ----
    // 只在内存里换回快照是不够的：磁盘上仍是「新商品 + 旧营业额」的撕裂状态，
    // 而标记一旦被清掉，下次启动就不会再回滚，用户重启后读到的还是坏数据。
    // 所以这里按 importBackup 的同款做法做「内存 + 磁盘一起回滚」：
    // 写盘成功才清标记；写失败就**保留标记**，下次启动再试一次。
    if (interrupted) {
      try {
        await _writeAll();
        await _writeRestoring(false);
      } catch (_) {
        saveError = '上次恢复备份被中断，数据已回滚但写盘失败，请立即导出备份';
      }
    }

    ready = true;

    // 数据整体换过 → 派生缓存一律作废（商品索引 / 最近常卖）
    _productIndex = null;
    _recentCache = null;

    notifyListeners();
  }

  /// 单条商品的容错解析：字段类型不对时返回 null，不抛异常
  static Product? _tryProduct(Map<String, dynamic> json) {
    try {
      return Product.fromJson(json);
    } catch (_) {
      return null;
    }
  }

  /// 单条赊账的容错解析
  static Credit? _tryCredit(Map<String, dynamic> json) {
    try {
      return Credit.fromJson(json);
    } catch (_) {
      return null;
    }
  }

  /// 首启弹窗选「载入示例数据」：24 商品 + 5 分类；选「从空开始」调用 markSeeded。
  ///
  /// 已有商品时拒绝执行并返回 false，避免把用户已经录入的商品整体覆盖掉。
  bool seedSampleData() {
    if (products.isNotEmpty) return false;
    products = SampleProducts.build();
    categories = List.of(SampleProducts.defaultCategories);
    seeded = true;
    for (final p in products) {
      final n = _seqOf(p.id);
      if (n >= _nextSeq) _nextSeq = n + 1;
    }
    _persistProducts();
    _persistCategories();
    _persistSeeded();
    _persistNextSeq();
    notifyListeners();
    return true;
  }

  /// 首启弹窗选「从空开始」：仅标记已询问。
  void markSeeded() {
    seeded = true;
    _persistSeeded();
    notifyListeners();
  }

  // ==================== 商品 ====================

  /// 根据条码查找商品（扫码后判断「已有 → 编辑 / 没有 → 新建」）
  Product? findByBarcode(String barcode) {
    for (final p in products) {
      if (p.barcode == barcode && barcode.isNotEmpty) return p;
    }
    return null;
  }

  /// 根据 id 查找商品（统计聚合、明细行取品牌、扫码定位用）。
  ///
  /// 走 [_index] 而不是线性扫描：明细行逐行取品牌时，线性扫是「行数 × 商品数」。
  Product? findById(String id) => _index[id];

  /// 明细行要显示的品牌。
  ///
  /// 优先用成交时的快照；快照为空（4.0.0 之前记的老数据、或手输行）时，
  /// 按 [SaleItem.productId] 回查商品库当前品牌兜底 —— 这样刚升级上来的用户
  /// 打开营业额页就能看到品牌，而不是要等新记录才生效。
  /// 纯手输行（productId 为 null）没有任何品牌可查，返回空串。
  String brandOf(SaleItem item) {
    if (item.brand.isNotEmpty) return item.brand;
    final id = item.productId;
    if (id == null) return '';
    return findById(id)?.brand ?? '';
  }

  /// 改单个商品的分类（商品列表里直接点分类标签就能改）。
  void setCategory(String productId, String category) {
    final p = findById(productId);
    if (p == null) return;
    if (p.category == category) return;
    p.category = category;
    _persistProducts();
    notifyListeners();
  }

  /// 分配一个编号但不立即落盘（批量导入时用，避免每行写一次存储）
  String _allocId() => 'SP${(_nextSeq++).toString().padLeft(4, '0')}';

  /// 把编号序列推进到「不小于现有商品与历史销售里出现过的最大编号 + 1」。
  /// 导入 / 恢复后调用，保证新编号不会撞上已有编号。
  void _syncSeq() {
    var seq = _nextSeq;
    for (final p in products) {
      final n = _seqOf(p.id);
      if (n >= seq) seq = n + 1;
    }
    for (final r in sales.values) {
      for (final it in r.items) {
        final n = _seqOf(it.productId);
        if (n >= seq) seq = n + 1;
      }
    }
    _nextSeq = seq;
  }

  /// 生成下一个编号：SP0001、SP0002 ……（单调递增，已用过的编号不回收）
  String nextId() {
    final id = _allocId();
    _persistNextSeq();
    return id;
  }

  /// **只读预览**下一个编号：不分配序号、不落盘。
  ///
  /// 给「新增商品」页展示用。旧实现在页面的 build() 里直接调 [nextId]，
  /// 于是每重建一次（改类别、切星标、键盘弹出）就消耗并写盘一个编号，
  /// 而且界面显示的编号与保存时再取的那个**对不上**。
  String peekNextId() => 'SP${_nextSeq.toString().padLeft(4, '0')}';

  /// 该条码是否已被**其它**商品占用（空条码不参与判断）
  bool barcodeTaken(String barcode, {String? ignoreId}) {
    if (barcode.isEmpty) return false;
    return products.any((p) => p.barcode == barcode && p.id != ignoreId);
  }

  /// 新增商品。返回 false 表示条码已被其它商品占用（调用方需提示用户）。
  bool addProduct(Product p) {
    if (barcodeTaken(p.barcode)) return false;
    products.add(p);
    // 若带进来的编号比当前序列大（导入/恢复/测试），把序列顶上去，
    // 保证之后生成的编号不会和它撞车
    final n = _seqOf(p.id);
    if (n >= _nextSeq) _nextSeq = n + 1;
    _persistProducts();
    _persistNextSeq();
    notifyListeners();
    return true;
  }

  /// 更新商品。返回 false 表示条码已被其它商品占用。
  bool updateProduct(Product p) {
    if (barcodeTaken(p.barcode, ignoreId: p.id)) return false;
    final i = products.indexWhere((e) => e.id == p.id);
    if (i >= 0) {
      // 编辑页不带 isFavorite 时以内存现值为准，避免误清
      p.isFavorite = products[i].isFavorite;
      products[i] = p;
    }
    _persistProducts();
    notifyListeners();
    return true;
  }

  void deleteProduct(String id) {
    products.removeWhere((e) => e.id == id);
    _persistProducts();
    notifyListeners();
  }

  /// 批量修改商品类别
  void batchSetCategory(List<String> ids, String category) {
    final idSet = ids.toSet();
    for (final p in products) {
      if (idSet.contains(p.id)) p.category = category;
    }
    _persistProducts();
    notifyListeners();
  }

  /// 批量删除商品
  void batchDelete(List<String> ids) {
    final idSet = ids.toSet();
    products.removeWhere((e) => idSet.contains(e.id));
    _persistProducts();
    notifyListeners();
  }

  /// 切换星标收藏（常用商品）
  void toggleFavorite(String id) {
    final p = findById(id);
    if (p == null) return;
    p.isFavorite = !p.isFavorite;
    _persistProducts();
    notifyListeners();
  }

  /// 常用商品列表（星标，保持商品列表顺序）
  List<Product> favoriteProducts() =>
      products.where((p) => p.isFavorite).toList();

  /// 「最近常卖」：按最近 [days] 天售出件数排序的商品。
  ///
  /// 完全由销售历史推导，不依赖手工加星 —— 新用户装上就能用上一键记账，
  /// 而不必先知道「要进编辑页把商品点亮」。
  List<Product> recentProducts({int limit = 8, int days = 30}) {
    final todayKey = du.todayKey();
    // 缓存命中（当天算过、且期间销售/商品没变过）直接切片返回
    final cached = _recentCache;
    if (cached != null && _recentCacheDay == todayKey) {
      return cached.take(limit).toList();
    }
    final sinceKey =
        du.dateKey(DateTime.now().subtract(Duration(days: days)));
    final qty = <String, int>{};
    sales.forEach((date, rec) {
      if (date.compareTo(sinceKey) < 0) return;
      for (final it in rec.items) {
        final id = it.productId;
        if (id == null) continue;
        qty[id] = (qty[id] ?? 0) + it.quantity;
      }
    });
    final list = products.where((p) => (qty[p.id] ?? 0) > 0).toList()
      ..sort((a, b) {
        final byQty = (qty[b.id] ?? 0).compareTo(qty[a.id] ?? 0);
        // 显式二级键（商品编号即创建顺序）：Dart 的 List.sort 不保证稳定，
        // 销量相同的商品顺序否则每次都会变。
        return byQty != 0 ? byQty : a.id.compareTo(b.id);
      });
    _recentCache = list;
    _recentCacheDay = todayKey;
    return list.take(limit).toList();
  }

  // ==================== 分类 ====================

  /// 新增分类。返回 false 表示重名（调用方提示「该分类已存在」）。
  bool addCategory(String name) {
    final n = name.trim();
    if (n.isEmpty) return true;
    if (_isDuplicateCategory(n)) return false;
    categories.add(n);
    _persistCategories();
    notifyListeners();
    return true;
  }

  /// 重命名分类，并联动更新商品类别。
  bool renameCategory(String oldName, String newName) {
    final n = newName.trim();
    if (n.isEmpty || n == oldName) return true;
    final idx = categories.indexOf(oldName);
    // 防御：oldName 不在列表里时 indexOf 返回 -1，直接按下标赋值会抛 RangeError。
    // UI 目前只走合法路径，但这是公开 API，不该让调用方踩崩。
    if (idx < 0) return false;
    if (_isDuplicateCategory(n, ignore: oldName)) return false;
    categories[idx] = n;
    for (final p in products) {
      if (p.category == oldName) {
        p.category = n;
      } else if (p.category.startsWith('$oldName/')) {
        p.category = '$n/${p.category.substring(oldName.length + 1)}';
      }
    }
    _persistCategories();
    _persistProducts();
    notifyListeners();
    return true;
  }

  /// 删除分类，并联动调整商品类别
  void deleteCategory(String name) {
    categories.remove(name);
    for (final p in products) {
      if (p.category == name) {
        p.category = kCategoryNone;
      } else if (p.category.startsWith('$name/')) {
        p.category = p.category.substring(name.length + 1);
      }
    }
    _persistCategories();
    _persistProducts();
    notifyListeners();
  }

  /// 上移 / 下移分类（自定义顺序），delta = -1 上移、1 下移。
  ///
  /// UI 已改用 [reorderCategories]（拖拽一次到位），这里保留是为了不改动
  /// 既有公开 API 与测试。
  void moveCategory(String name, int delta) {
    final i = categories.indexOf(name);
    if (i < 0) return;
    final j = i + delta;
    if (j < 0 || j >= categories.length) return;
    final t = categories[i];
    categories[i] = categories[j];
    categories[j] = t;
    _persistCategories();
    notifyListeners();
  }

  /// 整体重排分类（分类管理面板拖拽后一次性提交），只落盘一次。
  ///
  /// 传入的顺序即目标顺序；做了两重保护，避免拖拽回调给出残缺列表时
  /// 把分类**弄丢**：
  /// 1. 只保留确实存在的分类名，并去掉重复项；
  /// 2. 原列表里没被提到的分类，按原顺序补到末尾。
  void reorderCategories(List<String> ordered) {
    final seen = <String>{};
    final next = <String>[];
    for (final name in ordered) {
      if (categories.contains(name) && seen.add(name)) next.add(name);
    }
    for (final name in categories) {
      if (!seen.contains(name)) next.add(name);
    }
    if (_sameOrder(next, categories)) return;
    categories = next;
    _persistCategories();
    notifyListeners();
  }

  static bool _sameOrder(List<String> a, List<String> b) {
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (a[i] != b[i]) return false;
    }
    return true;
  }

  bool _isDuplicateCategory(String name, {String? ignore}) {
    if (name == kCategoryAll || name == kCategoryNone) return true;
    return categories.any((c) => c == name && c != ignore);
  }

  // ==================== 销售记录 ====================

  /// 某天的明细行列表（无记录返回空列表，不创建空记录）
  List<SaleItem> itemsOf(String date) => sales[date]?.items ?? [];

  /// 某天的日合计
  double dayTotal(String date) => sales[date]?.total ?? 0;

  /// [start, end] 闭区间内**有记录**的天，按日期倒序（最近的在前）。
  ///
  /// 供「查账」页使用：按关键字在历史明细里翻找，必须跨天，而不是只看某一天。
  List<DailyRecord> recordsInRange(String startKey, String endKey) {
    final list = sales.entries
        .where((e) =>
            e.key.compareTo(startKey) >= 0 &&
            e.key.compareTo(endKey) <= 0 &&
            e.value.items.isNotEmpty)
        .map((e) => e.value)
        .toList()
      ..sort((a, b) => b.date.compareTo(a.date));
    return list;
  }

  /// 新增 / 更新一行销售明细。
  ///
  /// 库存联动已随「库存功能」一并移除：本应用只记营业额，不跟踪库存。
  ///
  /// [deferSave] 供输入框使用：每敲一个字都会走到这里，传 true 让磁盘写入走
  /// 合并窗口（内存与 UI 仍是即时的），明细多时才不会打字发涩。
  /// 详见 [_persistSales]。
  void upsertSaleItem(String date, SaleItem newItem, {bool deferSave = false}) {
    final record = sales.putIfAbsent(date, () => DailyRecord(date: date));
    final idx = record.items.indexWhere((e) => e.id == newItem.id);
    if (idx >= 0) {
      record.items[idx] = newItem;
    } else {
      record.items.add(newItem);
    }
    _persistSales(coalesce: deferSave);
    notifyListeners();
  }

  /// 记录一件商品的销售：当天已有**同商品同计价方式**的行 → 数量+1 合并，
  /// 否则新建一行。
  ///
  /// 为什么不跨计价方式合并：一行零售价、一行批发价是两笔账，
  /// 合并会把两套单价揉成一个数字，事后谁也说不清卖的是什么价。
  ///
  /// 手动改过总价的行（抹零 / 改价）合并时，把那份总价理解为**该行的实际
  /// 单价**再按新数量等比放大：1 件手动 ¥5 → 再卖 1 件 = 2 件 ¥10。
  /// 旧实现直接沿用原总价，会出现「件数 +1、营业额却一分没涨」的漏记。
  ///
  /// 返回被新增（或合并进去）的那一行 id，供 UI 滚动定位到它。
  String recordSaleFromProduct(
    String date,
    Product product, {
    SalePriceMode mode = SalePriceMode.retail,
  }) {
    final record = sales[date];
    if (record != null) {
      final idx = record.items.indexWhere(
          (e) => e.productId == product.id && e.priceMode == mode);
      if (idx >= 0) {
        final it = record.items[idx];
        final q = it.quantity + 1;
        final double total = it.isManualMode
            ? (it.quantity > 0
                ? it.totalPrice / it.quantity * q
                : q * it.unitPrice)
            : q * it.unitPrice;
        final next = it.copy()
          ..quantity = q
          ..totalPrice = total;
        // 手动价的行合并后，把单价同步成「实际单价」，让单价 × 数量 = 总价重新自洽。
        // 否则单价还停在商品原价上，用户之后一按数量加减就会用旧单价把总价改掉
        // （例如抹零成 1 件 ¥5、单价字段仍是 ¥2，再点 + 就变成 3 件 ¥6）。
        if (it.isManualMode && q > 0) {
          next.unitPrice = total / q;
        }
        upsertSaleItem(date, next);
        return it.id;
      }
    }
    final item = SaleItem.fromProduct(product, mode: mode);
    upsertSaleItem(date, item);
    return item.id;
  }

  /// 删除一行销售明细。找不到返回 null。
  SaleItem? deleteSaleItem(String date, String itemId) {
    final record = sales[date];
    if (record == null) return null;
    final idx = record.items.indexWhere((e) => e.id == itemId);
    if (idx < 0) return null;
    final item = record.items.removeAt(idx);
    if (record.items.isEmpty) {
      sales.remove(date); // 清空当天则不保留空记录
    }
    _persistSales();
    notifyListeners();
    return item;
  }

  // ==================== 统计 ====================

  /// 按**月**聚合统计（含环比、商品排行、估算毛利）
  MonthlyStats monthlyStats(String yearMonth) => StatsCalculator.monthly(
        sales: sales,
        products: products,
        yearMonth: yearMonth,
      );

  /// 按**任意区间**聚合统计（含起止两天，环比对象为上一等长区间）
  MonthlyStats statsForRange(String startKey, String endKey, {String? label}) =>
      StatsCalculator.range(
        sales: sales,
        products: products,
        startKey: startKey,
        endKey: endKey,
        label: label ?? '$startKey – $endKey',
      );

  /// 按**年**聚合统计（12 个月完整列出）
  YearlyStats yearlyStats(String year) => StatsCalculator.yearly(
        sales: sales,
        products: products,
        year: year,
      );

  /// 商品维度排行（monthlyStats 的便捷入口）
  List<ProductRank> productStats(String yearMonth) =>
      monthlyStats(yearMonth).productRanking;

  // ==================== 赊账台账 ====================

  /// 赊账的登记顺序表，给排序当显式二级键用。
  ///
  /// **Dart 的 `List.sort` 不保证稳定**：只按日期或金额排的话，并列项的相对
  /// 顺序会随机漂移（催款列表看着像在乱跳）。用登记顺序兜底。
  Map<String, int> _creditOrder() {
    final m = <String, int>{};
    for (var i = 0; i < credits.length; i++) {
      m[credits[i].id] = i;
    }
    return m;
  }

  /// 未结清的赊账，按「挂得最久的排最前」（催款优先级）
  List<Credit> unsettledCredits() {
    final order = _creditOrder();
    final list = credits.where((c) => !c.settled).toList()
      ..sort((a, b) {
        final byDate = a.date.compareTo(b.date);
        return byDate != 0
            ? byDate
            : (order[a.id] ?? 0).compareTo(order[b.id] ?? 0);
      });
    return list;
  }

  /// 已结清的赊账，最近结清的排最前
  List<Credit> settledCredits() {
    final order = _creditOrder();
    final list = credits.where((c) => c.settled).toList()
      ..sort((a, b) {
        final byDate =
            (b.settledDate ?? b.date).compareTo(a.settledDate ?? a.date);
        return byDate != 0
            ? byDate
            : (order[a.id] ?? 0).compareTo(order[b.id] ?? 0);
      });
    return list;
  }

  /// 全部赊账按日期倒序（列表展示用）
  List<Credit> allCredits() {
    final order = _creditOrder();
    final list = List<Credit>.of(credits)
      ..sort((a, b) {
        final byDate = b.date.compareTo(a.date);
        return byDate != 0
            ? byDate
            : (order[a.id] ?? 0).compareTo(order[b.id] ?? 0);
      });
    return list;
  }

  /// 未收回的欠款合计
  double get unsettledCreditTotal => credits
      .where((c) => !c.settled)
      .fold(0.0, (sum, c) => sum + c.amount);

  /// 按客户聚合未结清欠款（「谁一共欠多少」），欠得多的排前面
  List<CreditByCustomer> creditsByCustomer() {
    final map = <String, List<Credit>>{};
    for (final c in unsettledCredits()) {
      final key = c.customer.trim().isEmpty ? '（未填写姓名）' : c.customer.trim();
      map.putIfAbsent(key, () => []).add(c);
    }
    final out = map.entries.map((e) {
      final list = e.value;
      final oldest = list
          .map((c) => c.date)
          .reduce((a, b) => a.compareTo(b) <= 0 ? a : b);
      return CreditByCustomer(
        customer: e.key,
        total: list.fold(0.0, (s, c) => s + c.amount),
        count: list.length,
        oldestDate: oldest,
      );
    }).toList()
      ..sort((a, b) {
        final byTotal = b.total.compareTo(a.total);
        // 显式二级键：欠得一样多的客户顺序不能每次都不一样
        //（**Dart 的 `List.sort` 不保证稳定**）。
        return byTotal != 0 ? byTotal : a.customer.compareTo(b.customer);
      });
    return out;
  }

  void addCredit(Credit c) {
    credits.add(c);
    _persistCredits();
    notifyListeners();
  }

  void updateCredit(Credit c) {
    final i = credits.indexWhere((e) => e.id == c.id);
    if (i >= 0) credits[i] = c;
    _persistCredits();
    notifyListeners();
  }

  void deleteCredit(String id) {
    credits.removeWhere((e) => e.id == id);
    _persistCredits();
    notifyListeners();
  }

  /// 标记结清（[date] 默认今天）
  void settleCredit(String id, {String? date}) {
    final i = credits.indexWhere((e) => e.id == id);
    if (i < 0) return;
    credits[i] = credits[i].copyWith(
      settled: true,
      settledDate: date ?? du.todayKey(),
    );
    _persistCredits();
    notifyListeners();
  }

  /// 撤销结清
  void unsettleCredit(String id) {
    final i = credits.indexWhere((e) => e.id == id);
    if (i < 0) return;
    credits[i] = credits[i].copyWith(settled: false, clearSettledDate: true);
    _persistCredits();
    notifyListeners();
  }

  // ==================== 跨 Tab 预填 ====================

  /// 商品页发起「记一笔」：RootPage 监听后切到营业额首页。
  void requestPrefill(String productId) {
    final p = findById(productId);
    if (p == null) return;
    salePrefill.value =
        SalePrefill(productId: p.id, name: p.name, unitPrice: p.retailPrice);
  }

  /// SalesPage 消费预填请求（返回后清空，避免重复入账）。
  SalePrefill? consumePrefill() {
    final v = salePrefill.value;
    salePrefill.value = null;
    return v;
  }

  // ==================== 备份 / 恢复 ====================

  /// 导出全部数据为单 JSON 字符串（v3：商品 + 分类 + 销售 + 赊账）
  ///
  /// [at] 可显式指定 `exportedAt`，便于云同步记住「这份就是我传上去的那份」。
  String exportBackup({DateTime? at}) => BackupCodec.encode(
        products: products,
        categories: categories,
        sales: sales,
        credits: credits,
        now: at,
      );

  /// 记下「刚刚成功备份过」，供首页提醒使用。
  void markBackedUp() {
    lastBackupAt = DateTime.now();
    _persistLastBackup();
    notifyListeners();
  }

  /// 距上次备份的天数；从未备份返回 null
  int? get daysSinceBackup {
    final t = lastBackupAt;
    return t == null ? null : DateTime.now().difference(t).inDays;
  }

  /// 从备份 JSON 恢复。
  ///
  /// 分三阶段，关键点是**确认解析全部成功之后才替换内存**，并且写盘过程带
  /// 「中断自愈」：
  /// ① 解析到临时变量并校验（坏行跳过并计数），失败不动任何数据；
  /// ② 先把当前数据写成「恢复前快照」，再置 `sk_restoring` 标记，最后整体替换；
  /// ③ 落盘成功后清除标记。
  ///
  /// 若在 ② 与 ③ 之间被杀进程，下次启动时 [load] 会看到标记仍在，用快照把
  /// 数据回滚 —— 磁盘上那份「新商品 + 旧营业额」的撕裂状态因此可以自愈。
  ///
  /// [allowDataLoss]：备份里可能缺少本机现有的数据（v2 老备份没有欠账字段、
  /// v3 备份的 credits 缺失或类型不对、或备份里没有任何营业额记录），恢复这类
  /// 备份会把本机的对应数据整体清空。默认拒绝并要求调用方先向用户确认，
  /// 用户确认后带 true 重来一次。
  Future<RestoreResult> importBackup(
    String jsonText, {
    bool allowDataLoss = false,
  }) async {
    final BackupPayload? payload;
    try {
      payload = BackupCodec.decode(jsonText);
    } catch (_) {
      // decode 内部已逐条容错，这里只是兜底，保证异常不外泄到界面
      return RestoreResult.fail('这不是备份文件，无法解析');
    }
    if (payload == null) {
      return RestoreResult.fail('这不是备份文件，无法解析');
    }

    // 保护：备份里一个商品都没有，而本地有 → 多半选错了文件，宁可不动
    if (payload.products.isEmpty && products.isNotEmpty) {
      return RestoreResult.fail('备份里没有任何商品，已取消恢复以保护现有数据');
    }

    // 保护：备份里没有任何营业额记录，而本机有 → 多半是文件被裁剪过或选错了，
    // 直接恢复会把本机历史营业额**整体清空**。旧实现只护了「备份无商品」，
    // 对营业额没有对称的护栏。
    if (payload.sales.isEmpty && sales.isNotEmpty && !allowDataLoss) {
      return RestoreResult.needsSalesConfirm(sales.length);
    }

    // 保护：备份里没有「可用的欠账数据」，而本机有 → 直接恢复会把现有欠账整体清空。
    // 不能只看 version < 3：v3 备份的 credits 键缺失、或被裁成别的类型时，
    // 解码同样只能给出空列表，旧判断会漏掉这条与 v2 同源的静默清空路径。
    if (!payload.hasCredits && credits.isNotEmpty && !allowDataLoss) {
      return RestoreResult.needsCreditConfirm(credits.length);
    }

    // ---- 阶段二：存快照 → 置标记 → 整体替换 ----
    final snapshot = exportBackup();
    // seeded / 序号不属于业务数据，不在备份里，回滚时单独还原
    final prevSeeded = seeded;
    final prevNextSeq = _nextSeq;

    // 快照必须先写成功：它是恢复被打断后唯一能回到原状态的东西。
    // 「置标记」也放进同一个 try —— 它同样在写盘，抛异常时不能让裸异常
    // 穿出 importBackup（调用方只会处理 RestoreResult）。
    try {
      await _writeRestoreSnapshot(snapshot);
      await _writeRestoring(true);
    } catch (_) {
      return RestoreResult.fail('无法写入恢复前快照，已取消恢复（请检查存储空间）');
    }

    products = payload.products;
    categories = payload.categories;
    sales = payload.sales;
    credits = payload.credits;
    seeded = true;
    _syncSeq();
    hasRestoreSnapshot = true;

    // 内存里的商品 / 销售整体换过了 → 派生缓存立即作废（成功与回滚路径都要）
    _productIndex = null;
    _recentCache = null;

    // ---- 阶段三：落盘；失败则**内存 + 磁盘一起回滚** ----
    try {
      await _writeAll();
      await _writeRestoring(false);
    } catch (_) {
      final rollback = BackupCodec.decode(snapshot);
      if (rollback != null) {
        products = rollback.products;
        categories = rollback.categories;
        sales = rollback.sales;
        credits = rollback.credits;
      }
      seeded = prevSeeded;
      _nextSeq = prevNextSeq;
      hasRestoreSnapshot = false;

      // 关键：必须把回滚后的内存**重新写回磁盘**。
      // 上面的多步写入里，前面几步可能已经成功提交（例如商品 / 分类已换成
      // 备份里的），此时若只回滚内存，磁盘上就留下「新商品 + 旧营业额」的
      // 撕裂状态，且快照也没写成功 —— 用户杀进程重启后原数据再也找不回来。
      try {
        await _writeAll();
        await _writeRestoring(false);
      } catch (_) {
        // 磁盘彻底不可写：标记留着，下次启动会再用快照回滚一次
        saveError = '保存失败，请立即导出备份';
      }
      notifyListeners();
      return RestoreResult.fail('写入失败，已回滚到恢复前的数据，请尽快导出备份确认');
    }

    // 这次恢复改动了本机数据 → 记为「有未同步改动」，静默同步会把它传上云。
    // （applyRemote 恢复成功后紧接着会清掉这个标记：那份本来就来自云端。）
    localDirty = true;
    lastLocalChangeAt = DateTime.now();
    _dataRev++;
    _persistLocalState();
    _scheduleAutoSync();

    notifyListeners();
    return RestoreResult.ok(
      productCount: products.length,
      dayCount: sales.length,
      skipped: payload.skipped,
      creditCount: credits.length,
    );
  }

  /// 撤销上一次恢复：把数据还原成「执行那次恢复之前」的样子。
  ///
  /// 实现方式说明：这里是把「恢复前快照」当成一份备份再恢复一次，而
  /// [importBackup] 会**先把当前数据存成新的快照**。因此连点两次「撤销恢复」
  /// 会切回上一次的状态（两个状态之间来回切），而不是层层回退。
  /// 单次撤销的场景够用；要支持多级撤销得改成快照栈。
  Future<bool> undoLastRestore() async {
    final prefs = await SharedPreferences.getInstance();
    final text = prefs.getString(_kRestoreSnapshot);
    if (text == null || text.isEmpty) return false;
    final r = await importBackup(text);
    return r.ok;
  }

  /// 恢复前预览：只统计数量，不构造模型、不改动任何状态。
  /// 返回 null 表示这不是一个可识别的备份文件。
  BackupPreview? previewBackup(String jsonText) => BackupCodec.preview(jsonText);

  // ==================== 坚果云同步 ====================

  void updateSyncConfig(NutstoreConfig c) {
    syncConfig = c;
    _persistSyncConfig();
    notifyListeners();
  }

  /// 测连通性
  Future<SyncResult> testSync() => NutstoreSync.test(syncConfig);

  /// 上传：本地 → 云端
  Future<SyncResult> syncUpload({bool force = false}) async {
    final at = DateTime.now();
    // 记下导出时的数据版本：上传期间用户若又改了数据，成功后不能清掉 dirty
    final exportedAtRev = _dataRev;

    // 上传前先确认「云端那份还是我们上次看到的那一份」。
    // 只比较服务端给出的文件时间是否变过，不做跨设备时钟比较。
    if (!force) {
      final mtime = await NutstoreSync.remoteModified(syncConfig);
      final changedSinceSeen = mtime != null &&
          !remoteIsOurs &&
          mtime != lastSeenRemoteMtime;
      if (changedSinceSeen) {
        return SyncResult.conflict(
            '云端那份备份比本机上次看到的更新（可能有另一台设备写过）。'
            '上传会把云端那份覆盖掉。');
      }
    }

    final text = exportBackup(at: at);
    final r = await NutstoreSync.upload(syncConfig, text);
    if (r.ok) {
      lastSyncAt = at;
      lastSyncedExportedAt = at.toIso8601String();
      lastSyncError = null;
      // 这份数据已经上云 → 不再是「未同步改动」（期间又改过则保留脏标记）
      if (_dataRev == exportedAtRev) {
        localDirty = false;
        lastLocalChangeAt = null;
        _persistLocalState();
      }
      // 记下上传后的远端文件时间，免得下次启动把自己的上传当成「别人改过」
      final m = await NutstoreSync.remoteModified(syncConfig);
      if (m != null) {
        lastSeenRemoteMtime = m;
        remoteIsOurs = false;
      } else {
        remoteIsOurs = true; // 读不到就先认定「远端现在是我们写的」
      }
      markBackedUp(); // 云端有备份 = 已备份，首页提醒随之消失
      _persistSyncSeen();
    } else {
      lastSyncError = r.message;
    }
    _persistSyncLast();
    notifyListeners();
    return r;
  }

  /// 退出 / 切后台时的自动上传（**尽力而为、静默失败**）。
  ///
  /// 只做**安全**上传：不带 force —— 云端若被别的设备改过（`conflict`），
  /// 直接放弃，绝不覆盖（那会悄悄把别处的新数据冲掉）。
  /// 本地没有未同步改动时直接跳过：没改东西就没什么可传的。
  /// 不弹提示：这是后台行为，用户在退出时不该被报错打扰。
  ///
  /// 30 秒内同步过就跳过：避免「按返回 → 按 Home → 锁屏」连着传三次。
  Future<void> autoUploadOnExit() async {
    if (kIsWeb || !syncConfig.isConfigured) return;
    if (!localDirty) return; // 本地没有未同步的改动
    if (!hasBusinessData) return;
    final last = lastSyncAt;
    if (last != null &&
        DateTime.now().difference(last) < const Duration(seconds: 30)) {
      return;
    }
    try {
      await syncUpload();
    } catch (_) {
      // 网络 / 配置问题一律静默 —— 退出路径不该因为上传失败卡住或弹错
    }
  }

  /// 拉取远端备份文本（不落地）。远端不存在返回 null。
  /// 失败抛 [SyncException]（带一句人话）。
  Future<RemoteFile?> fetchRemote() async {
    final f = await NutstoreSync.download(syncConfig);
    if (f != null) {
      lastSyncError = null;
      _persistSyncLast();
    }
    return f;
  }

  /// 把远端文本恢复进本地（内部走 importBackup，因此自带快照 + 可撤销）
  ///
  /// [allowDataLoss] 见 [importBackup]：备份里缺本机现有的数据时，
  /// 需用户确认后才继续。
  ///
  /// [remoteMtime] 调用方刚从云端读到文件头里的修改时间时可直接传入，
  /// 省掉一次多余的 PROPFIND。
  Future<RestoreResult> applyRemote(String text,
      {bool allowDataLoss = false, DateTime? remoteMtime}) async {
    final r = await importBackup(text, allowDataLoss: allowDataLoss);
    if (r.ok) {
      lastSyncAt = DateTime.now();
      lastSyncError = null;
      // 记住这份内容与远端版本，避免下次启动又把同一份当成「新的」
      lastSyncedExportedAt =
          previewBackup(text)?.exportedAt ?? lastSyncedExportedAt;
      // 本地数据已经被云端这份整体替换 → 不再有「未同步的本地改动」
      localDirty = false;
      lastLocalChangeAt = null;
      _persistLocalState();
      // importBackup 会安排一次防抖自动同步；这里是刚同步完的，别再多跑一轮
      _autoSyncDebounce?.cancel();
      _autoSyncDebounce = null;
      final m = remoteMtime ?? await NutstoreSync.remoteModified(syncConfig);
      if (m != null) {
        lastSeenRemoteMtime = m;
        remoteIsOurs = false;
      } else {
        remoteIsOurs = true;
      }
      _persistSyncSeen();
      _persistSyncLast();
      pendingRemotePreview = null;
      _pendingRemoteText = null;
      _pendingRemoteModified = null;
      notifyListeners();
    }
    return r;
  }

  /// 打开软件时的同步入口（RootPage 启动时调用）：**云端优先 —— 从网盘下载并覆盖本地**。
  ///
  /// 用户要求（2027-01-02）：「打开软件的时候从网盘将同步的数据下载并且覆盖本地数据」。
  /// 所以这里不做「谁新用谁」的时间比较，规则更简单、确定：
  /// - 云端有备份且不是本机刚同步过的那一份 → **直接下载覆盖本地**（不管谁的时间新）；
  /// - 云端有备份、但正好就是本机上次同步过的那份（云端没变）：
  ///   - 本地没改动 → 什么都不做；
  ///   - 本地有未上传的改动 → 把本地传上去（云端还是旧的，不能让旧数据把刚记的账盖掉）；
  /// - 云端还没有备份 → 本机有数据就上传；
  /// - 云端备份不完整（缺欠账 / 营业额）→ 拒绝覆盖，只记 `lastSyncError`。
  Future<void> syncOnOpen() => _syncEntry(cloudWinsOnOpen: true);

  /// 平时（切回前台 / 改完数据停顿 / 重试）的静默同步：**谁新用谁**。
  ///
  /// 流程只有一次 GET + 按需一次 PUT，不弹任何提示、不打断用户：
  /// 1. 直接 `GET` 云端备份（一次请求同时拿到内容和文件时间）；
  /// 2. 交给 [SyncPolicy.decide] 判断：上传 / 下载 / 不动；
  /// 3. 下载前再确认「等待网络期间用户没改过数据」——改过就放弃这次覆盖，
  ///    留到下一轮把本地改动传上去（绝不吞掉用户刚录入的内容）。
  Future<void> silentSync() => _syncEntry(cloudWinsOnOpen: false);

  Future<void> _syncEntry({required bool cloudWinsOnOpen}) async {
    if (kIsWeb || !syncConfig.isConfigured || !syncConfig.autoSync) return;
    if (!ready) return; // 还没 load 完，缓存状态不可信
    if (loadError != null) return; // 本机数据都读坏了，别拿它去覆盖云端

    // 同一次启动里多个入口（启动 + 生命周期回调）只跑一次
    final now = DateTime.now();
    final lastAttempt = _lastSyncAttemptAt;
    if (lastAttempt != null && now.difference(lastAttempt) < _kSyncThrottle) {
      return;
    }

    if (_syncing) {
      _syncQueued = true;
      _queuedCloudWins = cloudWinsOnOpen;
      return;
    }
    _syncing = true;
    _lastSyncAttemptAt = now;
    try {
      if (cloudWinsOnOpen) {
        await _runOpenSync();
      } else {
        await _runSilentSync();
      }
      if (lastSyncError == null) {
        _syncRetryCount = 0;
      } else {
        _scheduleSyncRetry(cloudWinsOnOpen); // 例如上传失败（syncUpload 返回 fail 不抛异常）
      }
    } catch (e) {
      // 静默：任何网络 / 配置异常都不该让启动弹错或卡住。
      // 仅把原因记进 lastSyncError，供用户在「备份与同步」页自查。
      lastSyncError = e is SyncException ? e.message : '同步出错：$e';
      notifyListeners();
      _scheduleSyncRetry(cloudWinsOnOpen);
    } finally {
      _syncing = false;
      if (_syncQueued) {
        _syncQueued = false;
        _lastSyncAttemptAt = null; // 排队补跑的这一轮不能被节流挡掉
        unawaited(_syncEntry(cloudWinsOnOpen: _queuedCloudWins));
      }
    }
  }

  /// 同步失败后择机重试（4s、8s），避免启动时一次网络抖动就整天不同步。
  /// 只重试有限次数；仍然失败就等下个触发点（切前台 / 改数据 / 下次打开）。
  void _scheduleSyncRetry(bool cloudWins) {
    if (_syncRetryCount >= _kMaxSyncRetries) return;
    _syncRetryCount++;
    _retryCloudWins = cloudWins;
    _syncRetryTimer?.cancel();
    _syncRetryTimer = Timer(Duration(seconds: 4 * _syncRetryCount), () {
      _syncRetryTimer = null;
      _lastSyncAttemptAt = null;
      unawaited(_syncEntry(cloudWinsOnOpen: _retryCloudWins));
    });
  }

  /// 打开软件专用：**云端优先，下载覆盖本地**
  Future<void> _runOpenSync() async {
    final remote = await NutstoreSync.download(syncConfig);
    final revAtFetch = _dataRev;
    if (remote == null) {
      // 云端还没有备份文件 → 本机有数据就传上去（首次使用）
      if (hasBusinessData) await syncUpload(force: true);
      return;
    }
    final preview = previewBackup(remote.content);
    if (preview == null) return; // 云端那份不是有效备份，不碰本机

    final remoteAt = preview.exportedAt == null
        ? null
        : DateTime.tryParse(preview.exportedAt!);
    final baseAt = lastSyncedExportedAt == null
        ? null
        : DateTime.tryParse(lastSyncedExportedAt!);
    final sameAsBase = baseAt != null &&
        remoteAt != null &&
        remoteAt.isAtSameMomentAs(baseAt);

    if (sameAsBase) {
      // 云端还是本机上次同步过的那份（别的设备没动过）
      if (localDirty && hasBusinessData) {
        await syncUpload(force: true); // 本地有没传的改动 → 传上去
        return;
      }
      _noteRemoteSeen(remote.lastModified);
      lastSyncError = null;
      _persistSyncLast();
      notifyListeners();
      return;
    }

    // 云端那份不是本机刚同步过的那份 → 以云端为准，下载覆盖本地
    if (_dataRev != revAtFetch) return; // 等待网络期间用户已录入 → 不覆盖
    final r = await applyRemote(
      remote.content,
      remoteMtime: remote.lastModified,
    );
    if (r.needsConfirm) {
      lastSyncError = '云端备份不完整（缺欠账或营业额数据），'
          '未自动覆盖本机 —— 请到「备份与同步」页确认';
      notifyListeners();
    }
  }

  Future<void> _runSilentSync() async {
    final remote = await NutstoreSync.download(syncConfig);
    final revAtFetch = _dataRev;
    final preview = remote == null ? null : previewBackup(remote.content);
    final remoteAt = preview?.exportedAt == null
        ? null
        : DateTime.tryParse(preview!.exportedAt!);
    final baseAt = lastSyncedExportedAt == null
        ? null
        : DateTime.tryParse(lastSyncedExportedAt!);

    final action = SyncPolicy.decide(
      remoteExists: remote != null,
      remoteExportedAt: remoteAt,
      baseExportedAt: baseAt,
      localDirty: localDirty,
      localChangeAt: lastLocalChangeAt,
      hasLocalData: hasBusinessData,
    );

    switch (action) {
      case SyncAction.none:
        // 已一致（或无事可做）：记下远端文件时间，方便退出上传时判断冲突
        if (remote != null) {
          _noteRemoteSeen(remote.lastModified);
          lastSyncError = null;
          _persistSyncLast();
          notifyListeners();
        }
        return;

      case SyncAction.upload:
        await syncUpload(force: true);
        return;

      case SyncAction.download:
        // 云端那份不是有效备份 → 不碰本机
        if (remote == null || preview == null) return;
        // 等网络期间用户又改了数据 → 放弃覆盖，下一轮把本地改动传上去
        if (_dataRev != revAtFetch) return;
        final r = await applyRemote(
          remote.content,
          remoteMtime: remote.lastModified,
        );
        if (r.needsConfirm) {
          // 云端备份不完整：宁可不动本机，也不静默清空欠账 / 营业额
          lastSyncError = '云端备份不完整（缺欠账或营业额数据），'
              '未自动覆盖本机 —— 请到「备份与同步」页确认';
          notifyListeners();
        }
        return;
    }
  }

  /// 记录「远端现在是这一版」（不改变本机数据）
  void _noteRemoteSeen(DateTime? mtime) {
    if (mtime == null) return;
    if (lastSeenRemoteMtime != mtime || remoteIsOurs) {
      lastSeenRemoteMtime = mtime;
      remoteIsOurs = false;
      _persistSyncSeen();
    }
  }

  /// 旧版启动自动同步入口（5.4.0 的 API 名）—— 等同于 [syncOnOpen]。
  Future<void> autoSyncOnStart() => syncOnOpen();

  /// 启动时的自动同步检查。
  ///
  /// **只读比对，绝不静默覆盖本地数据**：发现云端有一份「没见过」的备份时，
  /// 把预览挂在 [pendingRemotePreview] 上由 UI 提示，是否恢复由用户决定；
  /// 用户选「先用本机的」也会被持久化（[dismissPendingRemote]），不会每次
  /// 启动都来问一遍。
  ///
  /// 注：5.4.0 起启动改走 [autoSyncOnStart]（自动双向同步），本方法保留但
  /// 启动路径不再调用它。
  ///
  /// 先用 PROPFIND 看文件时间做廉价判断 —— 大多数启动到此就结束，不必下载
  /// 整份备份。只有文件确实变过才下载并比对内容标识。
  /// 配置类错误会写进 [lastSyncError] 让用户看见；纯网络抖动仍然静默。
  Future<void> checkRemote() async {
    if (kIsWeb || !syncConfig.autoSync || !syncConfig.isConfigured) return;
    try {
      final mtime = await NutstoreSync.remoteModified(syncConfig);
      if (mtime == null) return; // 云端还没有备份文件

      // 文件没动过、且确定是我们自己写的 → 无事可做
      if (!remoteIsOurs && mtime == lastSeenRemoteMtime) return;

      final f = await NutstoreSync.download(syncConfig);
      if (f == null) return;
      final preview = previewBackup(f.content);
      if (preview == null) return;

      // 内容就是我们上次同步过的那份 → 记下时间即可，不用打扰用户
      final expo = preview.exportedAt;
      if (expo != null && expo == lastSyncedExportedAt) {
        lastSeenRemoteMtime = mtime;
        remoteIsOurs = false;
        _persistSyncSeen();
        return;
      }

      lastSyncError = null;
      pendingRemotePreview = preview;
      _pendingRemoteText = f.content;
      _pendingRemoteModified = mtime;
      notifyListeners();
    } on SyncException catch (e) {
      // 配置类错误（密码错 / 路径错）必须让用户看见，
      // 否则自动同步一直静默失败，用户还以为一切正常。
      lastSyncError = e.message;
      notifyListeners();
    } catch (_) {
      // 网络类异常静默：不该因为一次断网就在首页弹错误
    }
  }

  /// 用户选择「先用本机的」：把这次看到的远端版本记为已阅，
  /// 否则下次启动还会拿同一份来问，用户会被训练成无脑点过。
  void dismissPendingRemote() {
    if (_pendingRemoteModified != null) {
      lastSeenRemoteMtime = _pendingRemoteModified;
      remoteIsOurs = false;
      _persistSyncSeen();
    }
    pendingRemotePreview = null;
    _pendingRemoteText = null;
    _pendingRemoteModified = null;
    notifyListeners();
  }

  /// 应用启动时挂起的云端备份
  Future<RestoreResult> applyPendingRemote({bool allowDataLoss = false}) async {
    final text = _pendingRemoteText;
    if (text == null) {
      return RestoreResult.fail('没有待恢复的云端备份');
    }
    return applyRemote(text, allowDataLoss: allowDataLoss);
  }

  // ==================== 商品 CSV 导入 / 导出 ====================

  /// 导出全部商品为 CSV 文本（带表头）
  String exportCsv() {
    final rows = <List<String>>[Product.csvHeader];
    for (final p in products) {
      rows.add(p.toCsvRow());
    }
    return const CsvCodec().encode(rows);
  }

  /// 按条码合并导入商品。
  ///
  /// 已有条码 → 覆盖名称/分类/价格等字段，但**不碰库存字段**：库存已不再对外
  /// 使用，保留该字段只是为了避免销毁用户已有的历史数据。
  ///
  /// 价格字段为 0 时**保留原值**：CSV 里的空单元格会被解析成 0，直接覆盖会把
  /// 用户填好的零售价/进价静默清零（0 也不是合法的零售价）。
  ImportResult importProducts(List<Product> incoming) {
    int overwritten = 0, added = 0, skipped = 0;
    for (final p in incoming) {
      if (p.name.isEmpty && p.barcode.isEmpty) {
        skipped++;
        continue;
      }
      if (p.barcode.isNotEmpty) {
        final existing = findByBarcode(p.barcode);
        if (existing != null) {
          // 与价格字段保持一致：CSV 的空单元格解析出来是空串 / 0，无条件覆盖
          // 会把用户填好的名称、分类、品牌**静默清空**。空值一律保留原值
          // （确实想把分类清空的话，在 CSV 里写「未分类」即可）。
          if (p.name.isNotEmpty) existing.name = p.name;
          if (p.category.isNotEmpty) existing.category = p.category;
          if (p.brand.isNotEmpty) existing.brand = p.brand;
          existing.barcode = p.barcode;
          if (p.wholesalePrice > 0) existing.wholesalePrice = p.wholesalePrice;
          if (p.purchasePrice > 0) existing.purchasePrice = p.purchasePrice;
          if (p.retailPrice > 0) existing.retailPrice = p.retailPrice;
          overwritten++;
          continue;
        }
      }
      products.add(Product(
        id: _allocId(),
        name: p.name,
        category: p.category,
        brand: p.brand,
        barcode: p.barcode,
        wholesalePrice: p.wholesalePrice,
        purchasePrice: p.purchasePrice,
        retailPrice: p.retailPrice,
      ));
      added++;
    }
    _persistProducts();
    _persistNextSeq();
    notifyListeners();
    return ImportResult(overwritten: overwritten, added: added, skipped: skipped);
  }

  // ==================== 持久化 ====================

  /// 统一的落盘入口：**绝不静默吞掉失败**。
  ///
  /// 旧实现所有 `_persist*` 都不 await、不捕获异常，磁盘写失败或 Web 端
  /// localStorage 配额超限时改动直接丢失，而界面早已弹出「已保存」。
  /// 这里失败会写入 [saveError] 并通知 UI，提示用户立即导出备份。
  void _save(Future<void> Function() write) {
    write().then((_) {
      if (saveError != null) {
        saveError = null;
        notifyListeners();
      }
    }, onError: (Object _) {
      saveError = '保存失败，请立即导出备份';
      notifyListeners();
    });
  }

  /// 把还在合并窗口里的改动立即写盘。
  ///
  /// App 退到后台 / 即将退出时调用，避免「用户刚打完最后一个字就切走、
  /// 进程随后被杀」这一小段时间窗内的改动丢失。
  void flushPendingSaves() {
    final t = _salesSaveTimer;
    if (t == null) return;
    t.cancel();
    _salesSaveTimer = null;
    _save(_writeSales);
  }

  // 下面这组 `_persist*` 供各变更路径「发射后不管」地调用（自带失败捕获）。
  void _persistProducts() {
    _markLocalChanged();
    _productIndex = null; // 商品库变了 → id 索引与「最近常卖」缓存一并作废
    _recentCache = null;
    _save(_writeProducts);
  }

  void _persistCategories() {
    _markLocalChanged();
    _save(_writeCategories);
  }

  /// 业务数据被改动了：记脏（供静默同步判断）+ 安排一次防抖自动同步。
  ///
  /// 只在四个业务 `_persist*` 入口调用。恢复备份 / 静默拉取走 `_writeAll`，
  /// 不经过这里 —— 它们不是「本地新增改动」，不能被标脏。
  void _markLocalChanged() {
    localDirty = true;
    lastLocalChangeAt = DateTime.now();
    _dataRev++;
    _save(_writeLocalState);
    _scheduleAutoSync();
  }

  /// 本地改动后延迟自动同步（停顿 [_kAutoSyncDelay] 才同步，连续打字只算一次）
  void _scheduleAutoSync() {
    if (kIsWeb || !syncConfig.isConfigured || !syncConfig.autoSync) return;
    _autoSyncDebounce?.cancel();
    _autoSyncDebounce = Timer(_kAutoSyncDelay, () {
      _autoSyncDebounce = null;
      unawaited(silentSync());
    });
  }

  /// 销售记录的落盘入口。
  ///
  /// [coalesce] = true 时**只把磁盘写入**合并到一个短窗口内（内存与 UI 通知
  /// 仍是即时的，所以打字看不到延迟）。
  ///
  /// 为什么需要：名称 / 单价 / 数量输入框每敲一个字都会走 [upsertSaleItem]，
  /// 而 [_writeSales] 是「jsonEncode 整个 sales」+ 写盘 —— 明细上百条时，
  /// 每次按键都做一遍全量序列化，输入明显发涩。
  ///
  /// 代价：窗口期内的改动若进程被杀会丢。因此**只有输入路径**传 coalesce，
  /// 其余（新增行 / 删除 / 点一下记一笔 / 恢复备份 / 结算欠账）一律立即落盘。
  void _persistSales({bool coalesce = false}) {
    _markLocalChanged();
    _recentCache = null; // 销售历史变了 → 「最近常卖」要重算
    if (!coalesce) {
      _salesSaveTimer?.cancel();
      _salesSaveTimer = null;
      _save(_writeSales);
      return;
    }
    _salesSaveTimer?.cancel();
    _salesSaveTimer = Timer(_kSalesSaveWindow, () {
      _salesSaveTimer = null;
      _save(_writeSales);
    });
  }

  void _persistCredits() {
    _markLocalChanged();
    _save(_writeCredits);
  }
  void _persistSeeded() => _save(_writeSeeded);
  void _persistNextSeq() => _save(_writeNextSeq);
  void _persistLastBackup() => _save(_writeLastBackup);
  void _persistSyncConfig() => _save(_writeSyncConfig);
  void _persistSyncLast() => _save(_writeSyncLast);
  void _persistSyncSeen() => _save(_writeSyncSeen);
  void _persistLocalState() => _save(_writeLocalState);

  // 下面这组是真正的写入实现，失败会向上抛，供需要 `await` 的流程
  // （如恢复备份）使用，以便失败时回滚。

  /// 一次性把全部业务数据写盘。
  ///
  /// 恢复流程专用：多步分开写时，中途失败会留下「一半新一半旧」的磁盘状态，
  /// 所以提交路径和回滚路径都用这一把入口，尽量收敛到「全有或全无」。
  Future<void> _writeAll() async {
    final steps = <Future<void> Function()>[
      _writeProducts,
      _writeCategories,
      _writeSales,
      _writeCredits,
      _writeSeeded,
      _writeNextSeq,
    ];
    for (var i = 0; i < steps.length; i++) {
      if (debugFailWriteStep == i + 1) {
        // 只失败一次：回滚时的第二次写入必须能真正落盘
        debugFailWriteStep = 0;
        throw StateError('注入的写盘失败（仅测试）');
      }
      await steps[i]();
    }
  }

  /// 仅供测试：模拟 `_writeAll()` 执行到第 n 步时写盘失败。
  ///
  /// 用来验证恢复流程的失败回滚确实是**内存 + 磁盘一起回滚**，
  /// 而不是只把内存改回去、把「一半新一半旧」留在磁盘上。
  /// 设为 0（默认）表示不注入失败。
  @visibleForTesting
  int debugFailWriteStep = 0;

  Future<void> _writeProducts() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(
        _kProducts, jsonEncode(products.map((p) => p.toJson()).toList()));
  }

  Future<void> _writeCategories() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setStringList(_kCategories, categories);
  }

  Future<void> _writeSales() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(
        _kSales, jsonEncode(sales.map((k, v) => MapEntry(k, v.toJson()))));
  }

  Future<void> _writeCredits() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(
        _kCredits, jsonEncode(credits.map((c) => c.toJson()).toList()));
  }

  Future<void> _writeSeeded() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(_kSeeded, seeded);
  }

  Future<void> _writeNextSeq() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setInt(_kNextSeq, _nextSeq);
  }

  Future<void> _writeLastBackup() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(
        _kLastBackup, lastBackupAt?.toIso8601String() ?? '');
  }

  Future<void> _writeRestoreSnapshot(String text) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_kRestoreSnapshot, text);
  }

  /// 「正在恢复」标记：置上之后如果进程被杀，下次启动 load() 会用快照回滚
  Future<void> _writeRestoring(bool value) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(_kRestoring, value);
  }

  Future<void> _writeSyncConfig() async {
    final prefs = await SharedPreferences.getInstance();
    // Web 端不放凭据（同步在 Web 上本来就用不了，设置页也不提供填写入口）
    await prefs.setString(
        _kSyncConfig, jsonEncode(syncConfig.toJson(includeSecret: !kIsWeb)));
  }

  Future<void> _writeSyncLast() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_kSyncLast, lastSyncAt?.toIso8601String() ?? '');
  }

  Future<void> _writeSyncSeen() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(
        _kSyncSeen,
        jsonEncode({
          'mtime': lastSeenRemoteMtime?.toIso8601String(),
          'ours': remoteIsOurs,
          'expo': lastSyncedExportedAt,
        }));
  }

  Future<void> _writeLocalState() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(
        _kLocalState,
        jsonEncode({
          'dirty': localDirty,
          'at': lastLocalChangeAt?.toIso8601String(),
        }));
  }
}

/// 导入结果
class ImportResult {
  ImportResult(
      {required this.overwritten, required this.added, required this.skipped});

  final int overwritten; // 有条码且已存在 → 覆盖
  final int added; // 新条码 / 空条码 → 追加
  final int skipped; // 名称与条码都为空 → 跳过
}
