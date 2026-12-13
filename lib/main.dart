// LUCKORA — Bangla lottery / prize-draw app.
// API: https://lottery.droplomart.com.bd/api/  (all responses {ok, data, error})
// Ticket purchase is intentionally NOT in-app: the buy button opens the
// campaign page in the external browser.
import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:url_launcher/url_launcher.dart';

const String kApiBase = 'https://lottery.droplomart.com.bd/api/';
const String kSiteBase = 'https://lottery.droplomart.com.bd';

const Color kNavy = Color(0xFF062015); // dark green (logo theme)
const Color kNavy2 = Color(0xFF0C2E1E);
const Color kNavy3 = Color(0xFF17452D);
const Color kGold = Color(0xFFE6B84F);
const Color kGoldLight = Color(0xFFFFE9A8);
const Color kRed = Color(0xFFC8102E);
const Color kRedDark = Color(0xFF8C0B13);
const Color kMuted = Color(0xFFA9C4B2);
const Color kGreen = Color(0xFF2ECC71);

typedef Json = Map<String, dynamic>;

// ---------------------------------------------------------------------------
// Small data helpers (the API field names are read defensively with aliases)
// ---------------------------------------------------------------------------

Json asMap(dynamic v) {
  if (v is Map) {
    return v.map((dynamic k, dynamic val) => MapEntry(k.toString(), val));
  }
  return <String, dynamic>{};
}

List<Json> asList(dynamic v, [List<String> keys = const <String>[]]) {
  if (v is List) return v.map(asMap).toList();
  if (v is Map) {
    final Json m = asMap(v);
    for (final String k in keys) {
      if (m[k] is List) return (m[k] as List).map(asMap).toList();
    }
    for (final dynamic val in m.values) {
      if (val is List) return val.map(asMap).toList();
    }
    if (m.isNotEmpty) return <Json>[m];
  }
  return <Json>[];
}

String s(Json m, List<String> keys, [String fallback = '']) {
  for (final String k in keys) {
    final dynamic v = m[k];
    if (v != null && v.toString().trim().isNotEmpty) return v.toString().trim();
  }
  return fallback;
}

num n(Json m, List<String> keys, [num fallback = 0]) {
  for (final String k in keys) {
    final dynamic v = m[k];
    if (v is num) return v;
    if (v != null) {
      final num? parsed = num.tryParse(v.toString().replaceAll(',', ''));
      if (parsed != null) return parsed;
    }
  }
  return fallback;
}

bool truthy(dynamic v) {
  if (v is bool) return v;
  if (v is num) return v != 0;
  final String t = (v ?? '').toString().toLowerCase().trim();
  return t == '1' || t == 'true' || t == 'yes';
}

String groupNum(num v) {
  final String raw = v.round().abs().toString();
  final StringBuffer out = StringBuffer();
  for (int i = 0; i < raw.length; i++) {
    if (i > 0 && (raw.length - i) % 3 == 0) out.write(',');
    out.write(raw[i]);
  }
  return (v < 0 ? '-' : '') + out.toString();
}

/// ৳1.5 কোটি / ৳5 লাখ / ৳50,000 — same style as the website winner cards.
String money(num v) {
  if (v >= 10000000) return '৳${_trimNum(v / 10000000)} কোটি';
  if (v >= 100000) return '৳${_trimNum(v / 100000)} লাখ';
  if (v > 0) return '৳${groupNum(v)}';
  return '';
}

String _trimNum(double v) {
  String t = v.toStringAsFixed(2);
  if (t.contains('.')) t = t.replaceAll(RegExp(r'0+$'), '').replaceAll(RegExp(r'\.$'), '');
  return t;
}

DateTime? parseDate(String raw) {
  if (raw.trim().isEmpty) return null;
  String t = raw.trim().replaceFirst(' ', 'T');
  DateTime? d = DateTime.tryParse(t);
  d ??= DateTime.tryParse(raw.trim());
  return d?.toLocal();
}

String fmtDate(String raw) {
  final DateTime? d = parseDate(raw);
  if (d == null) return raw;
  const List<String> months = <String>[
    'Jan', 'Feb', 'Mar', 'Apr', 'May', 'Jun',
    'Jul', 'Aug', 'Sep', 'Oct', 'Nov', 'Dec',
  ];
  int hour = d.hour % 12;
  if (hour == 0) hour = 12;
  final String ampm = d.hour >= 12 ? 'PM' : 'AM';
  final String min = d.minute.toString().padLeft(2, '0');
  return '${d.day} ${months[d.month - 1]} ${d.year}, $hour:$min $ampm';
}

String imageUrl(String raw) {
  final String t = raw.trim();
  if (t.isEmpty) return '';
  if (t.startsWith('http://') || t.startsWith('https://')) return t;
  if (t.startsWith('//')) return 'https:$t';
  if (t.startsWith('/')) return '$kSiteBase$t';
  return '$kSiteBase/$t';
}

String stripHtml(String raw) {
  return raw
      .replaceAll(RegExp(r'<br\s*/?>', caseSensitive: false), '\n')
      .replaceAll(RegExp(r'<[^>]*>'), '')
      .replaceAll('&nbsp;', ' ')
      .replaceAll('&amp;', '&')
      .replaceAll('&lt;', '<')
      .replaceAll('&gt;', '>')
      .replaceAll('&quot;', '"')
      .trim();
}

String ticketLabel(String raw) {
  final String t = raw.trim();
  if (t.isEmpty) return '-';
  final int? v = int.tryParse(t);
  if (v != null) return v.toString().padLeft(6, '0');
  return t;
}

// ---------------------------------------------------------------------------
// API client + auth state
// ---------------------------------------------------------------------------

class ApiException implements Exception {
  ApiException(this.message, [this.statusCode]);
  final String message;
  final int? statusCode;
  @override
  String toString() => message;
}

final ValueNotifier<Json?> currentUser = ValueNotifier<Json?>(null);
final ValueNotifier<int> authTick = ValueNotifier<int>(0);

class Api {
  static String? _token;
  static bool get isLoggedIn => _token != null && _token!.isNotEmpty;

  static Future<void> loadSession() async {
    final SharedPreferences prefs = await SharedPreferences.getInstance();
    _token = prefs.getString('luckora_token');
    final String? userJson = prefs.getString('luckora_user');
    if (userJson != null && userJson.isNotEmpty) {
      try {
        currentUser.value = asMap(jsonDecode(userJson));
      } catch (_) {
        currentUser.value = null;
      }
    }
  }

  static Future<void> saveSession(String token, Json? user) async {
    _token = token;
    final SharedPreferences prefs = await SharedPreferences.getInstance();
    await prefs.setString('luckora_token', token);
    if (user != null) {
      currentUser.value = user;
      await prefs.setString('luckora_user', jsonEncode(user));
    }
    authTick.value++;
  }

  static Future<void> clearSession() async {
    _token = null;
    currentUser.value = null;
    final SharedPreferences prefs = await SharedPreferences.getInstance();
    await prefs.remove('luckora_token');
    await prefs.remove('luckora_user');
    authTick.value++;
  }

  static Future<dynamic> _request(
    String method,
    String path, {
    Map<String, String>? query,
    Json? body,
  }) async {
    Uri uri = Uri.parse('$kApiBase$path');
    if (query != null && query.isNotEmpty) {
      uri = uri.replace(queryParameters: query);
    }
    final Map<String, String> headers = <String, String>{
      'Accept': 'application/json',
    };
    if (isLoggedIn) headers['Authorization'] = 'Bearer $_token';
    if (body != null) headers['Content-Type'] = 'application/json';

    http.Response res;
    try {
      if (method == 'POST') {
        res = await http
            .post(uri, headers: headers, body: jsonEncode(body ?? <String, dynamic>{}))
            .timeout(const Duration(seconds: 25));
      } else {
        res = await http.get(uri, headers: headers).timeout(const Duration(seconds: 25));
      }
    } on TimeoutException {
      throw ApiException('সার্ভার সাড়া দিচ্ছে না। ইন্টারনেট সংযোগ দেখে আবার চেষ্টা করুন।');
    } catch (_) {
      throw ApiException('ইন্টারনেট সংযোগ পাওয়া যাচ্ছে না। আবার চেষ্টা করুন।');
    }

    dynamic decoded;
    try {
      decoded = jsonDecode(utf8.decode(res.bodyBytes));
    } catch (_) {
      throw ApiException('সার্ভার থেকে ভুল উত্তর এসেছে (${res.statusCode})।', res.statusCode);
    }

    if (decoded is Map && decoded.containsKey('ok')) {
      if (truthy(decoded['ok'])) return decoded['data'];
      final String msg = _errorText(decoded['error']);
      if (res.statusCode == 401) await clearSession();
      throw ApiException(
        msg.isEmpty ? 'কিছু একটা ভুল হয়েছে। আবার চেষ্টা করুন।' : msg,
        res.statusCode,
      );
    }
    if (res.statusCode >= 200 && res.statusCode < 300) return decoded;
    if (res.statusCode == 401) await clearSession();
    throw ApiException('সার্ভার এরর (${res.statusCode})। আবার চেষ্টা করুন।', res.statusCode);
  }

  static String _errorText(dynamic e) {
    if (e == null) return '';
    if (e is String) return e;
    if (e is Map) {
      return s(asMap(e), <String>['message', 'msg', 'error', 'detail']);
    }
    if (e is List && e.isNotEmpty) return _errorText(e.first);
    return e.toString();
  }

  static Future<dynamic> get(String path, [Map<String, String>? query]) =>
      _request('GET', path, query: query);

  static Future<dynamic> post(String path, Json body) =>
      _request('POST', path, body: body);
}

Future<void> openExternal(BuildContext context, String url) async {
  final Uri? uri = Uri.tryParse(url);
  bool ok = false;
  if (uri != null) {
    ok = await launchUrl(uri, mode: LaunchMode.externalApplication);
  }
  if (!ok && context.mounted) {
    ScaffoldMessenger.of(context).showSnackBar(
      const SnackBar(content: Text('লিংকটি খোলা যায়নি। ব্রাউজারে চেষ্টা করুন।')),
    );
  }
}

void showSnack(BuildContext context, String msg) {
  ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(msg)));
}

// ---------------------------------------------------------------------------
// App / theme / splash / shell
// ---------------------------------------------------------------------------

void main() {
  WidgetsFlutterBinding.ensureInitialized();
  runApp(const LuckoraApp());
}

class LuckoraApp extends StatelessWidget {
  const LuckoraApp({super.key});

  @override
  Widget build(BuildContext context) {
    final ThemeData base = ThemeData.dark(useMaterial3: true);
    return MaterialApp(
      title: 'LUCKORA',
      debugShowCheckedModeBanner: false,
      theme: base.copyWith(
        scaffoldBackgroundColor: kNavy,
        colorScheme: base.colorScheme.copyWith(
          primary: kGold,
          secondary: kGold,
          surface: kNavy2,
          error: const Color(0xFFFF6B6B),
        ),
        appBarTheme: const AppBarTheme(
          backgroundColor: kNavy,
          foregroundColor: Colors.white,
          elevation: 0,
          centerTitle: false,
        ),
        navigationBarTheme: NavigationBarThemeData(
          backgroundColor: kNavy2,
          indicatorColor: kGold.withValues(alpha: 0.22),
          labelTextStyle: WidgetStateProperty.resolveWith<TextStyle>(
            (Set<WidgetState> states) => TextStyle(
              fontSize: 11,
              fontWeight: FontWeight.w700,
              color: states.contains(WidgetState.selected) ? kGold : kMuted,
            ),
          ),
          iconTheme: WidgetStateProperty.resolveWith<IconThemeData>(
            (Set<WidgetState> states) => IconThemeData(
              color: states.contains(WidgetState.selected) ? kGold : kMuted,
            ),
          ),
        ),
        inputDecorationTheme: InputDecorationTheme(
          filled: true,
          fillColor: kNavy2,
          hintStyle: const TextStyle(color: kMuted),
          labelStyle: const TextStyle(color: kMuted),
          border: OutlineInputBorder(
            borderRadius: BorderRadius.circular(14),
            borderSide: const BorderSide(color: kNavy3),
          ),
          enabledBorder: OutlineInputBorder(
            borderRadius: BorderRadius.circular(14),
            borderSide: const BorderSide(color: kNavy3),
          ),
          focusedBorder: OutlineInputBorder(
            borderRadius: BorderRadius.circular(14),
            borderSide: const BorderSide(color: kGold, width: 1.6),
          ),
        ),
        snackBarTheme: const SnackBarThemeData(
          backgroundColor: kNavy3,
          contentTextStyle: TextStyle(color: Colors.white),
          behavior: SnackBarBehavior.floating,
        ),
        progressIndicatorTheme: const ProgressIndicatorThemeData(color: kGold),
      ),
      home: const SplashPage(),
    );
  }
}

class SplashPage extends StatefulWidget {
  const SplashPage({super.key});
  @override
  State<SplashPage> createState() => _SplashPageState();
}

class _SplashPageState extends State<SplashPage> {
  @override
  void initState() {
    super.initState();
    _boot();
  }

  Future<void> _boot() async {
    // Load the saved session; warm the config endpoint without blocking
    // the splash if the network is slow.
    await Api.loadSession();
    try {
      await Future.wait<dynamic>(<Future<dynamic>>[
        Future<dynamic>.delayed(const Duration(milliseconds: 1400)),
        Api.get('config.php').timeout(const Duration(seconds: 4)),
      ]);
    } catch (_) {
      await Future<dynamic>.delayed(const Duration(milliseconds: 600));
    }
    if (!mounted) return;
    Navigator.of(context).pushReplacement(
      MaterialPageRoute<void>(builder: (_) => const ShellPage()),
    );
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      body: Container(
        decoration: const BoxDecoration(
          gradient: RadialGradient(
            center: Alignment(0, -0.4),
            radius: 1.2,
            colors: <Color>[Color(0xFF175C36), kNavy],
          ),
        ),
        child: Center(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: <Widget>[
              Image.asset(
                'assets/logo.png',
                width: 290,
                fit: BoxFit.contain,
                errorBuilder: (_, __, ___) => const Icon(
                  Icons.emoji_events,
                  size: 96,
                  color: kGold,
                ),
              ),
              const SizedBox(height: 14),
              const Text(
                'আপনার ভাগ্যের টিকেট',
                style: TextStyle(fontSize: 16, color: Colors.white70),
              ),
              const SizedBox(height: 34),
              const SizedBox(
                width: 26,
                height: 26,
                child: CircularProgressIndicator(strokeWidth: 3),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class ShellPage extends StatefulWidget {
  const ShellPage({super.key});
  @override
  State<ShellPage> createState() => _ShellPageState();
}

class _ShellPageState extends State<ShellPage> {
  int _index = 0;

  @override
  Widget build(BuildContext context) {
    return ValueListenableBuilder<int>(
      valueListenable: authTick,
      builder: (BuildContext context, int tick, Widget? _) {
        final List<Widget> pages = <Widget>[
          const HomePage(),
          const WinnersPage(),
          const VerifyPage(),
          MyTicketsPage(key: ValueKey<String>('tickets-$tick')),
          ProfilePage(key: ValueKey<String>('profile-$tick')),
        ];
        return Scaffold(
          body: IndexedStack(index: _index, children: pages),
          bottomNavigationBar: NavigationBar(
            selectedIndex: _index,
            onDestinationSelected: (int i) => setState(() => _index = i),
            destinations: const <NavigationDestination>[
              NavigationDestination(icon: Icon(Icons.home_outlined), selectedIcon: Icon(Icons.home), label: 'হোম'),
              NavigationDestination(icon: Icon(Icons.emoji_events_outlined), selectedIcon: Icon(Icons.emoji_events), label: 'বিজয়ী'),
              NavigationDestination(icon: Icon(Icons.verified_outlined), selectedIcon: Icon(Icons.verified), label: 'যাচাই'),
              NavigationDestination(icon: Icon(Icons.confirmation_number_outlined), selectedIcon: Icon(Icons.confirmation_number), label: 'আমার টিকেট'),
              NavigationDestination(icon: Icon(Icons.person_outline), selectedIcon: Icon(Icons.person), label: 'প্রোফাইল'),
            ],
          ),
        );
      },
    );
  }
}

// ---------------------------------------------------------------------------
// Shared widgets
// ---------------------------------------------------------------------------

class GoldButton extends StatelessWidget {
  const GoldButton({
    super.key,
    required this.label,
    required this.onPressed,
    this.icon,
    this.busy = false,
  });
  final String label;
  final VoidCallback? onPressed;
  final IconData? icon;
  final bool busy;

  @override
  Widget build(BuildContext context) {
    return SizedBox(
      width: double.infinity,
      height: 52,
      child: ElevatedButton(
        onPressed: busy ? null : onPressed,
        style: ElevatedButton.styleFrom(
          backgroundColor: kGold,
          foregroundColor: kNavy,
          disabledBackgroundColor: kGold.withValues(alpha: 0.5),
          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14)),
          textStyle: const TextStyle(fontSize: 16, fontWeight: FontWeight.w800),
        ),
        child: busy
            ? const SizedBox(
                width: 22,
                height: 22,
                child: CircularProgressIndicator(strokeWidth: 3, color: kNavy),
              )
            : Row(
                mainAxisSize: MainAxisSize.min,
                children: <Widget>[
                  if (icon != null) ...<Widget>[Icon(icon, size: 20), const SizedBox(width: 8)],
                  Text(label),
                ],
              ),
      ),
    );
  }
}

class ErrorBox extends StatelessWidget {
  const ErrorBox({super.key, required this.message, required this.onRetry});
  final String message;
  final VoidCallback onRetry;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.all(28),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          const Icon(Icons.cloud_off, size: 54, color: kMuted),
          const SizedBox(height: 14),
          Text(message, textAlign: TextAlign.center, style: const TextStyle(color: Colors.white70)),
          const SizedBox(height: 18),
          OutlinedButton.icon(
            onPressed: onRetry,
            icon: const Icon(Icons.refresh),
            label: const Text('আবার চেষ্টা করুন'),
            style: OutlinedButton.styleFrom(foregroundColor: kGold, side: const BorderSide(color: kGold)),
          ),
        ],
      ),
    );
  }
}

class EmptyBox extends StatelessWidget {
  const EmptyBox({super.key, required this.icon, required this.message});
  final IconData icon;
  final String message;

  @override
  Widget build(BuildContext context) {
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.symmetric(vertical: 34, horizontal: 20),
      decoration: BoxDecoration(
        color: kNavy2,
        borderRadius: BorderRadius.circular(16),
        border: Border.all(color: kNavy3),
      ),
      child: Column(
        children: <Widget>[
          Icon(icon, size: 44, color: kGold.withValues(alpha: 0.7)),
          const SizedBox(height: 12),
          Text(message, textAlign: TextAlign.center, style: const TextStyle(color: kMuted)),
        ],
      ),
    );
  }
}

class SectionTitle extends StatelessWidget {
  const SectionTitle(this.text, {super.key});
  final String text;
  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.only(top: 22, bottom: 12),
      child: Row(
        children: <Widget>[
          Container(width: 4, height: 20, color: kGold),
          const SizedBox(width: 10),
          Text(text, style: const TextStyle(fontSize: 18, fontWeight: FontWeight.w800)),
        ],
      ),
    );
  }
}

class InfoRow extends StatelessWidget {
  const InfoRow(this.label, this.value, {super.key, this.valueColor});
  final String label;
  final String value;
  final Color? valueColor;
  @override
  Widget build(BuildContext context) {
    if (value.trim().isEmpty) return const SizedBox.shrink();
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 5),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          SizedBox(width: 128, child: Text(label, style: const TextStyle(color: kMuted, fontSize: 13))),
          Expanded(
            child: Text(
              value,
              style: TextStyle(fontWeight: FontWeight.w700, color: valueColor ?? Colors.white),
            ),
          ),
        ],
      ),
    );
  }
}

class NetImage extends StatelessWidget {
  const NetImage({super.key, required this.url, required this.height, this.icon = Icons.emoji_events});
  final String url;
  final double height;
  final IconData icon;

  @override
  Widget build(BuildContext context) {
    final Widget fallback = Container(
      height: height,
      width: double.infinity,
      decoration: const BoxDecoration(
        gradient: LinearGradient(
          colors: <Color>[Color(0xFF175C36), kNavy2],
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
        ),
      ),
      child: Icon(icon, size: 64, color: kGold.withValues(alpha: 0.85)),
    );
    if (url.isEmpty) return fallback;
    return Image.network(
      url,
      height: height,
      width: double.infinity,
      fit: BoxFit.cover,
      errorBuilder: (_, __, ___) => fallback,
      loadingBuilder: (BuildContext context, Widget child, ImageChunkEvent? progress) {
        if (progress == null) return child;
        return SizedBox(height: height, child: const Center(child: CircularProgressIndicator()));
      },
    );
  }
}

class CountdownText extends StatefulWidget {
  const CountdownText({super.key, required this.target, this.big = false});
  final DateTime? target;
  final bool big;
  @override
  State<CountdownText> createState() => _CountdownTextState();
}

class _CountdownTextState extends State<CountdownText> {
  Timer? _timer;
  @override
  void initState() {
    super.initState();
    _timer = Timer.periodic(const Duration(seconds: 1), (_) {
      if (mounted) setState(() {});
    });
  }

  @override
  void dispose() {
    _timer?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final DateTime? target = widget.target;
    if (target == null) return const SizedBox.shrink();
    Duration diff = target.difference(DateTime.now());
    if (diff.isNegative) diff = Duration.zero;
    final int days = diff.inDays;
    final int hours = diff.inHours % 24;
    final int mins = diff.inMinutes % 60;
    final int secs = diff.inSeconds % 60;
    final List<List<String>> parts = <List<String>>[
      <String>[days.toString().padLeft(2, '0'), 'দিন'],
      <String>[hours.toString().padLeft(2, '0'), 'ঘণ্টা'],
      <String>[mins.toString().padLeft(2, '0'), 'মিনিট'],
      <String>[secs.toString().padLeft(2, '0'), 'সেকেন্ড'],
    ];
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: parts.map((List<String> p) {
        return Container(
          margin: const EdgeInsets.only(right: 6),
          padding: EdgeInsets.symmetric(horizontal: widget.big ? 12 : 8, vertical: widget.big ? 8 : 5),
          decoration: BoxDecoration(
            color: kNavy,
            borderRadius: BorderRadius.circular(10),
            border: Border.all(color: kGold.withValues(alpha: 0.55)),
          ),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: <Widget>[
              Text(
                p[0],
                style: TextStyle(
                  fontSize: widget.big ? 20 : 15,
                  fontWeight: FontWeight.w900,
                  color: kGold,
                ),
              ),
              Text(p[1], style: const TextStyle(fontSize: 9, color: kMuted)),
            ],
          ),
        );
      }).toList(),
    );
  }
}

String campaignId(Json c) => s(c, <String>['id', 'campaign_id']);
String campaignTitle(Json c) => s(c, <String>['title', 'name', 'campaign_title'], 'LUCKORA ক্যাম্পেইন');
String campaignPrize(Json c) {
  final String label = s(c, <String>['prize_label', 'prize_text']);
  if (label.isNotEmpty) return label;
  final String m = money(n(c, <String>['prize_value', 'prize_amount', 'value']));
  final String name = s(c, <String>['prize_name', 'prize']);
  if (m.isNotEmpty && name.isNotEmpty) return '$m · $name';
  if (m.isNotEmpty) return m;
  return name.isEmpty ? 'Grand Prize' : name;
}

String campaignDrawRaw(Json c) =>
    s(c, <String>['draw_date', 'draw_at', 'end_date', 'ends_at', 'close_date']);

// ---------------------------------------------------------------------------
// Home + campaign detail
// ---------------------------------------------------------------------------

class HomeData {
  HomeData(this.config, this.campaigns);
  final Json config;
  final List<Json> campaigns;
}

class HomePage extends StatefulWidget {
  const HomePage({super.key});
  @override
  State<HomePage> createState() => _HomePageState();
}

class _HomePageState extends State<HomePage> {
  late Future<HomeData> _future;

  @override
  void initState() {
    super.initState();
    _future = _load();
  }

  Future<HomeData> _load() async {
    Json config = <String, dynamic>{};
    try {
      config = asMap(await Api.get('config.php'));
    } catch (_) {
      config = <String, dynamic>{};
    }
    final dynamic data = await Api.get('campaigns.php');
    return HomeData(config, asList(data, <String>['campaigns', 'items', 'data']));
  }

  Future<void> _refresh() async {
    setState(() => _future = _load());
    try {
      await _future;
    } catch (_) {}
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: Row(
          children: <Widget>[
            Image.asset(
              'assets/logo.png',
              height: 38,
              fit: BoxFit.contain,
              errorBuilder: (_, __, ___) =>
                  const Icon(Icons.emoji_events, color: kGold),
            ),
            const SizedBox(width: 8),
            const Text('LUCKORA', style: TextStyle(fontWeight: FontWeight.w900, letterSpacing: 2, color: kGold)),
          ],
        ),
        actions: <Widget>[
          IconButton(
            icon: const Icon(Icons.refresh),
            tooltip: 'রিফ্রেশ',
            onPressed: _refresh,
          ),
        ],
      ),
      body: FutureBuilder<HomeData>(
        future: _future,
        builder: (BuildContext context, AsyncSnapshot<HomeData> snap) {
          if (snap.connectionState == ConnectionState.waiting) {
            return const Center(child: CircularProgressIndicator());
          }
          if (snap.hasError) {
            return Center(child: ErrorBox(message: snap.error.toString(), onRetry: _refresh));
          }
          final HomeData data = snap.data!;
          final String announcement = s(
            data.config,
            <String>['announcement', 'notice', 'banner_text', 'tagline'],
          );
          return RefreshIndicator(
            color: kGold,
            onRefresh: _refresh,
            child: ListView(
              physics: const AlwaysScrollableScrollPhysics(),
              padding: const EdgeInsets.fromLTRB(16, 8, 16, 28),
              children: <Widget>[
                Container(
                  padding: const EdgeInsets.all(20),
                  decoration: BoxDecoration(
                    gradient: const LinearGradient(
                      colors: <Color>[Color(0xFF175C36), kNavy2],
                      begin: Alignment.topLeft,
                      end: Alignment.bottomRight,
                    ),
                    borderRadius: BorderRadius.circular(20),
                    border: Border.all(color: kGold.withValues(alpha: 0.4)),
                  ),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: <Widget>[
                      const Text(
                        'আপনার ভাগ্যের টিকেট',
                        style: TextStyle(fontSize: 24, fontWeight: FontWeight.w900),
                      ),
                      const SizedBox(height: 6),
                      Text(
                        announcement.isEmpty
                            ? 'চলমান ক্যাম্পেইনে টিকেট কিনুন, ড্রয়ের দিন লাইভ ফলাফল দেখুন।'
                            : announcement,
                        style: const TextStyle(color: kMuted, height: 1.45),
                      ),
                    ],
                  ),
                ),
                const SectionTitle('চলমান ক্যাম্পেইন'),
                if (data.campaigns.isEmpty)
                  const EmptyBox(
                    icon: Icons.hourglass_empty,
                    message: 'এখন কোনো ক্যাম্পেইন চলছে না।\nনতুন ক্যাম্পেইন এলে এখানে দেখা যাবে।',
                  )
                else
                  ...data.campaigns.map((Json c) => CampaignCard(campaign: c)),
                const SizedBox(height: 18),
                const Text(
                  'টিকেট কেনা ও পেমেন্ট ওয়েবসাইটে সম্পন্ন হয়। দায়িত্বশীলভাবে অংশ নিন — ১৮ বছরের নিচে অংশগ্রহণ নয়।',
                  textAlign: TextAlign.center,
                  style: TextStyle(color: kMuted, fontSize: 12, height: 1.5),
                ),
              ],
            ),
          );
        },
      ),
    );
  }
}

class CampaignCard extends StatelessWidget {
  const CampaignCard({super.key, required this.campaign});
  final Json campaign;

  @override
  Widget build(BuildContext context) {
    final String img = imageUrl(s(campaign, <String>['image_url', 'image', 'banner_url', 'photo_url']));
    final num price = n(campaign, <String>['ticket_price', 'price']);
    final num sold = n(campaign, <String>['sold', 'sold_tickets', 'tickets_sold', '_sold']);
    final num total = n(campaign, <String>['total_tickets', 'total_ticket', 'max_tickets', 'ticket_limit']);
    final String status = s(campaign, <String>['status'], 'active');
    final DateTime? draw = parseDate(campaignDrawRaw(campaign));

    return Card(
      color: kNavy2,
      margin: const EdgeInsets.only(bottom: 16),
      clipBehavior: Clip.antiAlias,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(18),
        side: BorderSide(color: kGold.withValues(alpha: 0.25)),
      ),
      child: InkWell(
        onTap: () {
          Navigator.of(context).push(
            MaterialPageRoute<void>(
              builder: (_) => CampaignDetailPage(campaign: campaign),
            ),
          );
        },
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            Stack(
              children: <Widget>[
                NetImage(url: img, height: 170),
                Positioned(
                  top: 12,
                  left: 12,
                  child: Container(
                    padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
                    decoration: BoxDecoration(
                      color: kGold,
                      borderRadius: BorderRadius.circular(999),
                    ),
                    child: Text(
                      status.toUpperCase(),
                      style: const TextStyle(color: kNavy, fontSize: 11, fontWeight: FontWeight.w900),
                    ),
                  ),
                ),
              ],
            ),
            Padding(
              padding: const EdgeInsets.all(16),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: <Widget>[
                  Text(
                    campaignTitle(campaign),
                    style: const TextStyle(fontSize: 18, fontWeight: FontWeight.w800),
                  ),
                  const SizedBox(height: 6),
                  Text(
                    campaignPrize(campaign),
                    style: const TextStyle(fontSize: 22, fontWeight: FontWeight.w900, color: kGold),
                  ),
                  const SizedBox(height: 10),
                  Wrap(
                    spacing: 14,
                    runSpacing: 6,
                    children: <Widget>[
                      if (price > 0)
                        _meta(Icons.confirmation_number_outlined, 'টিকেট ${money(price)}'),
                      if (total > 0)
                        _meta(Icons.groups_outlined, 'বিক্রিত ${groupNum(sold)} / ${groupNum(total)}'),
                      if (campaignDrawRaw(campaign).isNotEmpty)
                        _meta(Icons.event_outlined, 'ড্র: ${fmtDate(campaignDrawRaw(campaign))}'),
                    ],
                  ),
                  if (total > 0) ...<Widget>[
                    const SizedBox(height: 12),
                    ClipRRect(
                      borderRadius: BorderRadius.circular(999),
                      child: LinearProgressIndicator(
                        value: (sold / total).clamp(0, 1).toDouble(),
                        minHeight: 8,
                        backgroundColor: kNavy3,
                        valueColor: const AlwaysStoppedAnimation<Color>(kGold),
                      ),
                    ),
                  ],
                  if (draw != null && draw.isAfter(DateTime.now())) ...<Widget>[
                    const SizedBox(height: 14),
                    const Text('ড্র শুরু হতে বাকি', style: TextStyle(color: kMuted, fontSize: 12)),
                    const SizedBox(height: 6),
                    CountdownText(target: draw),
                  ],
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _meta(IconData icon, String text) {
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: <Widget>[
        Icon(icon, size: 16, color: kGold),
        const SizedBox(width: 5),
        Text(text, style: const TextStyle(color: Colors.white70, fontSize: 13)),
      ],
    );
  }
}

class CampaignDetailPage extends StatefulWidget {
  const CampaignDetailPage({super.key, required this.campaign});
  final Json campaign;
  @override
  State<CampaignDetailPage> createState() => _CampaignDetailPageState();
}

class _CampaignDetailPageState extends State<CampaignDetailPage> {
  late Future<Json> _future;

  @override
  void initState() {
    super.initState();
    _future = _load();
  }

  Future<Json> _load() async {
    final String id = campaignId(widget.campaign);
    if (id.isEmpty) return widget.campaign;
    try {
      final dynamic data = await Api.get('campaign.php', <String, String>{'id': id});
      final Json m = asMap(data);
      final Json inner = asMap(m['campaign']);
      final Json result = inner.isNotEmpty ? inner : m;
      // Keep list data as a base so missing detail fields still render.
      return <String, dynamic>{...widget.campaign, ...result};
    } catch (_) {
      return widget.campaign;
    }
  }

  Future<void> _refresh() async {
    setState(() => _future = _load());
    try {
      await _future;
    } catch (_) {}
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text('ক্যাম্পেইন বিস্তারিত')),
      body: FutureBuilder<Json>(
        future: _future,
        builder: (BuildContext context, AsyncSnapshot<Json> snap) {
          if (snap.connectionState == ConnectionState.waiting) {
            return const Center(child: CircularProgressIndicator());
          }
          final Json c = snap.data ?? widget.campaign;
          final String id = campaignId(c);
          final String img = imageUrl(s(c, <String>['image_url', 'image', 'banner_url', 'photo_url']));
          final String desc = stripHtml(s(c, <String>['description', 'details', 'body']));
          final num price = n(c, <String>['ticket_price', 'price']);
          final num sold = n(c, <String>['sold', 'sold_tickets', 'tickets_sold', '_sold']);
          final num total = n(c, <String>['total_tickets', 'total_ticket', 'max_tickets', 'ticket_limit']);
          final DateTime? draw = parseDate(campaignDrawRaw(c));
          final bool ended = draw != null && draw.isBefore(DateTime.now());

          return RefreshIndicator(
            color: kGold,
            onRefresh: _refresh,
            child: ListView(
              physics: const AlwaysScrollableScrollPhysics(),
              padding: const EdgeInsets.fromLTRB(16, 12, 16, 28),
              children: <Widget>[
                ClipRRect(
                  borderRadius: BorderRadius.circular(18),
                  child: NetImage(url: img, height: 220),
                ),
                const SizedBox(height: 18),
                Text(
                  campaignTitle(c),
                  style: const TextStyle(fontSize: 24, fontWeight: FontWeight.w900),
                ),
                const SizedBox(height: 8),
                Text(
                  campaignPrize(c),
                  style: const TextStyle(fontSize: 30, fontWeight: FontWeight.w900, color: kGold),
                ),
                const SizedBox(height: 16),
                Container(
                  padding: const EdgeInsets.all(16),
                  decoration: BoxDecoration(
                    color: kNavy2,
                    borderRadius: BorderRadius.circular(16),
                    border: Border.all(color: kNavy3),
                  ),
                  child: Column(
                    children: <Widget>[
                      InfoRow('টিকেটের দাম', price > 0 ? money(price) : ''),
                      InfoRow('ড্রয়ের তারিখ', fmtDate(campaignDrawRaw(c))),
                      InfoRow('অবস্থা', s(c, <String>['status'])),
                      InfoRow(
                        'বিক্রিত টিকেট',
                        total > 0 ? '${groupNum(sold)} / ${groupNum(total)}' : '',
                      ),
                      InfoRow(
                        'জনপ্রতি সর্বোচ্চ',
                        n(c, <String>['per_user_limit']) > 0
                            ? '${groupNum(n(c, <String>['per_user_limit']))}টি'
                            : '',
                      ),
                    ],
                  ),
                ),
                if (draw != null && !ended) ...<Widget>[
                  const SectionTitle('ড্র শুরু হতে বাকি'),
                  CountdownText(target: draw, big: true),
                ],
                if (desc.isNotEmpty) ...<Widget>[
                  const SectionTitle('বিস্তারিত'),
                  Text(desc, style: const TextStyle(color: Colors.white70, height: 1.6)),
                ],
                const SizedBox(height: 26),
                GoldButton(
                  label: ended ? 'ড্র শেষ হয়ে গেছে' : 'টিকেট কিনুন (ওয়েবসাইটে)',
                  icon: Icons.open_in_browser,
                  onPressed: (ended || id.isEmpty)
                      ? null
                      : () => openExternal(context, '$kSiteBase/campaign.php?id=$id'),
                ),
                const SizedBox(height: 10),
                const Text(
                  'পেমেন্ট ও টিকেট বাছাই নিরাপদে ওয়েবসাইটে সম্পন্ন হবে। অ্যাপের ভিতরে কোনো পেমেন্ট নেওয়া হয় না।',
                  textAlign: TextAlign.center,
                  style: TextStyle(color: kMuted, fontSize: 12, height: 1.5),
                ),
              ],
            ),
          );
        },
      ),
    );
  }
}

// ---------------------------------------------------------------------------
// Winners + results
// ---------------------------------------------------------------------------

class WinnersData {
  WinnersData(this.winners, this.results, this.winnersError, this.resultsError);
  final List<Json> winners;
  final List<Json> results;
  final String winnersError;
  final String resultsError;
}

class WinnersPage extends StatefulWidget {
  const WinnersPage({super.key});
  @override
  State<WinnersPage> createState() => _WinnersPageState();
}

class _WinnersPageState extends State<WinnersPage> {
  late Future<WinnersData> _future;
  int _tab = 0; // 0 = winners, 1 = results

  @override
  void initState() {
    super.initState();
    _future = _load();
  }

  Future<WinnersData> _load() async {
    List<Json> winners = <Json>[];
    List<Json> results = <Json>[];
    String wErr = '';
    String rErr = '';
    try {
      winners = asList(await Api.get('winners.php'), <String>['winners', 'items']);
    } catch (e) {
      wErr = e.toString();
    }
    try {
      results = asList(await Api.get('results.php'), <String>['results', 'items', 'campaigns']);
    } catch (e) {
      rErr = e.toString();
    }
    if (wErr.isNotEmpty && rErr.isNotEmpty) throw ApiException(wErr);
    return WinnersData(winners, results, wErr, rErr);
  }

  Future<void> _refresh() async {
    setState(() => _future = _load());
    try {
      await _future;
    } catch (_) {}
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text('বিজয়ী ও ফলাফল', style: TextStyle(fontWeight: FontWeight.w800))),
      body: FutureBuilder<WinnersData>(
        future: _future,
        builder: (BuildContext context, AsyncSnapshot<WinnersData> snap) {
          if (snap.connectionState == ConnectionState.waiting) {
            return const Center(child: CircularProgressIndicator());
          }
          if (snap.hasError) {
            return Center(child: ErrorBox(message: snap.error.toString(), onRetry: _refresh));
          }
          final WinnersData data = snap.data!;
          return RefreshIndicator(
            color: kGold,
            onRefresh: _refresh,
            child: ListView(
              physics: const AlwaysScrollableScrollPhysics(),
              padding: const EdgeInsets.fromLTRB(16, 12, 16, 28),
              children: <Widget>[
                SegmentedButton<int>(
                  segments: const <ButtonSegment<int>>[
                    ButtonSegment<int>(value: 0, label: Text('বিজয়ী'), icon: Icon(Icons.emoji_events)),
                    ButtonSegment<int>(value: 1, label: Text('ড্র ফলাফল'), icon: Icon(Icons.list_alt)),
                  ],
                  selected: <int>{_tab},
                  onSelectionChanged: (Set<int> v) => setState(() => _tab = v.first),
                  style: SegmentedButton.styleFrom(
                    backgroundColor: kNavy2,
                    foregroundColor: kMuted,
                    selectedBackgroundColor: kGold,
                    selectedForegroundColor: kNavy,
                  ),
                ),
                const SizedBox(height: 18),
                if (_tab == 0) ...<Widget>[
                  if (data.winnersError.isNotEmpty)
                    ErrorBox(message: data.winnersError, onRetry: _refresh)
                  else if (data.winners.isEmpty)
                    const EmptyBox(
                      icon: Icons.emoji_events_outlined,
                      message: 'এখনো কোনো বিজয়ী ঘোষণা করা হয়নি।\nড্র শেষ হলে ফলাফল এখানে প্রকাশ করা হবে।',
                    )
                  else
                    ...data.winners.map((Json w) => WinnerCard(winner: w)),
                ] else ...<Widget>[
                  if (data.resultsError.isNotEmpty)
                    ErrorBox(message: data.resultsError, onRetry: _refresh)
                  else if (data.results.isEmpty)
                    const EmptyBox(
                      icon: Icons.list_alt,
                      message: 'এখনো কোনো সম্পন্ন ড্র নেই।\nড্র শেষ হলে ফলাফল এখানে থাকবে।',
                    )
                  else
                    ...data.results.map((Json r) => ResultCard(result: r)),
                ],
              ],
            ),
          );
        },
      ),
    );
  }
}

/// Red/gold winner showcase card, mirroring the website design.
class WinnerCard extends StatelessWidget {
  const WinnerCard({super.key, required this.winner});
  final Json winner;

  @override
  Widget build(BuildContext context) {
    final String name = s(
      winner,
      <String>['display_name', 'full_name', 'name', 'user_name', 'winner_name'],
      'LUCKORA Winner',
    );
    final String photo = imageUrl(s(winner, <String>['photo_url', 'photo', 'image_url', 'image']));
    final String ticket = s(winner, <String>['ticket_no', 'ticket', 'ticket_number', 'winning_ticket']);
    final String series = s(winner, <String>['campaign_title', 'title', 'campaign'], 'LUCKORA');
    final String district = s(winner, <String>['district', 'city', 'location', 'address']);

    return Container(
      margin: const EdgeInsets.only(bottom: 18),
      decoration: BoxDecoration(
        color: Colors.white,
        borderRadius: BorderRadius.circular(20),
        boxShadow: <BoxShadow>[
          BoxShadow(color: kRed.withValues(alpha: 0.25), blurRadius: 22, offset: const Offset(0, 8)),
        ],
      ),
      clipBehavior: Clip.antiAlias,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Stack(
            children: <Widget>[
              Container(
                height: 230,
                width: double.infinity,
                decoration: const BoxDecoration(
                  gradient: LinearGradient(
                    colors: <Color>[Color(0xFFD81F26), Color(0xFFA80F18), kRedDark],
                    begin: Alignment.topLeft,
                    end: Alignment.bottomRight,
                  ),
                ),
                child: photo.isEmpty
                    ? const Center(
                        child: Icon(Icons.emoji_events_outlined, size: 96, color: Color(0xFFFFD873)),
                      )
                    : Image.network(
                        photo,
                        fit: BoxFit.cover,
                        alignment: Alignment.topCenter,
                        errorBuilder: (_, __, ___) => const Center(
                          child: Icon(Icons.emoji_events_outlined, size: 96, color: Color(0xFFFFD873)),
                        ),
                      ),
              ),
              if (ticket.isNotEmpty)
                Positioned(
                  top: 16,
                  right: 16,
                  child: Container(
                    decoration: BoxDecoration(
                      borderRadius: BorderRadius.circular(12),
                      boxShadow: <BoxShadow>[
                        BoxShadow(color: Colors.black.withValues(alpha: 0.25), blurRadius: 10),
                      ],
                    ),
                    clipBehavior: Clip.antiAlias,
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: <Widget>[
                        Container(
                          color: const Color(0xFFB30F18),
                          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 9),
                          child: const Text(
                            'Ticket',
                            style: TextStyle(color: Colors.white, fontWeight: FontWeight.w800, fontSize: 13),
                          ),
                        ),
                        Container(
                          color: kRedDark,
                          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 9),
                          child: Text(
                            ticketLabel(ticket),
                            style: const TextStyle(
                              color: Colors.white,
                              fontWeight: FontWeight.w900,
                              fontSize: 17,
                              letterSpacing: 1,
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
            ],
          ),
          Padding(
            padding: const EdgeInsets.all(20),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                Text(
                  name,
                  style: const TextStyle(fontSize: 24, fontWeight: FontWeight.w900, color: Color(0xFF0B2E1F)),
                ),
                const SizedBox(height: 6),
                Row(
                  children: <Widget>[
                    Container(
                      width: 20,
                      height: 20,
                      decoration: const BoxDecoration(color: Color(0xFF0A7A5C), shape: BoxShape.circle),
                      child: Center(
                        child: Container(
                          width: 11,
                          height: 11,
                          decoration: const BoxDecoration(color: Color(0xFFE0262E), shape: BoxShape.circle),
                        ),
                      ),
                    ),
                    const SizedBox(width: 7),
                    Expanded(
                      child: Text(
                        district.isEmpty ? 'বাংলাদেশ' : '📍 $district, বাংলাদেশ',
                        style: const TextStyle(color: Color(0xFF5B6A86)),
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 16),
                Container(
                  padding: const EdgeInsets.all(16),
                  decoration: BoxDecoration(
                    gradient: const LinearGradient(
                      colors: <Color>[Color(0xFFFFF3F3), Color(0xFFFFF8EC)],
                    ),
                    borderRadius: BorderRadius.circular(14),
                  ),
                  child: Row(
                    children: <Widget>[
                      const Icon(Icons.emoji_events, size: 40, color: Color(0xFFC7952E)),
                      const SizedBox(width: 14),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: <Widget>[
                            Text(
                              campaignPrize(winner),
                              style: const TextStyle(
                                fontSize: 28,
                                fontWeight: FontWeight.w900,
                                color: kRed,
                                height: 1.1,
                              ),
                            ),
                            const SizedBox(height: 3),
                            Text(
                              '$series | Grand Prize',
                              style: const TextStyle(color: Color(0xFF5B6A86), fontSize: 13),
                            ),
                          ],
                        ),
                      ),
                    ],
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

class ResultCard extends StatelessWidget {
  const ResultCard({super.key, required this.result});
  final Json result;

  @override
  Widget build(BuildContext context) {
    final String winnerName = s(
      result,
      <String>['display_name', 'winner_name', 'user_name', 'full_name', 'name'],
    );
    final String ticket = s(
      result,
      <String>['ticket_no', 'winning_ticket', 'winner_ticket', 'ticket'],
    );
    return Container(
      margin: const EdgeInsets.only(bottom: 14),
      padding: const EdgeInsets.all(18),
      decoration: BoxDecoration(
        color: kNavy2,
        borderRadius: BorderRadius.circular(16),
        border: Border.all(color: kNavy3),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: <Widget>[
              Expanded(
                child: Text(
                  campaignTitle(result),
                  style: const TextStyle(fontSize: 17, fontWeight: FontWeight.w800),
                ),
              ),
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
                decoration: BoxDecoration(color: kNavy3, borderRadius: BorderRadius.circular(999)),
                child: Text(
                  s(result, <String>['status'], 'Completed'),
                  style: const TextStyle(fontSize: 11, fontWeight: FontWeight.w700, color: kGold),
                ),
              ),
            ],
          ),
          const SizedBox(height: 8),
          Text(
            campaignPrize(result),
            style: const TextStyle(fontSize: 20, fontWeight: FontWeight.w900, color: kGold),
          ),
          const SizedBox(height: 8),
          InfoRow('ড্রয়ের তারিখ', fmtDate(campaignDrawRaw(result))),
          InfoRow('বিজয়ী', winnerName),
          InfoRow(
            'শহর',
            () {
              final Object? w = result['winner'];
              final String c = w is Map
                  ? s(Map<String, dynamic>.from(w), <String>['city'])
                  : s(result, <String>['city']);
              return c.isEmpty ? 'বাংলাদেশ' : '📍 $c, বাংলাদেশ';
            }(),
          ),
          InfoRow('বিজয়ী টিকেট', ticket.isEmpty ? '' : ticketLabel(ticket), valueColor: kGold),
          InfoRow(
            'বিক্রিত টিকেট',
            n(result, <String>['sold', 'sold_tickets']) > 0
                ? groupNum(n(result, <String>['sold', 'sold_tickets']))
                : '',
          ),
        ],
      ),
    );
  }
}

// ---------------------------------------------------------------------------
// Verify ticket
// ---------------------------------------------------------------------------

class VerifyPage extends StatefulWidget {
  const VerifyPage({super.key});
  @override
  State<VerifyPage> createState() => _VerifyPageState();
}

class _VerifyPageState extends State<VerifyPage> {
  final TextEditingController _controller = TextEditingController();
  bool _busy = false;
  Json? _result;
  String _error = '';

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  Future<void> _verify() async {
    final String ticket = _controller.text.trim();
    if (ticket.isEmpty) {
      showSnack(context, 'টিকেট নম্বর লিখুন');
      return;
    }
    setState(() {
      _busy = true;
      _error = '';
      _result = null;
    });
    try {
      final dynamic data = await Api.get('verify.php', <String, String>{'ticket': ticket});
      Json m = asMap(data);
      final Json inner = asMap(m['ticket']);
      if (inner.isNotEmpty) m = <String, dynamic>{...m, ...inner};
      if (!mounted) return;
      setState(() => _result = m);
    } catch (e) {
      if (!mounted) return;
      setState(() => _error = e.toString());
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text('টিকেট যাচাই', style: TextStyle(fontWeight: FontWeight.w800))),
      body: ListView(
        padding: const EdgeInsets.fromLTRB(16, 16, 16, 28),
        children: <Widget>[
          Container(
            padding: const EdgeInsets.all(20),
            decoration: BoxDecoration(
              color: kNavy2,
              borderRadius: BorderRadius.circular(18),
              border: Border.all(color: kNavy3),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                const Icon(Icons.verified, size: 40, color: kGold),
                const SizedBox(height: 12),
                const Text(
                  'আপনার টিকেটটি আসল কি না যাচাই করুন',
                  style: TextStyle(fontSize: 18, fontWeight: FontWeight.w800),
                ),
                const SizedBox(height: 6),
                const Text(
                  'টিকেট নম্বরটি লিখে যাচাই বোতামে চাপ দিন।',
                  style: TextStyle(color: kMuted),
                ),
                const SizedBox(height: 18),
                TextField(
                  controller: _controller,
                  keyboardType: TextInputType.number,
                  textInputAction: TextInputAction.search,
                  onSubmitted: (_) => _verify(),
                  style: const TextStyle(fontSize: 20, fontWeight: FontWeight.w800, letterSpacing: 2),
                  decoration: const InputDecoration(
                    labelText: 'টিকেট নম্বর',
                    hintText: 'যেমন: 000123',
                    prefixIcon: Icon(Icons.confirmation_number_outlined, color: kGold),
                  ),
                ),
                const SizedBox(height: 16),
                GoldButton(label: 'যাচাই করুন', icon: Icons.search, busy: _busy, onPressed: _verify),
              ],
            ),
          ),
          if (_error.isNotEmpty) ...<Widget>[
            const SizedBox(height: 18),
            Container(
              padding: const EdgeInsets.all(18),
              decoration: BoxDecoration(
                color: kRedDark.withValues(alpha: 0.35),
                borderRadius: BorderRadius.circular(16),
                border: Border.all(color: kRed),
              ),
              child: Row(
                children: <Widget>[
                  const Icon(Icons.cancel, color: Color(0xFFFF6B6B)),
                  const SizedBox(width: 12),
                  Expanded(child: Text(_error, style: const TextStyle(height: 1.45))),
                ],
              ),
            ),
          ],
          if (_result != null) ...<Widget>[
            const SizedBox(height: 18),
            _VerifyResultCard(result: _result!),
          ],
        ],
      ),
    );
  }
}

class _VerifyResultCard extends StatelessWidget {
  const _VerifyResultCard({required this.result});
  final Json result;

  @override
  Widget build(BuildContext context) {
    final String status = s(result, <String>['status', 'state']);
    final bool isWinner = truthy(result['is_winner']) ||
        truthy(result['winner']) ||
        status.toLowerCase().contains('win');
    final bool valid = !truthy(result['invalid']) &&
        status.toLowerCase() != 'invalid' &&
        status.toLowerCase() != 'not_found';
    final Color accent = isWinner ? kGold : (valid ? kGreen : const Color(0xFFFF6B6B));
    final String headline = isWinner
        ? 'অভিনন্দন! এই টিকেটটি বিজয়ী'
        : (valid ? 'টিকেটটি বৈধ' : 'টিকেটটি বৈধ নয়');

    return Container(
      padding: const EdgeInsets.all(20),
      decoration: BoxDecoration(
        color: kNavy2,
        borderRadius: BorderRadius.circular(18),
        border: Border.all(color: accent, width: 1.6),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Row(
            children: <Widget>[
              Icon(isWinner ? Icons.emoji_events : Icons.verified, color: accent, size: 32),
              const SizedBox(width: 12),
              Expanded(
                child: Text(
                  headline,
                  style: TextStyle(fontSize: 18, fontWeight: FontWeight.w900, color: accent),
                ),
              ),
            ],
          ),
          const SizedBox(height: 14),
          InfoRow(
            'টিকেট নম্বর',
            ticketLabel(s(result, <String>['ticket_no', 'ticket', 'ticket_number'])),
            valueColor: kGold,
          ),
          InfoRow('ক্যাম্পেইন', s(result, <String>['campaign_title', 'title', 'campaign'])),
          InfoRow('পুরস্কার', campaignPrize(result)),
          InfoRow('অবস্থা', status),
          InfoRow('মালিক', s(result, <String>['owner_name', 'user_name', 'name', 'full_name'])),
          InfoRow('ড্রয়ের তারিখ', fmtDate(campaignDrawRaw(result))),
          InfoRow(
            'ক্রয়ের তারিখ',
            fmtDate(s(result, <String>['purchased_at', 'created_at', 'bought_at'])),
          ),
        ],
      ),
    );
  }
}

// ---------------------------------------------------------------------------
// Login
// ---------------------------------------------------------------------------

class LoginPage extends StatefulWidget {
  const LoginPage({super.key});
  @override
  State<LoginPage> createState() => _LoginPageState();
}

class _LoginPageState extends State<LoginPage> {
  final TextEditingController _identifier = TextEditingController();
  final TextEditingController _password = TextEditingController();
  bool _busy = false;
  bool _obscure = true;
  String _error = '';

  @override
  void dispose() {
    _identifier.dispose();
    _password.dispose();
    super.dispose();
  }

  Future<void> _login() async {
    final String identifier = _identifier.text.trim();
    final String password = _password.text;
    if (identifier.isEmpty || password.isEmpty) {
      showSnack(context, 'মোবাইল/ইমেইল ও পাসওয়ার্ড দিন');
      return;
    }
    setState(() {
      _busy = true;
      _error = '';
    });
    try {
      final dynamic data = await Api.post('login.php', <String, dynamic>{
        'identifier': identifier,
        'password': password,
      });
      final Json m = asMap(data);
      final String token = s(m, <String>['token', 'access_token', 'api_token']);
      if (token.isEmpty) {
        throw ApiException('লগইন সফল হলেও টোকেন পাওয়া যায়নি। আবার চেষ্টা করুন।');
      }
      Json user = asMap(m['user']);
      await Api.saveSession(token, user.isEmpty ? null : user);
      if (user.isEmpty) {
        try {
          user = asMap(await Api.get('me.php'));
          final Json inner = asMap(user['user']);
          await Api.saveSession(token, inner.isNotEmpty ? inner : user);
        } catch (_) {}
      }
      if (!mounted) return;
      showSnack(context, 'লগইন সফল হয়েছে');
      Navigator.of(context).pop(true);
    } catch (e) {
      if (!mounted) return;
      setState(() => _error = e.toString());
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text('লগইন')),
      body: ListView(
        padding: const EdgeInsets.fromLTRB(20, 24, 20, 28),
        children: <Widget>[
          Center(
            child: Image.asset(
              'assets/logo.png',
              height: 150,
              fit: BoxFit.contain,
              errorBuilder: (_, __, ___) =>
                  const Icon(Icons.emoji_events, size: 64, color: kGold),
            ),
          ),
          const SizedBox(height: 14),
          const Text(
            'LUCKORA-তে লগইন করুন',
            textAlign: TextAlign.center,
            style: TextStyle(fontSize: 22, fontWeight: FontWeight.w900),
          ),
          const SizedBox(height: 6),
          const Text(
            'ওয়েবসাইটের অ্যাকাউন্ট দিয়েই লগইন করুন।',
            textAlign: TextAlign.center,
            style: TextStyle(color: kMuted),
          ),
          const SizedBox(height: 28),
          TextField(
            controller: _identifier,
            keyboardType: TextInputType.emailAddress,
            textInputAction: TextInputAction.next,
            decoration: const InputDecoration(
              labelText: 'মোবাইল নম্বর / ইমেইল',
              prefixIcon: Icon(Icons.person_outline, color: kGold),
            ),
          ),
          const SizedBox(height: 14),
          TextField(
            controller: _password,
            obscureText: _obscure,
            textInputAction: TextInputAction.done,
            onSubmitted: (_) => _login(),
            decoration: InputDecoration(
              labelText: 'পাসওয়ার্ড',
              prefixIcon: const Icon(Icons.lock_outline, color: kGold),
              suffixIcon: IconButton(
                icon: Icon(_obscure ? Icons.visibility_outlined : Icons.visibility_off_outlined),
                onPressed: () => setState(() => _obscure = !_obscure),
              ),
            ),
          ),
          if (_error.isNotEmpty) ...<Widget>[
            const SizedBox(height: 14),
            Text(_error, style: const TextStyle(color: Color(0xFFFF6B6B), height: 1.45)),
          ],
          const SizedBox(height: 22),
          GoldButton(label: 'লগইন করুন', icon: Icons.login, busy: _busy, onPressed: _login),
          const SizedBox(height: 12),
          TextButton(
            onPressed: () => openExternal(context, '$kSiteBase/forgot_password.php'),
            child: const Text('পাসওয়ার্ড ভুলে গেছেন?', style: TextStyle(color: kGold)),
          ),
          TextButton(
            onPressed: () => openExternal(context, '$kSiteBase/register.php'),
            child: const Text(
              'অ্যাকাউন্ট নেই? ওয়েবসাইটে রেজিস্টার করুন',
              style: TextStyle(color: kMuted),
            ),
          ),
        ],
      ),
    );
  }
}

class LoginPrompt extends StatelessWidget {
  const LoginPrompt({super.key, required this.message});
  final String message;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.all(24),
      child: Column(
        mainAxisAlignment: MainAxisAlignment.center,
        children: <Widget>[
          const Icon(Icons.lock_outline, size: 56, color: kGold),
          const SizedBox(height: 16),
          Text(message, textAlign: TextAlign.center, style: const TextStyle(color: kMuted, height: 1.5)),
          const SizedBox(height: 22),
          GoldButton(
            label: 'লগইন করুন',
            icon: Icons.login,
            onPressed: () {
              Navigator.of(context).push(
                MaterialPageRoute<void>(builder: (_) => const LoginPage()),
              );
            },
          ),
        ],
      ),
    );
  }
}

// ---------------------------------------------------------------------------
// My tickets + orders
// ---------------------------------------------------------------------------

class MyData {
  MyData(this.tickets, this.orders, this.ticketsError, this.ordersError);
  final List<Json> tickets;
  final List<Json> orders;
  final String ticketsError;
  final String ordersError;
}

class MyTicketsPage extends StatefulWidget {
  const MyTicketsPage({super.key});
  @override
  State<MyTicketsPage> createState() => _MyTicketsPageState();
}

class _MyTicketsPageState extends State<MyTicketsPage> {
  Future<MyData>? _future;
  int _tab = 0;

  @override
  void initState() {
    super.initState();
    if (Api.isLoggedIn) _future = _load();
  }

  Future<MyData> _load() async {
    List<Json> tickets = <Json>[];
    List<Json> orders = <Json>[];
    String tErr = '';
    String oErr = '';
    try {
      tickets = asList(await Api.get('my_tickets.php'), <String>['tickets', 'items']);
    } catch (e) {
      tErr = e.toString();
    }
    try {
      orders = asList(await Api.get('my_orders.php'), <String>['orders', 'items']);
    } catch (e) {
      oErr = e.toString();
    }
    if (tErr.isNotEmpty && oErr.isNotEmpty) throw ApiException(tErr);
    return MyData(tickets, orders, tErr, oErr);
  }

  Future<void> _refresh() async {
    if (!Api.isLoggedIn) return;
    setState(() => _future = _load());
    try {
      await _future;
    } catch (_) {}
  }

  @override
  Widget build(BuildContext context) {
    if (!Api.isLoggedIn) {
      return Scaffold(
        appBar: AppBar(title: const Text('আমার টিকেট', style: TextStyle(fontWeight: FontWeight.w800))),
        body: const LoginPrompt(message: 'আপনার কেনা টিকেট ও অর্ডার দেখতে লগইন করুন।'),
      );
    }
    _future ??= _load();
    return Scaffold(
      appBar: AppBar(title: const Text('আমার টিকেট', style: TextStyle(fontWeight: FontWeight.w800))),
      body: FutureBuilder<MyData>(
        future: _future,
        builder: (BuildContext context, AsyncSnapshot<MyData> snap) {
          if (snap.connectionState == ConnectionState.waiting) {
            return const Center(child: CircularProgressIndicator());
          }
          if (snap.hasError) {
            return Center(child: ErrorBox(message: snap.error.toString(), onRetry: _refresh));
          }
          final MyData data = snap.data!;
          return RefreshIndicator(
            color: kGold,
            onRefresh: _refresh,
            child: ListView(
              physics: const AlwaysScrollableScrollPhysics(),
              padding: const EdgeInsets.fromLTRB(16, 12, 16, 28),
              children: <Widget>[
                SegmentedButton<int>(
                  segments: <ButtonSegment<int>>[
                    ButtonSegment<int>(
                      value: 0,
                      label: Text('টিকেট (${data.tickets.length})'),
                      icon: const Icon(Icons.confirmation_number),
                    ),
                    ButtonSegment<int>(
                      value: 1,
                      label: Text('অর্ডার (${data.orders.length})'),
                      icon: const Icon(Icons.receipt_long),
                    ),
                  ],
                  selected: <int>{_tab},
                  onSelectionChanged: (Set<int> v) => setState(() => _tab = v.first),
                  style: SegmentedButton.styleFrom(
                    backgroundColor: kNavy2,
                    foregroundColor: kMuted,
                    selectedBackgroundColor: kGold,
                    selectedForegroundColor: kNavy,
                  ),
                ),
                const SizedBox(height: 18),
                if (_tab == 0) ...<Widget>[
                  if (data.ticketsError.isNotEmpty)
                    ErrorBox(message: data.ticketsError, onRetry: _refresh)
                  else if (data.tickets.isEmpty)
                    const EmptyBox(
                      icon: Icons.confirmation_number_outlined,
                      message: 'এখনো কোনো টিকেট কেনা হয়নি।\nহোম থেকে ক্যাম্পেইন বেছে টিকেট কিনুন।',
                    )
                  else
                    ...data.tickets.map((Json t) => _TicketCard(ticket: t)),
                ] else ...<Widget>[
                  if (data.ordersError.isNotEmpty)
                    ErrorBox(message: data.ordersError, onRetry: _refresh)
                  else if (data.orders.isEmpty)
                    const EmptyBox(
                      icon: Icons.receipt_long_outlined,
                      message: 'এখনো কোনো অর্ডার নেই।',
                    )
                  else
                    ...data.orders.map((Json o) => _OrderCard(order: o)),
                ],
              ],
            ),
          );
        },
      ),
    );
  }
}

class _TicketCard extends StatelessWidget {
  const _TicketCard({required this.ticket});
  final Json ticket;

  @override
  Widget build(BuildContext context) {
    final String status = s(ticket, <String>['status', 'state']);
    final bool winner = truthy(ticket['is_winner']) || status.toLowerCase().contains('win');
    return Container(
      margin: const EdgeInsets.only(bottom: 14),
      decoration: BoxDecoration(
        color: kNavy2,
        borderRadius: BorderRadius.circular(16),
        border: Border.all(color: winner ? kGold : kNavy3, width: winner ? 1.6 : 1),
      ),
      child: Row(
        children: <Widget>[
          Container(
            width: 92,
            padding: const EdgeInsets.symmetric(vertical: 22, horizontal: 8),
            decoration: BoxDecoration(
              color: winner ? kGold : kNavy3,
              borderRadius: const BorderRadius.horizontal(left: Radius.circular(16)),
            ),
            child: Column(
              children: <Widget>[
                Icon(
                  winner ? Icons.emoji_events : Icons.confirmation_number,
                  color: winner ? kNavy : kGold,
                ),
                const SizedBox(height: 6),
                Text(
                  ticketLabel(s(ticket, <String>['ticket_no', 'ticket', 'ticket_number', 'number'])),
                  textAlign: TextAlign.center,
                  style: TextStyle(
                    fontWeight: FontWeight.w900,
                    fontSize: 15,
                    color: winner ? kNavy : Colors.white,
                  ),
                ),
              ],
            ),
          ),
          Expanded(
            child: Padding(
              padding: const EdgeInsets.all(14),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: <Widget>[
                  Text(
                    s(ticket, <String>['campaign_title', 'title', 'campaign'], 'LUCKORA ক্যাম্পেইন'),
                    style: const TextStyle(fontWeight: FontWeight.w800, fontSize: 15),
                  ),
                  const SizedBox(height: 6),
                  if (winner)
                    const Text(
                      'বিজয়ী টিকেট!',
                      style: TextStyle(color: kGold, fontWeight: FontWeight.w900),
                    )
                  else if (status.isNotEmpty)
                    Text(status, style: const TextStyle(color: kMuted, fontSize: 13)),
                  if (campaignDrawRaw(ticket).isNotEmpty)
                    Padding(
                      padding: const EdgeInsets.only(top: 4),
                      child: Text(
                        'ড্র: ${fmtDate(campaignDrawRaw(ticket))}',
                        style: const TextStyle(color: kMuted, fontSize: 13),
                      ),
                    ),
                  if (s(ticket, <String>['created_at', 'purchased_at']).isNotEmpty)
                    Padding(
                      padding: const EdgeInsets.only(top: 2),
                      child: Text(
                        'কেনা: ${fmtDate(s(ticket, <String>['created_at', 'purchased_at']))}',
                        style: const TextStyle(color: kMuted, fontSize: 13),
                      ),
                    ),
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _OrderCard extends StatelessWidget {
  const _OrderCard({required this.order});
  final Json order;

  @override
  Widget build(BuildContext context) {
    final num amount = n(order, <String>['amount', 'total', 'total_amount', 'price', 'paid_amount']);
    final String status = s(order, <String>['status', 'payment_status', 'state']);
    final bool paid = status.toLowerCase().contains('paid') ||
        status.toLowerCase().contains('success') ||
        status.toLowerCase().contains('complete');
    return Container(
      margin: const EdgeInsets.only(bottom: 14),
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(
        color: kNavy2,
        borderRadius: BorderRadius.circular(16),
        border: Border.all(color: kNavy3),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Row(
            children: <Widget>[
              Expanded(
                child: Text(
                  s(order, <String>['campaign_title', 'title', 'campaign'], 'অর্ডার'),
                  style: const TextStyle(fontWeight: FontWeight.w800),
                ),
              ),
              if (status.isNotEmpty)
                Container(
                  padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
                  decoration: BoxDecoration(
                    color: (paid ? kGreen : kGold).withValues(alpha: 0.18),
                    borderRadius: BorderRadius.circular(999),
                  ),
                  child: Text(
                    status,
                    style: TextStyle(
                      fontSize: 11,
                      fontWeight: FontWeight.w800,
                      color: paid ? kGreen : kGold,
                    ),
                  ),
                ),
            ],
          ),
          const SizedBox(height: 8),
          InfoRow('অর্ডার নম্বর', s(order, <String>['order_no', 'order_id', 'id', 'invoice_id'])),
          InfoRow('পরিমাণ', amount > 0 ? money(amount) : '', valueColor: kGold),
          InfoRow(
            'টিকেট সংখ্যা',
            n(order, <String>['ticket_count', 'quantity', 'tickets']) > 0
                ? '${groupNum(n(order, <String>['ticket_count', 'quantity', 'tickets']))}টি'
                : '',
          ),
          InfoRow('তারিখ', fmtDate(s(order, <String>['created_at', 'ordered_at', 'date']))),
        ],
      ),
    );
  }
}

// ---------------------------------------------------------------------------
// Profile + support + logout
// ---------------------------------------------------------------------------

class ProfilePage extends StatefulWidget {
  const ProfilePage({super.key});
  @override
  State<ProfilePage> createState() => _ProfilePageState();
}

class _ProfilePageState extends State<ProfilePage> {
  Future<Json>? _future;
  bool _loggingOut = false;

  @override
  void initState() {
    super.initState();
    if (Api.isLoggedIn) _future = _load();
  }

  Future<Json> _load() async {
    final dynamic data = await Api.get('me.php');
    Json m = asMap(data);
    final Json inner = asMap(m['user']);
    if (inner.isNotEmpty) m = inner;
    if (m.isNotEmpty) {
      currentUser.value = m;
      final SharedPreferences prefs = await SharedPreferences.getInstance();
      await prefs.setString('luckora_user', jsonEncode(m));
    }
    return m;
  }

  Future<void> _refresh() async {
    if (!Api.isLoggedIn) return;
    setState(() => _future = _load());
    try {
      await _future;
    } catch (_) {}
  }

  Future<void> _logout() async {
    final bool? yes = await showDialog<bool>(
      context: context,
      builder: (BuildContext context) => AlertDialog(
        backgroundColor: kNavy2,
        title: const Text('লগআউট করবেন?'),
        content: const Text('আবার টিকেট দেখতে লগইন করতে হবে।'),
        actions: <Widget>[
          TextButton(
            onPressed: () => Navigator.of(context).pop(false),
            child: const Text('না', style: TextStyle(color: kMuted)),
          ),
          TextButton(
            onPressed: () => Navigator.of(context).pop(true),
            child: const Text('হ্যাঁ, লগআউট', style: TextStyle(color: kGold)),
          ),
        ],
      ),
    );
    if (yes != true) return;
    setState(() => _loggingOut = true);
    try {
      await Api.post('logout.php', <String, dynamic>{});
    } catch (_) {
      // Even if the server call fails, clear the local session.
    }
    await Api.clearSession();
    if (!mounted) return;
    setState(() => _loggingOut = false);
    showSnack(context, 'লগআউট হয়েছে');
  }

  @override
  Widget build(BuildContext context) {
    if (!Api.isLoggedIn) {
      return Scaffold(
        appBar: AppBar(title: const Text('প্রোফাইল', style: TextStyle(fontWeight: FontWeight.w800))),
        body: ListView(
          padding: const EdgeInsets.all(20),
          children: <Widget>[
            const SizedBox(height: 30),
            const Icon(Icons.person_outline, size: 64, color: kGold),
            const SizedBox(height: 16),
            const Text(
              'আপনার অ্যাকাউন্ট',
              textAlign: TextAlign.center,
              style: TextStyle(fontSize: 20, fontWeight: FontWeight.w900),
            ),
            const SizedBox(height: 8),
            const Text(
              'টিকেট, অর্ডার ও সাপোর্টের জন্য লগইন করুন।',
              textAlign: TextAlign.center,
              style: TextStyle(color: kMuted),
            ),
            const SizedBox(height: 24),
            GoldButton(
              label: 'লগইন করুন',
              icon: Icons.login,
              onPressed: () {
                Navigator.of(context).push(
                  MaterialPageRoute<void>(builder: (_) => const LoginPage()),
                );
              },
            ),
            const SizedBox(height: 14),
            _ProfileLinks(),
          ],
        ),
      );
    }

    _future ??= _load();
    return Scaffold(
      appBar: AppBar(title: const Text('প্রোফাইল', style: TextStyle(fontWeight: FontWeight.w800))),
      body: FutureBuilder<Json>(
        future: _future,
        builder: (BuildContext context, AsyncSnapshot<Json> snap) {
          if (snap.connectionState == ConnectionState.waiting && currentUser.value == null) {
            return const Center(child: CircularProgressIndicator());
          }
          final Json user = snap.data ?? currentUser.value ?? <String, dynamic>{};
          final String name = s(user, <String>['name', 'full_name', 'display_name'], 'LUCKORA সদস্য');
          return RefreshIndicator(
            color: kGold,
            onRefresh: _refresh,
            child: ListView(
              physics: const AlwaysScrollableScrollPhysics(),
              padding: const EdgeInsets.fromLTRB(16, 16, 16, 28),
              children: <Widget>[
                Container(
                  padding: const EdgeInsets.all(20),
                  decoration: BoxDecoration(
                    gradient: const LinearGradient(
                      colors: <Color>[Color(0xFF175C36), kNavy2],
                      begin: Alignment.topLeft,
                      end: Alignment.bottomRight,
                    ),
                    borderRadius: BorderRadius.circular(18),
                    border: Border.all(color: kGold.withValues(alpha: 0.35)),
                  ),
                  child: Row(
                    children: <Widget>[
                      CircleAvatar(
                        radius: 30,
                        backgroundColor: kGold,
                        child: Text(
                          name.isEmpty ? 'L' : String.fromCharCode(name.runes.first).toUpperCase(),
                          style: const TextStyle(
                            color: kNavy,
                            fontSize: 26,
                            fontWeight: FontWeight.w900,
                          ),
                        ),
                      ),
                      const SizedBox(width: 16),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: <Widget>[
                            Text(
                              name,
                              style: const TextStyle(fontSize: 20, fontWeight: FontWeight.w900),
                            ),
                            const SizedBox(height: 4),
                            Text(
                              s(user, <String>['phone', 'mobile', 'email', 'identifier']),
                              style: const TextStyle(color: kMuted),
                            ),
                          ],
                        ),
                      ),
                    ],
                  ),
                ),
                if (snap.hasError) ...<Widget>[
                  const SizedBox(height: 14),
                  ErrorBox(message: snap.error.toString(), onRetry: _refresh),
                ],
                const SectionTitle('অ্যাকাউন্টের তথ্য'),
                Container(
                  padding: const EdgeInsets.all(16),
                  decoration: BoxDecoration(
                    color: kNavy2,
                    borderRadius: BorderRadius.circular(16),
                    border: Border.all(color: kNavy3),
                  ),
                  child: Column(
                    children: <Widget>[
                      InfoRow('নাম', name),
                      InfoRow('মোবাইল', s(user, <String>['phone', 'mobile', 'phone_number'])),
                      InfoRow('ইমেইল', s(user, <String>['email'])),
                      InfoRow('জেলা', s(user, <String>['district', 'city'])),
                      InfoRow(
                        'সদস্য হয়েছেন',
                        fmtDate(s(user, <String>['created_at', 'joined_at', 'registered_at'])),
                      ),
                      InfoRow(
                        'যাচাই অবস্থা',
                        truthy(user['is_verified']) || truthy(user['verified'])
                            ? 'যাচাইকৃত'
                            : s(user, <String>['verification_status', 'kyc_status']),
                      ),
                    ],
                  ),
                ),
                const SizedBox(height: 20),
                GoldButton(
                  label: 'সাপোর্টে বার্তা পাঠান',
                  icon: Icons.support_agent,
                  onPressed: () {
                    Navigator.of(context).push(
                      MaterialPageRoute<void>(builder: (_) => const SupportPage()),
                    );
                  },
                ),
                const SizedBox(height: 14),
                _ProfileLinks(),
                const SizedBox(height: 20),
                OutlinedButton.icon(
                  onPressed: _loggingOut ? null : _logout,
                  icon: _loggingOut
                      ? const SizedBox(
                          width: 18,
                          height: 18,
                          child: CircularProgressIndicator(strokeWidth: 2),
                        )
                      : const Icon(Icons.logout),
                  label: const Text('লগআউট'),
                  style: OutlinedButton.styleFrom(
                    foregroundColor: const Color(0xFFFF6B6B),
                    side: const BorderSide(color: Color(0xFFFF6B6B)),
                    minimumSize: const Size(double.infinity, 50),
                    shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14)),
                  ),
                ),
              ],
            ),
          );
        },
      ),
    );
  }
}

class _ProfileLinks extends StatelessWidget {
  @override
  Widget build(BuildContext context) {
    final List<List<String>> links = <List<String>>[
      <String>['শর্তাবলি', '$kSiteBase/terms.php'],
      <String>['গোপনীয়তা নীতি', '$kSiteBase/privacy.php'],
      <String>['রিফান্ড নীতি', '$kSiteBase/refund.php'],
      <String>['দায়িত্বশীল অংশগ্রহণ', '$kSiteBase/responsible-play.php'],
      <String>['ওয়েবসাইট খুলুন', kSiteBase],
    ];
    return Container(
      decoration: BoxDecoration(
        color: kNavy2,
        borderRadius: BorderRadius.circular(16),
        border: Border.all(color: kNavy3),
      ),
      child: Column(
        children: links.map((List<String> link) {
          return ListTile(
            title: Text(link[0]),
            trailing: const Icon(Icons.open_in_new, size: 18, color: kGold),
            onTap: () => openExternal(context, link[1]),
          );
        }).toList(),
      ),
    );
  }
}

class SupportPage extends StatefulWidget {
  const SupportPage({super.key});
  @override
  State<SupportPage> createState() => _SupportPageState();
}

class _SupportPageState extends State<SupportPage> {
  final TextEditingController _name = TextEditingController();
  final TextEditingController _phone = TextEditingController();
  final TextEditingController _email = TextEditingController();
  final TextEditingController _subject = TextEditingController();
  final TextEditingController _message = TextEditingController();
  bool _busy = false;

  @override
  void initState() {
    super.initState();
    final Json? user = currentUser.value;
    if (user != null) {
      _name.text = s(user, <String>['name', 'full_name']);
      _phone.text = s(user, <String>['phone', 'mobile', 'phone_number']);
      _email.text = s(user, <String>['email']);
    }
  }

  @override
  void dispose() {
    _name.dispose();
    _phone.dispose();
    _email.dispose();
    _subject.dispose();
    _message.dispose();
    super.dispose();
  }

  Future<void> _send() async {
    if (_subject.text.trim().isEmpty || _message.text.trim().isEmpty) {
      showSnack(context, 'বিষয় ও বার্তা লিখুন');
      return;
    }
    setState(() => _busy = true);
    try {
      await Api.post('support.php', <String, dynamic>{
        'name': _name.text.trim(),
        'phone': _phone.text.trim(),
        'email': _email.text.trim(),
        'subject': _subject.text.trim(),
        'message': _message.text.trim(),
      });
      if (!mounted) return;
      showSnack(context, 'বার্তা পাঠানো হয়েছে। ধন্যবাদ!');
      Navigator.of(context).pop();
    } catch (e) {
      if (!mounted) return;
      showSnack(context, e.toString());
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text('সাপোর্ট')),
      body: ListView(
        padding: const EdgeInsets.fromLTRB(16, 16, 16, 28),
        children: <Widget>[
          const Text(
            'কোনো সমস্যা বা প্রশ্ন থাকলে বার্তা পাঠান।',
            style: TextStyle(color: kMuted, height: 1.5),
          ),
          const SizedBox(height: 18),
          TextField(
            controller: _name,
            decoration: const InputDecoration(labelText: 'আপনার নাম'),
          ),
          const SizedBox(height: 12),
          TextField(
            controller: _phone,
            keyboardType: TextInputType.phone,
            decoration: const InputDecoration(labelText: 'মোবাইল নম্বর'),
          ),
          const SizedBox(height: 12),
          TextField(
            controller: _email,
            keyboardType: TextInputType.emailAddress,
            decoration: const InputDecoration(labelText: 'ইমেইল (ঐচ্ছিক)'),
          ),
          const SizedBox(height: 12),
          TextField(
            controller: _subject,
            decoration: const InputDecoration(labelText: 'বিষয় *'),
          ),
          const SizedBox(height: 12),
          TextField(
            controller: _message,
            minLines: 5,
            maxLines: 8,
            decoration: const InputDecoration(
              labelText: 'আপনার বার্তা *',
              alignLabelWithHint: true,
            ),
          ),
          const SizedBox(height: 20),
          GoldButton(label: 'বার্তা পাঠান', icon: Icons.send, busy: _busy, onPressed: _send),
        ],
      ),
    );
  }
}
