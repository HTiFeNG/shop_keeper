import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../services/store_service.dart';
import '../theme/app_theme.dart';
import '../widgets/app_snackbar.dart';
import 'product_manage_page.dart';
import 'sales_page.dart';

/// 根页面：底部两 Tab（营业额 / 商品）。
///
/// - IndexedStack 保持各页状态，切换不丢失；
/// - 监听 [StoreService.salePrefill]：商品页「记一笔」→ 自动切到营业额首页，
///   由 SalesPage 消费预填（见 SalePage._consumePrefill）。
class RootPage extends StatefulWidget {
  const RootPage({super.key});

  @override
  State<RootPage> createState() => _RootPageState();
}

class _RootPageState extends State<RootPage> with WidgetsBindingObserver {
  int _tab = 0;

  /// 上一次按返回键的时间戳（用于「再按一次退出」两级容错）
  DateTime? _lastBackPress;

  StoreService get store => StoreService.instance;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    store.load().then((_) {
      // 启动即静默同步：与云端比一次，该下载下载、该上传上传（见 silentSync）
      unawaited(store.silentSync());
    });
    // 商品页发起「记一笔」→ 切到营业额首页（SalesPage 监听 salePrefill 消费）
    store.salePrefill.addListener(_onPrefill);
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    // 切到后台 = 用户「离开」了（退出前的最后一步）：有未同步改动才推一份到云端。
    // 监听 paused 而不是 inactive —— 后者太频繁（下拉通知栏 / 来电都会触发）。
    if (state == AppLifecycleState.paused) {
      unawaited(store.autoUploadOnExit());
    }
    // 切回前台 = 用户又「打开」了：静默拉一次云端最新的数据。
    // 这样在另一台设备上记的账，切回来就能看到，不用重启 App。
    if (state == AppLifecycleState.resumed) {
      unawaited(store.silentSync());
    }
  }

  void _onPrefill() {
    if (StoreService.instance.salePrefill.value != null && mounted) {
      setState(() => _tab = 0);
    }
  }

  /// 安卓返回键容错：防止误触直接退出。
  /// - 非营业额 Tab → 切回营业额（不弹提示）；
  /// - 已在营业额 → 首次提示「再按一次退出」，2.5 秒内再按才真正退出。
  void _handleBack() {
    if (_tab != 0) {
      setState(() => _tab = 0);
      _lastBackPress = null;
      return;
    }
    final now = DateTime.now();
    final last = _lastBackPress;
    if (last != null && now.difference(last) < const Duration(milliseconds: 2500)) {
      _lastBackPress = null; // 退出前重置，避免退出动画期间误判
      _exitApp();
      return;
    }
    _lastBackPress = now;
    showToast(context, '再按一次退出应用');
    // 「再按一次退出」的提示一出来就开始后台上传 —— 用户可能直接切走，
    // 不按第二次。这比等到真退出时才传更可靠。
    unawaited(store.autoUploadOnExit());
  }

  /// 真正退出：**直接退**，不等上传。
  ///
  /// 用户要求（2027-01-02）：「不要退出时停留 2s，直接退出，不管数据上传是否成功」。
  /// 上传只是尽力发出 —— 上一次按返回键时已经发起过一次，这里再发一次就退。
  void _exitApp() {
    unawaited(store.autoUploadOnExit());
    SystemNavigator.pop();
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    StoreService.instance.salePrefill.removeListener(_onPrefill);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return PopScope(
      canPop: false,
      onPopInvokedWithResult: (didPop, result) {
        if (!didPop) _handleBack();
      },
      child: Scaffold(
        body: ListenableBuilder(
          listenable: StoreService.instance,
          builder: (context, _) {
            final store = StoreService.instance;
            if (!store.ready) {
              // 首次加载数据时显示启动画面
              return Center(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    CircularProgressIndicator(),
                    SizedBox(height: 14),
                    Text('店铺管家', style: AppTheme.pageTitle),
                  ],
                ),
              );
            }
            return IndexedStack(
              index: _tab,
              children: const [
                SalesPage(),
                ProductManagePage(),
              ],
            );
          },
        ),
        bottomNavigationBar: ListenableBuilder(
          listenable: StoreService.instance,
          builder: (context, _) {
            final ready = StoreService.instance.ready;
            return NavigationBar(
              selectedIndex: _tab,
              // 数据还没加载完时先别让用户点（点了也不会切页面）
              onDestinationSelected:
                  ready ? (i) => setState(() => _tab = i) : null,
              height: 68,
              destinations: const [
                NavigationDestination(
                  icon: Icon(Icons.receipt_long_outlined),
                  selectedIcon: Icon(Icons.receipt_long),
                  label: '营业额',
                ),
                NavigationDestination(
                  icon: Icon(Icons.inventory_2_outlined),
                  selectedIcon: Icon(Icons.inventory_2),
                  label: '商品',
                ),
              ],
            );
          },
        ),
      ),
    );
  }
}
