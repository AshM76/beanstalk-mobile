import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_svg/flutter_svg.dart';
import 'package:intl/intl.dart';
import 'pages/lessons/lessons_page.dart';
import 'pages/stocks/stock_search_page.dart';
import 'pages/stocks/stock_detail_page.dart';
import 'pages/contests/contests_page.dart';
import 'pages/profile/profile_page.dart';
import 'pages/onboarding/onboarding_flow.dart';
import 'pages/notifications/notifications_page.dart';
import 'pages/groups/groups_page.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'services/api/auth_token_storage.dart';
import 'services/portfolio/portfolio_service.dart';
import 'models/holding.dart';
import 'services/notification/notification_service.dart';
import 'services/group/group_service.dart';
import 'services/api/api_service.dart';
import 'services/notification/push_service.dart';
import 'package:firebase_core/firebase_core.dart';
import 'services/market/market_service.dart';
import 'utils/contest_color.dart';
import 'data/cash_tips.dart';
import 'pages/auth/login_page.dart';
import 'widgets/asset_class_chip.dart';
import 'widgets/cash_advisor_sheet.dart';
import 'models/asset_class.dart';

/// Context-free navigation + messaging, so ApiService can bounce an expired
/// session to login (and toast) without holding a BuildContext.
final GlobalKey<NavigatorState> navigatorKey = GlobalKey<NavigatorState>();
final GlobalKey<ScaffoldMessengerState> scaffoldMessengerKey =
    GlobalKey<ScaffoldMessengerState>();

/// Switch the main bottom-nav to a tab by index from anywhere in the app.
/// Registered by [HomeScreen] while it's mounted; null otherwise (so callers
/// no-op safely). Used e.g. by the contest learning-gate to send a user to the
/// Learn tab (index 3). Tab order: 0 Home · 1 Contests · 2 Trade · 3 Learn ·
/// 4 Groups · 5 Profile.
void Function(int index)? goToMainTab;

/// Index of the Learn tab in [HomeScreen]'s bottom nav.
const int kLearnTabIndex = 3;

void main() async {
  WidgetsFlutterBinding.ensureInitialized();
  await SystemChrome.setPreferredOrientations([
    DeviceOrientation.portraitUp,
  ]);

  // In debug mode, clear any persisted auth so the app always boots to the
  // login screen with a fresh device identity. Prevents stale JWTs or
  // leftover user ids from earlier builds from tripping auth flows. The
  // device userId is regenerated inside ApiService().init() below.
  if (kDebugMode) {
    final prefs = await SharedPreferences.getInstance();
    await prefs.remove('api_jwt');
    await prefs.remove('api_user_id');
    await prefs.remove('api_user_name');
    // Auth now lives in secure storage (Keychain/Keystore); wipe it too, or
    // debug builds would start keeping sessions across launches.
    await AuthTokenStorage.instance.deleteAll();
    debugPrint('[main] debug build — cleared persisted auth state');
  }

  // Load/persist the device-scoped userId + any cached JWT before any
  // service touches the API. The base URL is resolved from AppConfig (the
  // single source of truth: --dart-define=API_BASE_URL, defaulting to the
  // production Fly.io host), so no override is needed here — ApiService
  // already reads AppConfig.apiBaseUrl by default.
  await ApiService().init();

  // Push notifications (mobile only; no-op on web). Firebase reads the native
  // config files (GoogleService-Info.plist / google-services.json). PushService
  // registers the device token with the backend once a user is authenticated,
  // and re-registers after login (see login/signup flows).
  if (!kIsWeb) {
    try {
      await Firebase.initializeApp();
      await PushService.instance.start();
    } catch (e) {
      debugPrint('[main] push init skipped: $e');
    }
  }

  // When any protected call 401s (expired/invalid token), ApiService clears
  // the session and calls this: tell the user, then reset the nav stack to
  // login. pushNamedAndRemoveUntil lands on login exactly once, so this is
  // safe even if it's already showing.
  ApiService().onUnauthorized = () {
    scaffoldMessengerKey.currentState?.showSnackBar(
      const SnackBar(content: Text('Session expired — please sign in again.')),
    );
    navigatorKey.currentState?.pushNamedAndRemoveUntil('/login', (_) => false);
  };

  runApp(const BeanstalkApp());
}

class BeanstalkApp extends StatelessWidget {
  const BeanstalkApp({super.key});
  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'Beanstalk',
      navigatorKey: navigatorKey,
      scaffoldMessengerKey: scaffoldMessengerKey,
      debugShowCheckedModeBanner: false,
      theme: ThemeData(
        colorScheme: ColorScheme.fromSeed(
          seedColor: const Color(0xFF2E7D32),
          primary: const Color(0xFF2E7D32),
        ),
        useMaterial3: true,
      ),
      home: const SplashScreen(),
      routes: {
        '/home': (_) => const HomeScreen(),
        '/login': (_) => const LoginPage(),
      },
    );
  }
}

class SplashScreen extends StatefulWidget {
  const SplashScreen({super.key});
  @override
  State<SplashScreen> createState() => _SplashScreenState();
}

class _SplashScreenState extends State<SplashScreen> {
  @override
  void initState() {
    super.initState();
    Future.delayed(const Duration(seconds: 2), () async {
      if (!mounted) return;

      // Auth gate: send unauthenticated users to login first.
      if (!ApiService().isAuthenticated) {
        Navigator.pushReplacement(
          context,
          MaterialPageRoute(builder: (_) => const LoginPage()),
        );
        return;
      }

      // Onboarding gate: send new users through age/risk profile.
      final done = await isOnboardingComplete();
      if (!mounted) return;
      Navigator.pushReplacement(
        context,
        MaterialPageRoute(
          builder: (_) => done ? const HomeScreen() : const OnboardingFlow(),
        ),
      );
    });
  }

  @override
  Widget build(BuildContext context) {
    return const Scaffold(
      backgroundColor: Color(0xFF2E7D32),
      body: Center(
        child: Column(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            Text('🌱', style: TextStyle(fontSize: 80)),
            SizedBox(height: 16),
            Text('Beanstalk',
                style: TextStyle(
                    color: Colors.white,
                    fontSize: 36,
                    fontWeight: FontWeight.bold)),
            SizedBox(height: 8),
            Text('Learn. Trade. Compete.',
                style: TextStyle(color: Colors.white70, fontSize: 16)),
          ],
        ),
      ),
    );
  }
}

// ── Home Screen ───────────────────────────────────────────────────────────────

class HomeScreen extends StatefulWidget {
  const HomeScreen({super.key});
  @override
  State<HomeScreen> createState() => _HomeScreenState();
}

class _HomeScreenState extends State<HomeScreen> {
  int _index = 0;
  int _groupCount = 0;
  // Keys let us call reload() on LessonsPage and ProfilePage when their tabs
  // are selected, ensuring XP is always up-to-date without relying solely on initState.
  final _lessonsKey   = GlobalKey<LessonsPageState>();
  final _profileKey   = GlobalKey<ProfilePageState>();
  final _dashboardKey = GlobalKey<_DashboardPageState>();

  @override
  void initState() {
    super.initState();
    _loadGroupCount();
    // Let the rest of the app switch tabs (e.g. contest gate → Learn).
    goToMainTab = _selectTab;
  }

  @override
  void dispose() {
    if (goToMainTab == _selectTab) goToMainTab = null;
    super.dispose();
  }

  /// Switch to bottom-nav tab [i] and run the same per-tab refresh the nav bar
  /// does on tap, so programmatic switches stay consistent with user taps.
  void _selectTab(int i) {
    if (!mounted) return;
    setState(() => _index = i);
    if (i == 0) _dashboardKey.currentState?.reload();
    if (i == 3) _lessonsKey.currentState?.reload();
    if (i == 4) _loadGroupCount();
    if (i == 5) _profileKey.currentState?.reload();
  }

  Future<void> _loadGroupCount() async {
    final count = await GroupService.joinedCount();
    if (!mounted) return;
    setState(() => _groupCount = count);
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      body: IndexedStack(
        index: _index,
        children: [
          DashboardPage(key: _dashboardKey),
          const ContestsPage(),
          const StockSearchPage(),
          LessonsPage(key: _lessonsKey),
          const GroupsPage(),
          ProfilePage(key: _profileKey),
        ],
      ),
      bottomNavigationBar: BottomNavigationBar(
        currentIndex: _index,
        onTap: _selectTab,
        type: BottomNavigationBarType.fixed,
        selectedItemColor: const Color(0xFF2E7D32),
        unselectedItemColor: Colors.grey,
        items: [
          const BottomNavigationBarItem(icon: Icon(Icons.home_outlined),           activeIcon: Icon(Icons.home),           label: 'Home'),
          const BottomNavigationBarItem(icon: Icon(Icons.emoji_events_outlined),   activeIcon: Icon(Icons.emoji_events),   label: 'Contests'),
          const BottomNavigationBarItem(icon: Icon(Icons.search_outlined),         activeIcon: Icon(Icons.search),         label: 'Trade'),
          const BottomNavigationBarItem(icon: Icon(Icons.school_outlined),         activeIcon: Icon(Icons.school),         label: 'Learn'),
          BottomNavigationBarItem(
            icon: _groupCount > 0
                ? Badge(
                    label: Text('$_groupCount',
                        style: const TextStyle(fontSize: 10, color: Colors.white)),
                    backgroundColor: const Color(0xFF2E7D32),
                    child: const Icon(Icons.group_outlined))
                : const Icon(Icons.group_outlined),
            activeIcon: const Icon(Icons.group),
            label: 'Groups',
          ),
          const BottomNavigationBarItem(icon: Icon(Icons.person_outline),          activeIcon: Icon(Icons.person),         label: 'Profile'),
        ],
      ),
    );
  }
}

// ── Dashboard Page ────────────────────────────────────────────────────────────

class DashboardPage extends StatefulWidget {
  const DashboardPage({super.key});
  @override
  State<DashboardPage> createState() => _DashboardPageState();
}

/// Lightweight descriptor used by the dashboard's portfolio switcher.
/// `id` is null for the main portfolio, or a contest_id for a contest.
class _PortfolioChoice {
  final String? id;
  final String label;
  const _PortfolioChoice({required this.id, required this.label});
  bool get isMain => id == null;
}

/// Fractional-aware quantity formatting for a holding. Uses the asset's
/// `quantityDecimals` (4 for stocks/ETFs, 6 for crypto) and trims trailing
/// zeros so "5.0000" renders as "5" and "0.5000" as "0.5".
String _fmtHoldingQty(Holding h) {
  final s = h.quantity.toStringAsFixed(h.assetClass.quantityDecimals);
  if (!s.contains('.')) return s;
  return s.replaceFirst(RegExp(r'0+$'), '').replaceFirst(RegExp(r'\.$'), '');
}

/// Unit suffix for a holding row: " share", " shares" for stocks/ETFs
/// (fractional-aware — "0.5 shares"), " BTC" etc. for crypto.
String _holdingUnit(Holding h) {
  if (h.assetClass == AssetClass.crypto) return ' ${h.symbol}';
  return ' share${h.quantity == 1 ? '' : 's'}';
}

class _DashboardPageState extends State<DashboardPage> {
  static const _featured = ['AAPL', 'MSFT', 'GOOGL', 'NVDA', 'SPY'];
  static final _currency = NumberFormat.currency(locale: 'en_US', symbol: '\$');

  double _cash          = 10000;
  double _holdingsValue = 0;
  double _todayGain     = 0;
  Map<String, Holding> _holdings = {};
  int _unreadNotifs = 0;
  // First name from the auth response (ApiService.userName). Null until the
  // user has logged in on a build that captures it — falls back to the
  // 'Beanstalk' app-bar title in that case.
  String? _firstName;

  // Live prices keyed by symbol, populated from MarketService on every
  // portfolio reload. Anything not in this map falls back to the catalog
  // price in kAllStocks (stale) or the holding's avg cost as a last resort.
  Map<String, double> _livePrices = const {};

  // Portfolio switcher state.
  //   _choices      — always starts with the Main portfolio, then one entry
  //                   per contest the user has joined (read from the
  //                   SharedPreferences cache maintained by contests_page).
  //   _selectedIdx  — index into _choices; 0 = main.
  List<_PortfolioChoice> _choices = const [_PortfolioChoice(id: null, label: 'My Portfolio')];
  int _selectedIdx = 0;

  _PortfolioChoice get _selected => _choices[_selectedIdx];

  @override
  void initState() {
    super.initState();
    _loadChoicesAndPortfolio();
    _loadUnreadCount();
    _loadFirstName();
  }

  Future<void> _loadFirstName() async {
    final full = ApiService().userName;
    if (full == null || full.trim().isEmpty) return;
    final first = full.trim().split(RegExp(r'\s+')).first;
    if (!mounted) return;
    setState(() => _firstName = first);
  }

  String get _greeting {
    final h = DateTime.now().hour;
    if (h < 12) return 'Good morning';
    if (h < 18) return 'Good afternoon';
    return 'Good evening';
  }

  Future<void> reload() async {
    await _loadChoicesAndPortfolio();
    await _loadUnreadCount();
  }

  /// Rebuild the portfolio switcher from scratch (picks up newly-joined
  /// contests) and then reload whichever portfolio is currently selected.
  /// Preserves the user's selection across reloads when possible.
  Future<void> _loadChoicesAndPortfolio() async {
    // Home shows the user's MAIN portfolio only. Each contest now has its own
    // themed workspace (the Portfolio tab inside the contest's detail screen),
    // so the dashboard no longer mixes portfolios — removing the "which
    // portfolio am I looking at?" ambiguity. The single-choice switcher below
    // stays hidden (it only renders when there's more than one choice).
    if (!mounted) return;
    setState(() {
      _choices = const [_PortfolioChoice(id: null, label: 'My Portfolio')];
      _selectedIdx = 0;
    });
    await _loadPortfolio();
  }

  void _selectPortfolio(int idx) {
    if (idx == _selectedIdx) return;
    setState(() => _selectedIdx = idx);
    _loadPortfolio();
  }

  Future<void> _loadUnreadCount() async {
    final count = await NotificationService.unreadCount();
    if (!mounted) return;
    setState(() => _unreadNotifs = count);
  }

  Future<void> _openNotifications() async {
    await Navigator.push(
      context,
      MaterialPageRoute(builder: (_) => const NotificationsPage()),
    );
    // Refresh badge after returning
    _loadUnreadCount();
  }

  Future<void> _loadPortfolio() async {
    final contestId = _selected.id;
    debugPrint('[Dashboard._loadPortfolio] called  mounted=$mounted  contest=${contestId ?? "main"}');
    final data = await PortfolioService.load(contestId: contestId);
    if (!mounted) {
      debugPrint('[Dashboard._loadPortfolio] BAILED — not mounted');
      return;
    }

    debugPrint('[Dashboard._loadPortfolio] cash=${data.cash}  holdingsCount=${data.holdings.length}  keys=${data.holdings.keys.toList()}');

    // Fetch live prices for every symbol we're about to render: all holdings
    // (for valuations and today's gain) and the featured row (for Market
    // Today). Batched into a single backend call.
    final neededSymbols = <String>{
      ...data.holdings.keys,
      ..._featured,
    }.toList();
    final livePrices = await MarketService.getPrices(neededSymbols);
    if (!mounted) return;

    double holdingsValue = 0;
    double todayGain     = 0;
    for (final holding in data.holdings.values) {
      final live = livePrices[holding.symbol];
      final catalog = kAllStocks
          .where((s) => s.symbol == holding.symbol)
          .firstOrNull;
      final price = live ?? catalog?.price ?? holding.avgCost;
      holdingsValue += holding.quantity * price;
      // Today's gain still relies on the catalog's mock changePercent (we
      // don't have an intraday delta from Alpaca here). When a live price
      // is present, scale the catalog's percentage against it so the
      // number at least moves with the real price.
      if (catalog != null) {
        todayGain += holding.quantity * (price * catalog.changePercent / 100);
      }
      debugPrint(
        '[Dashboard._loadPortfolio]   → ${holding.symbol} '
        'qty=${holding.quantity} live=${live ?? "<miss>"} price=$price',
      );
    }

    setState(() {
      _cash          = data.cash;
      _holdings      = data.holdings;
      _holdingsValue = holdingsValue;
      _todayGain     = todayGain;
      _livePrices    = livePrices;
    });
    debugPrint('[Dashboard._loadPortfolio] setState done  _holdings.length=${_holdings.length}');
  }

  double get _totalValue => _cash + _holdingsValue;

  @override
  Widget build(BuildContext context) {
    final gainPositive = _todayGain >= 0;

    return Scaffold(
      backgroundColor: const Color(0xFFF5F5F5),
      appBar: AppBar(
        backgroundColor: const Color(0xFF2E7D32),
        foregroundColor: Colors.white,
        // Taller bar so the greeting can wrap onto two lines without the
        // first name getting clipped by the title/action width.
        toolbarHeight: 72,
        title: _firstName != null && _firstName!.isNotEmpty
            ? Column(
                mainAxisSize: MainAxisSize.min,
                mainAxisAlignment: MainAxisAlignment.center,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    '$_greeting,',
                    style: const TextStyle(
                      color: Colors.white,
                      fontSize: 14,
                      fontWeight: FontWeight.w500,
                    ),
                  ),
                  // Safety net: scale very long names down instead of clipping.
                  FittedBox(
                    fit: BoxFit.scaleDown,
                    alignment: Alignment.centerLeft,
                    child: Text(
                      '$_firstName! 🌱',
                      maxLines: 1,
                      style: const TextStyle(
                        color: Colors.white,
                        fontSize: 20,
                        fontWeight: FontWeight.bold,
                      ),
                    ),
                  ),
                ],
              )
            : const Text(
                'Beanstalk',
                style: TextStyle(fontWeight: FontWeight.bold),
              ),
        actions: [
          Stack(
            clipBehavior: Clip.none,
            children: [
              IconButton(
                icon: const Icon(Icons.notifications_outlined),
                onPressed: _openNotifications,
              ),
              if (_unreadNotifs > 0)
                Positioned(
                  right: 8,
                  top: 8,
                  child: IgnorePointer(
                    child: Container(
                      width: 18,
                      height: 18,
                      decoration: BoxDecoration(
                        color: Colors.red,
                        shape: BoxShape.circle,
                        border: Border.all(color: const Color(0xFF2E7D32), width: 1.5),
                      ),
                      alignment: Alignment.center,
                      child: Text(
                        _unreadNotifs > 9 ? '9+' : '$_unreadNotifs',
                        style: const TextStyle(
                          color: Colors.white,
                          fontSize: 10,
                          fontWeight: FontWeight.bold,
                          height: 1,
                        ),
                      ),
                    ),
                  ),
                ),
            ],
          ),
        ],
      ),
      body: RefreshIndicator(
        onRefresh: _loadChoicesAndPortfolio,
        child: ListView(
          padding: const EdgeInsets.all(16),
          children: [
            // Portfolio switcher — only shown once the user has joined at
            // least one contest (otherwise the single "My Portfolio" chip
            // is redundant).
            if (_choices.length > 1) ...[
              SizedBox(
                height: 36,
                child: ListView.separated(
                  scrollDirection: Axis.horizontal,
                  itemCount: _choices.length,
                  separatorBuilder: (_, __) => const SizedBox(width: 8),
                  itemBuilder: (ctx, i) {
                    final c = _choices[i];
                    final selected = i == _selectedIdx;
                    // Per-contest accent so the chip visually matches the
                    // contest's card on the contests page and the picker on
                    // stock detail. Main portfolio falls back to green.
                    final accent = contestColorFor(c.id);
                    return ChoiceChip(
                      // Cap the chip so an unexpectedly long contest name
                      // truncates instead of consuming the whole row.
                      label: ConstrainedBox(
                        constraints: const BoxConstraints(maxWidth: 150),
                        child: Text(
                          c.label,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                      selected: selected,
                      avatar: Icon(
                        c.isMain ? Icons.account_balance_wallet : Icons.emoji_events,
                        size: 16,
                        color: selected ? Colors.white : accent,
                      ),
                      selectedColor: accent,
                      backgroundColor: Colors.white,
                      labelStyle: TextStyle(
                        color: selected ? Colors.white : Colors.black87,
                        fontWeight: FontWeight.w600,
                      ),
                      side: BorderSide(
                        color: selected ? accent : Colors.grey.shade300,
                      ),
                      onSelected: (_) => _selectPortfolio(i),
                    );
                  },
                ),
              ),
              const SizedBox(height: 12),
            ],
            // Portfolio card
            Container(
              padding: const EdgeInsets.all(24),
              decoration: BoxDecoration(
                gradient: const LinearGradient(
                  colors: [Color(0xFF2E7D32), Color(0xFF1B5E20)],
                ),
                borderRadius: BorderRadius.circular(20),
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    _selected.isMain
                        ? 'Portfolio Value'
                        : '${_selected.label} · Portfolio Value',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(color: Colors.white70, fontSize: 14),
                  ),
                  const SizedBox(height: 8),
                  Text(
                    _currency.format(_totalValue),
                    style: const TextStyle(
                        color: Colors.white,
                        fontSize: 36,
                        fontWeight: FontWeight.bold),
                  ),
                  const SizedBox(height: 4),
                  Text(
                    '${gainPositive ? '+' : ''}${_currency.format(_todayGain)} today',
                    style: TextStyle(
                        color: gainPositive
                            ? Colors.greenAccent.shade100
                            : Colors.red.shade200,
                        fontSize: 13),
                  ),
                  if (_holdings.isNotEmpty) ...[
                    const SizedBox(height: 12),
                    Row(
                      children: [
                        _portfolioChip(
                            'Cash', _currency.format(_cash)),
                        const SizedBox(width: 10),
                        _portfolioChip(
                            'Invested', _currency.format(_holdingsValue)),
                      ],
                    ),
                  ],
                ],
              ),
            ),
            // Holdings section — always rendered so empty state is visible
            const SizedBox(height: 20),
            const Text('Your Holdings',
                style: TextStyle(fontWeight: FontWeight.bold, fontSize: 16)),
            const SizedBox(height: 8),
            if (_holdings.isEmpty)
              Container(
                padding: const EdgeInsets.all(20),
                decoration: BoxDecoration(
                    color: Colors.white,
                    borderRadius: BorderRadius.circular(12)),
                child: const Center(
                  child: Text('No holdings yet — buy a stock to get started',
                      style: TextStyle(color: Colors.grey, fontSize: 13)),
                ),
              )
            else
              ..._holdingsGroupedByClass(),
            // Ask Cash CTA — sits directly above the daily tip so the two
            // "Cash" surfaces form a single cluster (action first, then
            // passive tip).
            const SizedBox(height: 8),
            _askCashCard(),
            // Cash daily tip
            const SizedBox(height: 8),
            _cashTipCard(),
            const SizedBox(height: 8),
            Row(
              mainAxisAlignment: MainAxisAlignment.spaceBetween,
              children: [
                const Text('Market Today',
                    style: TextStyle(fontWeight: FontWeight.bold, fontSize: 16)),
                TextButton(
                  onPressed: () => Navigator.push(context,
                      MaterialPageRoute(builder: (_) => const StockSearchPage())),
                  child: const Text('See all',
                      style: TextStyle(color: Color(0xFF2E7D32))),
                ),
              ],
            ),
            const SizedBox(height: 4),
            ..._featured.map((sym) {
              final stock = kAllStocks.where((s) => s.symbol == sym).firstOrNull;
              if (stock == null) return const SizedBox.shrink();
              // Overlay the live price on top of the static catalog entry
              // so symbol/name/sector/changePercent still come from the
              // catalog (we have no intraday % from Alpaca here yet).
              final live = _livePrices[sym];
              final effective = live == null
                  ? stock
                  : StockItem(
                      symbol: stock.symbol,
                      name: stock.name,
                      price: live,
                      changePercent: stock.changePercent,
                      sector: stock.sector,
                    );
              return _stockRow(context, effective);
            }),
          ],
        ),
      ),
    );
  }

  Widget _portfolioChip(String label, String value) => Container(
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
        decoration: BoxDecoration(
          color: Colors.white.withValues(alpha: 0.15),
          borderRadius: BorderRadius.circular(8),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(label,
                style: const TextStyle(color: Colors.white60, fontSize: 10)),
            Text(value,
                style: const TextStyle(
                    color: Colors.white,
                    fontSize: 13,
                    fontWeight: FontWeight.bold)),
          ],
        ),
      );

  /// Group holdings into per-asset-class sections: Stocks → ETFs → Crypto.
  /// Sections with zero holdings are omitted entirely. Within a section,
  /// holdings keep their original insertion order from [_holdings] (which
  /// mirrors the backend response order), so grouping is purely additive —
  /// it does not re-sort.
  ///
  /// Applies to every portfolio surfaced on this dashboard: the user's main
  /// portfolio and any contest portfolio reached via the switcher both load
  /// into the same [_holdings] map, so grouping happens by construction
  /// without a per-view conditional.
  List<Widget> _holdingsGroupedByClass() {
    final widgets = <Widget>[];
    for (final ac in AssetClass.values) {
      final group = _holdings.values.where((h) => h.assetClass == ac).toList();
      if (group.isEmpty) continue;
      widgets.add(_holdingsSectionHeader(ac, group.length));
      for (final h in group) {
        final stock = kAllStocks
            .where((s) => s.symbol == h.symbol)
            .firstOrNull;
        // Prefer live Alpaca price; fall back to catalog then avg cost so
        // the row still renders if the network is down.
        final price = _livePrices[h.symbol] ?? stock?.price ?? h.avgCost;
        final value = h.quantity * price;
        final gain  = h.unrealizedGain(price);
        final pos   = gain >= 0;
        widgets.add(_holdingRow(h, price, value, gain, pos));
      }
    }
    return widgets;
  }

  /// Tiny header for one asset-class group on the holdings list.
  /// Chip + label + count, intentionally lighter weight than the parent
  /// "Your Holdings" h2 so the visual hierarchy is: page → holdings →
  /// section.
  Widget _holdingsSectionHeader(AssetClass ac, int count) {
    final label = switch (ac) {
      AssetClass.stock => 'Stocks',
      AssetClass.etf => 'ETFs',
      AssetClass.crypto => 'Crypto',
    };
    return Padding(
      padding: const EdgeInsets.only(top: 8, bottom: 6, left: 2),
      child: Row(
        children: [
          AssetClassChip(assetClass: ac),
          const SizedBox(width: 8),
          Text(
            '$label ($count)',
            style: const TextStyle(
              fontSize: 13,
              fontWeight: FontWeight.w600,
              color: Color(0xFF555555),
            ),
          ),
        ],
      ),
    );
  }

  Widget _holdingRow(
      Holding h, double price, double value, double gain, bool pos) {
    final gainPct = h.avgCost > 0
        ? ((price - h.avgCost) / h.avgCost * 100)
        : 0.0;
    return GestureDetector(
      onTap: () {
        final stock =
            kAllStocks.where((s) => s.symbol == h.symbol).firstOrNull;
        if (stock != null) {
          Navigator.push(context,
              MaterialPageRoute(
                  builder: (_) => StockDetailPage(stock: stock)))
              .then((_) => _loadPortfolio());
        }
      },
      child: Container(
        margin: const EdgeInsets.only(bottom: 8),
        padding: const EdgeInsets.all(14),
        decoration: BoxDecoration(
            color: Colors.white, borderRadius: BorderRadius.circular(12)),
        child: Row(
          children: [
            Container(
              width: 40,
              height: 40,
              decoration: BoxDecoration(
                  color: const Color(0xFFE8F5E9),
                  borderRadius: BorderRadius.circular(10)),
              child: Center(
                child: Text(
                  h.symbol.substring(0, h.symbol.length.clamp(0, 2)),
                  style: const TextStyle(
                      fontWeight: FontWeight.bold,
                      fontSize: 12,
                      color: Color(0xFF2E7D32)),
                ),
              ),
            ),
            const SizedBox(width: 12),
            Expanded(
              child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      mainAxisSize: MainAxisSize.min,
                      crossAxisAlignment: CrossAxisAlignment.center,
                      children: [
                        Flexible(
                          child: Text(h.symbol,
                              overflow: TextOverflow.ellipsis,
                              style: const TextStyle(
                                  fontWeight: FontWeight.bold, fontSize: 14)),
                        ),
                        const SizedBox(width: 6),
                        AssetClassChip(assetClass: h.assetClass),
                      ],
                    ),
                    Text(
                      '${_fmtHoldingQty(h)}${_holdingUnit(h)}'
                      '  ·  avg ${_currency.format(h.avgCost)}',
                      style: const TextStyle(fontSize: 12, color: Colors.grey),
                    ),
                  ]),
            ),
            Column(crossAxisAlignment: CrossAxisAlignment.end, children: [
              Text(_currency.format(value),
                  style: const TextStyle(
                      fontWeight: FontWeight.bold, fontSize: 14)),
              Text(
                '${pos ? '+' : ''}${_currency.format(gain)} (${gainPct.toStringAsFixed(1)}%)',
                style: TextStyle(
                    fontSize: 11,
                    color: pos ? const Color(0xFF2E7D32) : Colors.red),
              ),
            ]),
          ],
        ),
      ),
    );
  }

  Widget _askCashCard() {
    return Container(
      margin: const EdgeInsets.symmetric(vertical: 4),
      decoration: BoxDecoration(
        color: Colors.white,
        borderRadius: BorderRadius.circular(16),
        border: Border.all(color: const Color(0xFFA5D6A7), width: 1),
      ),
      child: ListTile(
        onTap: () {
          final hasCash = _cash > 0;
          // Whole-dollar formatting per spec ("$3,200", no decimals).
          // decimalDigits: 0 also handles thousands separator via locale.
          final amt = hasCash
              ? NumberFormat.currency(
                  locale: 'en_US', symbol: '\$', decimalDigits: 0)
                  .format(_cash)
              : null;
          showCashAdvisor(
            context,
            seedMessage: hasCash
                ? "I have $amt in virtual cash available. "
                  "Where should I put it?"
                : null,
          );
        },
        leading: const Text('🌱', style: TextStyle(fontSize: 22)),
        title: const Text(
          'Ask Cash',
          style: TextStyle(
            color: Colors.black87,
            fontWeight: FontWeight.w600,
            fontSize: 14,
          ),
        ),
        subtitle: const Text(
          'AI ideas for your virtual cash',
          style: TextStyle(color: Color(0xFF2E7D32), fontSize: 12),
        ),
        trailing: const Icon(
          Icons.arrow_forward_ios,
          color: Color(0xFF2E7D32),
          size: 14,
        ),
      ),
    );
  }

  Widget _cashTipCard() {
    return Container(
      margin: const EdgeInsets.symmetric(vertical: 4),
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: Colors.white,
        borderRadius: BorderRadius.circular(16),
        border: Border.all(color: const Color(0xFFA5D6A7), width: 1),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.center,
        children: [
          // Cash avatar — circle container so full face is always visible
          Container(
            width: 48,
            height: 48,
            decoration: const BoxDecoration(
              color: Color(0xFFE8F5E9),
              shape: BoxShape.circle,
            ),
            clipBehavior: Clip.hardEdge,
            child: SvgPicture.asset(
              'assets/images/cash/cash_thinking.svg',
              fit: BoxFit.cover,
            ),
          ),
          const SizedBox(width: 12),
          // Tip content
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Container(
                  padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                  decoration: BoxDecoration(
                    color: const Color(0xFFE8F5E9),
                    borderRadius: BorderRadius.circular(8),
                  ),
                  child: const Text("Cash's Daily Tip",
                      style: TextStyle(
                          fontSize: 11,
                          fontWeight: FontWeight.bold,
                          color: Color(0xFF2E7D32))),
                ),
                const SizedBox(height: 6),
                Text(
                  CashTips.getDailyTip(),
                  style: const TextStyle(
                      fontSize: 13, height: 1.5, color: Colors.black87),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _stockRow(BuildContext context, StockItem stock) {
    return GestureDetector(
      onTap: () => Navigator.push(context,
          MaterialPageRoute(builder: (_) => StockDetailPage(stock: stock)))
          .then((_) => _loadPortfolio()),
      child: Container(
        margin: const EdgeInsets.only(bottom: 8),
        padding: const EdgeInsets.all(14),
        decoration: BoxDecoration(
            color: Colors.white, borderRadius: BorderRadius.circular(12)),
        child: Row(
          children: [
            Container(
              width: 40,
              height: 40,
              decoration: BoxDecoration(
                  color: const Color(0xFFE8F5E9),
                  borderRadius: BorderRadius.circular(10)),
              child: Center(
                child: Text(
                  stock.symbol.substring(0, stock.symbol.length.clamp(0, 2)),
                  style: const TextStyle(
                      fontWeight: FontWeight.bold,
                      fontSize: 12,
                      color: Color(0xFF2E7D32)),
                ),
              ),
            ),
            const SizedBox(width: 12),
            Expanded(
              child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(stock.symbol,
                        style: const TextStyle(
                            fontWeight: FontWeight.bold, fontSize: 14)),
                    Text(stock.name,
                        style:
                            const TextStyle(fontSize: 12, color: Colors.grey)),
                  ]),
            ),
            Column(crossAxisAlignment: CrossAxisAlignment.end, children: [
              Text(stock.formattedPrice,
                  style: const TextStyle(
                      fontWeight: FontWeight.bold, fontSize: 14)),
              Container(
                padding:
                    const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                decoration: BoxDecoration(
                  color: stock.isPositive
                      ? const Color(0xFFE8F5E9)
                      : const Color(0xFFFFEBEE),
                  borderRadius: BorderRadius.circular(6),
                ),
                child: Text(stock.formattedChange,
                    style: TextStyle(
                        fontSize: 11,
                        fontWeight: FontWeight.bold,
                        color: stock.isPositive
                            ? const Color(0xFF2E7D32)
                            : Colors.red)),
              ),
            ]),
          ],
        ),
      ),
    );
  }
}

